import CLibSSH2
import CryptoKit
import Darwin
import Foundation

// MARK: - 오류

enum SSHError: LocalizedError {
    case resolve(String)
    case connect(String)
    case timeout
    case handshake(String)
    case hostKeyRejected
    case authFailed(String)
    case cancelled
    case channel(String)
    case sftp(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .resolve(let host): return "호스트 이름을 찾을 수 없습니다: \(host)"
        case .connect(let msg): return "서버에 연결할 수 없습니다: \(msg)"
        case .timeout: return "연결 시간이 초과되었습니다."
        case .handshake(let msg): return "SSH 협상에 실패했습니다: \(msg)"
        case .hostKeyRejected: return "서버 키를 신뢰하지 않아 연결을 중단했습니다."
        case .authFailed(let msg): return "로그인에 실패했습니다: \(msg)"
        case .cancelled: return "사용자가 취소했습니다."
        case .channel(let msg): return "채널 오류: \(msg)"
        case .sftp(let msg): return "파일 작업 오류: \(msg)"
        case .closed: return "연결이 닫혔습니다."
        }
    }
}

// MARK: - 접속 정보

enum AuthMethod: String, Codable, CaseIterable, Identifiable {
    case auto, password, publicKey, agent
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "자동 (에이전트 → 키 → 비밀번호)"
        case .password: return "비밀번호"
        case .publicKey: return "개인 키 파일"
        case .agent: return "SSH 에이전트"
        }
    }
}

/// 연결 하나를 만드는 데 필요한 모든 값. 스레드 사이로 넘겨도 안전한 값 타입.
struct SSHConnectConfig {
    var profileID: UUID
    var displayName: String
    var host: String
    var port: Int
    var username: String
    var auth: AuthMethod
    var keyPath: String
    var timeout: TimeInterval = 15
    /// 대용량 전송용 연결: 하드웨어 가속(AES-NI, Apple Silicon)되는 AES-GCM 을 먼저 협상한다
    var preferFastCiphers = false
    /// 셸 채널에서 X11 포워딩을 요청한다 (ssh -Y)
    var x11Forwarding = false
}

/// 인증 중 알아낸 비밀값. 같은 프로필의 다음 연결(SFTP, 분할 등)에서 다시 묻지 않도록 메모리에 둔다.
final class CredentialCache: @unchecked Sendable {
    static let shared = CredentialCache()
    private let lock = NSLock()
    private var passwords: [UUID: String] = [:]
    private var passphrases: [UUID: String] = [:]

    func password(for id: UUID) -> String? { lock.withLock { passwords[id] } }
    func passphrase(for id: UUID) -> String? { lock.withLock { passphrases[id] } }
    func setPassword(_ v: String?, for id: UUID) { lock.withLock { passwords[id] = v } }
    func setPassphrase(_ v: String?, for id: UUID) { lock.withLock { passphrases[id] = v } }
    func clear(_ id: UUID) { lock.withLock { passwords[id] = nil; passphrases[id] = nil } }
}

/// 서버 키 정보 (사용자 확인 창에 표시)
struct HostKeyInfo {
    var host: String
    var port: Int
    var keyType: String
    var keyBase64: String
    var fingerprint: String  // SHA256:...
}

/// 백그라운드 스레드에서 사용자에게 물어볼 때 쓰는 콜백. 모두 응답이 올 때까지 막힌다.
struct SSHInteraction {
    /// 처음 보는 서버 키 (changed == true 이면 이전과 다른 키)
    var confirmHostKey: (_ info: HostKeyInfo, _ changed: Bool) -> Bool
    /// 비밀번호/패스프레이즈/OTP 입력. 반환값: (값, 키체인에 저장할지)
    var askSecret: (_ title: String, _ message: String, _ echo: Bool, _ offerSave: Bool) -> (String, Bool)?
    /// 인증에 성공한 비밀번호를 저장하라고 요청 (Keychain)
    var savePassword: (_ password: String) -> Void
    var savePassphrase: (_ passphrase: String) -> Void
}

// MARK: - 세션

/// libssh2 세션 하나. 스레드 안전하지 않으므로 한 스레드(또는 직렬 큐)에서만 사용한다.
final class SSHSession {
    private(set) var session: OpaquePointer?
    private(set) var sock: Int32 = -1
    let config: SSHConnectConfig

    init(config: SSHConnectConfig) {
        self.config = config
    }

    deinit { close() }

