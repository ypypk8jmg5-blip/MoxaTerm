import AppKit
import Darwin
import Foundation

/// 이 Mac 에서 창을 그려 줄 X 서버(보통 XQuartz)를 찾고 연결한다.
/// 다른 컴퓨터의 X 서버로는 보내지 않는다 (쿠키와 화면이 네트워크로 나가지 않도록).
struct X11Display: Equatable {
    enum Endpoint: Equatable {
        case unix(String)
        case loopback(port: UInt16)
    }

    var endpoint: Endpoint
    var number: Int
    var screen: Int

    static let downloadPage = URL(string: "https://www.xquartz.org")!

    /// XQuartz 앱의 위치 (설치되지 않았으면 nil)
    static var xquartzURL: URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.xquartz.X11") { return url }
        let usual = URL(fileURLWithPath: "/Applications/Utilities/XQuartz.app")
        return FileManager.default.fileExists(atPath: usual.path) ? usual : nil
    }

    // MARK: 찾기

    /// DISPLAY 값 해석. ":0", "unix:0.1", "localhost:10.0", "/private/tmp/com.apple.launchd.x/org.xquartz:0"
    static func parse(_ text: String) -> X11Display? {
        guard let colon = text.lastIndex(of: ":") else { return nil }
        let host = String(text[..<colon])
        let numbers = text[text.index(after: colon)...].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(numbers.count), let number = Int(numbers[0]), (0...59535).contains(number) else { return nil }
        let screen = numbers.count == 2 ? Int(numbers[1]) : 0
        guard let screen, screen >= 0 else { return nil }
        switch host {
        case "", "unix":
            return X11Display(endpoint: .unix("/tmp/.X11-unix/X\(number)"), number: number, screen: screen)
        case "localhost", "127.0.0.1":
            return X11Display(endpoint: .loopback(port: UInt16(6000 + number)), number: number, screen: screen)
        case let path where path.hasPrefix("/"):
            // launchd 가 만든 소켓은 파일 이름에 ":0" 까지 들어 있다
            return X11Display(endpoint: .unix("\(path):\(number)"), number: number, screen: screen)
        default:
            return nil
        }
    }

    /// 쓸 수 있는 X 서버. 없으면 nil. (launchctl 을 부를 수 있으니 메인 스레드에서 쓰지 않는다)
    static func current() -> X11Display? {
        let installed = xquartzURL != nil
        for text in [ProcessInfo.processInfo.environment["DISPLAY"], launchdDisplay()] {
            guard let text, let display = parse(text) else { continue }
            // XQuartz 를 다시 설치하면 예전 소켓 경로가 환경에 남아 있을 수 있다
            if case .unix(let path) = display.endpoint, !FileManager.default.fileExists(atPath: path) { continue }
            return display
        }
        let standard = X11Display(endpoint: .unix("/tmp/.X11-unix/X0"), number: 0, screen: 0)
        return installed || FileManager.default.fileExists(atPath: "/tmp/.X11-unix/X0") ? standard : nil
    }

    /// XQuartz 설치 뒤 로그인하면 launchd 가 DISPLAY 를 갖고 있다. 앱이 먼저 떠 있었어도 알 수 있게 직접 묻는다.
    private static func launchdDisplay() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["getenv", "DISPLAY"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: 연결

    /// X 서버에 연결한다. XQuartz 가 꺼져 있으면 켜고 기다린다 (막히므로 백그라운드에서만).
    func open() -> (fd: Int32, cookie: Data?)? {
        var fd = connectOnce()
        if fd < 0, number == 0, case .unix = endpoint, let app = Self.xquartzURL {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            let deadline = Date().addingTimeInterval(20)
            while fd < 0, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                fd = connectOnce()
            }
        }
        guard fd >= 0 else { return nil }
        return (fd, waitForCookie())
    }

    private func connectOnce() -> Int32 {
        let fd: Int32
        let ok: Bool
        switch endpoint {
        case .unix(let path):
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return -1 }
            withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return -1 }
            ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                }
            }
        case .loopback(let port):
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port.bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return -1 }
            var one: Int32 = 1
            setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }
        guard ok else { Darwin.close(fd); return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        return fd
    }

    // MARK: 인증 쿠키

    /// XQuartz 는 켜지는 도중에 쿠키를 적으므로, 막 켜졌을 때만 잠깐 기다린다.
    private func waitForCookie() -> Data? {
        if let c = cookie() { return c }
        guard Self.xquartzURL != nil, case .unix = endpoint else { return nil }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.xquartz.X11").first
            if let started = running?.launchDate, Date().timeIntervalSince(started) > 10 { break }
            Thread.sleep(forTimeInterval: 0.25)
            if let c = cookie() { return c }
        }
        return nil
    }

    private func cookie() -> Data? {
        let path = ProcessInfo.processInfo.environment["XAUTHORITY"] ?? NSHomeDirectory() + "/.Xauthority"
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return Self.cookie(in: data, display: number, hostName: Self.hostName)
    }

    /// X 프로그램이 쿠키를 적을 때 쓰는 이름. ProcessInfo.hostName 은 DNS 를 조회해 몇 초씩 걸릴 수 있어 쓰지 않는다.
    private static var hostName: String {
        var name = [CChar](repeating: 0, count: 256)
        guard gethostname(&name, name.count - 1) == 0 else { return "" }
        return String(cString: name)
    }

    /// .Xauthority 에서 이 Mac 의 해당 화면 번호에 맞는 MIT-MAGIC-COOKIE-1 을 고른다.
    /// 항목 형식: family(2) · 주소 · 화면 번호 · 방식 이름 · 값 (각각 길이 2바이트 + 내용, 빅 엔디언)
    static func cookie(in file: Data, display: Int, hostName: String) -> Data? {
        let bytes = [UInt8](file)
        var i = 0
        func u16() -> Int? {
            guard i + 2 <= bytes.count else { return nil }
            defer { i += 2 }
            return Int(bytes[i]) << 8 | Int(bytes[i + 1])
        }
        func field() -> [UInt8]? {
            guard let n = u16(), i + n <= bytes.count else { return nil }
            defer { i += n }
            return Array(bytes[i..<(i + n)])
        }
        let local = 256, wild = 65535
        var otherLocal: Data?
        while let family = u16(), let address = field(), let number = field(), let name = field(), let value = field() {
            guard family == local || family == wild, name == Array("MIT-MAGIC-COOKIE-1".utf8), !value.isEmpty,
                  number.isEmpty || number == Array(String(display).utf8) else { continue }
            if family == wild || address == Array(hostName.utf8) { return Data(value) }
            // 네트워크가 바뀌면 호스트 이름이 달라질 수 있어, 이름이 다른 로컬 항목도 남겨 둔다
            otherLocal = Data(value)
        }
        return otherLocal
    }
}
