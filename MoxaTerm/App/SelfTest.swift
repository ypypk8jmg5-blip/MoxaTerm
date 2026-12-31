import CLibSSH2
import Foundation
import Security

/// 개발용 자동 점검: MoxaTerm --selftest <host> <port> <user> <keyPath 또는 ->
/// 셸 · SFTP · 포트 포워딩을 실제 서버에 대고 확인하고 결과를 표준 출력에 쓴 뒤 종료한다.
///
/// 환경 변수 (명령줄에 비밀번호가 드러나지 않도록)
///   MOXATERM_TEST_PASSWORD      비밀번호 인증으로 시험 (keyPath 자리에 - )
///   MOXATERM_TEST_MB            이 크기(MB)로 올리기·내려받기 속도 측정
///   MOXATERM_TEST_X11           서버에서 실행할 X11 명령 (예: "xdpyinfo | head -3"). DISPLAY 의 X 서버로 X11 포워딩을 시험
///   MOXATERM_TEST_X11_EXPECT    위 명령의 출력에 있어야 할 글자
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
        if args.contains("--selftest-link") { linkTest() }
        if args.contains("--selftest-keychain") { keychainTest() }
        if args.contains("--keychain-check") { keychainCheck() }
        if let i = args.firstIndex(of: "--keychain-bench"), args.count > i + 1 { keychainBench(args[i + 1]) }
        if let i = args.firstIndex(of: "--selftest-relay"), args.count >= i + 4 {
            let (tsv, a, b) = (args[i + 1], args[i + 2], args[i + 3])
            let extra = Array(args[(i + 4)...].prefix { !$0.hasPrefix("-") })
            Thread.detachNewThread { relayTest(tsv: tsv, from: a, to: b, extra: extra) }
            return
        }
        guard let i = args.firstIndex(of: "--selftest"), args.count >= i + 5 else { return }
        let usePassword = args[i + 4] == "-"
        let config = SSHConnectConfig(profileID: UUID(), displayName: "selftest", host: args[i + 1],
                                      port: Int(args[i + 2]) ?? 22, username: args[i + 3],
                                      auth: usePassword ? .password : .publicKey, keyPath: usePassword ? "" : args[i + 4])
        Thread.detachNewThread { run(config) }
    }

    /// moxaterm:// 주소 해석과 저장된 세션 찾기 (네트워크를 쓰지 않는다)
    private static func linkTest() -> Never {
        func parse(_ s: String) -> SessionProfile? { URL(string: s).flatMap(LinkShareLink.parse) }
        var failed = 0
        func check(_ name: String, _ ok: Bool) { log("\(ok ? "PASS" : "FAIL") \(name)"); if !ok { failed += 1 } }
        let p = parse("moxaterm://connect?host=192.168.0.10&port=2222&user=sam&name=%EC%9E%91%EC%97%85%EC%8B%A4&password=x&keyPath=/k&startupScript=rm")
        check("주소", p?.host == "192.168.0.10" && p?.port == 2222 && p?.username == "sam" && p?.name == "작업실" && p?.folder == "LinkShare")
        check("키와 명령은 받지 않음", p?.keyPath == "" && p?.startupScript == "" && p?.startupScriptIDs == [] && p?.auth == .auto)
        check("기본 포트", parse("moxaterm://connect?host=h&user=u")?.port == 22)
        for bad in ["moxaterm://connect?host=-oProxyCommand&user=u", "moxaterm://connect?host=h&user=-l", "moxaterm://connect?host=h",
                    "moxaterm://connect?user=u", "moxaterm://connect?host=h&user=u&port=0", "moxaterm://connect?host=h&user=u&port=x",
                    "moxaterm://run?host=h&user=u", "moxaterm://connect?host=a%20b&user=u", "moxaterm://connect?host=h&user=u%0Ax", "moxaterm://connect?host=h&user=u%0A"] {
            check("거부 \(bad)", parse(bad) == nil)
        }
        check("이름의 줄바꿈 제거", parse("moxaterm://connect?host=h&user=u&name=a%0Ab%E2%80%AEc")?.name == "abc")
        guard let p else { exit(1) }
        var other = p; other.id = UUID(); other.folder = "운영"
        var moved = p; moved.id = UUID(); moved.host = "192.168.0.99"
        check("LinkShare 폴더의 세션은 바로 접속", LinkShareLink.match(p, in: [other, p]) == .saved(p))
        check("다른 폴더의 세션은 확인", LinkShareLink.match(p, in: [other]) == .savedElsewhere(other))
        check("바뀐 주소", LinkShareLink.match(p, in: [moved]) == .moved(moved))
        check("처음 보는 서버", LinkShareLink.match(p, in: []) == .unknown)
        exit(failed == 0 ? 0 : 1)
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

    // MARK: 키체인 보관함 점검
    // MoxaTerm --selftest-keychain : 시험용 서비스 이름으로 보관함 쓰기·읽기·옮기기·지우기를 확인한다 (실제 비밀번호는 건드리지 않음)
    // MoxaTerm --keychain-check    : 저장된 세션 비밀번호를 모두 열어 보고, 몇 개를 열었는지·암호 창이 몇 번 떴을지 센다.
    //                                MOXATERM_KEYCHAIN_NO_UI=1 과 함께 쓰면 암호 창 대신 거부로 센다.

    private static func keychainTest() {
        setenv("MOXATERM_KEYCHAIN_SERVICE", "com.moxaterm.MoxaTerm.selftest", 1)
        guard ProcessInfo.processInfo.environment["MOXATERM_KEYCHAIN_SERVICE"] == "com.moxaterm.MoxaTerm.selftest" else { exit(1) }
        var fails = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            log("\(ok ? "PASS" : "FAIL") keychain \(name)\(detail.isEmpty ? "" : "  " + detail)")
            if !ok { fails += 1 }
        }
        Keychain.testWipe()
        let ids = (0..<10).map { _ in UUID() }
        // 1) 예전 버전이 세션마다 만든 항목 → 처음 열 때 보관함으로 옮김
        for (n, id) in ids.enumerated() { Keychain.testWriteLegacy("pw-\(n)", for: id, kind: .password) }
        Keychain.testWriteLegacy("pp-0", for: ids[0], kind: .passphrase)
        Keychain.testResetMemory()
        check("legacy has (값을 열지 않음)", ids.allSatisfy { Keychain.has($0, kind: .password) } && Keychain.has(ids[0], kind: .passphrase))
        let got = ids.map { Keychain.get($0, kind: .password) }
        check("migrate", got == (0..<10).map { "pw-\($0)" } && Keychain.get(ids[0], kind: .passphrase) == "pp-0"
              && Keychain.testLegacyCount == 0, "예전 항목 남은 수 \(Keychain.testLegacyCount)")
        // 2) 새로 실행한 것처럼: 보관함에서 읽기
        Keychain.testResetMemory()
        check("reload", ids.enumerated().allSatisfy { Keychain.get($1, kind: .password) == "pw-\($0)" })
        // 3) 쓰기·지우기
        Keychain.set("new-0", for: ids[0], kind: .password)
        Keychain.delete(ids[1])
        Keychain.testResetMemory()
        check("has after delete", !Keychain.has(ids[1], kind: .password) && Keychain.has(ids[0], kind: .password) && !Keychain.has(UUID(), kind: .password))
        check("set/delete persisted", Keychain.get(ids[0], kind: .password) == "new-0" && Keychain.get(ids[1], kind: .password) == nil
              && Keychain.get(ids[2], kind: .password) == "pw-2")
        // 4) 여러 패널이 동시에 열어도 결과가 같다
        Keychain.testResetMemory()
        let group = DispatchGroup()
        let lock = NSLock()
        var concurrent = 0
        for (n, id) in ids.enumerated() where n >= 2 {
            DispatchQueue.global().async(group: group) {
                let ok = Keychain.get(id, kind: .password) == "pw-\(n)"
                lock.lock(); if ok { concurrent += 1 }; lock.unlock()
            }
        }
        group.wait()
        check("concurrent reads", concurrent == 8)
        check("one vault item", Keychain.testLegacyCount == 0)
        Keychain.testWipe()
        log(fails == 0 ? "ALL PASS" : "FAILURES: \(fails)")
        exit(fails == 0 ? 0 : 1)
    }

    /// 빌드가 바뀌었을 때 암호 창이 몇 번 뜨는지 재는 도구 (시험용 서비스 이름만 씀)
    /// write-legacy: 예전처럼 세션마다 항목 10개 / write-vault: 보관함 하나에 10개 / read: 10개를 모두 열어 봄 / wipe
    private static func keychainBench(_ mode: String) {
        setenv("MOXATERM_KEYCHAIN_SERVICE", "com.moxaterm.MoxaTerm.bench", 1)
        let ids = (0..<10).map { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0))! }
        switch mode {
        case "write-legacy":
            Keychain.testWipe()
            for (n, id) in ids.enumerated() { Keychain.testWriteLegacy("pw-\(n)", for: id, kind: .password) }
        case "write-vault":
            Keychain.testWipe()
            for (n, id) in ids.enumerated() { Keychain.set("pw-\(n)", for: id, kind: .password) }
        case "read":
            let opened = ids.enumerated().filter { Keychain.get($1, kind: .password) == "pw-\($0)" }.count
            log("BENCH opened \(opened)/10, prompts \(Keychain.deniedReads), legacy left \(Keychain.testLegacyCount)")
        default:
            Keychain.testWipe()
        }
        log("BENCH \(mode) done")
        exit(0)
    }

    @MainActor private static func keychainCheck() {
        let store = SessionStore()
        var stored = 0, opened = 0
        for p in store.profiles {
            for kind in [Keychain.Kind.password, .passphrase] where Keychain.has(p.id, kind: kind) {
                stored += 1
                if Keychain.get(p.id, kind: kind) != nil { opened += 1 }
            }
        }
        log("KEYCHAIN stored \(stored), opened \(opened), prompts \(Keychain.deniedReads)")
        exit(0)
    }

    // MARK: 패널 → 패널 (서버 → 서버 중계) 점검
    // MoxaTerm --selftest-relay <credentials.tsv> <보내는 세션 이름> <받는 세션 이름> [동시에 받을 세션 이름…]
    // MOXATERM_TEST_DIRECT=user@host[:port] 이면 보내는 서버 → 받는 서버 직접 보내기도 점검한다 (키가 준비돼 있어야 함)
    // 비밀번호는 tsv 에서 읽는다 (명령줄에 드러나지 않게). 두 서버의 /tmp 에만 쓰고 끝나면 지운다.

    private static func relayTest(tsv: String, from: String, to: String, extra: [String] = []) {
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

        // 같은 서버 복사 점검용: 보내는 서버에 연결을 하나 더
        let src2 = client(ra, "relay-src2")
        let links = ["링크.txt": "a.txt", "링크 폴더": "하위", "끊어진 링크": "없는 파일"]

        check("relay setup") {
            try sync {
                try await src.run { c in
                    try c.mkdir(srcDir)
                    try c.upload(local, to: srcDir + "/" + fileName, progress: { _ in }, cancelled: { false })
                    try c.chmod(srcDir + "/" + fileName, mode: 0o640)
                    // 폴더 트리: 폴더/a.txt, 폴더/하위/b.txt, 빈 폴더, 심볼릭 링크 셋 (파일·폴더·끊어진 것)
                    try c.mkdir(srcDir + "/폴더")
                    try c.mkdir(srcDir + "/폴더/하위")
                    try c.mkdir(srcDir + "/폴더/빈 폴더")
                    try c.upload(smallURL, to: srcDir + "/폴더/a.txt", progress: { _ in }, cancelled: { false })
                    try c.upload(smallURL, to: srcDir + "/폴더/하위/b.txt", progress: { _ in }, cancelled: { false })
                    try c.chmod(srcDir + "/폴더/하위/b.txt", mode: 0o600)
                    for (name, target) in links { try c.placeSymlink(srcDir + "/폴더/" + name, pointingTo: target) }
                    for (name, target) in links {
                        let got = try c.readlink(srcDir + "/폴더/" + name)
                        guard got == target else { throw SSHError.sftp("링크 만들기 확인 실패: \(name) → \(got)") }
                    }
                }
                try await dst.run { c in try c.mkdir(dstDir) }
            }
            return "\(ra[0]) → \(rb[0]), \(data.count) bytes, 링크 \(links.count)개"
        }

        func fetch(_ path: String, from c: SFTPClient? = nil) throws -> Data {
            let back = tmp.appendingPathComponent("back-\(UUID().uuidString.prefix(6))")
            try sync { try await (c ?? dst).run { c in try c.download(path, to: back, progress: { _ in }, cancelled: { false }) } }
            defer { try? FileManager.default.removeItem(at: back) }
            return try Data(contentsOf: back)
        }
        func perms(_ path: String, on c: SFTPClient? = nil) throws -> String {
            let dir = (path as NSString).deletingLastPathComponent
            return try sync { try await (c ?? dst).run { c in try c.list(dir).first { $0.path == path }?.permissionString ?? "?" } }
        }
        func relay(_ engine: RelayEngine, _ path: String, into dir: String, _ conflict: ConflictPolicy = .rename,
                   progress: ProgressBox = ProgressBox()) throws -> String {
            guard let made = try sync({ try await engine.relay(path, intoDir: dir, conflict: conflict, progress: progress) }) else {
                throw SSHError.sftp("건너뜀 (예상하지 않음)")
            }
            return made
        }
        func checkLinks(_ dir: String, on c: SFTPClient) throws {
            try sync {
                try await c.run { c in
                    for (name, target) in links {
                        let got = try c.readlink(dir + "/" + name)
                        guard got == target else { throw SSHError.sftp("링크 다름: \(name) → \(got)") }
                    }
                }
            }
        }

        for (sm, dm) in [(TransferMethod.scp, TransferMethod.scp), (.sftp, .sftp), (.scp, .sftp), (.sftp, .scp)] {
            check("relay file \(sm.rawValue)→\(dm.rawValue)") {
                let engine = RelayEngine(source: src, sourceMethod: sm, dest: dst, destMethod: dm, flag: AtomicFlag())
                let progress = ProgressBox()
                let sub = dstDir + "/\(sm.rawValue)-\(dm.rawValue)"
                try sync { try await dst.run { c in try c.mkdir(sub) } }
                let t0 = Date()
                let made = try relay(engine, srcDir + "/" + fileName, into: sub, progress: progress)
                let secs = Date().timeIntervalSince(t0)
                guard made == sub + "/" + fileName else { throw SSHError.sftp("경로 다름: \(made)") }
                let (moved, total, _) = progress.snapshot()
                guard moved == Int64(data.count), total == Int64(data.count) else { throw SSHError.sftp("진행률 \(moved)/\(total)") }
                guard try fetch(made) == data else { throw SSHError.sftp("내용 불일치") }
                let p = try perms(made)
                guard p == "-rw-r-----" else { throw SSHError.sftp("권한 불일치 \(p)") }
                let left = try sync { try await dst.run { c in c.lexists(made + ".moxapart") } }
                guard !left else { throw SSHError.sftp("part 파일이 남음") }
                var detail = String(format: "%.0f MB/s, perms %@", Double(data.count) / 1_048_576 / secs, p)
                if let n = engine.notice { detail += " — \(n)" }
                return detail
            }
        }

        check("relay folder tree + links") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            let made = try relay(engine, srcDir + "/폴더", into: dstDir)
            guard made == dstDir + "/폴더" else { throw SSHError.sftp("경로 다름: \(made)") }
            guard try fetch(made + "/a.txt") == small, try fetch(made + "/하위/b.txt") == small else { throw SSHError.sftp("내용 불일치") }
            let empty = try sync { try await dst.run { c in c.exists(made + "/빈 폴더") } }
            guard empty else { throw SSHError.sftp("빈 폴더가 없음") }
            let p = try perms(made + "/하위/b.txt")
            guard p == "-rw-------" else { throw SSHError.sftp("권한 불일치 \(p)") }
            try checkLinks(made, on: dst)
            // 링크 폴더를 따라 들어가 내용을 복사하지 않았는지 (링크 자체여야 함)
            let isLink = try sync { try await dst.run { c in
                (try c.stat(made + "/링크 폴더", follow: false).permissions & UInt(LIBSSH2_SFTP_S_IFMT)) == UInt(LIBSSH2_SFTP_S_IFLNK)
            } }
            guard isLink else { throw SSHError.sftp("링크 폴더가 링크가 아님 (내용을 복사함)") }
            return "a.txt, 하위/b.txt(\(p)), 빈 폴더, 링크 3개(끊어진 것 포함) 그대로"
        }

        check("relay conflicts") {
            let engine = RelayEngine(source: src, sourceMethod: .sftp, dest: dst, destMethod: .sftp, flag: AtomicFlag())
            let into = dstDir + "/폴더"
            let renamed = try relay(engine, srcDir + "/폴더/a.txt", into: into, .rename)
            guard renamed == into + "/a (1).txt" else { throw SSHError.sftp("이름 바꾸기 안 됨: \(renamed)") }
            let same = try relay(engine, srcDir + "/폴더/a.txt", into: into, .overwrite)
            guard same == into + "/a.txt" else { throw SSHError.sftp("덮어쓰기 안 됨: \(same)") }
            let skipped = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: into, conflict: .skip, progress: ProgressBox()) }
            guard skipped == nil else { throw SSHError.sftp("건너뛰지 않음: \(skipped ?? "")") }
            let dirAgain = try relay(engine, srcDir + "/폴더", into: dstDir, .rename)
            guard dirAgain == dstDir + "/폴더 (1)" else { throw SSHError.sftp("폴더 이름 바꾸기 안 됨: \(dirAgain)") }
            // 덮어쓰기 = 폴더 합치기: 받는 쪽에만 있는 파일은 남고, 링크·파일은 원본대로
            try sync { try await dst.run { c in try c.upload(smallURL, to: into + "/받는 쪽에만.txt", progress: { _ in }, cancelled: { false }) } }
            let merged = try relay(engine, srcDir + "/폴더", into: dstDir, .overwrite)
            guard merged == dstDir + "/폴더" else { throw SSHError.sftp("합치기 안 됨: \(merged)") }
            let kept = try sync { try await dst.run { c in c.exists(into + "/받는 쪽에만.txt") } }
            guard kept else { throw SSHError.sftp("합칠 때 받는 쪽 파일이 사라짐") }
            try checkLinks(merged, on: dst)
            return "a (1).txt, 덮어쓰기 a.txt, 건너뛰기, 폴더 (1), 폴더 합치기"
        }

        check("relay home folder (~)") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            let made = try relay(engine, srcDir + "/폴더/a.txt", into: "~")
            try sync { try await dst.run { c in try c.remove(made) } }
            return made
        }

        check("relay missing folder") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, flag: AtomicFlag())
            do {
                _ = try relay(engine, srcDir + "/폴더/a.txt", into: dstDir + "/없는 폴더")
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
                    _ = try relay(engine, srcDir + "/" + fileName, into: sub, progress: progress)
                    throw SSHError.sftp("취소되지 않고 끝남 (파일이 너무 작을 수 있음)")
                } catch SSHError.cancelled {}
                let (moved, _, _) = progress.snapshot()
                let names = try sync { try await dst.run { c in try c.list(sub).map(\.name) } }
                guard names.isEmpty else { throw SSHError.sftp("남은 파일: \(names)") }
                return "\(moved) 바이트에서 취소, 남은 파일 없음"
            }
        }

        // MARK: 같은 서버 안 복사 (cp -a)
        let sameDir = srcDir + "/같은 서버"
        check("same-server file") {
            try sync { try await src2.run { c in try c.mkdir(sameDir) } }
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: src2, destMethod: .scp, sameServer: true, flag: AtomicFlag())
            let t0 = Date()
            let made = try relay(engine, srcDir + "/" + fileName, into: sameDir)
            let secs = Date().timeIntervalSince(t0)
            guard made == sameDir + "/" + fileName else { throw SSHError.sftp("경로 다름: \(made)") }
            guard engine.notice?.contains("같은 서버") == true else { throw SSHError.sftp("중계로 감: \(engine.notice ?? "-")") }
            guard try fetch(made, from: src2) == data else { throw SSHError.sftp("내용 불일치") }
            let p = try perms(made, on: src2)
            guard p == "-rw-r-----" else { throw SSHError.sftp("권한 불일치 \(p)") }
            return String(format: "%.2f초, perms %@", secs, p)
        }

        check("same-server folder + conflicts") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: src2, destMethod: .scp, sameServer: true, flag: AtomicFlag())
            let made = try relay(engine, srcDir + "/폴더", into: sameDir)
            guard made == sameDir + "/폴더" else { throw SSHError.sftp("경로 다름: \(made)") }
            try checkLinks(made, on: src2)
            let renamed = try relay(engine, srcDir + "/폴더/a.txt", into: made, .rename)
            guard renamed == made + "/a (1).txt" else { throw SSHError.sftp("이름 바꾸기 안 됨: \(renamed)") }
            let skipped = try sync { try await engine.relay(srcDir + "/폴더/a.txt", intoDir: made, conflict: .skip, progress: ProgressBox()) }
            guard skipped == nil else { throw SSHError.sftp("건너뛰지 않음") }
            let over = try relay(engine, srcDir + "/폴더/a.txt", into: made, .overwrite)
            guard over == made + "/a.txt" else { throw SSHError.sftp("덮어쓰기 안 됨: \(over)") }
            try sync { try await src2.run { c in try c.upload(smallURL, to: made + "/받는 쪽에만.txt", progress: { _ in }, cancelled: { false }) } }
            let merged = try relay(engine, srcDir + "/폴더", into: sameDir, .overwrite)
            guard merged == made else { throw SSHError.sftp("합치기 안 됨: \(merged)") }
            let kept = try sync { try await src2.run { c in c.exists(made + "/받는 쪽에만.txt") } }
            guard kept else { throw SSHError.sftp("합칠 때 받는 쪽 파일이 사라짐") }
            let dirAgain = try relay(engine, srcDir + "/폴더", into: sameDir, .rename)
            guard dirAgain == sameDir + "/폴더 (1)" else { throw SSHError.sftp("폴더 이름 바꾸기 안 됨: \(dirAgain)") }
            try checkLinks(dirAgain, on: src2)
            return "링크 그대로, a (1).txt, 건너뛰기, 덮어쓰기, 합치기, 폴더 (1)"
        }

        check("same-server same spot") {
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: src2, destMethod: .scp, sameServer: true, flag: AtomicFlag())
            // 같은 폴더에 덮어쓰기 = 자기 자신 → 건너뜀
            let same = try sync { try await engine.relay(srcDir + "/폴더", intoDir: srcDir, conflict: .overwrite, progress: ProgressBox()) }
            guard same == nil, engine.notice?.contains("같아") == true else { throw SSHError.sftp("자기 자신에 덮어씀: \(same ?? "-")") }
            // 폴더를 그 안의 하위 폴더로 → 거절
            do {
                _ = try relay(engine, srcDir + "/폴더", into: srcDir + "/폴더/하위")
                throw SSHError.sftp("제 안으로 보내기를 막지 못함")
            } catch SSHError.sftp(let m) where m.contains("안으로") {}
            let intact = try sync { try await src2.run { c in try c.list(srcDir + "/폴더/하위").map(\.name) } }
            guard intact == ["b.txt"] else { throw SSHError.sftp("하위 폴더가 바뀜: \(intact)") }
            return "같은 자리 건너뜀, 제 안으로 보내기 거절"
        }

        check("same-server cancel") {
            // cp 가 시간이 걸리도록 1GB 파일을 서버에서 만든다
            let big = srcDir + "/big.bin"
            let made = try sync { try await src2.run { c in try c.exec("dd if=/dev/zero of=\(RelayEngine.shellQuote(big)) bs=1M count=1024 2>/dev/null", cancelled: { false }) } }
            guard made.status == 0 else { throw SSHError.sftp("큰 파일 만들기 실패: \(made.message)") }
            let sub = sameDir + "/cancel"
            try sync { try await src2.run { c in try c.mkdir(sub) } }
            let flag = AtomicFlag()
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: src2, destMethod: .scp, sameServer: true, flag: flag)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { flag.set() }
            let t0 = Date()
            do {
                _ = try relay(engine, big, into: sub)
                throw SSHError.sftp("취소되지 않고 끝남")
            } catch SSHError.cancelled {}
            let secs = Date().timeIntervalSince(t0)
            Thread.sleep(forTimeInterval: 0.5)
            let names = try sync { try await src2.run { c in try c.list(sub).map(\.name) } }
            guard names.isEmpty else { throw SSHError.sftp("남은 파일: \(names)") }
            let running = try sync { try await src2.run { c -> Bool in
                let r = try c.exec("pgrep -x cp >/dev/null", cancelled: { false })
                return r.status == 0
            } }
            guard !running else { throw SSHError.sftp("취소 뒤에도 서버에서 cp 가 돌고 있음") }
            return String(format: "%.2f초 만에 멈춤, 남은 파일·cp 없음", secs)
        }

        check("same-server fallback") {
            // 다른 서버인데 같은 서버로 잘못 판단해도, 원본이 안 보이므로 중계로 넘어간다
            let engine = RelayEngine(source: src, sourceMethod: .scp, dest: dst, destMethod: .scp, sameServer: true, flag: AtomicFlag())
            let made = try relay(engine, srcDir + "/폴더/a.txt", into: dstDir)
            guard engine.notice?.contains("같은 서버") != true else { throw SSHError.sftp("다른 서버인데 서버 안 복사를 함") }
            guard try fetch(made) == small else { throw SSHError.sftp("내용 불일치") }
            return "중계로 전송: \(made)"
        }

        // MARK: 3단계 — 병렬 중계, 여러 대 동시, 서버끼리 직접, 내용 비교

        func sendAll(_ engine: RelayEngine, _ path: String, _ dests: [RelayDestination], progress: ProgressBox = ProgressBox()) throws -> [RelayOutcome] {
            try sync { try await engine.send(path, to: dests, progress: progress) }
        }
        func noPart(_ dir: String, on c: SFTPClient) throws {
            let left = try sync { try await c.run { c in try c.list(dir).filter { $0.name.contains("moxapart") }.map(\.name) } }
            guard left.isEmpty else { throw SSHError.sftp("임시 파일이 남음: \(left)") }
        }

        check("relay parallel ×4") {
            let sub = dstDir + "/parallel"
            try sync { try await dst.run { c in try c.mkdir(sub) } }
            let engine = RelayEngine(source: src, sourceMethod: .parallel, dest: dst, destMethod: .scp, streams: 4, flag: AtomicFlag())
            let progress = ProgressBox()
            let t0 = Date()
            let made = try relay(engine, srcDir + "/" + fileName, into: sub, progress: progress)
            let secs = Date().timeIntervalSince(t0)
            guard try fetch(made) == data else { throw SSHError.sftp("내용 불일치") }
            let p = try perms(made)
            guard p == "-rw-r-----" else { throw SSHError.sftp("권한 불일치 \(p)") }
            let (moved, _, _) = progress.snapshot()
            guard moved == Int64(data.count) else { throw SSHError.sftp("진행률 \(moved)") }
            try noPart(sub, on: dst)
            guard engine.notice?.contains("쌍으로 나눠") == true else { throw SSHError.sftp("병렬로 보내지 않음: \(engine.notice ?? "-")") }
            return String(format: "%.0f MB/s — %@", Double(data.count) / 1_048_576 / secs, engine.notice ?? "")
        }

        check("relay parallel cancel") {
            let sub = dstDir + "/parallel-cancel"
            try sync { try await dst.run { c in try c.mkdir(sub) } }
            let flag = AtomicFlag()
            let engine = RelayEngine(source: src, sourceMethod: .parallel, dest: dst, destMethod: .parallel, streams: 4, flag: flag)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { flag.set() }
            do {
                _ = try relay(engine, srcDir + "/" + fileName, into: sub)
                throw SSHError.sftp("취소되지 않음")
            } catch SSHError.cancelled {}
            let left = try sync { try await dst.run { c in try c.list(sub).map(\.name) } }
            guard left.isEmpty else { throw SSHError.sftp("남은 파일: \(left)") }
            return "취소 뒤 남은 파일 없음"
        }

        check("relay verify (sha256)") {
            let sub = dstDir + "/verify"
            try sync { try await dst.run { c in try c.mkdir(sub) } }
            let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 1, verify: true, flag: AtomicFlag())
            let d = RelayDestination(client: dst, method: .scp, name: rb[0], directory: sub, conflict: .rename)
            let out = try sendAll(engine, srcDir + "/폴더", [d])
            guard case .done = out[0] else { throw SSHError.sftp("결과: \(out[0])") }
            guard let n = engine.notice, n.contains("sha256 일치") else { throw SSHError.sftp("비교 안 함: \(engine.notice ?? "-")") }
            // 서버에서 계산한 값과 Mac 에서 SFTP 로 읽어 계산한 값이 같은지
            let flag = AtomicFlag()
            let server = try sync { try await RelayEngine.hashes(sub + "/폴더", on: dst, flag: flag) }
            let mac = try sync { try await dst.run { c in try c.hashesOverSFTP(sub + "/폴더", cancelled: { false }) } }
            guard server == mac, server.count == 2 else { throw SSHError.sftp("해시 다름: \(server) / \(mac)") }
            // 받은 파일을 바꾸면 비교에서 잡힌다
            let bad = tmp.appendingPathComponent("bad.txt")
            try Data("tampered\n".utf8).write(to: bad)
            try sync { try await dst.run { c in try c.upload(bad, to: sub + "/폴더/a.txt", progress: { _ in }, cancelled: { false }) } }
            let a = try sync { try await RelayEngine.hashes(srcDir + "/폴더", on: src, flag: flag) }
            let b = try sync { try await RelayEngine.hashes(sub + "/폴더", on: dst, flag: flag) }
            guard a["./a.txt"] != b["./a.txt"], a["./하위/b.txt"] == b["./하위/b.txt"] else { throw SSHError.sftp("바뀐 파일을 못 잡음") }
            return n
        }

        let extras = extra.compactMap { rows[$0] }.map { client($0, "relay-x-\($0[0])") }
        if !extras.isEmpty {
            check("fan-out setup") {
                for x in extras { try sync { try await x.run { c in try c.mkdir(dstDir) } } }
                return "받는 서버 \(extras.count + 1)대: \(([rb[0]] + extra).joined(separator: ", "))"
            }
            let all = [dst] + extras
            let names = [rb[0]] + extra
            check("fan-out file → \(all.count)대") {
                let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 4, flag: AtomicFlag())
                let dests = zip(all, names).map { RelayDestination(client: $0, method: .scp, name: $1, directory: dstDir, conflict: .rename) }
                let progress = ProgressBox()
                let t0 = Date()
                let out = try sendAll(engine, srcDir + "/" + fileName, dests, progress: progress)
                let secs = Date().timeIntervalSince(t0)
                for (k, o) in out.enumerated() {
                    guard case .done(let path, let via) = o else { throw SSHError.sftp("\(names[k]): \(o)") }
                    guard via.hasPrefix("중계") else { throw SSHError.sftp("길: \(via)") }
                    guard try fetch(path, from: all[k]) == data else { throw SSHError.sftp("\(names[k]) 내용 불일치") }
                    try noPart(dstDir, on: all[k])
                }
                let (moved, total, _) = progress.snapshot()
                guard moved == total, total == Int64(data.count * all.count) else { throw SSHError.sftp("진행률 \(moved)/\(total)") }
                let detail = String(format: "%.1f초, 원본 기준 %.0f MB/s, 받은 합계 %.0f MB/s", secs,
                                    Double(data.count) / 1_048_576 / secs, Double(data.count * all.count) / 1_048_576 / secs)
                // 비교: 원본 한 번 + 받은 서버 동시
                let check = RelayEngine(source: src, sourceMethod: .scp, streams: 1, verify: true, flag: AtomicFlag())
                let sub = dstDir + "/fan-verify"
                for x in all { try sync { try await x.run { c in try c.mkdir(sub) } } }
                let vd = zip(all, names).map { RelayDestination(client: $0, method: .scp, name: $1, directory: sub, conflict: .rename) }
                let v0 = Date()
                let vout = try sendAll(check, srcDir + "/" + fileName, vd)
                guard vout.allSatisfy({ if case .done = $0 { return true }; return false }), check.notice?.contains("\(all.count)대") == true else {
                    throw SSHError.sftp("비교 결과: \(vout) \(check.notice ?? "")")
                }
                return detail + String(format: " · 비교 포함 다시 보내기 %.1f초", Date().timeIntervalSince(v0))
            }
            check("fan-out folder + one bad target") {
                let engine = RelayEngine(source: src, sourceMethod: .sftp, streams: 1, flag: AtomicFlag())
                var dests = zip(all, names).map { RelayDestination(client: $0, method: .sftp, name: $1, directory: dstDir, conflict: .rename) }
                dests[dests.count - 1] = RelayDestination(client: all.last!, method: .sftp, name: names.last!, directory: dstDir + "/없는 폴더",
                                                          conflict: .rename)
                let out = try sendAll(engine, srcDir + "/폴더", dests)
                for (k, o) in out.enumerated() {
                    if k == out.count - 1 {
                        guard case .failed(let e) = o, e.localizedDescription.contains("받을 폴더가 없습니다") else {
                            throw SSHError.sftp("없는 폴더인데: \(o)")
                        }
                        continue
                    }
                    guard case .done(let path, _) = o else { throw SSHError.sftp("\(names[k]): \(o)") }
                    guard try fetch(path + "/하위/b.txt", from: all[k]) == small else { throw SSHError.sftp("\(names[k]) 내용 불일치") }
                    try checkLinks(path, on: all[k])
                }
                return "\(out.count - 1)대 성공, 없는 폴더 1대만 실패"
            }
            check("fan-out cancel") {
                let flag = AtomicFlag()
                let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 1, flag: flag)
                let sub = "/tmp/moxa-fan-cancel-\(tag)"
                for x in all { try sync { try await x.run { c in try c.mkdir(sub) } } }
                let dests = zip(all, names).map { RelayDestination(client: $0, method: .scp, name: $1, directory: sub, conflict: .rename) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { flag.set() }
                do {
                    _ = try sendAll(engine, srcDir + "/" + fileName, dests)
                    throw SSHError.sftp("취소되지 않음")
                } catch SSHError.cancelled {}
                for (k, x) in all.enumerated() {
                    let left = try sync { try await x.run { c in try c.list(sub).map(\.name) } }
                    guard left.isEmpty else { throw SSHError.sftp("\(names[k]) 남은 파일: \(left)") }
                    try sync { try await x.run { c in try c.remove(sub) } }
                }
                return "모든 서버에 남은 파일 없음"
            }
        }

        check("direct → relay fallback") {
            let sub = dstDir + "/direct-fallback"
            try sync { try await dst.run { c in try c.mkdir(sub) } }
            let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 1, flag: AtomicFlag())
            // 보내는 서버에서 닿지 않는 주소 → 직접 보내기는 실패하고 중계로
            let d = RelayDestination(client: dst, method: .scp, name: rb[0], directory: sub, conflict: .rename,
                                     directAddress: "\(rb[3])@127.0.0.1:1")
            let out = try sendAll(engine, srcDir + "/" + fileName, [d])
            guard case .done(let path, let via) = out[0], via.hasPrefix("중계") else { throw SSHError.sftp("결과: \(out[0])") }
            guard try fetch(path) == data else { throw SSHError.sftp("내용 불일치") }
            guard let n = engine.notice, n.contains("직접 보내기가 안 되어") else { throw SSHError.sftp("알림 없음: \(engine.notice ?? "-")") }
            let left = try sync { try await dst.run { c in try c.list(sub).map(\.name) } }
            guard left == [fileName] else { throw SSHError.sftp("남은 것: \(left)") }
            return n
        }

        if let address = env["MOXATERM_TEST_DIRECT"], !address.isEmpty {
            check("direct file + folder") {
                let sub = dstDir + "/direct"
                try sync { try await dst.run { c in try c.mkdir(sub) } }
                let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 1, verify: true, flag: AtomicFlag())
                let d = RelayDestination(client: dst, method: .scp, name: rb[0], directory: sub, conflict: .rename, directAddress: address)
                let progress = ProgressBox()
                let t0 = Date()
                let out = try sendAll(engine, srcDir + "/" + fileName, [d], progress: progress)
                let secs = Date().timeIntervalSince(t0)
                guard case .done(let path, let via) = out[0], via == "직접" else { throw SSHError.sftp("결과: \(out[0]) — \(engine.notice ?? "")") }
                guard try fetch(path) == data else { throw SSHError.sftp("내용 불일치") }
                guard try perms(path) == "-rw-r-----" else { throw SSHError.sftp("권한 불일치") }
                let out2 = try sendAll(engine, srcDir + "/폴더", [d])
                guard case .done(let dir, "직접") = out2[0] else { throw SSHError.sftp("폴더: \(out2[0])") }
                try checkLinks(dir, on: dst)
                guard try perms(dir + "/하위/b.txt") == "-rw-------" else { throw SSHError.sftp("폴더 안 권한 불일치") }
                // 같은 이름 → 이름 바꾸기
                let out3 = try sendAll(engine, srcDir + "/" + fileName, [d])
                guard case .done(let p3, "직접") = out3[0], p3.hasSuffix("원본 파일 (1).bin") else { throw SSHError.sftp("이름 바꾸기: \(out3[0])") }
                let left = try sync { try await dst.run { c in try c.list(sub).map(\.name).sorted() } }
                guard left == [fileName, "원본 파일 (1).bin", "폴더"].sorted() else { throw SSHError.sftp("남은 것: \(left)") }
                return String(format: "%.0f MB/s, %@", Double(data.count) / 1_048_576 / secs, engine.notice ?? "")
            }
            check("direct cancel") {
                let sub = dstDir + "/direct-cancel"
                try sync { try await dst.run { c in try c.mkdir(sub) } }
                let flag = AtomicFlag()
                let engine = RelayEngine(source: src, sourceMethod: .scp, streams: 1, flag: flag)
                let d = RelayDestination(client: dst, method: .scp, name: rb[0], directory: sub, conflict: .rename, directAddress: address)
                // 큰 파일을 서버에서 만들어 보내다가 취소
                let r = try sync { try await src.run { c in try c.exec("dd if=/dev/zero of=\(srcDir)/big.bin bs=1M count=1024 2>/dev/null", cancelled: { false }) } }
                guard r.status == 0 else { throw SSHError.sftp("dd 실패") }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { flag.set() }
                do {
                    _ = try sendAll(engine, srcDir + "/big.bin", [d])
                    throw SSHError.sftp("취소되지 않음")
                } catch SSHError.cancelled {}
                Thread.sleep(forTimeInterval: 0.5)
                let left = try sync { try await dst.run { c in try c.list(sub).map(\.name) } }
                guard left.isEmpty else { throw SSHError.sftp("남은 것: \(left)") }
                let ps = try sync { try await src.run { c in try c.exec("pgrep -u $(id -u) -x tar; pgrep -u $(id -u) -x ssh", cancelled: { false }, captureOutput: true) } }
                let pids = String(decoding: ps.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard pids.isEmpty else { throw SSHError.sftp("보내는 서버에 tar/ssh 가 남음: \(pids)") }
                return "남은 파일·프로세스 없음"
            }
        }

        check("relay cleanup") {
            try sync {
                try await src.run { c in try c.remove(srcDir) }
                try await dst.run { c in try c.remove(dstDir) }
                for x in extras { try await x.run { c in try c.remove(dstDir) } }
            }
            return "removed"
        }
        extras.forEach { $0.disconnect() }
        src2.disconnect()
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

    private static func x11ParsingTest() throws -> String {
        func expect(_ ok: Bool, _ what: String) throws { if !ok { throw SSHError.channel(what) } }
        // DISPLAY
        try expect(X11Display.parse(":0") == X11Display(endpoint: .unix("/tmp/.X11-unix/X0"), number: 0, screen: 0), ":0")
        try expect(X11Display.parse("localhost:10.1") == X11Display(endpoint: .loopback(port: 6010), number: 10, screen: 1), "localhost:10.1")
        try expect(X11Display.parse("/tmp/launch-a/org.xquartz:0")?.endpoint == .unix("/tmp/launch-a/org.xquartz:0"), "launchd")
        for bad in ["", "0", "server.example.com:0", ":x", ":-1", ":99999", ":0.0.0"] {
            try expect(X11Display.parse(bad) == nil, "거절해야 함: \(bad)")
        }
        // .Xauthority
        func entry(_ family: Int, _ parts: [[UInt8]]) -> [UInt8] {
            ([UInt8(family >> 8), UInt8(family & 255)]) + parts.flatMap { [UInt8($0.count >> 8), UInt8($0.count & 255)] + $0 }
        }
        let name = Array(X11Forwarder.authName.utf8)
        func c(_ v: UInt8) -> [UInt8] { [UInt8](repeating: v, count: 16) }
        let file = Data(entry(0, [[10, 0, 0, 1], Array("0".utf8), name, c(1)])
            + entry(256, [Array("old".utf8), Array("0".utf8), name, c(2)])
            + entry(256, [Array("mac".utf8), Array("1".utf8), name, c(3)])
            + entry(256, [Array("mac".utf8), Array("0".utf8), name, c(4)]))
        try expect(X11Display.cookie(in: file, display: 0, hostName: "mac") == Data(c(4)), "쿠키: 이름 일치")
        try expect(X11Display.cookie(in: file, display: 0, hostName: "new") != nil, "쿠키: 이름이 바뀐 경우")
        try expect(X11Display.cookie(in: file, display: 5, hostName: "mac") == nil, "쿠키: 없는 화면")
        try expect(X11Display.cookie(in: file.prefix(file.count - 5), display: 0, hostName: "mac") == Data(c(2)), "쿠키: 잘린 파일")
        // 첫 패킷
        let fake = Data(c(9)), real = Data(c(7))
        func packet(big: Bool, _ value: [UInt8]) -> Data {
            func n(_ v: UInt8) -> [UInt8] { big ? [0, v] : [v, 0] }
            return Data([big ? 0x42 : 0x6C, 0] + n(11) + n(0) + n(18) + n(16) + [0, 0] + name + [0, 0] + value)
        }
        for big in [true, false] {
            let sent = packet(big: big, c(9))
            try expect(X11Forwarder.replaceCookie(in: sent + Data([5, 6]), expected: fake, real: real)
                       == .accepted(packet(big: big, c(7)) + Data([5, 6])), "쿠키 바꾸기 big=\(big)")
            for cut in 0..<sent.count {
                try expect(X11Forwarder.replaceCookie(in: sent.prefix(cut), expected: fake, real: real) == .needMore, "조각 \(cut)")
            }
            try expect(X11Forwarder.replaceCookie(in: packet(big: big, c(8)), expected: fake, real: real) == .rejected, "틀린 쿠키")
            guard case .accepted(let bare) = X11Forwarder.replaceCookie(in: sent, expected: fake, real: nil) else {
                throw SSHError.channel("쿠키 없는 X 서버")
            }
            try expect(bare.count == 12 && bare[6...9].allSatisfy { $0 == 0 }, "쿠키 없는 X 서버 길이")
        }
        try expect(X11Forwarder.replaceCookie(in: Data("GET / HTTP/1.1".utf8), expected: fake, real: real) == .rejected, "X11 이 아닌 데이터")
        // 빠른 접속 · ssh config
        try expect(SessionProfile.parseQuick("ssh -Y a@h")?.x11Forwarding == true, "-Y")
        try expect(SessionProfile.parseQuick("ssh -CX -p 2222 a@h")?.x11Forwarding == true, "-CX")
        try expect(SessionProfile.parseQuick("ssh -i /k/X.pem a@h")?.x11Forwarding == false, "옵션 없음")
        return "DISPLAY · Xauthority · 쿠키 교체 · -Y"
    }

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

        // 1-1) X11: 주소·쿠키 해석은 서버 없이도 확인한다
        check("x11 parsing") { try x11ParsingTest() }
        if let command = env["MOXATERM_TEST_X11"], let expect = env["MOXATERM_TEST_X11_EXPECT"] {
            check("x11 forward") {
                var x11Config = config
                x11Config.x11Forwarding = true
                let sem = DispatchSemaphore(value: 0)
                let lock = NSLock()
                var output = ""
                var notices: [String] = []
                let conn = SSHShellConnection(config: x11Config, interaction: interaction, cols: 100, rows: 30)
                conn.onData = { d in
                    let done = lock.withLock { () -> Bool in
                        output += String(decoding: d, as: UTF8.self)
                        return output.contains("X11_DONE_7")
                    }
                    if done { sem.signal() }
                }
                conn.onNotice = { n in lock.withLock { notices.append(n) } }
                conn.onState = { s in
                    if case .connected = s { conn.send(Data("\(command); echo X11_DONE_$((3+4))\r".utf8)) }
                    if case .failed(let m) = s { lock.withLock { notices.append(m) }; sem.signal() }
                }
                let t0 = Date()
                conn.start()
                let finished = sem.wait(timeout: .now() + 60) == .success
                let took = Date().timeIntervalSince(t0)
                conn.close()
                let (text, told) = lock.withLock { (output, notices.joined(separator: " / ")) }
                guard finished, (text + told).contains(expect) else {
                    throw SSHError.channel("‘\(expect)’ 없음. 안내: \(told) 출력: \(text.suffix(1500))")
                }
                return String(format: "‘%@’ 확인 (%.1f초)%@", expect, took, told.isEmpty ? "" : " 안내: " + told)
            }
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