    var lastError: String {
        guard let session else { return "세션 없음" }
        var msg: UnsafeMutablePointer<CChar>?
        var len: Int32 = 0
        libssh2_session_last_error(session, &msg, &len, 0)
        if let msg, len > 0 { return String(cString: msg) }
        return "알 수 없는 오류"
    }

    /// 협상된 암호 (서버 → 클라이언트 방향)
    var cipher: String {
        guard let session, let p = libssh2_session_methods(session, LIBSSH2_METHOD_CRYPT_SC) else { return "" }
        return String(cString: p)
    }

    var lastErrno: Int32 {
        guard let session else { return 0 }
        return libssh2_session_last_errno(session)
    }

    // MARK: 연결 · 협상

    /// TCP 연결 + SSH 협상 + 서버 키 확인 + 인증을 모두 한다 (블로킹).
    func open(interaction: SSHInteraction) throws {
        try connectSocket()
        try handshake()
        try verifyHostKey(interaction: interaction)
        try authenticate(interaction: interaction)
    }

    private func connectSocket() throws {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(config.host, String(config.port), &hints, &res)
        guard rc == 0, let first = res else { throw SSHError.resolve(config.host) }
        defer { freeaddrinfo(res) }

        var lastMessage = "연결 거부"
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let cur = ai {
            let fd = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
            if fd >= 0 {
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                if connectWithTimeout(fd: fd, addr: cur.pointee.ai_addr, len: cur.pointee.ai_addrlen) {
                    sock = fd
                    return
                }
                lastMessage = String(cString: strerror(errno))
                Darwin.close(fd)
            }
            ai = cur.pointee.ai_next
        }
        if lastMessage == String(cString: strerror(ETIMEDOUT)) { throw SSHError.timeout }
        throw SSHError.connect(lastMessage)
    }

