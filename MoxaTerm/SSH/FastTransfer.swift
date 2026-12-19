import CLibSSH2
import Darwin
import Foundation

/// 파일 내용을 옮기는 방법들: scp, 그리고 10G망용 병렬 조각 전송.
/// 모두 SFTPClient 의 직렬 큐(전송 스레드) 안에서 블로킹으로 호출한다.
extension SFTPClient {
    /// 한 번에 주고받는 크기. 클수록 libssh2 가 요청을 많이 겹쳐 보내(파이프라이닝) 빠른 회선에서 유리하다.
    static let fastBufferSize = 2 * 1024 * 1024

    // MARK: - scp

    enum SCPOutcome { case sent, unavailable(String) }

    /// 서버에서 scp 를 실행할 수 있는지 연결마다 한 번 확인한다.
    /// libssh2 는 서버에 scp 가 없어도 채널을 돌려주는 경우가 있어(보낸 데이터가 쌓이기만 하다 멈춤) 미리 확인한다.
    func scpAvailable() -> Bool {
        if let known = scpProbe { return known }
        guard let session = ssh?.session else { return false }
        var ok = false
        if let ch = libssh2_channel_open_ex(session, "session", 7, 2 * 1024 * 1024, 32768, nil, 0) {
            let cmd = "command -v scp >/dev/null 2>&1"
            if libssh2_channel_process_startup(ch, "exec", 4, cmd, UInt32(cmd.utf8.count)) == 0 {
                var buf = [CChar](repeating: 0, count: 256)
                // 출력은 버리고 끝날 때까지 기다린다
                while libssh2_channel_read_ex(ch, 0, &buf, buf.count) > 0 {}
                while libssh2_channel_read_ex(ch, Int32(SSH_EXTENDED_DATA_STDERR), &buf, buf.count) > 0 {}
                libssh2_channel_wait_closed(ch)
                ok = libssh2_channel_get_exit_status(ch) == 0
            }
            libssh2_channel_free(ch)
        }
        scpProbe = ok
        return ok
    }

    /// scp 로 올린다. 서버가 scp 를 실행하지 못하면(.unavailable) 아무것도 쓰지 않은 상태로 돌아온다.
    func scpUpload(_ local: URL, to remote: String, mode: Int, progress: (Int) -> Void, cancelled: () -> Bool) throws -> SCPOutcome {
        guard let ssh, let session = ssh.session else { throw SSHError.closed }
        let attrs = try FileManager.default.attributesOfItem(atPath: local.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = time_t((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let fd = open(local.path, O_RDONLY)
        guard fd >= 0 else { throw SSHError.sftp("로컬 파일을 읽을 수 없습니다: \(local.path)") }
        defer { Darwin.close(fd) }

        guard let ch = libssh2_scp_send64(session, remote, Int32(mode & 0o777), size, mtime, mtime) else {
            if isSocketError { throw SSHError.closed }
            return .unavailable(ssh.lastError)
        }
        defer { libssh2_channel_free(ch) }

        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        var sent: Int64 = 0
        while sent < size {
            if cancelled() { throw SSHError.cancelled }
            let n = read(fd, buf, Int(min(Int64(Self.fastBufferSize), size - sent)))
            guard n > 0 else { throw SSHError.sftp("로컬 파일 읽기 실패: \(local.path)") }
            var off = 0
            while off < n {
                let w = libssh2_channel_write_ex(ch, 0, buf + off, n - off)
                guard w >= 0 else { throw SSHError.channel("scp 보내기 실패 — \(remote): \(ssh.lastError)") }
                off += w
                progress(w)
            }
            sent += Int64(n)
        }
        // scp 규약: 내용 뒤에 0 바이트 하나로 ‘끝’을 알리고, 서버의 확인을 받은 뒤 닫는다
        var zero: CChar = 0
        _ = libssh2_channel_write_ex(ch, 0, &zero, 1)
        libssh2_channel_send_eof(ch)
        libssh2_channel_wait_eof(ch)
        libssh2_channel_wait_closed(ch)
        let code = libssh2_channel_get_exit_status(ch)
        if code != 0 { throw SSHError.channel("scp 가 오류로 끝났습니다 (종료 코드 \(code)) — \(remote)") }
        return .sent
    }

    /// scp 로 내려받는다. 받는 동안은 .moxapart 파일에 쓰고 다 받으면 이름을 바꾼다.
    func scpDownload(_ remote: String, to local: URL, progress: (Int) -> Void, cancelled: () -> Bool) throws -> SCPOutcome {
        guard let ssh, let session = ssh.session else { throw SSHError.closed }
        var st = libssh2_struct_stat()
        guard let ch = libssh2_scp_recv2(session, remote, &st) else {
            if isSocketError { throw SSHError.closed }
            return .unavailable(ssh.lastError)
        }
        defer { libssh2_channel_free(ch) }
        let partial = local.appendingPathExtension("moxapart")
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw SSHError.sftp("로컬 파일을 만들 수 없습니다: \(local.path)") }
        var ok = false
        defer {
            Darwin.close(fd)
            if !ok { unlink(partial.path) }
        }
        let size = Int64(st.st_size)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        var got: Int64 = 0
        while got < size {
            if cancelled() { throw SSHError.cancelled }
            let n = libssh2_channel_read_ex(ch, 0, buf, Int(min(Int64(Self.fastBufferSize), size - got)))
            if n < 0 { throw SSHError.channel("scp 받기 실패 — \(remote): \(ssh.lastError)") }
            if n == 0 {
                if libssh2_channel_eof(ch) != 0 { throw SSHError.channel("scp 연결이 중간에 끊겼습니다 — \(remote)") }
                continue
            }
            guard write(fd, buf, n) == n else { throw SSHError.sftp("로컬 디스크 쓰기 실패: \(local.path)") }
            got += Int64(n)
            progress(n)
        }
        // 원본의 수정 시각을 그대로 둔다
        var times = [timespec(tv_sec: st.st_atimespec.tv_sec, tv_nsec: 0), timespec(tv_sec: st.st_mtimespec.tv_sec, tv_nsec: 0)]
        futimens(fd, &times)
        if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
        try FileManager.default.moveItem(at: partial, to: local)
        ok = true
        return .sent
    }

    // MARK: - 조각 전송 (병렬 전송의 한 연결 몫)

    /// 원격 파일을 만들거나 비운다
    func createEmpty(_ remote: String, mode: Int) throws {
        guard let sftp else { throw SSHError.closed }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), flags, mode, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 만들기 실패", remote)
        }
        libssh2_sftp_close_handle(h)
    }

