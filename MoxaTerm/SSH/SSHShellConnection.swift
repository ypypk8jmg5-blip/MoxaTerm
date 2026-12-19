import CLibSSH2
import Darwin
import Foundation

/// 대화형 셸 채널 하나. 전용 스레드에서 libssh2 를 비블로킹으로 돌린다.
/// 콜백은 모두 메인 스레드에서 호출된다.
final class SSHShellConnection: @unchecked Sendable {
    enum State: Equatable {
        case connecting
        case connected
        case closed(exitStatus: Int32?)
        case failed(String)
    }

    var onData: ((Data) -> Void)?
    var onState: ((State) -> Void)?

    private let config: SSHConnectConfig
    private let interaction: SSHInteraction
    private let keepAliveInterval: Int32

    private let lock = NSLock()
    private var pendingWrite = Data()
    private var pendingResize: (cols: Int, rows: Int)?
    private var shouldClose = false
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1
    private var thread: Thread?
    private var size: (cols: Int, rows: Int)

    init(config: SSHConnectConfig, interaction: SSHInteraction, cols: Int, rows: Int, keepAlive: Int = 30) {
        self.config = config
        self.interaction = interaction
        self.size = (max(cols, 20), max(rows, 5))
        self.keepAliveInterval = Int32(keepAlive)
        var fds: [Int32] = [0, 0]
        if pipe(&fds) == 0 {
            wakeRead = fds[0]
            wakeWrite = fds[1]
            _ = fcntl(wakeRead, F_SETFL, O_NONBLOCK)
            _ = fcntl(wakeWrite, F_SETFL, O_NONBLOCK)
        }
    }

    deinit {
        if wakeRead >= 0 { Darwin.close(wakeRead) }
        if wakeWrite >= 0 { Darwin.close(wakeWrite) }
    }

    func start() {
        let t = Thread { [self] in run() }
        t.name = "ssh-shell \(config.host)"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func send(_ data: Data) {
        lock.withLock { pendingWrite.append(data) }
        wake()
    }

    func resize(cols: Int, rows: Int) {
        lock.withLock { pendingResize = (cols, rows) }
        wake()
    }

    func close() {
        lock.withLock { shouldClose = true }
        wake()
    }

    private func wake() {
        var b: UInt8 = 1
        _ = write(wakeWrite, &b, 1)
    }

    private func emit(_ state: State) {
        DispatchQueue.main.async { self.onState?(state) }
    }

    // MARK: 스레드 본체

    private func run() {
        emit(.connecting)
        let ssh = SSHSession(config: config)
        do {
            try ssh.open(interaction: interaction)
            let channel = try openShell(ssh)
            emit(.connected)
            let status = loop(ssh: ssh, channel: channel)
            libssh2_session_set_blocking(ssh.session, 1)
            libssh2_channel_close(channel)
            libssh2_channel_free(channel)
            ssh.close()
            emit(.closed(exitStatus: status))
        } catch {
            ssh.close()
            if lock.withLock({ shouldClose }) {
                emit(.closed(exitStatus: nil))
            } else {
                emit(.failed(error.localizedDescription))
            }
        }
    }

    private func openShell(_ ssh: SSHSession) throws -> OpaquePointer {
        guard let session = ssh.session else { throw SSHError.closed }
        guard let channel = libssh2_channel_open_ex(
            session, "session", 7, UInt32(2 * 1024 * 1024), UInt32(LIBSSH2_CHANNEL_PACKET_DEFAULT), nil, 0)
        else { throw SSHError.channel(ssh.lastError) }

        // 서버가 허용하는 경우에만 적용된다 (AcceptEnv)
        for (k, v) in [("LANG", "ko_KR.UTF-8"), ("LC_CTYPE", "UTF-8")] {
            _ = libssh2_channel_setenv_ex(channel, k, UInt32(k.utf8.count), v, UInt32(v.utf8.count))
        }
        let term = "xterm-256color"
        let (cols, rows) = lock.withLock { size }
        guard libssh2_channel_request_pty_ex(channel, term, UInt32(term.utf8.count), nil, 0,
                                             Int32(cols), Int32(rows), 0, 0) == 0 else {
            throw SSHError.channel("터미널(pty) 요청 실패: \(ssh.lastError)")
        }
        guard libssh2_channel_process_startup(channel, "shell", 5, nil, 0) == 0 else {
            throw SSHError.channel("셸 시작 실패: \(ssh.lastError)")
        }
        return channel
    }

    /// 종료 상태 코드를 돌려준다.
    private func loop(ssh: SSHSession, channel: OpaquePointer) -> Int32? {
        guard let session = ssh.session else { return nil }
        libssh2_session_set_blocking(session, 0)
        libssh2_keepalive_config(session, 1, UInt32(keepAliveInterval))

        let bufSize = 32 * 1024
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        var outbox = Data()
        var nextKeepAlive: Int32 = keepAliveInterval

        while true {
            // 1) 대기: 소켓 읽기 / 쓰기 대기 / 깨우기 파이프
            var events = Int16(POLLIN)
            if !outbox.isEmpty || libssh2_session_block_directions(session) & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 {
                events |= Int16(POLLOUT)
            }
            var fds = [pollfd(fd: ssh.sock, events: events, revents: 0),
                       pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let timeout = max(Int32(200), min(nextKeepAlive * 1000, 5000))
            _ = poll(&fds, 2, timeout)
            if fds[1].revents & Int16(POLLIN) != 0 {
                var drain = [UInt8](repeating: 0, count: 256)
                while read(wakeRead, &drain, drain.count) > 0 {}
            }

            // 2) 앱 → 서버
            let (closing, resize, incoming): (Bool, (Int, Int)?, Data) = lock.withLock {
                let r = (shouldClose, pendingResize, pendingWrite)
                pendingResize = nil
                pendingWrite.removeAll(keepingCapacity: true)
                return r
            }
            if closing { return nil }
            if let (c, r) = resize {
                let rc = libssh2_channel_request_pty_size_ex(channel, Int32(c), Int32(r), 0, 0)
                if rc == LIBSSH2_ERROR_EAGAIN { lock.withLock { if pendingResize == nil { pendingResize = (c, r) } } }
            }
            outbox.append(incoming)
            while !outbox.isEmpty {
                let n = outbox.withUnsafeBytes { raw in
                    libssh2_channel_write_ex(channel, 0, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                }
                if n > 0 { outbox.removeFirst(n) } else { break }
            }

            // 3) 서버 → 앱 (stdout, stderr)
            var received = Data()
            for stream: Int32 in [0, SSH_EXTENDED_DATA_STDERR] {
                while true {
                    let n = libssh2_channel_read_ex(channel, stream, buf, bufSize)
                    if n > 0 {
                        received.append(UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: n)
                    } else if n == LIBSSH2_ERROR_EAGAIN || n == 0 {
                        break
                    } else {
                        deliver(received)
                        return nil
                    }
                }
            }
            deliver(received)

            if libssh2_channel_eof(channel) != 0 {
                return libssh2_channel_get_exit_status(channel)
            }

            // 4) keep-alive
            var next: Int32 = 0
            if libssh2_keepalive_send(session, &next) == 0 { nextKeepAlive = max(next, 1) }
        }
    }

    private func deliver(_ data: Data) {
        guard !data.isEmpty else { return }
        DispatchQueue.main.async { self.onData?(data) }
    }
}
