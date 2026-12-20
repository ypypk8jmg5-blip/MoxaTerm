import Foundation
import LocalAuthentication
import Security

/// 비밀번호 · 패스프레이즈를 macOS 키체인에 보관한다. 평문 파일에는 절대 저장하지 않는다.
///
/// 모든 비밀값은 키체인 항목 **하나**(보관함)에 모아 둔다.
/// Apple 팀 ID 없이 서명한 앱은 빌드가 바뀔 때마다 macOS 가 키체인 항목마다 Mac 암호를 다시 묻는다.
/// 세션마다 항목을 두면 새 버전에서 세션 수만큼 묻게 되므로, 한 항목에 모아 한 번만 묻게 한다.
///
/// - 보관함 데이터: `{"pw:<세션 UUID>": "...", "pp:<세션 UUID>": "..."}` (JSON, 키체인이 암호화)
/// - 보관함의 일반 속성(kSecAttrGeneric): 어떤 키가 있는지 목록만. 값을 열지 않고도 ‘저장됨’ 여부를
///   알 수 있어, 화면을 그리는 중에 암호 창이 뜨지 않는다.
/// - 예전 버전이 세션마다 만든 항목은 처음 보관함을 열 때 옮기고 지운다.
enum Keychain {
    /// 시험할 때는 MOXATERM_KEYCHAIN_SERVICE 로 다른 이름을 써서 실제 보관함을 건드리지 않는다
    private static let service = ProcessInfo.processInfo.environment["MOXATERM_KEYCHAIN_SERVICE"] ?? "com.moxaterm.MoxaTerm"
    private static let vaultAccount = "vault-v1"

    enum Kind: String { case password = "pw", passphrase = "pp" }

    private static func key(_ id: UUID, _ kind: Kind) -> String { "\(kind.rawValue):\(id.uuidString)" }

    // MARK: 공개 API

    static func set(_ value: String, for id: UUID, kind: Kind) {
        let k = key(id, kind)
        vaultLock.lock(); defer { vaultLock.unlock() }
        guard var all = loadVault(retryIfDenied: true) else {
            // 보관함을 열 수 없으면(암호 창에서 거부) 예전 방식으로 따로 저장해 둔다. 다음에 보관함을 열 때 옮긴다.
            legacySet(value, account: k)
            invalidateIndex()
            return
        }
        all[k] = value
        saveVault(all)
    }

    static func get(_ id: UUID, kind: Kind) -> String? {
        let k = key(id, kind)
        vaultLock.lock(); defer { vaultLock.unlock() }
        if let all = loadVault(retryIfDenied: false) { return all[k] }
        return legacyGet(account: k)
    }

    /// 값을 열지 않고 저장 여부만 본다 (암호 창이 뜨지 않는다). 화면에서 불러도 된다.
    static func has(_ id: UUID, kind: Kind) -> Bool {
        index().contains(key(id, kind))
    }

    static func delete(_ id: UUID) {
        let keys = [key(id, .password), key(id, .passphrase)]
        for k in keys { legacyDelete(account: k) }
        vaultLock.lock(); defer { vaultLock.unlock() }
        guard index().contains(where: keys.contains) else { return }
        if var all = loadVault(retryIfDenied: false) {
            for k in keys { all[k] = nil }
            saveVault(all)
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

    // MARK: 보관함

    /// 보관함 열기·쓰기는 한 번에 하나씩 (여러 패널이 동시에 접속해도 암호 창은 한 번)
    private static let vaultLock = NSLock()
    /// 이번 실행에서 연 보관함 내용 (vaultLock 안에서만)
    private nonisolated(unsafe) static var cache: [String: String]?
    /// 이번 실행에서 보관함 열기를 거부당했는지 (vaultLock 안에서만)
    private nonisolated(unsafe) static var denied = false

    /// 시험용: 암호 창을 띄우지 않고 실패하게 한다 (MOXATERM_KEYCHAIN_NO_UI=1)
    private static let noUI = ProcessInfo.processInfo.environment["MOXATERM_KEYCHAIN_NO_UI"] == "1"
    /// 시험용: 보관함을 열다 거부당한 횟수 (= 사용자가 봤을 암호 창 수)
    nonisolated(unsafe) static var deniedReads = 0

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func withUIPolicy(_ q: [String: Any]) -> [String: Any] {
        guard noUI else { return q }
        var q = q
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return q
    }

    /// vaultLock 을 잡은 채로 부른다. 열 수 없으면 nil.
    private static func loadVault(retryIfDenied: Bool) -> [String: String]? {
        if let cache { return cache }
        if denied && !retryIfDenied { return nil }

        var q = baseQuery(vaultAccount)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(withUIPolicy(q) as CFDictionary, &out)
        var all: [String: String]
        switch status {
        case errSecSuccess:
            guard let data = out as? Data,
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                NSLog("MoxaTerm: 키체인 보관함을 읽지 못했습니다 (형식 오류)")
                denied = true
                return nil
            }
            all = decoded
        case errSecItemNotFound:
            all = [:]
        default:
            // 암호 창에서 거부(-128) · 인증 실패 등
            deniedReads += 1
            denied = true
            NSLog("MoxaTerm: 키체인 보관함을 열지 못했습니다 (\(status))")
            return nil
        }
        denied = false
        if migrateLegacy(into: &all) || status == errSecItemNotFound && !all.isEmpty {
            saveVault(all)
        }
        cache = all
        return all
    }

    /// vaultLock 을 잡은 채로 부른다.
    private static func saveVault(_ all: [String: String]) {
        guard let data = try? JSONEncoder().encode(all),
              let keys = try? JSONEncoder().encode(all.keys.sorted()) else { return }
        let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: keys]
        var status = SecItemUpdate(baseQuery(vaultAccount) as CFDictionary, attrs as CFDictionary)
        if status != errSecSuccess {
            // 없거나(처음) 이 빌드가 고칠 수 없으면 새로 만든다. 내용은 모두 메모리에 있으므로 잃는 것이 없다.
            if status != errSecItemNotFound { SecItemDelete(baseQuery(vaultAccount) as CFDictionary) }
            var add = baseQuery(vaultAccount)
            add.merge(attrs) { $1 }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            add[kSecAttrLabel as String] = "MoxaTerm 저장된 비밀번호"
            add[kSecAttrDescription as String] = "MoxaTerm 세션의 비밀번호와 키 암호 문구"
            status = SecItemAdd(add as CFDictionary, nil)
            if status != errSecSuccess { NSLog("MoxaTerm: 키체인 보관함을 저장하지 못했습니다 (\(status))") }
        }
        cache = all
        setIndex(Set(all.keys))
    }

