import CLibSSH2
import Darwin
import Foundation

struct RemoteFile: Identifiable, Hashable {
    var name: String
    var path: String
    var isDirectory: Bool
    var isSymlink: Bool
    var size: UInt64
    var modified: Date?
    var permissions: UInt32

    var id: String { path }

    var permissionString: String {
        let chars: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        let kind: Character = isDirectory ? "d" : (isSymlink ? "l" : "-")
        return String(kind) + String(chars.map { permissions & $0.0 != 0 ? $0.1 : "-" })
    }
}

/// SFTP 전용 SSH 연결. 터미널과 별도 연결이라 큰 전송 중에도 터미널이 느려지지 않는다.
/// 모든 libssh2 호출은 직렬 큐 하나에서 블로킹으로 실행한다.
final class SFTPClient: @unchecked Sendable {
    let config: SSHConnectConfig
    let interaction: SSHInteraction
    private let queue: DispatchQueue
    private(set) var ssh: SSHSession?
    private(set) var sftp: OpaquePointer?
    /// 서버에 scp 가 있는지 확인한 결과 (연결마다 한 번, FastTransfer.scpAvailable)
    var scpProbe: Bool?

    init(config: SSHConnectConfig, interaction: SSHInteraction, label: String) {
        var config = config
        config.preferFastCiphers = true
        self.config = config
        self.interaction = interaction
        self.queue = DispatchQueue(label: "sftp.\(label).\(config.host)", qos: .userInitiated)
    }

    deinit {
        let ssh = self.ssh, sftp = self.sftp
        queue.async {
            if let sftp { libssh2_sftp_shutdown(sftp) }
            ssh?.close()
        }
    }

