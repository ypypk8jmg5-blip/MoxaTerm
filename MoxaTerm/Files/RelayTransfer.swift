import CLibSSH2
import Darwin
import Foundation

/// 서버 A 의 파일을 Mac 을 거쳐 서버 B 로 옮긴다 (패널 → 패널 전송).
/// A 연결이 읽은 조각을 메모리의 작은 버퍼로 넘기면 B 연결이 바로 쓴다. 디스크에는 아무것도 남기지 않는다.
/// 두 서버가 서로 접속할 수 없어도, 서버에 비밀번호를 넘기지 않아도 된다.
final class RelayEngine: @unchecked Sendable {
    let source: SFTPClient
    let dest: SFTPClient
    let sourceMethod: TransferMethod
    let destMethod: TransferMethod
    let flag: AtomicFlag
    private let lock = NSLock()
    private var _notice: String?
    var notice: String? { lock.withLock { _notice } }

    init(source: SFTPClient, sourceMethod: TransferMethod, dest: SFTPClient, destMethod: TransferMethod, flag: AtomicFlag) {
        self.source = source
        self.dest = dest
        self.sourceMethod = sourceMethod
        self.destMethod = destMethod
        self.flag = flag
    }

    private func note(_ s: String) { lock.withLock { _notice = s } }

    /// 옮길 파일·폴더 하나 (원본 기준 상대 경로)
    struct Entry: Sendable {
        var relative: String
        var isDirectory: Bool
        var size: UInt64
        var mode: Int
        var mtime: UInt
    }

    /// srcPath(파일 또는 폴더)를 받는 서버의 destDir 안에 같은 이름으로 옮긴다.
    /// overwrite 가 false 이고 같은 이름이 있으면 ‘이름 (1)’ 처럼 겹치지 않는 이름을 쓴다. 실제로 만든 경로를 돌려준다.
    func relay(_ srcPath: String, intoDir destDir: String, overwrite: Bool, progress: ProgressBox) async throws -> String {
        // 1) 보내는 쪽: 목록과 크기를 먼저 모은다
        let (entries, srcSCP) = try await source.run { [sourceMethod, flag] c -> ([Entry], Bool) in
            let attrs = try c.stat(srcPath)
            let name = (srcPath as NSString).lastPathComponent
            var list: [Entry] = []
            if SFTPClient.isDir(attrs) {
                list.append(Entry(relative: name, isDirectory: true, size: 0, mode: Int(attrs.permissions & 0o7777), mtime: attrs.mtime))
                try Self.walk(c, path: srcPath, relative: name, into: &list, flag: flag)
            } else {
                list.append(Entry(relative: name, isDirectory: false, size: attrs.filesize, mode: Int(attrs.permissions & 0o7777), mtime: attrs.mtime))
            }
            return (list, sourceMethod != .sftp && c.scpAvailable())
        }
        progress.setTotal(Int64(entries.reduce(UInt64(0)) { $0 + $1.size }))

        // 2) 받는 쪽: 폴더 확인, 겹치지 않는 이름 고르기, 폴더 만들기
        let top = entries[0]
        let (root, dstSCP) = try await dest.run { [destMethod] c -> (String, Bool) in
            let dir = try Self.resolve(destDir, on: c)
            guard c.exists(dir), SFTPClient.isDir(try c.stat(dir)) else {
                throw SSHError.sftp("받을 폴더가 없습니다 — \(dir)")
            }
            var target = Self.join(dir, top.relative)
            if c.exists(target) {
                let existingIsDir = SFTPClient.isDir(try c.stat(target))
                if !overwrite || existingIsDir != top.isDirectory {
                    target = Self.uniqueName(for: target, on: c)
                }
            }
            for e in entries where e.isDirectory {
                let path = Self.join(target, String(e.relative.dropFirst(top.relative.count)))
                if !c.exists(path) { try c.mkdir(path, mode: (e.mode & 0o777) | 0o700) }
            }
            return (target, destMethod != .sftp && c.scpAvailable())
        }
        if sourceMethod == .parallel || destMethod == .parallel {
            note("서버 사이 전송은 연결 하나로 보냅니다 (병렬은 Mac ↔ 서버 전송에 적용)")
        }
        if (sourceMethod != .sftp && !srcSCP) || (destMethod != .sftp && !dstSCP) {
            note("서버에서 scp 를 쓸 수 없어 SFTP 로 보냈습니다")
        }

        // 3) 파일 내용: 하나씩 중계
        for e in entries where !e.isDirectory {
            if flag.isSet { throw SSHError.cancelled }
            let rest = String(e.relative.dropFirst(top.relative.count))
            let from = rest.isEmpty ? srcPath : Self.join(srcPath, rest)
            let to = rest.isEmpty ? root : Self.join(root, rest)
            progress.setFile((from as NSString).lastPathComponent)
            try await relayFile(from: from, to: to, entry: e, srcSCP: srcSCP, dstSCP: dstSCP, progress: progress)
        }
        return root
    }