    private func connectWithTimeout(fd: Int32, addr: UnsafeMutablePointer<sockaddr>, len: socklen_t) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(fd, F_SETFL, flags) }
        if Darwin.connect(fd, addr, len) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let r = poll(&pfd, 1, Int32(config.timeout * 1000))
        if r <= 0 { errno = ETIMEDOUT; return false }
        var err: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen)
        if err != 0 { errno = err; return false }
        return true
    }

    private func handshake() throws {
        session = libssh2_session_init_ex(nil, nil, nil, nil)
        guard let session else { throw SSHError.handshake("세션을 만들 수 없음") }
        libssh2_session_set_blocking(session, 1)
        libssh2_session_set_timeout(session, Int(config.timeout * 1000))
        if config.preferFastCiphers {
            // 서버가 모르면 뒤의 것으로 넘어가므로 호환성은 그대로다
            let order = "aes128-gcm@openssh.com,aes256-gcm@openssh.com,aes128-ctr,aes256-ctr,chacha20-poly1305@openssh.com,aes192-ctr"
            _ = libssh2_session_method_pref(session, LIBSSH2_METHOD_CRYPT_CS, order)
            _ = libssh2_session_method_pref(session, LIBSSH2_METHOD_CRYPT_SC, order)
        }
        // 압축은 느린 회선에서 유리하지만 기본은 끈다. 키 교환 실패 시 메시지를 알 수 있도록 기다린다.
        if libssh2_session_handshake(session, libssh2_socket_t(sock)) != 0 {
            throw SSHError.handshake(lastError)
        }
        libssh2_session_set_timeout(session, 0)
    }

    // MARK: 서버 키

    private func verifyHostKey(interaction: SSHInteraction) throws {
        guard let session else { throw SSHError.closed }
        var len = 0
        var type: Int32 = 0
        guard let keyPtr = libssh2_session_hostkey(session, &len, &type), len > 0 else {
            throw SSHError.handshake("서버 키를 받지 못함")
        }
        let keyData = Data(bytes: keyPtr, count: len)
        let info = HostKeyInfo(
            host: config.host, port: config.port,
            keyType: Self.keyTypeName(type),
            keyBase64: keyData.base64EncodedString(),
            fingerprint: Self.fingerprint(keyData))

        switch KnownHosts.shared.check(info, session: session, rawKey: keyPtr, keyLen: len, keyType: type) {
        case .match:
            return
        case .notFound:
            guard interaction.confirmHostKey(info, false) else { throw SSHError.hostKeyRejected }
            KnownHosts.shared.trust(info)
        case .mismatch:
            guard interaction.confirmHostKey(info, true) else { throw SSHError.hostKeyRejected }
            KnownHosts.shared.trust(info)
        }
    }

    static func keyTypeName(_ type: Int32) -> String {
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: return "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return "ssh-ed25519"
        default: return "unknown"
        }
    }

    static func fingerprint(_ key: Data) -> String {
        let digest = SHA256.hash(data: key)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    // MARK: 인증

    private func authenticate(interaction: SSHInteraction) throws {
        guard let session else { throw SSHError.closed }
        let user = config.username
        let listPtr = libssh2_userauth_list(session, user, UInt32(user.utf8.count))
        if listPtr == nil, libssh2_userauth_authenticated(session) != 0 { return }
        let methods = listPtr.map { String(cString: $0).split(separator: ",").map(String.init) } ?? []
        let has = { (m: String) in methods.contains(m) }

        switch config.auth {
        case .agent:
            if has("publickey"), tryAgent() { return }
        case .publicKey:
            if has("publickey") {
                if try tryKeyFile(expand(config.keyPath), interaction: interaction, required: true) { return }
            }
        case .auto:
            if has("publickey") {
                if tryAgent() { return }
                if !config.keyPath.isEmpty,
                   try tryKeyFile(expand(config.keyPath), interaction: interaction, required: true) { return }
                for name in ["id_ed25519", "id_ecdsa", "id_rsa"] {
                    let path = NSHomeDirectory() + "/.ssh/" + name
                    if FileManager.default.fileExists(atPath: path),
                       try tryKeyFile(path, interaction: interaction, required: false) { return }
                }
            }
        case .password:
            break
        }

        if has("password") || has("keyboard-interactive") {
            if try tryPassword(methods: methods, interaction: interaction) { return }
        }
        throw SSHError.authFailed(methods.isEmpty ? lastError : "허용된 방식: \(methods.joined(separator: ", "))")
    }

    private func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private func tryAgent() -> Bool {
        guard let session, let agent = libssh2_agent_init(session) else { return false }
        defer { libssh2_agent_disconnect(agent); libssh2_agent_free(agent) }
        guard libssh2_agent_connect(agent) == 0, libssh2_agent_list_identities(agent) == 0 else { return false }
        var prev: UnsafeMutablePointer<libssh2_agent_publickey>?
        var identity: UnsafeMutablePointer<libssh2_agent_publickey>?
        while libssh2_agent_get_identity(agent, &identity, prev) == 0 {
            if libssh2_agent_userauth(agent, config.username, identity) == 0 { return true }
            prev = identity
        }
        return false
    }

    /// 키 파일로 로그인. 암호화된 키면 패스프레이즈를 캐시 → 사용자 입력 순으로 시도한다.
    private func tryKeyFile(_ path: String, interaction: SSHInteraction, required: Bool) throws -> Bool {
        guard let session else { return false }
        guard FileManager.default.isReadableFile(atPath: path) else {
            if required { throw SSHError.authFailed("키 파일을 읽을 수 없습니다: \(path)") }
            return false
        }
        let pub = FileManager.default.fileExists(atPath: path + ".pub") ? path + ".pub" : nil
        func attempt(_ pass: String?) -> Int32 {
            libssh2_userauth_publickey_fromfile_ex(
                session, config.username, UInt32(config.username.utf8.count), pub, path, pass)
        }
        let cached = CredentialCache.shared.passphrase(for: config.profileID)
        if attempt(cached) == 0 { return true }
        if attempt(nil) == 0 { return true }

        // 패스프레이즈가 필요한 경우에만 묻는다.
        // PUBLICKEY_UNVERIFIED 는 '서버가 이 키를 거부함'이라 묻지 않는다.
        let err = lastErrno
        guard err == LIBSSH2_ERROR_FILE || err == LIBSSH2_ERROR_DECRYPT else {
            return false
        }
        guard required || config.auth == .auto else { return false }
        for i in 0..<3 {
            let msg = i == 0 ? "키 파일 \((path as NSString).lastPathComponent)의 패스프레이즈를 입력하세요."
                             : "패스프레이즈가 맞지 않습니다. 다시 입력하세요."
            guard let (pass, save) = interaction.askSecret("\(config.displayName) — 키 패스프레이즈", msg, false, true) else {
                throw SSHError.cancelled
            }
            if attempt(pass) == 0 {
                CredentialCache.shared.setPassphrase(pass, for: config.profileID)
                if save { interaction.savePassphrase(pass) }
                return true
            }
        }
        return false
    }

    private func tryPassword(methods: [String], interaction: SSHInteraction) throws -> Bool {
        var candidate = CredentialCache.shared.password(for: config.profileID)
        var save = false
        for attemptNo in 0..<4 {
            if candidate == nil {
                let msg = attemptNo == 0
                    ? "\(config.username)@\(config.host) 의 비밀번호를 입력하세요."
                    : "비밀번호가 맞지 않습니다. 다시 입력하세요."
                guard let (pw, s) = interaction.askSecret("\(config.displayName) — 비밀번호", msg, false, true) else {
                    throw SSHError.cancelled
                }
                candidate = pw
                save = s
            }
            if let pw = candidate, passwordAuth(pw, methods: methods, interaction: interaction) {
                CredentialCache.shared.setPassword(pw, for: config.profileID)
                if save { interaction.savePassword(pw) }
                return true
            }
            candidate = nil
            CredentialCache.shared.setPassword(nil, for: config.profileID)
        }
        return false
    }

    private func passwordAuth(_ password: String, methods: [String], interaction: SSHInteraction) -> Bool {
        guard let session else { return false }
        let user = config.username
        if methods.contains("password") {
            let rc = libssh2_userauth_password_ex(
                session, user, UInt32(user.utf8.count), password, UInt32(password.utf8.count), nil)
            if rc == 0 { return true }
        }
        if methods.contains("keyboard-interactive") {
            let ctx = KbdIntContext(password: password, interaction: interaction, title: config.displayName)
            let abstract = libssh2_session_abstract(session)
            let saved = abstract?.pointee
            abstract?.pointee = Unmanaged.passUnretained(ctx).toOpaque()
            defer { abstract?.pointee = saved }
            let rc = libssh2_userauth_keyboard_interactive_ex(session, user, UInt32(user.utf8.count)) {
                _, _, instruction, instructionLen, numPrompts, prompts, responses, abstract in
                guard let raw = abstract?.pointee else { return }
                let ctx = Unmanaged<KbdIntContext>.fromOpaque(raw).takeUnretainedValue()
                let instr = instruction.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: Int(instructionLen)), as: UTF8.self) } ?? ""
                for i in 0..<Int(numPrompts) {
                    guard let p = prompts?[i] else { continue }
                    let text = p.text.map { String(decoding: UnsafeBufferPointer(start: $0, count: p.length), as: UTF8.self) } ?? ""
                    let answer = ctx.answer(prompt: text, instruction: instr, echo: p.echo != 0)
                    responses?[i].text = strdup(answer)
                    responses?[i].length = UInt32(answer.utf8.count)
                }
            }
            return rc == 0
        }
        return false
    }

    // MARK: 정리

    func close() {
        if let session {
            libssh2_session_set_blocking(session, 1)
            libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "bye", "")
            libssh2_session_free(session)
            self.session = nil
        }
        if sock >= 0 {
            Darwin.close(sock)
            sock = -1
        }
    }

    // MARK: 비블로킹 보조

    /// 비블로킹 모드에서 EAGAIN 이 나오면 소켓이 준비될 때까지 기다린다.
    func waitSocket(timeoutMs: Int32 = 1000) {
        guard let session else { return }
        let dir = libssh2_session_block_directions(session)
        var events: Int16 = 0
        if dir & LIBSSH2_SESSION_BLOCK_INBOUND != 0 { events |= Int16(POLLIN) }
        if dir & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
        if events == 0 { events = Int16(POLLIN) }
        var pfd = pollfd(fd: sock, events: events, revents: 0)
        _ = poll(&pfd, 1, timeoutMs)
    }
}

/// keyboard-interactive 콜백에 넘기는 상태.
private final class KbdIntContext {
    let password: String
    let interaction: SSHInteraction
    let title: String
    var usedPassword = false

    init(password: String, interaction: SSHInteraction, title: String) {
        self.password = password
        self.interaction = interaction
        self.title = title
    }

    func answer(prompt: String, instruction: String, echo: Bool) -> String {
        // 첫 번째 "Password:" 류 질문에는 저장된 비밀번호로 답하고, 그 외(OTP 등)는 사용자에게 묻는다.
        if !usedPassword, prompt.lowercased().contains("password") || prompt.contains("암호") || prompt.contains("비밀번호") {
            usedPassword = true
            return password
        }
        let msg = [instruction, prompt].filter { !$0.isEmpty }.joined(separator: "\n")
        return interaction.askSecret("\(title) — 추가 인증", msg, echo, false)?.0 ?? ""
    }
}
