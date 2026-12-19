import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("일반", systemImage: "gearshape") }
            TerminalSettings().tabItem { Label("터미널", systemImage: "terminal") }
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
            LabeledContent("동시 접속창", value: "최대 \(AppSettings.maxPanes)개")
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