    /// 파일 하나: 읽는 쪽과 쓰는 쪽이 각자의 연결(직렬 큐)에서 동시에 돌고, 사이를 ChunkPipe 가 잇는다.
    private func relayFile(from: String, to: String, entry: Entry, srcSCP: Bool, dstSCP: Bool, progress: ProgressBox) async throws {
        let pipe = ChunkPipe(capacity: 8, flag: flag)
        let part = to + ".moxapart"
        async let reading: Void = source.run { c in
            do {
                try c.relayRead(from, size: entry.size, useSCP: srcSCP, into: pipe)
                pipe.finish()
            } catch {
                pipe.fail(error)
                throw error
            }
        }
        async let writing: Void = dest.run { c in
            do {
                try c.relayWrite(to: part, size: entry.size, mode: entry.mode, mtime: entry.mtime, useSCP: dstSCP,
                                 from: pipe, progress: { progress.add($0) })
                try c.finishRelay(part: part, final: to, mode: entry.mode, mtime: entry.mtime)
            } catch {
                pipe.fail(error)
                _ = try? c.removeQuietly(part)
                throw error
            }
        }
        var errors: [Error] = []
        do { try await reading } catch { errors.append(error) }
        do { try await writing } catch { errors.append(error) }
        if flag.isSet { throw SSHError.cancelled }
        // 한쪽이 실패하면 다른 쪽은 ‘상대가 멈춤’으로 끝난다. 원인 쪽의 오류를 보여 준다.
        if let real = errors.first(where: { !($0 is ChunkPipe.OtherSideFailed) }) { throw real }
        if let any = errors.first { throw any }
    }

    // MARK: 경로 도우미

    private static func walk(_ c: SFTPClient, path: String, relative: String, into list: inout [Entry], flag: AtomicFlag) throws {
        for f in try c.list(path) {
            if flag.isSet { throw SSHError.cancelled }
            if f.isSymlink && f.isDirectory { continue }  // 링크 폴더는 무한 반복 방지를 위해 건너뜀
            let rel = relative + "/" + f.name
            if f.isDirectory {
                let a = try c.stat(f.path)
                list.append(Entry(relative: rel, isDirectory: true, size: 0, mode: Int(a.permissions & 0o7777), mtime: a.mtime))
                try walk(c, path: f.path, relative: rel, into: &list, flag: flag)
            } else {
                let a = try c.stat(f.path)
                list.append(Entry(relative: rel, isDirectory: false, size: a.filesize, mode: Int(a.permissions & 0o7777), mtime: a.mtime))
            }
        }
    }

    /// "~" 와 "~/…" 는 SFTP 가 풀어 주지 않으므로 로그인 폴더로 바꾼다
    static func resolve(_ dir: String, on c: SFTPClient) throws -> String {
        var d = dir.trimmingCharacters(in: .whitespaces)
        if d.isEmpty || d == "~" { return try c.realpath(".") }
        if d.hasPrefix("~/") { d = try c.realpath(".") + String(d.dropFirst(1)) }
        if !d.hasPrefix("/") { d = try c.realpath(".") + "/" + d }
        while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        return d
    }

    static func join(_ dir: String, _ name: String) -> String {
        let n = name.hasPrefix("/") ? String(name.dropFirst()) : name
        if n.isEmpty { return dir }
        return dir == "/" ? "/" + n : dir + "/" + n
    }