    /// 로컬 파일의 [offset, offset+length) 를 원격 파일의 같은 위치에 쓴다
    func uploadRange(fd: Int32, to remote: String, offset: UInt64, length: UInt64,
                     progress: (Int) -> Void, cancelled: () -> Bool) throws {
        guard let sftp else { throw SSHError.closed }
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_WRITE), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(h) }
        libssh2_sftp_seek64(h, offset)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        var done: UInt64 = 0
        while done < length {
            if cancelled() { throw SSHError.cancelled }
            let want = Int(min(UInt64(Self.fastBufferSize), length - done))
            let n = pread(fd, buf, want, off_t(offset + done))
            guard n > 0 else { throw SSHError.sftp("로컬 파일 읽기 실패") }
            var off = 0
            while off < n {
                let w = libssh2_sftp_write(h, buf + off, n - off)
                if w < 0 { throw error("쓰기 실패", remote) }
                off += w
                progress(w)
            }
            done += UInt64(n)
        }
    }

    /// 원격 파일의 [offset, offset+length) 를 로컬 파일의 같은 위치에 쓴다
    func downloadRange(_ remote: String, fd: Int32, offset: UInt64, length: UInt64,
                       progress: (Int) -> Void, cancelled: () -> Bool) throws {
        guard let sftp else { throw SSHError.closed }
        guard let h = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(h) }
        libssh2_sftp_seek64(h, offset)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Self.fastBufferSize)
        defer { buf.deallocate() }
        var done: UInt64 = 0
        while done < length {
            if cancelled() { throw SSHError.cancelled }
            // 이 조각 끝을 넘어 미리 읽지 않도록 남은 만큼만 요청한다
            let want = Int(min(UInt64(Self.fastBufferSize), length - done))
            let n = libssh2_sftp_read(h, buf, want)
            if n < 0 { throw error("읽기 실패", remote) }
            if n == 0 { throw SSHError.sftp("파일이 예상보다 짧습니다 (전송 중 바뀌었을 수 있음) — \(remote)") }
            guard pwrite(fd, buf, n, off_t(offset + done)) == n else { throw SSHError.sftp("로컬 디스크 쓰기 실패") }
            done += UInt64(n)
            progress(n)
        }
    }
}

// MARK: - 병렬 전송

/// 큰 파일 하나를 조각내어 SSH 연결 여러 개로 동시에 보낸다.
/// 연결은 전송 항목 하나 동안 재사용하고 끝나면 닫는다.
final class ParallelTransfer: @unchecked Sendable {
    /// 이보다 작은 파일은 조각낼 이득보다 준비 비용이 커서 연결 하나로 보낸다
    static let threshold: UInt64 = 32 * 1024 * 1024

    let primary: SFTPClient
    let streams: Int
    private var workers: [SFTPClient] = []
    private var prepared = false
    /// 실제로 연결된 동시 연결 수 (서버가 연결 수를 제한하면 요청보다 적을 수 있음)
    private(set) var activeStreams = 1

    init(primary: SFTPClient, streams: Int) {
        self.primary = primary
        self.streams = max(1, min(16, streams))
    }

    deinit { workers.forEach { $0.disconnect() } }

    func close() {
        workers.forEach { $0.disconnect() }
        workers = []
        prepared = false
    }

