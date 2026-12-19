import Foundation

/// 개발용 자동 점검: MoxaTerm --selftest <host> <port> <user> <keyPath>
/// 셸 · SFTP · 포트 포워딩을 실제 서버에 대고 확인하고 결과를 표준 출력에 쓴 뒤 종료한다.
enum SelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest"), args.count >= i + 5 else { return }
        let config = SSHConnectConfig(profileID: UUID(), displayName: "selftest", host: args[i + 1],
                                      port: Int(args[i + 2]) ?? 22, username: args[i + 3], auth: .publicKey, keyPath: args[i + 4])
        Thread.detachNewThread { run(config) }
    }

    private static func log(_ s: String) {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
    }

    private static let interaction = SSHInteraction(
        confirmHostKey: { info, changed in
            log("  host key \(info.keyType) \(info.fingerprint) changed=\(changed) → accept")
            return true
        },
        askSecret: { title, _, _, _ in
            log("  secret asked: \(title) → cancel")
            return nil
        },
        savePassword: { _ in }, savePassphrase: { _ in })

    private static func run(_ config: SSHConnectConfig) {
        var failures = 0
        func check(_ name: String, _ body: () throws -> String) {
            do {
                let detail = try body()
                log("PASS \(name)  \(detail)")
            } catch {
                failures += 1
                log("FAIL \(name)  \(error.localizedDescription)")
            }
        }

        // 1) 셸
        check("shell") {
            let sem = DispatchSemaphore(value: 0)
            let box = ProgressBox()
            var output = ""
            let lock = NSLock()
            let conn = SSHShellConnection(config: config, interaction: interaction, cols: 100, rows: 30)
            conn.onData = { d in
                lock.withLock { output += String(decoding: d, as: UTF8.self) }
                if lock.withLock({ output.contains("MOXA_OK_42") }) { sem.signal() }
            }
            conn.onState = { s in
                if case .connected = s { conn.send(Data("echo MOXA_OK_$((40+2)); stty size\r".utf8)) }
                if case .failed(let m) = s { box.setFile(m); sem.signal() }
            }
            conn.start()
            guard sem.wait(timeout: .now() + 20) == .success else { throw SSHError.timeout }
            let (_, _, failure) = box.snapshot()
            if !failure.isEmpty { throw SSHError.channel(failure) }
            // 크기 변경 확인
            Thread.sleep(forTimeInterval: 0.3)
            conn.resize(cols: 120, rows: 40)
            Thread.sleep(forTimeInterval: 0.3)
            lock.withLock { output = "" }
            conn.send(Data("stty size\r".utf8))
            Thread.sleep(forTimeInterval: 1.0)
            let sized = lock.withLock { output.contains("40 120") }
            conn.close()
            Thread.sleep(forTimeInterval: 0.3)
            guard sized else { throw SSHError.channel("pty 크기 변경이 반영되지 않음") }
            return "echo + pty resize ok"
        }

        // 2) SFTP
        let client = SFTPClient(config: config, interaction: interaction, label: "selftest")
        let base = "/tmp/moxaterm-selftest-\(UUID().uuidString.prefix(8))"
        func onQueue<T>(_ body: @escaping (SFTPClient) throws -> T) throws -> T {
            let sem = DispatchSemaphore(value: 0)
            var result: Result<T, Error>!
            Task {
                do { result = .success(try await client.run(body)) } catch { result = .failure(error) }
                sem.signal()
            }
            sem.wait()
            return try result.get()
        }
        check("sftp realpath/list") {
            let home = try onQueue { try $0.realpath(".") }
            let n = try onQueue { try $0.list(home).count }
            return "\(home) (\(n) entries)"
        }
        check("sftp mkdir/upload/download/rename/chmod/remove") {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moxa-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let src = tmp.appendingPathComponent("한글 파일.bin")
            var bytes = [UInt8](repeating: 0, count: 3 * 1024 * 1024 + 123)
            for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31) }
            try Data(bytes).write(to: src)
            let back = tmp.appendingPathComponent("back.bin")
            try onQueue { c in
                try c.mkdir(base)
                try c.upload(src, to: base + "/한글 파일.bin", progress: { _ in }, cancelled: { false })
                try c.rename(base + "/한글 파일.bin", to: base + "/renamed.bin")
                try c.chmod(base + "/renamed.bin", mode: 0o600)
                try c.download(base + "/renamed.bin", to: back, progress: { _ in }, cancelled: { false })
            }
            let perms = try onQueue { c in try c.list(base).first?.permissionString ?? "" }
            guard try Data(contentsOf: back) == Data(bytes) else { throw SSHError.sftp("내용 불일치") }
            guard perms == "-rw-------" else { throw SSHError.sftp("권한 불일치: \(perms)") }
            try onQueue { try $0.remove(base) }
            let gone = try onQueue { !$0.exists(base) }
            guard gone else { throw SSHError.sftp("삭제 안 됨") }
            return "3MB round-trip, perms \(perms)"
        }
        client.disconnect()

        // 3) 포트 포워딩: 원격의 sshd 포트로 터널을 열고 배너를 읽는다
        check("port forward") {
            let localPort = 39000 + Int.random(in: 0..<1000)
            let f = PortForwarder(config: config, interaction: interaction, localPort: localPort,
                                  remoteHost: "127.0.0.1", remotePort: config.port)
            let sem = DispatchSemaphore(value: 0)
            let box = ProgressBox()
            f.onState = { s in
                if case .running = s { sem.signal() }
                if case .failed(let m) = s { box.setFile(m); sem.signal() }
            }
            f.start()
            guard sem.wait(timeout: .now() + 15) == .success else { throw SSHError.timeout }
            let (_, _, failure) = box.snapshot()
            if !failure.isEmpty { throw SSHError.channel(failure) }
            defer { f.stop() }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(localPort).bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
            guard ok else { throw SSHError.connect("로컬 터널 포트 연결 실패") }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 256)
            let n = read(fd, &buf, buf.count)
            let banner = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard banner.hasPrefix("SSH-") else { throw SSHError.channel("배너를 받지 못함 (\(n))") }
            return banner
        }

        log(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }
}