    /// 파일.txt → 파일 (1).txt, 폴더 → 폴더 (1)
    static func uniqueName(for path: String, on c: SFTPClient) -> String {
        let ns = path as NSString
        let dir = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty || name.hasPrefix(".") ? name : (name as NSString).deletingPathExtension
        for i in 1...999 {
            let candidate = ext.isEmpty || name.hasPrefix(".") ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            let full = join(dir, candidate)
            if !c.exists(full) { return full }
        }
        return join(dir, "\(name) (\(UUID().uuidString.prefix(6)))")
    }
}

/// 두 전송 스레드 사이의 제한된 버퍼. 쓰는 쪽이 느리면 읽는 쪽이 기다린다 (메모리 상한 = capacity × 조각 크기).
final class ChunkPipe: @unchecked Sendable {
    /// 상대편이 실패하거나 멈춰서 이쪽도 그만두는 경우
    struct OtherSideFailed: LocalizedError {
        var errorDescription: String? { "상대 서버 쪽 전송이 멈췄습니다" }
    }

    private let cond = NSCondition()
    private var chunks: [Data] = []
    private var finished = false
    private var broken = false
    private let capacity: Int
    private let flag: AtomicFlag

    init(capacity: Int, flag: AtomicFlag) {
        self.capacity = capacity
        self.flag = flag
    }

    func put(_ d: Data) throws {
        cond.lock(); defer { cond.unlock() }
        while chunks.count >= capacity && !broken && !flag.isSet {
            cond.wait(until: Date().addingTimeInterval(0.2))
        }
        if flag.isSet { throw SSHError.cancelled }
        if broken { throw OtherSideFailed() }
        chunks.append(d)
        cond.broadcast()
    }

    /// 다음 조각. 읽는 쪽이 다 보냈으면 nil.
    func take() throws -> Data? {
        cond.lock(); defer { cond.unlock() }
        while chunks.isEmpty && !finished && !broken && !flag.isSet {
            cond.wait(until: Date().addingTimeInterval(0.2))
        }
        if flag.isSet { throw SSHError.cancelled }
        if broken { throw OtherSideFailed() }
        if chunks.isEmpty { return nil }
        let d = chunks.removeFirst()
        cond.broadcast()
        return d
    }

    func finish() {
        cond.lock(); finished = true; cond.broadcast(); cond.unlock()
    }

    func fail(_ error: Error) {
        cond.lock(); broken = true; cond.broadcast(); cond.unlock()
    }
}

// MARK: - 연결별 읽기·쓰기 (각 SFTPClient 의 직렬 큐 안에서 호출)

extension SFTPClient {
    /// 원격 파일 내용을 조각으로 pipe 에 넣는다
    func relayRead(_ remote: String, size: UInt64, useSCP: Bool, into pipe: ChunkPipe) throws {
        let bufSize = Self.fastBufferSize
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        if useSCP {
            guard let ssh, let session = ssh.session else { throw SSHError.closed }
            var st = libssh2_struct_stat()
            guard let ch = libssh2_scp_recv2(session, remote, &st) else {
                if isSocketError { throw SSHError.closed }
                throw SSHError.channel("scp 로 읽을 수 없습니다 — \(remote): \(ssh.lastError)")
            }
            defer { libssh2_channel_free(ch) }
            let total = UInt64(st.st_size)
            guard total == size else { throw SSHError.channel("보내는 동안 원본 크기가 바뀌었습니다 — \(remote)") }
            var got: UInt64 = 0
            while got < total {
                let n = libssh2_channel_read_ex(ch, 0, buf, Int(min(UInt64(bufSize), total - got)))
                if n < 0 { throw SSHError.channel("scp 받기 실패 — \(remote): \(ssh.lastError)") }
                if n == 0 {
                    if libssh2_channel_eof(ch) != 0 { throw SSHError.channel("scp 연결이 중간에 끊겼습니다 — \(remote)") }
                    continue
                }
                try pipe.put(Data(bytes: buf, count: n))
                got += UInt64(n)
            }
            return
        }
        guard let sftp else { throw SSHError.closed }
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        while true {
            let n = libssh2_sftp_read(handle, buf, bufSize)
            if n == 0 { break }
            if n < 0 { throw error("읽기 실패", remote) }
            try pipe.put(Data(bytes: buf, count: n))
        }
    }