    /// 보조 연결들을 동시에 연다. 일부가 실패해도(서버의 MaxStartups·MaxSessions 등) 열린 것만으로 진행한다.
    private func prepare() {
        guard !prepared else { return }
        prepared = true
        let candidates = (1..<streams).map { i in
            SFTPClient(config: primary.config, interaction: primary.interaction, label: "parallel\(i)")
        }
        let ok = UnsafeMutableBufferPointer<Bool>.allocate(capacity: candidates.count)
        ok.initialize(repeating: false)
        defer { ok.deallocate() }
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            ok[i] = (try? candidates[i].runSync { _ in true }) ?? false
        }
        workers = candidates.indices.filter { ok[$0] }.map { candidates[$0] }
        candidates.indices.filter { !ok[$0] }.forEach { candidates[$0].disconnect() }
        activeStreams = workers.count + 1
    }

    private static func ranges(size: UInt64, parts: Int) -> [(UInt64, UInt64)] {
        let mb: UInt64 = 1024 * 1024
        var chunk = (size + UInt64(parts) - 1) / UInt64(parts)
        chunk = (chunk + mb - 1) / mb * mb
        var out: [(UInt64, UInt64)] = []
        var off: UInt64 = 0
        while off < size {
            let len = min(chunk, size - off)
            out.append((off, len))
            off += len
        }
        return out
    }

    /// 조각마다 한 연결씩 맡겨 동시에 돌린다. 하나라도 실패하면 나머지를 멈추고 그 오류를 던진다.
    /// 조각마다 스레드를 따로 둔다 (GCD 의 동시 실행 수는 CPU 코어 수로 제한되어 16개를 다 못 돌릴 수 있음).
    private func runRanges(_ ranges: [(UInt64, UInt64)], cancelled: @escaping () -> Bool,
                           body: @escaping (SFTPClient, UInt64, UInt64, @escaping () -> Bool) throws -> Void) throws {
        let clients = [primary] + workers
        let abort = AtomicFlag()
        let lock = NSLock()
        var firstError: Error?
        let stop = { abort.isSet || cancelled() }
        let group = DispatchGroup()
        for (i, range) in ranges.enumerated() {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                do {
                    if i == 0 {
                        // 대표 연결의 큐는 지금 이 전송이 붙잡고 있으므로 직접 쓴다 (다른 스레드가 동시에 쓰지 않음)
                        try body(self.primary, range.0, range.1, stop)
                    } else {
                        try clients[i].runSync { c in try body(c, range.0, range.1, stop) }
                    }
                } catch {
                    abort.set()
                    // 다른 조각이 실패해서 멈춘 것은 원인이 아니므로 기록하지 않는다
                    if case SSHError.cancelled = error { return }
                    lock.withLock { if firstError == nil { firstError = error } }
                }
            }
            t.qualityOfService = .userInitiated
            t.start()
        }
        group.wait()
        if cancelled() { throw SSHError.cancelled }
        if let firstError { throw firstError }
        if abort.isSet { throw SSHError.cancelled }
    }

    func upload(_ local: URL, to remote: String, mode: Int, progress: @escaping (Int) -> Void, cancelled: @escaping () -> Bool) throws {
        let size = UInt64((try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? NSNumber)??.uint64Value ?? 0)
        if size >= Self.threshold { prepare() }
        guard size >= Self.threshold, activeStreams > 1 else {
            try primary.upload(local, to: remote, mode: mode, progress: progress, cancelled: cancelled)
            return
        }
        try primary.createEmpty(remote, mode: mode)
        let fd = open(local.path, O_RDONLY)
        guard fd >= 0 else { throw SSHError.sftp("로컬 파일을 읽을 수 없습니다: \(local.path)") }
        defer { Darwin.close(fd) }
        try runRanges(Self.ranges(size: size, parts: activeStreams), cancelled: cancelled) { c, off, len, stop in
            try c.uploadRange(fd: fd, to: remote, offset: off, length: len, progress: progress, cancelled: stop)
        }
    }

    func download(_ remote: String, to local: URL, progress: @escaping (Int) -> Void, cancelled: @escaping () -> Bool) throws {
        let size = UInt64(try primary.stat(remote).filesize)
        if size >= Self.threshold { prepare() }
        guard size >= Self.threshold, activeStreams > 1 else {
            try primary.download(remote, to: local, progress: progress, cancelled: cancelled)
            return
        }
        let partial = local.appendingPathExtension("moxapart")
        let fd = open(partial.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw SSHError.sftp("로컬 파일을 만들 수 없습니다: \(local.path)") }
        var ok = false
        defer {
            Darwin.close(fd)
            if !ok { unlink(partial.path) }
        }
        guard ftruncate(fd, off_t(size)) == 0 else { throw SSHError.sftp("로컬 디스크 공간이 부족합니다") }
        try runRanges(Self.ranges(size: size, parts: activeStreams), cancelled: cancelled) { c, off, len, stop in
            try c.downloadRange(remote, fd: fd, offset: off, length: len, progress: progress, cancelled: stop)
        }
        if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
        try FileManager.default.moveItem(at: partial, to: local)
        ok = true
    }
}
