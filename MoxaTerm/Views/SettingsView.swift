import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("일반", systemImage: "gearshape") }
            TerminalSettings().tabItem { Label("터미널", systemImage: "terminal") }
            ScriptSettings().tabItem { Label("스크립트", systemImage: "text.badge.checkmark") }
            SecuritySettings().tabItem { Label("보안", systemImage: "lock.shield") }
            AccessibilitySettings().tabItem { Label("손쉬운 사용", systemImage: "accessibility") }
        }
        .frame(width: 560, height: 460)
    }
}

private struct GeneralSettings: View {
    @ObservedObject var s = AppSettings.shared

    var body: some View {
        Form {
            Toggle("마우스로 선택하면 바로 복사", isOn: $s.copyOnSelect)
            Toggle("우클릭으로 붙여넣기 (⌃+클릭은 메뉴)", isOn: $s.rightClickPaste)
            Toggle("연결된 패널을 닫을 때 확인", isOn: $s.confirmClose)
            Toggle("시작할 때 마지막 작업 공간(탭·분할·연결) 다시 열기", isOn: $s.restoreLastWorkspace)
                .help("종료 직전의 화면 배치와 연결을 다음 실행 때 그대로 엽니다. 비밀번호는 키체인에 저장된 세션만 자동으로 들어갑니다.")
            Toggle("SSH 에 접속하면 사이드바를 파일(SFTP) 보기로 바꾸기", isOn: $s.autoShowFiles)
            Toggle("숨김 파일 보기 (SFTP)", isOn: $s.showHiddenFiles)
            HStack {
                TextField("다운로드 폴더", text: $s.downloadFolder)
                Button("선택…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    if p.runModal() == .OK, let u = p.url { s.downloadFolder = u.path }
                }
            }
            Stepper("연결 유지 신호: \(s.keepAliveSeconds)초마다", value: $s.keepAliveSeconds, in: 10...300, step: 10)
            LabeledContent("탭마다 접속창", value: "최대 \(AppSettings.maxPanes)개")
            LabeledContent("버전") { Text(AboutInfo.version).textSelection(.enabled) }
        }
        .formStyle(.grouped)
    }
}

private struct TerminalSettings: View {
    @ObservedObject var s = AppSettings.shared
    private let fonts = AppSettings.monospacedFonts

    var body: some View {
        Form {
            Picker("글꼴", selection: $s.fontName) {
                ForEach(fonts, id: \.self) { Text($0).tag($0) }
            }
            HStack {
                Slider(value: $s.fontSize, in: 8...40, step: 1) { Text("글자 크기") }
                Text("\(Int(s.fontSize))pt").monospacedDigit().frame(width: 44)
            }
            Picker("색 테마", selection: $s.themeID) {
                ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) }
            }
            ThemePreview(theme: s.theme, font: s.terminalFont)
            Stepper("스크롤 기록: \(s.scrollback)줄 (새 패널부터 적용)", value: $s.scrollback, in: 1000...100000, step: 1000)
        }
        .formStyle(.grouped)
    }
}

private struct ThemePreview: View {
    let theme: TerminalTheme
    let font: NSFont
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("user@server:~$ ls -l").foregroundStyle(Color(nsColor: theme.foreground))
            HStack(spacing: 0) {
                ForEach(0..<8, id: \.self) { i in
                    Text("■").foregroundStyle(Color(nsColor: theme.ansi[i]))
                }
                ForEach(8..<16, id: \.self) { i in
                    Text("■").foregroundStyle(Color(nsColor: theme.ansi[i]))
                }
            }
        }
        .font(Font(font))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: theme.background))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("테마 미리보기: \(theme.name)")
    }
}

private struct SecuritySettings: View {
    @ObservedObject var s = AppSettings.shared
    @State private var hosts = KnownHosts.shared.all

