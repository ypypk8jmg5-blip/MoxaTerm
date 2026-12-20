import AppKit
import SwiftUI

/// 백그라운드 연결 스레드가 사용자에게 묻는 창(비밀번호, 서버 키 확인)을 순서대로 띄운다.
@MainActor
final class PromptCenter: ObservableObject {
    static let shared = PromptCenter()

    struct Request: Identifiable {
        enum Kind {
            case secret(echo: Bool, offerSave: Bool)
            case hostKey(HostKeyInfo, changed: Bool)
        }
        let id = UUID()
        /// 이 요청을 띄울 창 (연결을 시작한 창). 없거나 닫혔으면 첫 창에 띄운다.
        var owner: UUID?
        let title: String
        let message: String
        let kind: Kind
        let reply: (Response?) -> Void
    }

    enum Response {
        case text(String, save: Bool)
        case accepted
    }

    @Published private(set) var current: Request?
    private var queue: [Request] = []

    func enqueue(_ r: Request) {
        queue.append(r)
        advance()
        NSApp.requestUserAttention(.informationalRequest)
    }

    func respond(_ response: Response?) {
        guard let cur = current else { return }
        current = nil
        cur.reply(response)
        // 시트가 닫힌 뒤 다음 요청을 띄운다
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.advance() }
    }

    private func advance() {
        guard current == nil, !queue.isEmpty else { return }
        current = queue.removeFirst()
        announce(current!.title)
    }

    /// 백그라운드 스레드 전용: 응답이 올 때까지 기다린다.
    nonisolated static func ask(title: String, message: String, kind: Request.Kind, owner: UUID?) -> Response? {
        precondition(!Thread.isMainThread, "메인 스레드에서 호출하면 멈춥니다")
        let sem = DispatchSemaphore(value: 0)
        var result: Response?
        DispatchQueue.main.async {
            PromptCenter.shared.enqueue(Request(owner: owner, title: title, message: message, kind: kind) { r in
                result = r
                sem.signal()
            })
        }
        sem.wait()
        return result
    }

    /// 프로필 하나에 대한 SSHInteraction (Keychain 연동 포함)
    nonisolated static func interaction(for profileID: UUID, persist: Bool, owner: UUID? = nil) -> SSHInteraction {
        SSHInteraction(
            confirmHostKey: { info, changed in
                let msg: String
                if changed {
                    msg = """
                    ⚠️ 이 서버의 키가 예전에 저장한 키와 다릅니다.
                    서버를 다시 설치했거나 키를 바꾼 경우가 아니라면 누군가 연결을 가로채고 있을 수 있습니다.

                    서버: \(KnownHosts.hostPort(info.host, info.port))
                    키 종류: \(info.keyType)
                    지문: \(info.fingerprint)

                    관리자에게 확인한 경우에만 '신뢰'를 누르세요.
                    """
                } else {
                    msg = """
                    처음 접속하는 서버입니다. 아래 지문이 서버 관리자가 알려 준 값과 같은지 확인하세요.

                    서버: \(KnownHosts.hostPort(info.host, info.port))
                    키 종류: \(info.keyType)
                    지문: \(info.fingerprint)
                    """
                }
                let r = ask(title: changed ? "서버 키가 바뀌었습니다" : "새 서버 키 확인", message: msg,
                            kind: .hostKey(info, changed: changed), owner: owner)
                if case .accepted = r { return true }
                return false
            },
            askSecret: { title, message, echo, offerSave in
                let r = ask(title: title, message: message, kind: .secret(echo: echo, offerSave: offerSave && persist), owner: owner)
                if case .text(let t, let save) = r { return (t, save) }
                return nil
            },
            savePassword: { pw in if persist { Keychain.set(pw, for: profileID, kind: .password) } },
            savePassphrase: { pp in if persist { Keychain.set(pp, for: profileID, kind: .passphrase) } }
        )
    }

    /// 저장된 비밀값을 메모리 캐시에 올린다 (Touch ID 설정 시 본인 확인). 백그라운드에서 호출.
    nonisolated static func loadStoredSecrets(for profile: SessionProfile, requireTouchID: Bool) {
        let id = profile.id
        guard CredentialCache.shared.password(for: id) == nil, CredentialCache.shared.passphrase(for: id) == nil else { return }
        let hasPw = Keychain.has(id, kind: .password), hasPp = Keychain.has(id, kind: .passphrase)
        guard hasPw || hasPp else { return }
        if requireTouchID, !Keychain.authenticateUser(reason: "\(profile.displayName)에 저장된 비밀번호로 로그인합니다") {
            return
        }
        if hasPw { CredentialCache.shared.setPassword(Keychain.get(id, kind: .password), for: id) }
        if hasPp { CredentialCache.shared.setPassphrase(Keychain.get(id, kind: .passphrase), for: id) }
    }
}

/// 비밀번호 · 서버 키 확인 시트
struct PromptSheet: View {
    let request: PromptCenter.Request
    @State private var text = ""
    @State private var save = true
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(request.title, systemImage: icon)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text(request.message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .font(isHostKey ? .system(.body, design: .monospaced) : .body)

            switch request.kind {
            case .secret(let echo, let offerSave):
                Group {
                    if echo { TextField("입력", text: $text) } else { SecureField("입력", text: $text) }
                }
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { submit() }
                .accessibilityLabel(request.title)
                if offerSave {
                    Toggle("키체인에 저장하고 다음부터 자동 로그인", isOn: $save)
                }
                HStack {
                    Spacer()
                    Button("취소", role: .cancel) { PromptCenter.shared.respond(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button("확인") { submit() }
                        .keyboardShortcut(.defaultAction)
                }
            case .hostKey(_, let changed):
                HStack {
                    Spacer()
                    // 키가 바뀐 경우 Enter 는 '연결 안 함'. 신뢰는 반드시 마우스/Tab 으로 골라야 한다.
                    Button("연결 안 함", role: .cancel) { PromptCenter.shared.respond(nil) }
                        .keyboardShortcut(changed ? KeyboardShortcut.defaultAction : KeyboardShortcut.cancelAction)
                    Button(changed ? "새 키를 신뢰하고 연결" : "신뢰하고 연결") { PromptCenter.shared.respond(.accepted) }
                        .keyboardShortcut(changed ? nil : KeyboardShortcut.defaultAction)
                        .tint(changed ? .red : .accentColor)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
        .onAppear { focused = true }
    }

    private var isHostKey: Bool { if case .hostKey = request.kind { return true } else { return false } }
    private var icon: String { isHostKey ? "key.viewfinder" : "lock.fill" }

    private func submit() {
        if case .secret(_, let offerSave) = request.kind {
            PromptCenter.shared.respond(.text(text, save: offerSave && save))
        }
    }
}