    /// pipe 의 조각을 원격 파일(part)에 쓴다. scp 는 크기를 미리 알려야 하므로 받은 양이 다르면 실패로 본다.
    func relayWrite(to remote: String, size: UInt64, mode: Int, mtime: UInt, useSCP: Bool,
                    from pipe: ChunkPipe, progress: (Int) -> Void) throws {
        if useSCP {
            guard let ssh, let session = ssh.session else { throw SSHError.closed }
            let t = time_t(mtime)
            guard let ch = libssh2_scp_send64(session, remote, Int32(mode & 0o777), Int64(size), t, t) else {
                if isSocketError { throw SSHError.closed }
                throw SSHError.channel("scp 로 쓸 수 없습니다 — \(remote): \(ssh.lastError)")
            }
            defer { libssh2_channel_free(ch) }
            var sent: UInt64 = 0
            while let chunk = try pipe.take() {
                guard sent + UInt64(chunk.count) <= size else { throw SSHError.channel("보내는 동안 원본 크기가 바뀌었습니다") }
                try chunk.withUnsafeBytes { raw in
                    let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                    var off = 0
                    while off < raw.count {
                        let w = libssh2_channel_write_ex(ch, 0, base + off, raw.count - off)
                        guard w >= 0 else { throw SSHError.channel("scp 보내기 실패 — \(remote): \(ssh.lastError)") }
                        off += w
                        progress(w)
                    }
                }
                sent += UInt64(chunk.count)
            }
            guard sent == size else { throw SSHError.channel("원본을 끝까지 읽지 못했습니다 (\(sent)/\(size) 바이트)") }
            var zero: CChar = 0
            _ = libssh2_channel_write_ex(ch, 0, &zero, 1)
            libssh2_channel_send_eof(ch)
            libssh2_channel_wait_eof(ch)
            libssh2_channel_wait_closed(ch)
            let code = libssh2_channel_get_exit_status(ch)
            if code != 0 { throw SSHError.channel("scp 가 오류로 끝났습니다 (종료 코드 \(code)) — \(remote)") }
            return
        }
        guard let sftp else { throw SSHError.closed }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), flags, mode & 0o777 | 0o600, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 만들기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        while let chunk = try pipe.take() {
            try chunk.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                var off = 0
                while off < raw.count {
                    let n = libssh2_sftp_write(handle, base + off, raw.count - off)
                    if n < 0 { throw error("쓰기 실패", remote) }
                    off += n
                    progress(n)
                }
            }
        }
    }

    /// 다 쓴 part 파일을 제 이름으로 바꾸고, 원본의 권한과 수정 시각을 입힌다
    func finishRelay(part: String, final: String, mode: Int, mtime: UInt) throws {
        guard let sftp else { throw SSHError.closed }
        // OpenSSH 의 SFTP 는 이미 있는 이름으로 바꾸기를 거절하므로 덮어쓸 파일은 먼저 지운다
        if exists(final) {
            if SFTPClient.isDir(try stat(final, follow: false)) {
                throw SSHError.sftp("같은 이름의 폴더가 있어 덮어쓸 수 없습니다 — \(final)")
            }
            guard libssh2_sftp_unlink_ex(sftp, final, UInt32(final.utf8.count)) == 0 else { throw error("덮어쓰기 실패", final) }
        }
        try rename(part, to: final)
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        attrs.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS | LIBSSH2_SFTP_ATTR_ACMODTIME)
        attrs.permissions = UInt(mode & 0o7777)
        attrs.atime = mtime
        attrs.mtime = mtime
        // 권한·시각은 못 바꿔도(다른 소유자 등) 전송 자체는 성공으로 본다
        _ = libssh2_sftp_stat_ex(sftp, final, UInt32(final.utf8.count), LIBSSH2_SFTP_SETSTAT, &attrs)
    }

    /// 실패·취소 뒤 정리용. 없는 파일이면 조용히 넘어간다.
    func removeQuietly(_ path: String) throws {
        guard let sftp, exists(path) else { return }
        _ = libssh2_sftp_unlink_ex(sftp, path, UInt32(path.utf8.count))
    }
}
