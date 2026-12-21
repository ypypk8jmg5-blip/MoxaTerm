import SwiftUI

/// 메뉴 막대 명령. 모든 기능을 메뉴에서도 찾을 수 있게 하고, 단축키를 메뉴에 표시한다.
struct AppCommands: Commands {
    /// 창이 하나도 없을 때(앱 시작 직후 메뉴를 만들 때) 대신 쓰는 빈 작업 공간
    let fallback: Workspace
    @FocusedObject private var focused: Workspace?
    @Environment(\.openWindow) private var openWindow

    /// 메뉴 명령은 지금 앞에 있는 창에 적용한다
    private var workspace: Workspace { focused ?? WorkspaceRegistry.shared.current ?? fallback }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("MoxaTerm에 관하여") { AboutInfo.showPanel() }
        }

        CommandGroup(replacing: .newItem) {
            Button("새 창") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: .command)
            Divider()
            Button("빠른 접속…") { workspace.showQuickConnect = true }
                .keyboardShortcut("l", modifiers: .command)
            Button("새 세션…") { workspace.newSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("새 로컬 터미널 탭") { workspace.open(nil) }
                .keyboardShortcut("t", modifiers: .command)
            Divider()
            Button("다시 연결") { workspace.reconnectFocused() }
                .keyboardShortcut("r", modifiers: .command)
            Button("패널 닫기") { workspace.close() }
                .keyboardShortcut("w", modifiers: .command)
            Button("탭 닫기") { if let t = workspace.selectedTab { workspace.closeTab(t) } }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            WorkspaceOpenMenu(store: workspace.workspaces, workspace: workspace)
            Button("작업 공간 저장…") { workspace.showSaveWorkspace = true }
            Divider()
            Button("~/.ssh/config 에서 세션 가져오기") {
                workspace.sidebarMode = .sessions
                workspace.showSidebar = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .moxaImportSSHConfig, object: nil) }
            }
            Button("MobaXterm 세션 가져오기…") {
                workspace.sidebarMode = .sessions
                workspace.showSidebar = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .moxaImportMobaXterm, object: nil) }
            }
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("찾기…") { workspace.findInFocused() }
                .keyboardShortcut("f", modifiers: .command)
            Button("화면 지우기") { workspace.clearFocused() }
                .keyboardShortcut("k", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            Button("세션 목록 보기") { show(.sessions) }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Button("파일(SFTP) 보기") { show(.files) }
                .keyboardShortcut("2", modifiers: [.command, .option])
            Button("터널 보기") { show(.tunnels) }
                .keyboardShortcut("3", modifiers: [.command, .option])
            Button("선택한 파일을 다른 패널로 보내기…") {
                show(.files)
                workspace.sendSelectionTick += 1
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
            Button("세션 검색") {
                show(.sessions)
                NotificationCenter.default.post(name: .moxaFocusSearch, object: nil)
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            Button("열린 창 목록 보기") { show(.windows) }
                .keyboardShortcut("4", modifiers: [.command, .option])
            Divider()
            Button("글자 크게") { AppSettings.shared.zoom(1) }
                .keyboardShortcut("+", modifiers: .command)
            Button("글자 작게") { AppSettings.shared.zoom(-1) }
                .keyboardShortcut("-", modifiers: .command)
            Button("글자 기본 크기") { AppSettings.shared.fontSize = 13 }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
        }

        CommandMenu("패널") {
            Button("오른쪽으로 분할") { workspace.split(axis: .horizontal) }
                .keyboardShortcut("d", modifiers: .command)
            Button("아래로 분할") { workspace.split(axis: .vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("패널 최대화 / 복원") { workspace.toggleZoom() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            ScriptRunMenu(workspace: workspace)
            Button("크기 균등하게") { workspace.selectedTab?.equalize() }
                .keyboardShortcut("e", modifiers: [.command, .option])
            Divider()
            Button("왼쪽 패널로") { workspace.moveFocus(.left) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("오른쪽 패널로") { workspace.moveFocus(.right) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("위 패널로") { workspace.moveFocus(.up) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("아래 패널로") { workspace.moveFocus(.down) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button("다음 탭") { workspace.cycleTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("이전 탭") { workspace.cycleTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            ForEach(1..<10) { i in
                Button("탭 \(i)") { workspace.selectTab(index: i - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i)")), modifiers: .command)
            }
            Button("탭 이름 바꾸기…") { workspace.renamingTab = workspace.selectedTab }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            Button("패널을 새 탭으로 떼기") { workspace.breakOutPane() }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Button("이동한 폴더 보기…") { workspace.historyPaneID = workspace.focusedPane?.id }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(workspace.focusedPane == nil)
            Divider()
            Button("작업 공간 저장…") { workspace.showSaveWorkspace = true }
                .keyboardShortcut("s", modifiers: [.command, .option])
        }

        CommandMenu("브로드캐스트") {
            Button("끄기") { workspace.setBroadcast(.off) }
                .keyboardShortcut("o", modifiers: [.command, .option])
            Button("같은 그룹에만 입력 보내기") { workspace.setBroadcast(.group) }
                .keyboardShortcut("g", modifiers: [.command, .option])
            Button("이 탭의 모든 패널에 입력 보내기") { workspace.setBroadcast(.all) }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Divider()
            Button("선택한 패널: 그룹 없음") { setGroup(nil) }
                .keyboardShortcut("0", modifiers: [.command, .control])
            ForEach(0..<BroadcastGroup.count, id: \.self) { g in
                Button("선택한 패널: \(BroadcastGroup.name(g))") { setGroup(g) }
                    .keyboardShortcut(KeyEquivalent(Character("\(g + 1)")), modifiers: [.command, .control])
            }
        }

        // 윈도우 메뉴: 창 여러 개를 한 창으로 모으거나 탭을 다른 창으로 옮긴다
        CommandGroup(before: .windowArrangement) {
            Button("모든 창을 이 창으로 합치기") { workspace.mergeWindows() }
                .keyboardShortcut("m", modifiers: [.command, .control])
            Button("탭을 새 창으로 옮기기") { workspace.moveTabToNewWindow() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            MoveTabMenu(workspace: workspace, tab: nil)
            Button("열린 창 목록 보기") { show(.windows) }
            Divider()
        }

        CommandGroup(replacing: .help) {
            Button("단축키 모음") { workspace.showShortcuts = true }
                .keyboardShortcut("/", modifiers: .command)
            Button("로그 폴더 열기") { NSWorkspace.shared.open(AppPaths.logs) }
            Divider()
            Button("GitHub 저장소 열기") { NSWorkspace.shared.open(AboutInfo.repository) }
            Button("문제 알리기 / 제안하기…") { NSWorkspace.shared.open(AboutInfo.issues) }
        }
    }

    private func show(_ mode: SidebarMode) {
        workspace.showSidebar = true
        workspace.sidebarMode = mode
    }

    private func setGroup(_ g: Int?) {
        guard let p = workspace.focusedPane else { return }
        p.group = g
        workspace.objectWillChange.send()
        announce(BroadcastGroup.name(g))
    }
}

// MARK: - 단축키 도움말

struct ShortcutsHelpView: View {
    @Environment(\.dismiss) var dismiss
    /// 창보다 크면 아래쪽이 잘려 ‘닫기’ 밖의 내용을 볼 수 없으므로 창 높이에 맞춘다
    @State private var height = SessionEditor.sheetHeight

    static let sections: [(String, [(String, String)])] = [
        ("접속", [("⌘N", "새 창"), ("⌘L", "빠른 접속 창 열기"), ("⌘⇧N", "새 세션 만들기"), ("⌘T", "로컬 터미널 탭 (접속창은 탭마다 최대 10개)"),
                  ("⌘R", "다시 연결 (끊긴 패널에서 Enter 도 됨)"), ("⌘W", "패널 닫기"), ("⌘⇧W", "탭 닫기")]),
        ("화면 분할 (Terminator)", [("⌘D", "오른쪽으로 분할"), ("⌘⇧D", "아래로 분할"), ("⌘⇧↩", "패널 최대화 / 복원"),
                                   ("⌘⌥E", "크기 균등하게"), ("⌘⌥ ←→↑↓", "옆 패널로 이동"), ("⌘1…9", "탭 바로 가기"),
                                   ("⌘⇧[ / ⌘⇧]", "이전 / 다음 탭"), ("⌘⌥S", "작업 공간 저장 (탭·분할·연결)"),
                                   ("제목 막대 끌기", "다른 패널과 위치 바꾸기")]),
        ("창 관리", [("⌘⌥4", "열린 창 목록 (모든 창의 탭·패널)"), ("⌃⌘M", "모든 창을 이 창으로 합치기"),
                    ("⌘⌥N", "지금 탭을 새 창으로 옮기기"), ("탭 우클릭", "다른 창으로 옮기기 · 이름 바꾸기"),
                    ("⌘⇧I", "탭 이름 바꾸기"), ("⌘⌥B", "분할된 패널을 새 탭으로 떼기"), ("⌘`", "다음 창으로")]),
        ("브로드캐스트 (여러 서버에 같은 입력)", [("⌘⌥A", "이 탭의 모든 패널"), ("⌘⌥G", "같은 그룹에만"), ("⌘⌥O", "끄기"),
                                     ("⌃⌘1…6", "선택한 패널을 그룹 1~6 으로"), ("⌃⌘0", "그룹 해제")]),
        ("터미널", [("드래그", "선택하면 바로 복사"), ("우클릭", "붙여넣기 (⌃+클릭은 메뉴)"), ("⌘F", "찾기"), ("⌘K", "화면 지우기"),
                   ("⌘+ / ⌘- / ⌘0", "글자 크게 / 작게 / 기본"),
                   ("패널 제목 누르기 / ⌘⇧H", "이 탭에서 이동한 폴더 보기 → 고르면 그 폴더로 cd"),
                   ("Finder 우클릭 › 서비스", "MoxaTerm에서 새 탭 열기 / 새 MoxaTerm 창 열기 (그 폴더에서 로컬 셸)")]),
        ("사이드바", [("⌘⌥1", "세션 목록"), ("⌘⌥2", "파일(SFTP)"), ("⌘⌥3", "터널"), ("⌘⌥4", "열린 창"), ("⌘⌥F", "세션 검색"),
                     ("Return / 두 번 클릭", "선택한 세션에 접속"), ("⌘ 또는 ⇧ + 클릭", "여러 세션 선택 → 격자로 열기")]),
        ("패널 → 패널 파일 보내기", [("⌘⌥T", "파일 창에서 고른 것을 다른 패널로 보내기"),
                                ("파일 끌어 놓기", "다른 패널의 터미널이나 파일 창에 놓으면 보내기 확인"),
                                ("우클릭 › 다른 패널로 보내기", "패널 하나, 또는 브로드캐스트 그룹 전체"),
                                ("확인 창 Return / Esc", "보내기 / 취소")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("단축키 모음").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Self.sections, id: \.0) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.0).font(.headline).accessibilityAddTraits(.isHeader)
                            ForEach(section.1, id: \.0) { item in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.0).font(.body.monospaced()).frame(width: 190, alignment: .leading)
                                    Text(item.1)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                .padding([.horizontal, .bottom], 20)
            }
        }
        .frame(width: 620, height: min(640, height))
    }
}

/// 파일 › 작업 공간 열기 — 저장 목록이 바뀌면 메뉴도 바로 바뀌도록 별도 뷰로 둔다
struct WorkspaceOpenMenu: View {
    @ObservedObject var store: WorkspaceStore
    let workspace: Workspace

    var body: some View {
        Menu("작업 공간 열기") {
            if store.last != nil {
                Button("마지막 작업 공간 (\(store.lastSummary))") { workspace.restoreLastSession() }
                if !store.saved.isEmpty { Divider() }
            }
            ForEach(store.saved) { w in
                Button("\(w.name)  —  \(w.summary)") { workspace.restore(w) }
            }
            if store.saved.isEmpty && store.last == nil {
                Text("저장된 작업 공간이 없습니다")
            }
        }
    }
}

/// ‘탭을 다른 창으로 옮기기’ 하위 메뉴 — 창이 열리고 닫힐 때마다 목록이 바뀐다
struct MoveTabMenu: View {
    @ObservedObject var registry = WorkspaceRegistry.shared
    let workspace: Workspace
    /// nil 이면 지금 선택된 탭
    let tab: TerminalTab?

    var body: some View {
        let others = registry.live.filter { $0 !== workspace }
        Menu("탭을 다른 창으로 옮기기") {
            if let tab = tab ?? workspace.selectedTab {
                ForEach(others, id: \.id) { w in
                    Button("\(w.displayName) — 탭 \(w.tabs.count)개") { workspace.moveTab(tab, to: w) }
                }
                if others.isEmpty { Text("다른 창이 없습니다 (⌘N 으로 새 창)") }
                Divider()
                Button("새 창으로") { workspace.moveTabToNewWindow(tab) }
                    .disabled(workspace.tabs.count < 2)
            } else {
                Text("옮길 탭이 없습니다")
            }
        }
        .disabled(tab == nil && workspace.selectedTab == nil)
    }
}

/// 탭 이름 바꾸기. 비워 두면 패널 이름을 따라간다.
struct RenameTabSheet: View {
    @ObservedObject var tab: TerminalTab
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("탭 이름 바꾸기").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            TextField("탭 이름", text: $name, prompt: Text(tab.automaticTitle))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
                .accessibilityLabel("탭 이름")
            Text("비워 두면 패널 이름(‘\(tab.automaticTitle)’)을 따라갑니다. 작업 공간을 저장하면 이름도 함께 저장됩니다.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("기본 이름으로") { tab.customTitle = nil; dismiss() }
                    .disabled(tab.customTitle == nil)
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("바꾸기", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { name = tab.customTitle ?? ""; focused = true }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        tab.customTitle = n.isEmpty ? nil : n
        announce("탭 이름: \(tab.title)")
        dismiss()
    }
}

/// 패널 › 스크립트 실행 — 보관함의 스크립트를 지금 패널에서 실행
struct ScriptRunMenu: View {
    @ObservedObject var store = ScriptStore.shared
    let workspace: Workspace

    var body: some View {
        Menu("스크립트 실행") {
            ForEach(store.scripts) { sc in
                Button(sc.name) { workspace.focusedPane?.runScript(sc) }
            }
            if store.scripts.isEmpty { Text("저장된 스크립트가 없습니다 (설정 › 스크립트)") }
            Divider()
            SettingsLink { Text("스크립트 관리…") }
        }
    }
}
