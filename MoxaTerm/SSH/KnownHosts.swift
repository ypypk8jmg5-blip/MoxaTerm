import CLibSSH2
import Foundation

/// 서버 키 저장소.
/// - 읽기: 앱 전용 목록(우선) → ~/.ssh/known_hosts (OpenSSH, 해시 항목 포함)
/// - 쓰기: 앱 전용 목록에만 쓴다 (사용자의 known_hosts 는 건드리지 않음)
final class KnownHosts: @unchecked Sendable {
    static let shared = KnownHosts()

    enum Result { case match, mismatch, notFound }

    struct Entry: Codable, Hashable, Identifiable {
        var hostPort: String
        var keyType: String
        var keyBase64: String
        var fingerprint: String
        var added: Date
        var id: String { hostPort + " " + keyType }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let url: URL

    private init() {
        url = AppPaths.support.appendingPathComponent("known_hosts.json")
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = list
        }
    }

    static func hostPort(_ host: String, _ port: Int) -> String {
        port == 22 ? host : "[\(host)]:\(port)"
    }

    var all: [Entry] { lock.withLock { entries } }

    func check(_ info: HostKeyInfo, session: OpaquePointer, rawKey: UnsafePointer<CChar>, keyLen: Int, keyType: Int32) -> Result {
        let hp = Self.hostPort(info.host, info.port)
        let mine = lock.withLock { entries.filter { $0.hostPort == hp } }
        if mine.contains(where: { $0.keyType == info.keyType && $0.keyBase64 == info.keyBase64 }) {
            return .match
        }
        if mine.contains(where: { $0.keyType == info.keyType }) {
            return .mismatch
        }
        // ~/.ssh/known_hosts
        let path = NSHomeDirectory() + "/.ssh/known_hosts"
        guard FileManager.default.fileExists(atPath: path), let kh = libssh2_knownhost_init(session) else {
            return .notFound
        }
        defer { libssh2_knownhost_free(kh) }
        guard libssh2_knownhost_readfile(kh, path, LIBSSH2_KNOWNHOST_FILE_OPENSSH) >= 0 else { return .notFound }
        let mask = LIBSSH2_KNOWNHOST_TYPE_PLAIN | LIBSSH2_KNOWNHOST_KEYENC_RAW | Self.knownHostKeyBits(keyType)
        var store: UnsafeMutablePointer<libssh2_knownhost>?
        let rc = libssh2_knownhost_checkp(kh, info.host, Int32(info.port), rawKey, keyLen, Int32(mask), &store)
        switch rc {
        case LIBSSH2_KNOWNHOST_CHECK_MATCH: return .match
        case LIBSSH2_KNOWNHOST_CHECK_MISMATCH: return .mismatch
        default: return .notFound
        }
    }

    private static func knownHostKeyBits(_ type: Int32) -> Int32 {
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return LIBSSH2_KNOWNHOST_KEY_SSHRSA
        case LIBSSH2_HOSTKEY_TYPE_DSS: return LIBSSH2_KNOWNHOST_KEY_SSHDSS
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return LIBSSH2_KNOWNHOST_KEY_ECDSA_256
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return LIBSSH2_KNOWNHOST_KEY_ECDSA_384
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return LIBSSH2_KNOWNHOST_KEY_ECDSA_521
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return LIBSSH2_KNOWNHOST_KEY_ED25519
        default: return LIBSSH2_KNOWNHOST_KEY_UNKNOWN
        }
    }

    func trust(_ info: HostKeyInfo) {
        let hp = Self.hostPort(info.host, info.port)
        lock.withLock {
            entries.removeAll { $0.hostPort == hp && $0.keyType == info.keyType }
            entries.append(Entry(hostPort: hp, keyType: info.keyType, keyBase64: info.keyBase64,
                                 fingerprint: info.fingerprint, added: Date()))
        }
        save()
    }

    func remove(_ entry: Entry) {
        lock.withLock { entries.removeAll { $0.id == entry.id } }
        save()
    }

    private func save() {
        let snapshot = lock.withLock { entries }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// 앱 데이터 경로
enum AppPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("MoxaTerm", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let logs: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Logs/MoxaTerm", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let editCache: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("MoxaTerm/edit", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}
