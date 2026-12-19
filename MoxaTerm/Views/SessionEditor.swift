import SwiftUI

struct SessionEditor: View {
    @State var profile: SessionProfile
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) var dismiss
    @State private var password = ""
    @State private var hasStoredPassword = false
    @FocusState private var hostFocused: Bool

    init(profile: SessionProfile) {
        _profile = State(initialValue: profile)
    }

    /// 창이 작아도 저장 버튼이 화면 밖으로 밀려나지 않도록 창 높이에 맞춘다
    /// 시트가 열린 뒤에는 keyWindow 가 시트 자신이 되므로, 처음 한 번만 본 창 높이로 계산해 둔다.
    static var sheetHeight: CGFloat {
        let key = NSApp.keyWindow
        let window = key?.sheetParent ?? key ?? NSApp.mainWindow
        let available = (window?.contentLayoutRect.height ?? 700) - 24
        return min(700, max(400, available))
    }
    @State private var sheetHeight: CGFloat = SessionEditor.sheetHeight

    private var isNew: Bool { store.profile(profile.id) == nil }
    private var valid: Bool { !profile.host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(profile.port) }

    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? "새 세션" : "세션 편집")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .accessibilityAddTraits(.isHeader)

            Form {
                Section("서버") {
                    TextField("서버 주소", text: $profile.host, prompt: Text(verbatim: "예: 192.168.0.10 또는 example.com"))
                        .focused($hostFocused)
                    PortField(title: "포트", port: $profile.port)
                    TextField("사용자 이름", text: $profile.username, prompt: Text(NSUserName()))
                    TextField("표시 이름", text: $profile.name, prompt: Text(profile.host.isEmpty ? "비워 두면 주소를 표시" : profile.address))
                    FolderField(folder: $profile.folder)
                }

                Section("로그인") {
                    Picker("인증 방식", selection: $profile.auth) {
                        ForEach(AuthMethod.allCases) { Text($0.label).tag($0) }
                    }
                    if profile.auth == .publicKey || profile.auth == .auto {
                        HStack {
                            TextField("개인 키 파일", text: $profile.keyPath, prompt: Text("~/.ssh/id_ed25519 (비워 두면 기본 키 자동 시도)"))
                            Button("찾기…", action: pickKey)
                        }
                    }
                    if profile.auth == .password || profile.auth == .auto {
                        SecureField(hasStoredPassword ? "비밀번호 (키체인에 저장됨 — 바꿀 때만 입력)" : "비밀번호 (선택)", text: $password)
                            .accessibilityHint("입력하면 키체인에 안전하게 저장되어 자동 로그인합니다")
                        if hasStoredPassword {
                            Button("저장된 비밀번호 지우기", role: .destructive) {
                                Keychain.delete(profile.id)
                                CredentialCache.shared.clear(profile.id)
                                hasStoredPassword = false
                            }
                        }
                    }
                    Text("비밀번호는 macOS 키체인에만 저장됩니다. 설정에서 ‘Touch ID로 확인’을 켜면 자동 로그인 전에 본인 확인을 합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("터미널") {
                    TextField("시작 폴더", text: $profile.startDirectory, prompt: Text("예: /var/log (선택)"))
                    Toggle("SFTP 패널이 터미널의 현재 폴더 따라가기", isOn: $profile.followTerminalFolder)
                        .help("접속 직후 셸(bash/zsh)에 짧은 연동 코드를 넣어, cd 할 때마다 파일 패널이 같은 폴더를 보여 줍니다.")
                    Toggle("터미널 출력을 로그 파일로 저장", isOn: $profile.logOutput)
                        .help("~/Library/Logs/MoxaTerm 에 저장됩니다.")
                    Picker("색 표시", selection: $profile.colorTag) {
                        Text("없음").tag(Int?.none)
                        ForEach(0..<BroadcastGroup.count, id: \.self) { i in
                            Text(BroadcastGroup.colorNames[i]).tag(Int?.some(i))
                        }
                    }
                }

                Section {
                    ForEach($profile.tunnels) { $t in
                        HStack {
                            TextField("이름", text: $t.name, prompt: Text("예: DB"))
                                .frame(width: 90)
                            PortField(title: "로컬 포트", port: $t.localPort)
                                .frame(width: 70)
                                .accessibilityLabel("로컬 포트")
                            Text("→").accessibilityHidden(true)
                            TextField("원격 호스트", text: $t.remoteHost)
                                .accessibilityLabel("원격 호스트")
                            PortField(title: "원격 포트", port: $t.remotePort)
                                .frame(width: 70)
                                .accessibilityLabel("원격 포트")
                            Button {
                                profile.tunnels.removeAll { $0.id == t.id }
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("터널 삭제")
                        }
                        .labelsHidden()
                    }
                    Button("터널 추가") { profile.tunnels.append(Tunnel()) }
                } header: {
                    Text("포트 포워딩 (ssh -L)")
                } footer: {
                    Text("예: 로컬 포트 15432 → 127.0.0.1:5432 로 만들면 이 Mac 의 localhost:15432 가 서버의 DB 로 연결됩니다. 사이드바 ‘터널’에서 켜고 끕니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("메모") {
                    TextField("메모", text: $profile.note, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .formStyle(.grouped)

            HStack {
                if !valid {
                    Label("서버 주소를 입력하세요", systemImage: "info.circle").foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") { save(connect: false) }
                    .disabled(!valid)
                Button("저장 후 접속") { save(connect: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
            .padding(16)
        }
        .frame(width: 600, height: sheetHeight)
        .onAppear {
            hasStoredPassword = Keychain.has(profile.id, kind: .password)
            if profile.host.isEmpty { hostFocused = true }
        }
    }

    private func pickKey() {
        let panel = NSOpenPanel()
        panel.title = "개인 키 파일 선택"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            profile.keyPath = url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
            if profile.auth == .password { profile.auth = .publicKey }
        }
    }

    private func save(connect: Bool) {
        profile.host = profile.host.trimmingCharacters(in: .whitespaces)
        profile.username = profile.username.trimmingCharacters(in: .whitespaces)
        if !password.isEmpty {
            Keychain.set(password, for: profile.id, kind: .password)
            CredentialCache.shared.setPassword(password, for: profile.id)
        }
        store.upsert(profile)
        // 이미 열린 패널의 임시 세션이면 저장된 세션으로 바꿔 둔다
        for pane in workspace.allPanes where pane.profile?.id == profile.id {
            pane.profile = store.profile(profile.id)
        }
        dismiss()
        if connect, let saved = store.profile(profile.id) {
            DispatchQueue.main.async { workspace.open(saved) }
        }
    }
}

/// 기존 폴더를 고르거나 새로 입력
struct FolderField: View {
    @Binding var folder: String
    @EnvironmentObject var store: SessionStore

    var body: some View {
        HStack {
            TextField("폴더", text: $folder, prompt: Text("예: 운영/웹 (비워 두면 최상위)"))
            Menu {
                Button("최상위") { folder = "" }
                ForEach(store.allFolders, id: \.self) { f in Button(f) { folder = f } }
            } label: {
                Image(systemName: "folder")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 30)
            .accessibilityLabel("기존 폴더 고르기")
        }
    }
}

/// 숫자 형식 TextField 는 Enter 나 포커스 이동 전까지 값을 반영하지 않아
/// 입력 직후 ‘저장’을 누르면 옛 값이 저장될 수 있다. 글자를 칠 때마다 바로 반영한다.
struct PortField: View {
    let title: String
    @Binding var port: Int

    var body: some View {
        TextField(title, text: Binding(
            get: { port == 0 ? "" : String(port) },
            set: { text in
                let digits = String(text.filter(\.isNumber).prefix(5))
                port = Int(digits) ?? 0
            }))
        .accessibilityValue(port == 0 ? "비어 있음" : String(port))
        .help("1–65535 사이의 숫자")
    }
}
