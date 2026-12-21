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
                    Picker("전송 방식", selection: $profile.transferMethod) {
                        ForEach(TransferMethod.allCases) { Text($0.label).tag($0) }
                    }
                    if profile.transferMethod == .parallel {
                        Stepper(value: $profile.parallelStreams, in: 2...16) {
                            Text("동시 연결 수: \(profile.parallelStreams)개")
                        }
                        .accessibilityValue("\(profile.parallelStreams)개")
                        .help("10Gbps 회선은 보통 4–8개면 채워집니다. 서버의 sshd 설정(MaxStartups, MaxSessions)이 낮으면 줄이세요.")
                    }
                } header: {
                    Text("파일 전송")
                } footer: {
                    Text(profile.transferMethod.detail + " 파일 목록 보기·폴더 만들기·이름 바꾸기는 어느 방식이든 SFTP 로 합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                StartupScriptSection(profile: $profile)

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

                X11Section(enabled: $profile.x11Forwarding)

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

/// 세션 편집 창의 ‘X11 포워딩’: 켜고 끄기 + XQuartz 설치 여부
struct X11Section: View {
    @Binding var enabled: Bool
    @Environment(\.openURL) private var openURL
    @State private var installed = X11Display.xquartzURL != nil

    var body: some View {
        Section {
            Toggle("서버 프로그램의 창을 이 Mac 에 띄우기", isOn: $enabled)
                .accessibilityHint("X11 포워딩을 켭니다. ssh 의 -Y 옵션과 같습니다")
                .help("서버에서 xclock, gedit 같은 그래픽 프로그램을 실행하면 창이 이 Mac 에 뜹니다 (ssh -Y)")
            if enabled {
                if installed {
                    Label("XQuartz 가 설치되어 있습니다. 창을 띄울 때 자동으로 켭니다.", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Label("창을 그려 줄 XQuartz 가 이 Mac 에 없습니다.", systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("내려받기 페이지 열기") { openURL(X11Display.downloadPage) }
                            .accessibilityHint("브라우저에서 xquartz.org 를 엽니다")
                    }
                }
            }
        } header: {
            Text("X11 포워딩 (ssh -Y)")
        } footer: {
            Text("믿을 수 있는 서버에서만 켜세요. 켜면 서버의 프로그램이 XQuartz 에 뜬 다른 창과 거기서 누르는 키도 볼 수 있습니다. 서버에는 xauth 와 sshd 설정 ‘X11Forwarding yes’ 가 필요합니다. 이미 연결된 터미널은 다시 연결해야 적용됩니다.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 설치하고 돌아오면 바로 반영
            installed = X11Display.xquartzURL != nil
        }
    }
}

/// 세션 편집 창의 ‘접속 후 실행’: 보관함 스크립트 고르기 + 이 연결 전용 명령
struct StartupScriptSection: View {
    @Binding var profile: SessionProfile
    @ObservedObject var scripts = ScriptStore.shared
    @State private var savingName = ""
    @State private var askName = false

    var body: some View {
        Section {
            if scripts.scripts.isEmpty {
                Text("저장된 스크립트가 없습니다. 아래에 직접 쓰거나, 설정 › 스크립트에서 만드세요.")
                    .foregroundStyle(.secondary)
            }
            ForEach(scripts.scripts) { sc in
                Toggle(isOn: Binding(
                    get: { profile.startupScriptIDs.contains(sc.id) },
                    set: { on in
                        if on { profile.startupScriptIDs.append(sc.id) } else { profile.startupScriptIDs.removeAll { $0 == sc.id } }
                    })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sc.name)
                        Text(StartupScript.commands(from: sc.body).joined(separator: " ; "))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .accessibilityHint("켜면 이 서버에 접속할 때마다 실행합니다")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("이 연결에서만 실행할 명령").font(.callout)
                CodeEditor(text: $profile.startupScript, accessibilityLabel: "이 연결에서만 실행할 명령")
                    .frame(minHeight: 70, maxHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                    .accessibilityHint("한 줄에 명령 하나. 샵으로 시작하는 줄은 설명으로 보고 보내지 않습니다")
                HStack {
                    Text("한 줄에 명령 하나 · # 으로 시작하는 줄은 보내지 않음")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("보관함에 저장…") { savingName = profile.displayName; askName = true }
                        .disabled(StartupScript.commands(from: profile.startupScript).isEmpty)
                        .help("이 명령을 이름 붙여 저장해 다른 연결에서도 고를 수 있게 합니다")
                }
            }
        } header: {
            Text("접속 후 실행 (스크립트)")
        } footer: {
            Text("로그인 직후 켠 스크립트를 위에서부터 차례로, 그다음 이 연결 전용 명령을 터미널에 입력합니다. 다시 연결하거나 같은 서버로 분할할 때도 실행합니다. 패널의 오른쪽 클릭 메뉴 ‘스크립트 실행’으로 언제든 다시 돌릴 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert("스크립트 보관함에 저장", isPresented: $askName) {
            TextField("이름", text: $savingName)
            Button("저장") {
                let name = savingName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                let sc = StartupScript(name: name, body: profile.startupScript)
                scripts.upsert(sc)
                // 보관함 것을 쓰도록 바꾸고 전용 칸은 비운다 (두 번 실행되지 않게)
                profile.startupScriptIDs.append(sc.id)
                profile.startupScript = ""
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("저장하면 이 연결은 보관함의 스크립트를 쓰도록 바뀝니다.")
        }
    }
}
