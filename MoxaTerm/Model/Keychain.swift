import Foundation
import LocalAuthentication
import Security

/// 비밀번호 · 패스프레이즈를 macOS 키체인에 보관한다. 평문 파일에는 절대 저장하지 않는다.
enum Keychain {
    private static let service = "com.moxaterm.MoxaTerm"

    enum Kind: String { case password = "pw", passphrase = "pp" }

    private static func account(_ id: UUID, _ kind: Kind) -> String { "\(kind.rawValue):\(id.uuidString)" }

    static func set(_ value: String, for id: UUID, kind: Kind) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(id, kind),
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrLabel as String] = "MoxaTerm \(kind == .password ? "비밀번호" : "키 패스프레이즈")"
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ id: UUID, kind: Kind) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(id, kind),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func has(_ id: UUID, kind: Kind) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(id, kind),
        ]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ id: UUID) {
        for kind in [Kind.password, .passphrase] {
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account(id, kind),
            ]
            SecItemDelete(q as CFDictionary)
        }
    }

    /// 저장된 비밀값을 쓰기 전에 Touch ID(또는 Mac 암호)로 본인 확인. 백그라운드 스레드에서 호출한다.
    static func authenticateUser(reason: String) -> Bool {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            ok = success
            sem.signal()
        }
        sem.wait()
        return ok
    }
}