    /// 큐에서 블로킹 작업을 돌리고 결과를 async 로 돌려준다.
    func run<T>(_ body: @escaping (SFTPClient) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    try self.ensureConnected()
                    cont.resume(returning: try body(self))
                } catch {
                    // 연결이 끊긴 경우 다음 호출에서 다시 연결하도록 정리
                    if case SSHError.closed = error { self.reset() }
                    if self.ssh?.session == nil || self.isSocketError { self.reset() }
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 이미 다른 큐(전송 스레드)에서 돌고 있을 때 이 연결로 블로킹 작업을 한다. 병렬 전송의 보조 연결이 쓴다.
    func runSync<T>(_ body: (SFTPClient) throws -> T) throws -> T {
        try queue.sync {
            do {
                try self.ensureConnected()
                return try body(self)
            } catch {
                if case SSHError.closed = error { self.reset() }
                if self.ssh?.session == nil || self.isSocketError { self.reset() }
                throw error
            }
        }
    }

    var isSocketError: Bool {
        guard let ssh else { return true }
        let e = ssh.lastErrno
        return e == LIBSSH2_ERROR_SOCKET_SEND || e == LIBSSH2_ERROR_SOCKET_RECV || e == LIBSSH2_ERROR_SOCKET_DISCONNECT
            || e == LIBSSH2_ERROR_TIMEOUT
    }

    private func reset() {
        scpProbe = nil
        if let sftp { libssh2_sftp_shutdown(sftp) }
        sftp = nil
        ssh?.close()
        ssh = nil
    }

    func disconnect() {
        queue.async { self.reset() }
    }

    private func ensureConnected() throws {
        if sftp != nil { return }
        let s = SSHSession(config: config)
        try s.open(interaction: interaction)
        libssh2_keepalive_config(s.session, 1, 30)
        guard let h = libssh2_sftp_init(s.session) else {
            let msg = s.lastError
            s.close()
            throw SSHError.sftp("SFTP를 시작할 수 없습니다 (서버에서 SFTP가 꺼져 있을 수 있음): \(msg)")
        }
        ssh = s
        sftp = h
    }

    func error(_ what: String, _ path: String) -> SSHError {
        var detail = ssh?.lastError ?? ""
        if let sftp, ssh?.lastErrno == LIBSSH2_ERROR_SFTP_PROTOCOL {
            switch libssh2_sftp_last_error(sftp) {
            case UInt(LIBSSH2_FX_NO_SUCH_FILE), UInt(LIBSSH2_FX_NO_SUCH_PATH): detail = "파일이나 폴더가 없습니다"
            case UInt(LIBSSH2_FX_PERMISSION_DENIED): detail = "권한이 없습니다"
            case UInt(LIBSSH2_FX_FILE_ALREADY_EXISTS): detail = "이미 있습니다"
            case UInt(LIBSSH2_FX_DIR_NOT_EMPTY): detail = "폴더가 비어 있지 않습니다"
            case UInt(LIBSSH2_FX_NO_SPACE_ON_FILESYSTEM), UInt(LIBSSH2_FX_QUOTA_EXCEEDED): detail = "공간이 부족합니다"
            case let code: detail = "SFTP 오류 코드 \(code)"
            }
        }
        return SSHError.sftp("\(what) — \(path): \(detail)")
    }

    // MARK: - 동기 API (run 블록 안에서만 호출)

    func realpath(_ path: String) throws -> String {
        guard let sftp else { throw SSHError.closed }
        var buf = [CChar](repeating: 0, count: 4096)
        let n = libssh2_sftp_symlink_ex(sftp, path, UInt32(path.utf8.count), &buf, UInt32(buf.count), LIBSSH2_SFTP_REALPATH)
        guard n > 0 else { throw error("경로 확인 실패", path) }
        return String(cString: buf)
    }

    func stat(_ path: String, follow: Bool = true) throws -> LIBSSH2_SFTP_ATTRIBUTES {
        guard let sftp else { throw SSHError.closed }
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        let rc = libssh2_sftp_stat_ex(sftp, path, UInt32(path.utf8.count), follow ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT, &attrs)
        guard rc == 0 else { throw error("정보 읽기 실패", path) }
        return attrs
    }

    func exists(_ path: String) -> Bool {
        (try? stat(path)) != nil
    }

    func list(_ path: String) throws -> [RemoteFile] {
        guard let sftp else { throw SSHError.closed }
        guard let handle = libssh2_sftp_open_ex(sftp, path, UInt32(path.utf8.count), 0, 0, LIBSSH2_SFTP_OPENDIR) else {
            throw error("폴더 열기 실패", path)
        }
        defer { libssh2_sftp_close_handle(handle) }
        var result: [RemoteFile] = []
        var name = [CChar](repeating: 0, count: 1024)
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        while true {
            let n = libssh2_sftp_readdir_ex(handle, &name, name.count, nil, 0, &attrs)
            if n <= 0 { break }
            let fileName = String(cString: name)
            if fileName == "." || fileName == ".." { continue }
            let full = path == "/" ? "/" + fileName : path + "/" + fileName
            var file = Self.file(name: fileName, path: full, attrs: attrs)
            if file.isSymlink, let target = try? stat(full) {
                file.isDirectory = Self.isDir(target)
            }
            result.append(file)
        }
        return result.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func isDir(_ a: LIBSSH2_SFTP_ATTRIBUTES) -> Bool {
        a.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 && (a.permissions & UInt(LIBSSH2_SFTP_S_IFMT)) == UInt(LIBSSH2_SFTP_S_IFDIR)
    }

    static func file(name: String, path: String, attrs a: LIBSSH2_SFTP_ATTRIBUTES) -> RemoteFile {
        let hasPerm = a.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0
        let type = a.permissions & UInt(LIBSSH2_SFTP_S_IFMT)
        return RemoteFile(
            name: name, path: path,
            isDirectory: hasPerm && type == UInt(LIBSSH2_SFTP_S_IFDIR),
            isSymlink: hasPerm && type == UInt(LIBSSH2_SFTP_S_IFLNK),
            size: a.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 ? a.filesize : 0,
            modified: a.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0 ? Date(timeIntervalSince1970: TimeInterval(a.mtime)) : nil,
            permissions: UInt32(a.permissions & 0o7777))
    }

    func mkdir(_ path: String, mode: Int = 0o755) throws {
        guard let sftp else { throw SSHError.closed }
        guard libssh2_sftp_mkdir_ex(sftp, path, UInt32(path.utf8.count), mode) == 0 else { throw error("폴더 만들기 실패", path) }
    }

    func rename(_ from: String, to: String) throws {
        guard let sftp else { throw SSHError.closed }
        let flags = Int(LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE)
        guard libssh2_sftp_rename_ex(sftp, from, UInt32(from.utf8.count), to, UInt32(to.utf8.count), flags) == 0 else {
            throw error("이름 바꾸기 실패", from)
        }
    }

    func chmod(_ path: String, mode: UInt32) throws {
        guard let sftp else { throw SSHError.closed }
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        attrs.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)
        attrs.permissions = UInt(mode)
        guard libssh2_sftp_stat_ex(sftp, path, UInt32(path.utf8.count), LIBSSH2_SFTP_SETSTAT, &attrs) == 0 else {
            throw error("권한 변경 실패", path)
        }
    }

    /// 파일 또는 폴더(하위 포함)를 지운다.
    func remove(_ path: String) throws {
        guard let sftp else { throw SSHError.closed }
        let a = try stat(path, follow: false)
        if Self.isDir(a) {
            for child in try list(path) {
                try remove(child.path)
            }
            guard libssh2_sftp_rmdir_ex(sftp, path, UInt32(path.utf8.count)) == 0 else { throw error("폴더 삭제 실패", path) }
        } else {
            guard libssh2_sftp_unlink_ex(sftp, path, UInt32(path.utf8.count)) == 0 else { throw error("삭제 실패", path) }
        }
    }

    // MARK: 전송

    /// 원격 파일 → 로컬 파일. progress 에는 이번에 옮긴 바이트 수를 넘긴다.
    func download(_ remote: String, to local: URL, progress: (Int) -> Void, cancelled: () -> Bool) throws {
        guard let sftp else { throw SSHError.closed }
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else {
            throw error("파일 열기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        let partial = local.appendingPathExtension("moxapart")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: partial) else { throw SSHError.sftp("로컬 파일을 만들 수 없습니다: \(local.path)") }
        var ok = false
        defer {
            try? out.close()
            if !ok { try? FileManager.default.removeItem(at: partial) }
        }
        let size = 256 * 1024
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: size)
        defer { buf.deallocate() }
        while true {
            if cancelled() { throw SSHError.cancelled }
            let n = libssh2_sftp_read(handle, buf, size)
            if n == 0 { break }
            if n < 0 { throw error("읽기 실패", remote) }
            out.write(Data(bytesNoCopy: buf, count: n, deallocator: .none))
            progress(n)
        }
        try? out.close()
        if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
        try FileManager.default.moveItem(at: partial, to: local)
        ok = true
    }

    func upload(_ local: URL, to remote: String, mode: Int = 0o644, progress: (Int) -> Void, cancelled: () -> Bool) throws {
        guard let sftp else { throw SSHError.closed }
        guard let input = try? FileHandle(forReadingFrom: local) else { throw SSHError.sftp("로컬 파일을 읽을 수 없습니다: \(local.path)") }
        defer { try? input.close() }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let handle = libssh2_sftp_open_ex(sftp, remote, UInt32(remote.utf8.count), flags, mode, LIBSSH2_SFTP_OPENFILE) else {
            throw error("원격 파일 만들기 실패", remote)
        }
        defer { libssh2_sftp_close_handle(handle) }
        while true {
            if cancelled() { throw SSHError.cancelled }
            let chunk = input.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            var offset = 0
            try chunk.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                while offset < raw.count {
                    let n = libssh2_sftp_write(handle, base + offset, raw.count - offset)
                    if n < 0 { throw error("쓰기 실패", remote) }
                    offset += n
                    progress(n)
                }
            }
        }
    }

    /// 전송 전 전체 크기 계산 (폴더는 재귀)
    func remoteSize(_ path: String) throws -> (bytes: UInt64, files: Int) {
        let a = try stat(path)
        if Self.isDir(a) {
            var total: (UInt64, Int) = (0, 0)
            for f in try list(path) where !f.isSymlink || !f.isDirectory {
                let s = try remoteSize(f.path)
                total.0 += s.bytes
                total.1 += s.files
            }
            return total
        }
        return (a.filesize, 1)
    }
}