    // MARK: 저장 여부 목록 (값을 열지 않음)

    private static let indexLock = NSLock()
    private nonisolated(unsafe) static var indexCache: Set<String>?

    private static func index() -> Set<String> {
        indexLock.lock(); defer { indexLock.unlock() }
        if let indexCache { return indexCache }
        var keys = Set(legacyAccounts())
        var q = baseQuery(vaultAccount)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
           let attrs = out as? [String: Any], let data = attrs[kSecAttrGeneric as String] as? Data,
           let list = try? JSONDecoder().decode([String].self, from: data) {
            keys.formUnion(list)
        }
        indexCache = keys
        return keys
    }

    private static func setIndex(_ keys: Set<String>) {
        indexLock.lock(); defer { indexLock.unlock() }
        indexCache = keys.union(legacyAccounts())
    }

    private static func invalidateIndex() {
        indexLock.lock(); defer { indexLock.unlock() }
        indexCache = nil
    }

    // MARK: 시험용

    /// 예전 버전처럼 세션마다 항목을 만든다 (옮기기 시험용)
    static func testWriteLegacy(_ value: String, for id: UUID, kind: Kind) { legacySet(value, account: key(id, kind)) }
    /// 메모리 캐시를 비워 다음 접근 때 키체인에서 다시 읽게 한다 (새로 실행한 것처럼)
    static func testResetMemory() {
        vaultLock.lock(); cache = nil; denied = false; vaultLock.unlock()
        invalidateIndex()
    }
    static var testLegacyCount: Int { legacyAccounts().count }
    /// 보관함까지 모두 지운다 (시험용 서비스 이름일 때만)
    static func testWipe() {
        guard service != "com.moxaterm.MoxaTerm" else { return }
        for a in legacyAccounts() { legacyDelete(account: a) }
        SecItemDelete(baseQuery(vaultAccount) as CFDictionary)
        testResetMemory()
    }

    // MARK: 예전 방식 (세션마다 항목 하나)

    /// 보관함이 아닌 예전 항목들의 계정 이름 (값은 열지 않음)
    private static func legacyAccounts() -> [String] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0 != vaultAccount && !$0.hasPrefix("vault") }
    }

    /// 예전 항목을 보관함으로 옮긴다. 옮긴 항목은 지운다. 하나라도 옮겼으면 true.
    private static func migrateLegacy(into all: inout [String: String]) -> Bool {
        var moved = false
        for account in legacyAccounts() {
            guard let value = legacyGet(account: account) else { continue }   // 거부하면 그대로 둔다
            if all[account] == nil { all[account] = value }
            legacyDelete(account: account)
            moved = true
        }
        return moved
    }

    private static func legacySet(_ value: String, account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
        var add = baseQuery(account)
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrLabel as String] = "MoxaTerm 비밀번호"
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func legacyGet(account: String) -> String? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(withUIPolicy(q) as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound { deniedReads += 1 }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func legacyDelete(account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }
}
