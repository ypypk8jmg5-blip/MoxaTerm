import CLibSSH2
import Darwin
import Foundation
import Security

/// X11 포워딩: 서버가 여는 "x11" 채널을 이 Mac 의 X 서버로 이어 준다.
/// `ready` 를 뺀 모든 상태는 셸 채널을 돌리는 SSH 스레드에서만 만진다.
///
/// 서버에는 진짜 쿠키 대신 이 연결에서만 쓰는 가짜 쿠키를 준다. 채널로 들어온 첫 패킷의 쿠키가
/// 그 값과 같을 때만 진짜 쿠키로 바꿔 X 서버에 보낸다 (OpenSSH 와 같은 방식).
final class X11Forwarder: @unchecked Sendable {
    static let authName = "MIT-MAGIC-COOKIE-1"
    private static let bufferLimit = 1024 * 1024
    private static let maxLinks = 128

    let display: X11Display
    private let fakeCookie: Data
    private let wake: () -> Void
    private let notify: (String) -> Void

    private var opened: [OpaquePointer] = []
    private var links: [Link] = []
    private let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 32 * 1024)

    private let lock = NSLock()
    private var ready: [(link: Link, result: (fd: Int32, cookie: Data?)?)] = []
    private var stopped = false

    private final class Link {
        let channel: OpaquePointer
        var fd: Int32 = -1
        var cookie: Data?
        var authenticated = false
        var toLocal = Data()
        var toRemote = Data()
        var localEOF = false
        var remoteEOF = false
        var failed = false
        init(channel: OpaquePointer) { self.channel = channel }

        var wantsRemote: Bool { !remoteEOF && !localEOF && toLocal.count < X11Forwarder.bufferLimit }
        var wantsLocal: Bool { fd >= 0 && !localEOF && toRemote.count < X11Forwarder.bufferLimit }
        var finished: Bool {
            failed || (localEOF && toRemote.isEmpty) || (remoteEOF && (toLocal.isEmpty || localEOF))
        }
    }

    init?(display: X11Display, wake: @escaping () -> Void, notify: @escaping (String) -> Void) {
        var cookie = Data(count: 16)
        guard cookie.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess
        else { return nil }
        self.display = display
        self.fakeCookie = cookie
        self.wake = wake
        self.notify = notify
    }

    deinit { buf.deallocate() }

    // MARK: 요청

    /// 셸을 시작하기 전에 부른다 (블로킹 모드). 서버가 거절하면 false.
    func request(session: OpaquePointer, channel: OpaquePointer) -> Bool {
        typealias OpenCallback = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<CChar>?, Int32,
                                                 UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Void
        let callback: OpenCallback = { _, channel, _, _, abstract in
            guard let channel, let raw = abstract?.pointee else { return }
            // libssh2 안에서 불리므로 여기서는 적어 두기만 한다
            Unmanaged<X11Forwarder>.fromOpaque(raw).takeUnretainedValue().opened.append(channel)
        }
        libssh2_session_abstract(session)?.pointee = Unmanaged.passUnretained(self).toOpaque()
        _ = libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_X11,
                                          unsafeBitCast(callback, to: (@convention(c) () -> Void).self))
        let hex = fakeCookie.map { String(format: "%02x", $0) }.joined()
        // 같은 서버에 여러 세션을 동시에 열면 sshd 끼리 같은 X11 포트를 잡으려다 한쪽이 거절될 수 있다.
        // 잠깐 뒤에는 되므로 간격을 흩어서 몇 번 더 요청한다.
        for attempt in 0..<5 {
            if attempt > 0 { Thread.sleep(forTimeInterval: Double.random(in: 0.05...0.25)) }
            let rc = libssh2_channel_x11_req_ex(channel, 0, Self.authName, hex, Int32(display.screen))
            if rc == 0 { return true }
            guard rc == LIBSSH2_ERROR_CHANNEL_REQUEST_DENIED else { break }
        }
        detach(session: session)
        return false
    }

    private func detach(session: OpaquePointer) {
        _ = libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_X11, nil)
        libssh2_session_abstract(session)?.pointee = nil
    }

    // MARK: SSH 스레드의 루프에서 부르는 것

    var pollFDs: [pollfd] {
        links.compactMap { l in
            let events = (l.wantsLocal ? Int16(POLLIN) : 0) | (l.fd >= 0 && l.authenticated && !l.toLocal.isEmpty ? Int16(POLLOUT) : 0)
            return events == 0 ? nil : pollfd(fd: l.fd, events: events, revents: 0)
        }
    }

    /// 소켓을 기다리지 않고 바로 처리할 것이 있는가 (다른 채널을 읽는 동안 libssh2 안에 쌓인 것 포함)
    var hasQueuedWork: Bool {
        if !opened.isEmpty { return true }
        return links.contains { l in
            (l.wantsRemote && (libssh2_poll_channel_read(l.channel, 0) == 1 || libssh2_channel_eof(l.channel) != 0))
                || (!l.toRemote.isEmpty && libssh2_channel_window_write_ex(l.channel, nil) > 0)
        }
    }

    /// - Parameter run: libssh2 호출을 감싸 보내다 만 패킷을 끝까지 보내 주는 함수
    func pump(run: (() -> Int) -> Int) {
        acceptChannels(run: run)
        for (link, result) in lock.withLock({ () -> [(link: Link, result: (fd: Int32, cookie: Data?)?)] in
            defer { ready.removeAll() }
            return ready
        }) {
            guard let result else {
                guard links.contains(where: { $0 === link }) else { continue }
                link.failed = true
                notify("X11: 이 Mac 의 X 서버(XQuartz)에 연결하지 못해 창을 띄울 수 없습니다.")
                continue
            }
            // 기다리는 사이 서버 쪽 프로그램이 끝난 경우
            guard links.contains(where: { $0 === link }) else { Darwin.close(result.fd); continue }
            link.fd = result.fd
            link.cookie = result.cookie
        }

        for l in links {
            // 서버 → X 서버
            while l.wantsRemote {
                let n = run { libssh2_channel_read_ex(l.channel, 0, self.buf, 32 * 1024) }
                if n > 0 {
                    l.toLocal.append(UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: n)
                } else {
                    if n < 0 && n != Int(LIBSSH2_ERROR_EAGAIN) { l.failed = true }
                    break
                }
            }
            if libssh2_channel_eof(l.channel) != 0 { l.remoteEOF = true }
            if l.fd >= 0, !l.authenticated {
                switch Self.replaceCookie(in: l.toLocal, expected: fakeCookie, real: l.cookie) {
                case .needMore:
                    if l.remoteEOF { l.failed = true }
                case .accepted(let data):
                    l.toLocal = data
                    l.authenticated = true
                case .rejected:
                    l.failed = true
                    notify("X11: 인증 값이 맞지 않는 연결을 막았습니다.")
                }
            }
            while l.authenticated, !l.toLocal.isEmpty {
                let w = l.toLocal.withUnsafeBytes { write(l.fd, $0.baseAddress!, $0.count) }
                if w > 0 { l.toLocal.removeFirst(w); continue }
                if errno == EINTR { continue }
                if errno != EAGAIN { l.localEOF = true }
                break
            }
            // X 서버 → 서버
            while l.wantsLocal {
                let n = read(l.fd, buf, 32 * 1024)
                if n > 0 {
                    l.toRemote.append(UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: n)
                    continue
                }
                if n < 0, errno == EINTR { continue }
                if n == 0 || errno != EAGAIN { l.localEOF = true }
                break
            }
            while !l.toRemote.isEmpty, !l.failed {
                let w = l.toRemote.withUnsafeBytes { raw in
                    run { libssh2_channel_write_ex(l.channel, 0, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count) }
                }
                if w > 0 { l.toRemote.removeFirst(w); continue }
                if w < 0 && w != Int(LIBSSH2_ERROR_EAGAIN) { l.failed = true }
                break
            }
            if l.finished {
                if l.fd >= 0 { Darwin.close(l.fd); l.fd = -1 }
                _ = run { Int(libssh2_channel_free(l.channel)) }
            }
        }
        links.removeAll { $0.finished }
    }

    private func acceptChannels(run: (() -> Int) -> Int) {
        let channels = opened
        opened.removeAll()
        for channel in channels {
            guard links.count < Self.maxLinks else {
                _ = run { Int(libssh2_channel_free(channel)) }
                continue
            }
            let link = Link(channel: channel)
            links.append(link)
            // XQuartz 를 켜느라 오래 걸릴 수 있어 터미널이 멈추지 않도록 따로 연결한다
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let result = display.open()
                let late = lock.withLock { () -> Bool in
                    if !stopped { ready.append((link, result)) }
                    return stopped
                }
                if late, let fd = result?.fd { Darwin.close(fd) }
                wake()
            }
        }
    }

    /// 셸이 끝났을 때. 채널 자체는 세션을 닫을 때 함께 정리된다.
    func stop(session: OpaquePointer) {
        detach(session: session)
        let waiting = lock.withLock { () -> [Int32] in
            stopped = true
            defer { ready.removeAll() }
            return ready.compactMap { $0.result?.fd }
        }
        waiting.forEach { Darwin.close($0) }
        for l in links where l.fd >= 0 { Darwin.close(l.fd) }
        links.removeAll()
        opened.removeAll()
    }

    // MARK: 첫 패킷의 쿠키 바꾸기

    enum CookieResult: Equatable {
        case needMore
        case accepted(Data)
        case rejected
    }

    /// X11 첫 패킷: 바이트 순서(1) · 여백(1) · 버전(4) · 이름 길이(2) · 값 길이(2) · 여백(2) · 이름 · 값 (4바이트 맞춤)
    static func replaceCookie(in data: Data, expected: Data, real: Data?) -> CookieResult {
        let b = [UInt8](data)
        guard b.count >= 12 else {
            return b.first.map { $0 == 0x42 || $0 == 0x6C } ?? true ? .needMore : .rejected
        }
        let big: Bool
        switch b[0] {
        case 0x42: big = true    // 'B'
        case 0x6C: big = false   // 'l'
        default: return .rejected
        }
        func u16(_ i: Int) -> Int { big ? Int(b[i]) << 8 | Int(b[i + 1]) : Int(b[i + 1]) << 8 | Int(b[i]) }
        func put(_ v: Int) -> [UInt8] {
            let hi = UInt8(v >> 8 & 0xFF), lo = UInt8(v & 0xFF)
            return big ? [hi, lo] : [lo, hi]
        }
        func padded(_ n: Int) -> Int { (n + 3) & ~3 }
        let nameLen = u16(6), valueLen = u16(8)
        guard nameLen == authName.utf8.count, valueLen == expected.count else { return .rejected }
        let valueStart = 12 + padded(nameLen)
        let end = valueStart + padded(valueLen)
        guard b.count >= end else { return .needMore }
        guard Array(b[12..<(12 + nameLen)]) == Array(authName.utf8) else { return .rejected }
        // 걸린 시간으로 값을 짐작할 수 없도록 끝까지 비교한다
        let diff = zip(b[valueStart..<(valueStart + valueLen)], expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) }
        guard diff == 0 else { return .rejected }

        // 이 Mac 에 쿠키가 없으면 인증 없이 보내 X 서버가 판단하게 한다
        let name = real == nil ? [] : [UInt8](authName.utf8)
        let value = real.map { [UInt8]($0) } ?? []
        var out = Array(b[0..<6]) + put(name.count) + put(value.count) + [0, 0]
        for field in [name, value] {
            out += field + [UInt8](repeating: 0, count: padded(field.count) - field.count)
        }
        out += b[end...]
        return .accepted(Data(out))
    }
}
