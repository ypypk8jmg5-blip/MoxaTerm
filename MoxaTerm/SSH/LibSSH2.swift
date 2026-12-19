import CLibSSH2

/// libssh2 전역 초기화와 버전 정보.
enum LibSSH2 {
    /// 앱 시작 시 한 번 호출한다 (libssh2_init 은 스레드 안전하지 않음).
    static func initialize() {
        let rc = libssh2_init(0)
        precondition(rc == 0, "libssh2_init 실패: \(rc)")
    }

    static var version: String {
        guard let cstr = libssh2_version(0) else { return "?" }
        return String(cString: cstr)
    }
}
