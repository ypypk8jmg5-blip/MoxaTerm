import Foundation
import Security

/// 개발용 자동 점검: MoxaTerm --selftest <host> <port> <user> <keyPath 또는 ->
/// 셸 · SFTP · 포트 포워딩을 실제 서버에 대고 확인하고 결과를 표준 출력에 쓴 뒤 종료한다.
///
/// 환경 변수 (명령줄에 비밀번호가 드러나지 않도록)
///   MOXATERM_TEST_PASSWORD      비밀번호 인증으로 시험 (keyPath 자리에 - )
///   MOXATERM_TEST_MB            이 크기(MB)로 올리기·내려받기 속도 측정
///   MOXATERM_TEST_FORWARD_PORT  포트 포워딩 대상 원격 포트 (기본: 접속 포트 — 컨테이너면 22)
///
/// 테스트 세션 등록: MoxaTerm --seed-sessions <credentials.tsv> <폴더>
///   name host port user password (탭 구분, 첫 줄 제목) 을 저장된 세션으로 만들고 비밀번호는 키체인에 넣는다.
enum SelfTest {
    private static let env = ProcessInfo.processInfo.environment
    private static let password = env["MOXATERM_TEST_PASSWORD"]

    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--seed-sessions"), args.count >= i + 3 {
            seedSessions(tsv: args[i + 1], folder: args[i + 2])
        }
        if let i = args.firstIndex(of: "--selftest-relay"), args.count >= i + 4 {
            let (tsv, a, b) = (args[i + 1], args[i + 2], args[i + 3])
            Thread.detachNewThread { relayTest(tsv: tsv, from: a, to: b) }
            return
        }
        guard let i = args.firstIndex(of: "--selftest"), args.count >= i + 5 else { return }
        let usePassword = args[i + 4] == "-"
        let config = SSHConnectConfig(profileID: UUID(), displayName: "selftest", host: args[i + 1],
                                      port: Int(args[i + 2]) ?? 22, username: args[i + 3],
                                      auth: usePassword ? .password : .publicKey, keyPath: usePassword ? "" : args[i + 4])
        Thread.detachNewThread { run(config) }
    }

    @MainActor
    private static func seedSessions(tsv: String, folder: String) {
        guard let text = try? String(contentsOfFile: tsv, encoding: .utf8) else {
            log("FAIL seed  \(tsv) 를 읽을 수 없음"); exit(1)
        }
        let store = SessionStore()
        var count = 0
        for line in text.split(separator: "\n").dropFirst() {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5, let port = Int(f[2]) else { continue }
            // 같은 이름이 있으면 그 세션을 고친다 (다시 실행해도 중복되지 않게)
            var p = store.profiles.first { $0.name == f[0] } ?? SessionProfile()
            p.name = f[0]; p.host = f[1]; p.port = port; p.username = f[3]
            p.auth = .password; p.folder = folder; p.followTerminalFolder = true
            store.upsert(p)
            Keychain.set(f[4], for: p.id, kind: .password)
            count += 1
        }
        log("SEEDED \(count) sessions in \(folder)")
        exit(0)
    }

    // MARK: 패널 → 패널 (서버 → 서버 중계) 점검
    // MoxaTerm --selftest-relay <credentials.tsv> <보내는 세션 이름> <받는 세션 이름>
    // 비밀번호는 tsv 에서 읽는다 (명령줄에 드러나지 않게). 두 서버의 /tmp 에만 쓰고 끝나면 지운다.

    private static func relayTest(tsv: String, from: String, to: String) {
        guard let text = try? String(contentsOfFile: tsv, encoding: .utf8) else { log("FAIL relay  \(tsv) 를 읽을 수 없음"); exit(1) }
        var rows: [String: [String]] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if f.count >= 5 { rows[f[0]] = f }
        }
        guard let ra = rows[from], let rb = rows[to] else { log("FAIL relay  세션 이름을 찾을 수 없음"); exit(1) }
        func client(_ r: [String], _ label: String) -> SFTPClient {
            let config = SSHConnectConfig(profileID: UUID(), displayName: r[0], host: r[1], port: Int(r[2]) ?? 22,
                                          username: r[3], auth: .password, keyPath: "")
            let pw = r[4]
            let inter = SSHInteraction(confirmHostKey: { _, _ in true }, askSecret: { _, _, _, _ in (pw, false) },
                                       savePassword: { _ in }, savePassphrase: { _ in })
            return SFTPClient(config: config, interaction: inter, label: label)
        }
        let src = client(ra, "relay-src"), dst = client(rb, "relay-dst")
        func sync<T>(_ body: @escaping () async throws -> T) throws -> T {
            let sem = DispatchSemaphore(value: 0)
            var result: Result<T, Error>!
            Task {
                do { result = .success(try await body()) } catch { result = .failure(error) }
                sem.signal()
            }
            sem.wait()
            return try result.get()
        }
        var failures = 0
        func check(_ name: String, _ body: () throws -> String) {
            do { log("PASS \(name)  \(try body())") } catch { failures += 1; log("FAIL \(name)  \(error.localizedDescription)") }
        }

        let tag = UUID().uuidString.prefix(6)
        let srcDir = "/tmp/moxa-relay-src-\(tag)", dstDir = "/tmp/moxa-relay-dst-\(tag)"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moxa-relay-\(tag)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mb = Int(env["MOXATERM_TEST_MB"] ?? "") ?? 64
        var data = Data(count: mb * 1024 * 1024 + 12_345)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let local = tmp.appendingPathComponent("data.bin")
        try? data.write(to: local)
        let small = Data("hello relay\n".utf8)
        let smallURL = tmp.appendingPathComponent("small.txt")
        try? small.write(to: smallURL)
        let fileName = "원본 파일.bin"

        check("relay setup") {
            try sync {
                try await src.run { c in
                    try c.mkdir(srcDir)
                    try c.upload(local, to: srcDir + "/" + fileName, progress: { _ in }, cancelled: { false })
                    try c.chmod(srcDir + "/" + fileName, mode: 0o640)
                    // 폴더 트리: 폴더/a.txt, 폴더/하위/b.txt, 빈 폴더
                    try c.mkdir(srcDir + "/폴더")
                    try c.mkdir(srcDir + "/폴더/하위")
                    try c.mkdir(srcDir + "/폴더/빈 폴더")
                    try c.upload(smallURL, to: srcDir + "/폴더/a.txt", progress: { _ in }, cancelled: { false })
                    try c.upload(smallURL, to: srcDir + "/폴더/하위/b.txt", progress: { _ in }, cancelled: { false })
                    try c.chmod(srcDir + "/폴더/하위/b.txt", mode: 0o600)
                }
                try await dst.run { c in try c.mkdir(dstDir) }
            }
            return "\(ra[0]) → \(rb[0]), \(data.count) bytes"
        }

        func fetch(_ path: String) throws -> Data {
            let back = tmp.appendingPathComponent("back-\(UUID().uuidString.prefix(6))")
            try sync { try await dst.run { c in try c.download(path, to: back, progress: { _ in }, cancelled: { false }) } }
            defer { try? FileManager.default.removeItem(at: back) }
            return try Data(contentsOf: back)
        }
        func perms(_ path: String) throws -> String {
            let dir = (path as NSString).deletingLastPathComponent
            return try sync { try await dst.run { c in try c.list(dir).first { $0.path == path }?.permissionString ?? "?" } }
        }

        for (sm, dm) in [(TransferMethod.scp, TransferMethod.scp), (.sftp, .sftp), (.scp, .sftp), (.sftp, .scp)] {
            check("relay file \(sm.rawValue)→\(dm.rawValue)") {
                let flag = AtomicFlag()
                let engine = RelayEngine(source: src, sourceMethod: sm, dest: dst, destMethod: dm, flag: flag)
                let progress = ProgressBox()
                let sub = dstDir + "/\(sm.rawValue)-\(dm.rawValue)"
                try sync { try await dst.run { c in try c.mkdir(sub) } }
                let t0 = Date()
                let made = try sync { try await engine.relay(srcDir + "/" + fileName, intoDir: sub, overwrite: false, progress: progress) }
                let secs = Date().timeIntervalSince(t0)
                guard made == sub + "/" + fileName else { throw SSHError.sftp("경로 다름: \(made)") }
                let (moved, total, _) = progress.snapshot()
                guard moved == Int64(data.count), total == Int64(data.count) else { throw SSHError.sftp("진행률 \(moved)/\(total)") }
                guard try fetch(made) == data else { throw SSHError.sftp("내용 불일치") }
                let p = try perms(made)
                guard p == "-rw-r-----" else { throw SSHError.sftp("권한 불일치 \(p)") }
                let left = try sync { try await dst.run { c in c.exists(made + ".moxapart") } }
                guard !left else { throw SSHError.sftp("part 파일이 남음") }
                var detail = String(format: "%.0f MB/s, perms %@", Double(data.count) / 1_048_576 / secs, p)
                if let n = engine.notice { detail += " — \(n)" }
                return detail
            }
        }

        check("relay folder tree") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            let made = try sync { try await engine.relay(srcDir + "/폴더", intoDir: dstDir, overwrite: false, progress: ProgressBox()) }
            guard made == dstDir + "/폴더" else { throw SSHError.sftp("경로 다름: \(made)") }
            guard try fetch(made + "/a.txt") == small, try fetch(made + "/하위/b.txt") == small else { throw SSHError.sftp("내용 불일치") }
            let empty = try sync { try await dst.run { c in c.exists(made + "/빈 폴더") } }
            guard empty else { throw SSHError.sftp("빈 폴더가 없음") }
            let p = try perms(made + "/하위/b.txt")
            guard p == "-rw-------" else { throw SSHError.sftp("권한 불일치 \(p)") }
            return "a.txt, 하위/b.txt(\(p)), 빈 폴더"
        }

        check("relay name conflict") {
            let engine = RelayEngine(source: src, sourceMethod: .sftp, dest: dst, destMethod: .sftp, flag: AtomicFlag())
            let into = dstDir + "/폴더"
            let renamed = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: into, overwrite: false, progress: ProgressBox()) }
            guard renamed == into + "/a (1).txt" else { throw SSHError.sftp("이름 바꾸기 안 됨: \(renamed)") }
            let same = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: into, overwrite: true, progress: ProgressBox()) }
            guard same == into + "/a.txt" else { throw SSHError.sftp("덮어쓰기 안 됨: \(same)") }
            let dirAgain = try sync { try await engine.relay(srcDir + "/폴더", intoDir: dstDir, overwrite: false, progress: ProgressBox()) }
            guard dirAgain == dstDir + "/폴더 (1)" else { throw SSHError.sftp("폴더 이름 바꾸기 안 됨: \(dirAgain)") }
            return "a (1).txt, 덮어쓰기 a.txt, 폴더 (1)"
        }

        check("relay home folder (~)") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            let made = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: "~", overwrite: false, progress: ProgressBox()) }
            try sync { try await dst.run { c in try c.remove(made) } }
            return made
        }

        check("relay missing folder") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            do {
                _ = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: dstDir + "/없는 폴더", overwrite: false, progress: ProgressBox()) }
            } catch {
                return "거절: \(error.localizedDescription)"
            }
            throw SSHError.sftp("없는 폴더인데 성공함")
        }

        for (sm, dm) in [(TransferMethod.scp, TransferMethod.scp), (.sftp, .sftp)] {
            check("relay cancel \(sm.rawValue)→\(dm.rawValue)") {
                let flag = AtomicFlag()
                let engine = RelayEngine(source: src, sourceMethod: sm, dest: dst, destMethod: dm, flag: flag)
                let progress = ProgressBox()
                let sub = dstDir + "/cancel-\(sm.rawValue)"
                try sync { try await dst.run { c in try c.mkdir(sub) } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { flag.set() }
                do {
                    _ = try sync { try await engine.relay(srcDir + "/" + fileName, intoDir: sub, overwrite: false, progress: progress) }
                    throw SSHError.sftp("취소되지 않고 끝남 (파일이 너무 작을 수 있음)")
                } catch SSHError.cancelled {}
                let (moved, _, _) = progress.snapshot()
                let names = try sync { try await dst.run { c in try c.list(sub).map(\.name) } }
                guard names.isEmpty else { throw SSHError.sftp("남은 파일: \(names)") }
                return "\(moved) 바이트에서 취소, 남은 파일 없음"
            }
        }

        check("relay cleanup") {
            try sync {
                try await src.run { c in try c.remove(srcDir) }
                try await dst.run { c in try c.remove(dstDir) }
            }
            return "removed"
        }
        src.disconnect(); dst.disconnect()
        log(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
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
            if let password { return (password, false) }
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
        if let mb = Int(env["MOXATERM_TEST_MB"] ?? ""), mb > 0 {
            check("throughput \(mb)MB") {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moxa-speed-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let src = tmp.appendingPathComponent("speed.bin")
                // 압축으로 빨라 보이지 않도록 무작위 데이터
                var data = Data(count: mb * 1024 * 1024)
                data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
                try data.write(to: src)
                let back = tmp.appendingPathComponent("back.bin")
                let remote = "/tmp/moxaterm-speed-\(UUID().uuidString.prefix(8)).bin"
                let t0 = Date()
                try onQueue { c in try c.upload(src, to: remote, progress: { _ in }, cancelled: { false }) }
                let up = Date().timeIntervalSince(t0)
                let t1 = Date()
                try onQueue { c in try c.download(remote, to: back, progress: { _ in }, cancelled: { false }) }
                let down = Date().timeIntervalSince(t1)
                try onQueue { c in try c.remove(remote) }
                guard try Data(contentsOf: back) == data else { throw SSHError.sftp("내용 불일치") }
                return String(format: "up %.1f MB/s (%.2fs), down %.1f MB/s (%.2fs)",
                              Double(mb) / up, up, Double(mb) / down, down)
            }
        }
        // 전송 방식별 점검: MOXATERM_TEST_METHODS=scp,sftp,parallel (크기는 MOXATERM_TEST_MB, 기본 64)
        if let methods = env["MOXATERM_TEST_METHODS"] {
            let mb = Int(env["MOXATERM_TEST_MB"] ?? "") ?? 64
            let streams = Int(env["MOXATERM_TEST_STREAMS"] ?? "") ?? 8
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moxa-method-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            // 조각 경계가 MB 단위로 딱 떨어지지 않도록 일부러 크기를 어긋나게 한다
            var data = Data(count: mb * 1024 * 1024 + 12_345)
            data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            let src = tmp.appendingPathComponent("원본 파일.bin")
            try? data.write(to: src)
            let cipher = (try? onQueue { $0.ssh?.cipher ?? "" }) ?? ""
            log("  cipher \(cipher)")
            for name in methods.split(separator: ",") {
                guard let method = TransferMethod(rawValue: String(name)) else { continue }
                check("transfer \(method.rawValue) \(mb)MB") {
                    let flag = AtomicFlag()
                    let engine = Engine(method: method, client: client, streams: streams, flag: flag)
                    let remote = "/tmp/moxa 전송 시험 \(UUID().uuidString.prefix(6)).bin"
                    let back = tmp.appendingPathComponent("back-\(method.rawValue).bin")
                    let progress = ProgressBox()
                    let t0 = Date()
                    try onQueue { _ in try engine.upload(src, to: remote, mode: 0o640, progress: progress) }
                    let up = Date().timeIntervalSince(t0)
                    let t1 = Date()
                    try onQueue { _ in try engine.download(remote, to: back, progress: progress) }
                    let down = Date().timeIntervalSince(t1)
                    let perms = try onQueue { c in try c.list("/tmp").first { $0.path == remote }?.permissionString ?? "?" }
                    try onQueue { c in try c.remove(remote) }
                    engine.finish()
                    let (moved, _, _) = progress.snapshot()
                    guard try Data(contentsOf: back) == data else { throw SSHError.sftp("내용 불일치") }
                    guard moved == Int64(data.count) * 2 else { throw SSHError.sftp("진행률 합계 불일치 \(moved)") }
                    let size = Double(data.count) / 1_048_576
                    var detail = String(format: "up %.0f MB/s, down %.0f MB/s, perms %@", size / up, size / down, perms)
                    if let n = engine.notice { detail += " — \(n)" }
                    return detail
                }
            }
        }
        client.disconnect()

        // 3) 포트 포워딩: 원격의 sshd 포트로 터널을 열고 배너를 읽는다
        check("port forward") {
            let localPort = 39000 + Int.random(in: 0..<1000)
            let f = PortForwarder(config: config, interaction: interaction, localPort: localPort,
                                  remoteHost: "127.0.0.1", remotePort: Int(env["MOXATERM_TEST_FORWARD_PORT"] ?? "") ?? config.port)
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