    var body: some View {
        Form {
            Section {
                Toggle("저장된 비밀번호를 쓰기 전에 Touch ID / Mac 암호로 확인", isOn: $s.requireTouchID)
                Text("비밀번호와 키 패스프레이즈는 macOS 키체인에만 저장되며, 이 Mac 에서만 쓸 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("신뢰한 서버 키 (\(hosts.count)개)") {
                if hosts.isEmpty {
                    Text("아직 없습니다. ~/.ssh/known_hosts 에 있는 서버는 따로 묻지 않습니다.").foregroundStyle(.secondary)
                }
                ForEach(hosts) { h in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(h.hostPort)
                            Text("\(h.keyType) · \(h.fingerprint)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("삭제") {
                            KnownHosts.shared.remove(h)
                            hosts = KnownHosts.shared.all
                        }
                        .accessibilityLabel("\(h.hostPort) 서버 키 삭제")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AccessibilitySettings: View {
    @ObservedObject var s = AppSettings.shared

    var body: some View {
        Form {
            Toggle("큰 버튼과 컨트롤 사용", isOn: $s.largeUI)
            Toggle("연결·끊김·브로드캐스트 상태를 VoiceOver 로 알려 주기", isOn: $s.announceStatus)
            Button("저시력용 고대비 테마로 바꾸기") {
                s.themeID = "contrast"
                if s.fontSize < 16 { s.fontSize = 16 }
            }
            Section("도움말") {
                Text("""
                • 모든 기능은 메뉴 막대에도 있으며, 메뉴 항목 옆에 단축키가 표시됩니다. ⌘/ 로 단축키 모음을 볼 수 있습니다.
                • VoiceOver 를 켠 상태에서 새로 연 패널은 화면 읽기 모드로 동작합니다.
                • 브로드캐스트 그룹은 색과 함께 번호(1~6)로도 표시됩니다.
                • 분할 경계는 VoiceOver 에서 ‘조절 가능’ 항목이라 위/아래로 크기를 바꿀 수 있습니다.
                """)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

/// 설정 › 스크립트: 접속 후 실행할 스크립트 보관함
private struct ScriptSettings: View {
    @ObservedObject var store = ScriptStore.shared
    @State private var selection: UUID?
    @State private var draft = StartupScript(name: "", body: "")
    @State private var confirmDelete = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(store.scripts) { sc in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(sc.name.isEmpty ? "이름 없음" : sc.name)
                            Text("명령 \(sc.lineCount)줄").font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(sc.id)
                        .accessibilityLabel("\(sc.name), 명령 \(sc.lineCount)줄")
                    }
                    .onMove { store.move(from: $0, to: $1) }
                }
                .accessibilityLabel("스크립트 목록")
                HStack(spacing: 4) {
                    Button {
                        let sc = StartupScript(name: "새 스크립트", body: "# 한 줄에 명령 하나\n")
                        store.upsert(sc)
                        selection = sc.id
                    } label: { Image(systemName: "plus").frame(width: 20, height: 20) }
                        .accessibilityLabel("스크립트 추가")
                    Button { confirmDelete = true } label: { Image(systemName: "minus").frame(width: 20, height: 20) }
                        .disabled(selection == nil)
                        .accessibilityLabel("선택한 스크립트 삭제")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(width: 180)
            Divider()
            if selection != nil {
                Form {
                    TextField("이름", text: $draft.name)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("명령")
                        CodeEditor(text: $draft.body, accessibilityLabel: "명령")
                            .frame(minHeight: 180)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                        Text("한 줄에 명령 하나씩 터미널에 입력합니다. 빈 줄과 # 으로 시작하는 줄은 보내지 않습니다. 세션 편집 › ‘접속 후 실행’에서 연결마다 켭니다.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .formStyle(.grouped)
                .onChange(of: draft) { _, new in
                    if store.script(new.id) != new { store.upsert(new) }
                }
            } else {
                Text("왼쪽에서 스크립트를 고르거나 + 로 새로 만드세요.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: selection) { _, id in
            if let id, let sc = store.script(id) { draft = sc }
        }
        .onAppear {
            if selection == nil { selection = store.scripts.first?.id }
            if let id = selection, let sc = store.script(id) { draft = sc }
        }
        .confirmationDialog("‘\(draft.name)’ 스크립트를 지울까요?", isPresented: $confirmDelete) {
            Button("삭제", role: .destructive) {
                if let id = selection { store.delete(id) }
                selection = store.scripts.first?.id
            }
        } message: {
            Text("이 스크립트를 켜 둔 세션에서는 더 이상 실행되지 않습니다.")
        }
    }
}
