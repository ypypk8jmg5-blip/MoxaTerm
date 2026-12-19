import Foundation

/// 로컬 포트 포워딩 규칙 (ssh -L)
struct Tunnel: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    var localPort: Int = 8080
    var remoteHost: String = "127.0.0.1"
    var remotePort: Int = 80

    var summary: String { "localhost:\(localPort) → \(remoteHost):\(remotePort)" }
}

/// 저장된 SSH 세션 하나
struct SessionProfile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    /// "운영/DB" 처럼 / 로 구분한 폴더 경로. 빈 문자열이면 최상위.
    var folder: String = ""
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var auth: AuthMethod = .auto
    var keyPath: String = ""
    var startDirectory: String = ""
    /// SFTP 패널이 터미널의 현재 폴더를 따라가도록 셸에 연동 코드를 넣는다.
    var followTerminalFolder: Bool = false
    var colorTag: Int? = nil
    var logOutput: Bool = false
    var tunnels: [Tunnel] = []
    var note: String = ""
    var lastConnected: Date? = nil
    /// 빠른 접속으로 만든 임시 세션 (목록에 저장하지 않음)
    var isTemporary: Bool = false

    var displayName: String { name.isEmpty ? "\(username.isEmpty ? "" : username + "@")\(host)" : name }
    var address: String {
        let u = username.isEmpty ? "" : "\(username)@"
        return port == 22 ? "\(u)\(host)" : "\(u)\(host):\(port)"
    }

    var connectConfig: SSHConnectConfig {
        SSHConnectConfig(profileID: id, displayName: displayName, host: host, port: port,
                         username: username.isEmpty ? NSUserName() : username, auth: auth, keyPath: keyPath)
    }

    init() {}

    // 예전 파일에 없는 키가 있어도 읽히도록 직접 디코딩
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SessionProfile()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? d.name
        folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? d.folder
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? d.host
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? d.port
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
        auth = try c.decodeIfPresent(AuthMethod.self, forKey: .auth) ?? d.auth
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath) ?? d.keyPath
        startDirectory = try c.decodeIfPresent(String.self, forKey: .startDirectory) ?? d.startDirectory
        followTerminalFolder = try c.decodeIfPresent(Bool.self, forKey: .followTerminalFolder) ?? d.followTerminalFolder
        colorTag = try c.decodeIfPresent(Int.self, forKey: .colorTag)
        logOutput = try c.decodeIfPresent(Bool.self, forKey: .logOutput) ?? d.logOutput
        tunnels = try c.decodeIfPresent([Tunnel].self, forKey: .tunnels) ?? d.tunnels
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? d.note
        // 날짜 하나가 깨졌다고 세션 전체를 버리지 않는다
        lastConnected = (try? c.decodeIfPresent(Date.self, forKey: .lastConnected)) ?? nil
        isTemporary = false
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, folder, host, port, username, auth, keyPath, startDirectory, followTerminalFolder
        case colorTag, logOutput, tunnels, note, lastConnected
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(folder, forKey: .folder)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encode(auth, forKey: .auth)
        try c.encode(keyPath, forKey: .keyPath)
        try c.encode(startDirectory, forKey: .startDirectory)
        try c.encode(followTerminalFolder, forKey: .followTerminalFolder)
        try c.encodeIfPresent(colorTag, forKey: .colorTag)
        try c.encode(logOutput, forKey: .logOutput)
        try c.encode(tunnels, forKey: .tunnels)
        try c.encode(note, forKey: .note)
        try c.encodeIfPresent(lastConnected, forKey: .lastConnected)
    }

    /// "user@host:port", "ssh -p 2222 user@host", "host" 형식을 해석한다.
    static func parseQuick(_ text: String) -> SessionProfile? {
        var tokens = text.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        if tokens.first == "ssh" { tokens.removeFirst() }
        var port: Int?
        var user: String?
        var target: String?
        var key: String?
        // 값을 하나 받는 ssh 옵션 — 그 값을 서버 주소로 착각하지 않도록 건너뛴다
        let takesValue: Set<String> = ["-o", "-F", "-J", "-L", "-R", "-D", "-E", "-b", "-c", "-m", "-O", "-Q", "-S", "-W", "-w", "-B", "-e"]
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if t == "-p", i + 1 < tokens.count { port = Int(tokens[i + 1]); i += 2; continue }
            if t == "-l", i + 1 < tokens.count { user = tokens[i + 1]; i += 2; continue }
            if t == "-i", i + 1 < tokens.count { key = tokens[i + 1]; i += 2; continue }
            if takesValue.contains(t) { i += 2; continue }
            if !t.hasPrefix("-"), target == nil { target = t }
            i += 1
        }
        guard var rest = target, !rest.isEmpty else { return nil }
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = String(rest[rest.index(after: at)...])
        }
        // [ipv6]:port 또는 host:port
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            let host = String(rest[rest.index(after: rest.startIndex)..<close])
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":"), let p = Int(after.dropFirst()) { port = p }
            rest = host
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            if let p = Int(rest[rest.index(after: colon)...]) { port = p }
            rest = String(rest[..<colon])
        }
        guard !rest.isEmpty else { return nil }
        var p = SessionProfile()
        p.host = rest
        p.port = port ?? 22
        p.username = user ?? ""
        if let key { p.keyPath = key; p.auth = .publicKey }
        p.isTemporary = true
        return p
    }
}

/// 사람이 고르기 쉬운 세션 색상 (색 이름도 함께 보여 준다 — 색만으로 구분하지 않기)
enum TagColor: Int, CaseIterable, Identifiable {
    case red = 0, orange, yellow, green, blue, purple, gray
    var id: Int { rawValue }
    var name: String {
        switch self {
        case .red: return "빨강"
        case .orange: return "주황"
        case .yellow: return "노랑"
        case .green: return "초록"
        case .blue: return "파랑"
        case .purple: return "보라"
        case .gray: return "회색"
        }
    }
}
