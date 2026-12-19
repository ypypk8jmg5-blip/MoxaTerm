import CLibSSH2
import Darwin
import Foundation

/// 로컬 포트 포워딩 (ssh -L localPort:remoteHost:remotePort).
/// 전용 스레드 하나에서 리슨 소켓과 모든 클라이언트를 poll 로 처리한다.
final class PortForwarder: @unchecked Sendable {
    enum State: Equatable {
        case starting
        case running(connections: Int)
        case stopped
        case failed(String)
    }

    var onState: ((State) -> Void)?

    private let config: SSHConnectConfig
    private let interaction: SSHInteraction
    private let localPort: Int
    private let remoteHost: String
    private let remotePort: Int
    private let lock = NSLock()
    private var stopRequested = false

    init(config: SSHConnectConfig, interaction: SSHInteraction, localPort: Int, remoteHost: String, remotePort: Int) {
        self.config = config
        self.interaction = interaction
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }

    func start() {
        let t = Thread { [self] in run() }
        t.name = "forward \(localPort)"
        t.start()
    }

    func stop() {
        lock.withLock { stopRequested = true }
    }

    private func emit(_ s: State) {
        DispatchQueue.main.async { self.onState?(s) }
    }

    private final class Link {
        let fd: Int32
        let channel: OpaquePointer
        var toRemote = Data()
        var toLocal = Data()
        var closed = false
        init(fd: Int32, channel: OpaquePointer) { self.fd = fd; self.channel = channel }
    }

    private func run() {
        emit(.starting)
        let listener = makeListener()
        guard listener >= 0 else {
            emit(.failed("로컬 포트 \(localPort)를 열 수 없습니다 (이미 사용 중일 수 있음)."))
            return
        }
        defer { Darwin.close(listener) }

        let ssh = SSHSession(config: config)
        do {
            try ssh.open(interaction: interaction)
        } catch {
            emit(.failed(error.localizedDescription))
            return
        }
        defer { ssh.close() }
        guard let session = ssh.session else { return }
        libssh2_keepalive_config(session, 1, 30)
        libssh2_session_set_blocking(session, 0)
        emit(.running(connections: 0))

        var links: [Link] = []
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 32 * 1024)
        defer { buf.deallocate() }
        var lastCount = 0

        while !lock.withLock({ stopRequested }) {
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: ssh.sock, events: Int16(POLLIN), revents: 0)]
            for l in links {
                fds.append(pollfd(fd: l.fd, events: Int16(POLLIN) | (l.toLocal.isEmpty ? 0 : Int16(POLLOUT)), revents: 0))
            }
            _ = poll(&fds, nfds_t(fds.count), 200)

            // 새 클라이언트
            if fds[0].revents & Int16(POLLIN) != 0 {
                let client = accept(listener, nil, nil)
                if client >= 0 {
                    _ = fcntl(client, F_SETFL, O_NONBLOCK)
                    var one: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    if let ch = openDirect(ssh: ssh) {
                        links.append(Link(fd: client, channel: ch))
                    } else {
                        Darwin.close(client)
                    }
                }
            }

            for l in links where !l.closed {
                // 로컬 → 원격
                let n = read(l.fd, buf, 32 * 1024)
                if n > 0 {
                    l.toRemote.append(UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: n)
                } else if n == 0 {
                    l.closed = true
                }
                while !l.toRemote.isEmpty {
                    let w = l.toRemote.withUnsafeBytes { raw in
                        libssh2_channel_write_ex(l.channel, 0, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                    }
                    if w > 0 { l.toRemote.removeFirst(w) } else { if w != LIBSSH2_ERROR_EAGAIN { l.closed = true }; break }
                }
                // 원격 → 로컬
                while true {
                    let r = libssh2_channel_read_ex(l.channel, 0, buf, 32 * 1024)
                    if r > 0 { l.toLocal.append(UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: r) }
                    else { if r != LIBSSH2_ERROR_EAGAIN && r != 0 { l.closed = true }; break }
                }
                while !l.toLocal.isEmpty {
                    let w = l.toLocal.withUnsafeBytes { raw in write(l.fd, raw.baseAddress!, raw.count) }
                    if w > 0 { l.toLocal.removeFirst(w) } else { break }
                }
                if libssh2_channel_eof(l.channel) != 0 && l.toLocal.isEmpty { l.closed = true }
            }

            for l in links where l.closed {
                Darwin.close(l.fd)
                libssh2_channel_free(l.channel)
            }
            links.removeAll { $0.closed }
            if links.count != lastCount {
                lastCount = links.count
                emit(.running(connections: links.count))
            }
            var next: Int32 = 0
            if libssh2_keepalive_send(session, &next) != 0 && ssh.lastErrno != LIBSSH2_ERROR_EAGAIN {
                emit(.failed("서버 연결이 끊겼습니다."))
                links.forEach { Darwin.close($0.fd); libssh2_channel_free($0.channel) }
                return
            }
        }
        links.forEach { Darwin.close($0.fd); libssh2_channel_free($0.channel) }
        emit(.stopped)
    }

    private func openDirect(ssh: SSHSession) -> OpaquePointer? {
        guard let session = ssh.session else { return nil }
        for _ in 0..<200 {
            if let ch = libssh2_channel_direct_tcpip_ex(session, remoteHost, Int32(remotePort), "127.0.0.1", Int32(localPort)) {
                return ch
            }
            guard ssh.lastErrno == LIBSSH2_ERROR_EAGAIN else { return nil }
            ssh.waitSocket(timeoutMs: 100)
        }
        return nil
    }

    private func makeListener() -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(localPort).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok, listen(fd, 16) == 0 else { Darwin.close(fd); return -1 }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        return fd
    }
}
