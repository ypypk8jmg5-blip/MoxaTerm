import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var store: SessionStore
    @ObservedObject var prompts = PromptCenter.shared
    @ObservedObject var settings = AppSettings.shared
    /// 창이 열리고 닫힐 때만 바뀐다 (창이 여럿이면 제목 아래에 창 번호를 보여 준다)
    @ObservedObject var registry = WorkspaceRegistry.shared
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 520)
        } detail: {
            VStack(spacing: 0) {
                if workspace.tabs.isEmpty {
                    WelcomeView()
                } else {
                    TabBar()
                    Divider()
                    if let tab = workspace.selectedTab {
                        TabContentView(tab: tab)
                            .id(tab.id)
                    }
                }
                Divider()
                StatusBar()
            }
            // 비밀번호·서버 키 확인은 그 연결을 시작한 창에만 띄운다
            .sheet(item: Binding(get: { promptForThisWindow }, set: { if $0 == nil, promptForThisWindow != nil { prompts.respond(nil) } })) { req in
                PromptSheet(request: req)
            }
        }
        .toolbar { MainToolbar() }
        .sheet(item: $workspace.editingProfile) { p in
            SessionEditor(profile: p)
        }
        .sheet(isPresented: $workspace.showShortcuts) { ShortcutsHelpView() }
        .sheet(isPresented: $workspace.showSaveWorkspace) { SaveWorkspaceSheet() }
        .sheet(isPresented: $workspace.showQuickConnect) { QuickConnectSheet() }
        .sheet(item: $workspace.sendRequest) { req in SendToPaneSheet(request: req, transfers: workspace.transfers) }
        .sheet(item: $workspace.renamingTab) { tab in RenameTabSheet(tab: tab) }
        .controlSize(settings.largeUI ? .large : .regular)
        .environment(\.uiScale, settings.largeUI ? 1.35 : 1)
        .onChange(of: workspace.showSidebar) { _, show in columnVisibility = show ? .all : .detailOnly }
        .onChange(of: columnVisibility) { _, v in workspace.showSidebar = v != .detailOnly }
        .navigationTitle(workspace.focusedPane?.displayName ?? "MoxaTerm")
        .navigationSubtitle(registry.live.count > 1
            ? workspace.displayName + (workspace.tabs.isEmpty ? "" : " · 탭 \(workspace.tabs.count)개") : "")
    }

    private var promptForThisWindow: PromptCenter.Request? {
        guard let r = prompts.current, WorkspaceRegistry.shared.promptHost(for: r.owner) == workspace.id else { return nil }
        return r
    }
}

// MARK: - 툴바

struct MainToolbar: ToolbarContent {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var workspaces: WorkspaceStore

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            QuickConnectField()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { workspace.newSession() } label: { Label("새 세션", systemImage: "plus.rectangle.on.rectangle") }
                .help("새 세션 만들기 (⌘⇧N)")
            Button { workspace.open(nil) } label: { Label("로컬 터미널", systemImage: "terminal") }
                .help("이 Mac 의 터미널 열기 (⌘T)")
            Menu {
                Button("오른쪽으로 분할  ⌘D") { workspace.split(axis: .horizontal) }
                Button("아래로 분할  ⌘⇧D") { workspace.split(axis: .vertical) }
                Divider()
                Button("패널 최대화 / 복원  ⌘⇧↩") { workspace.toggleZoom() }
                Button("크기 균등하게  ⌘⌥E") { workspace.selectedTab?.equalize() }
                Divider()
                Button("작업 공간 저장…  ⌘⌥S") { workspace.showSaveWorkspace = true }
                WorkspaceOpenMenu(store: workspaces, workspace: workspace)
            } label: {
                Label("분할", systemImage: "rectangle.split.2x2")
            }
            .help("화면 분할과 작업 공간 저장·열기")
            BroadcastMenu()
        }
    }
}

struct BroadcastMenu: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        let mode = workspace.selectedTab?.broadcast ?? .off
        Menu {
            Picker("입력 브로드캐스트", selection: Binding(get: { mode }, set: { workspace.setBroadcast($0) })) {
                Text("끔  ⌘⌥O").tag(BroadcastMode.off)
                Text("같은 그룹에만  ⌘⌥G").tag(BroadcastMode.group)
                Text("이 탭의 모든 패널  ⌘⌥A").tag(BroadcastMode.all)
            }
            .pickerStyle(.inline)
            Divider()
            if let pane = workspace.focusedPane {
                Menu("선택한 패널의 그룹") {
                    Button("그룹 없음") { pane.group = nil; workspace.objectWillChange.send() }
                    ForEach(0..<BroadcastGroup.count, id: \.self) { g in
                        Button(BroadcastGroup.name(g) + "  ⌃⌘\(g + 1)") { pane.group = g; workspace.objectWillChange.send() }
                    }
                }
            }
        } label: {
            Label(mode == .off ? "브로드캐스트" : "브로드캐스트: \(mode.label)",
                  systemImage: mode == .off ? "dot.radiowaves.left.and.right" : "dot.radiowaves.forward")
        }
        .help("여러 패널에 같은 입력을 동시에 보내기 (MultiExec)")
        .foregroundStyle(mode == .off ? Color.primary : Color.orange)
    }
}

// MARK: - 빠른 접속

/// ⌘L 로 여는 빠른 접속 창. 크게, 예시와 함께 보여 준다.
struct QuickConnectSheet: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("빠른 접속").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            TextField("사용자@서버:포트", text: $text, prompt: Text(verbatim: "예: root@192.168.0.10  또는  ssh -p 2222 user@host"))
                .textFieldStyle(.roundedBorder)
                .font(.title3)
                .focused($focused)
                .onSubmit(connect)
                .accessibilityLabel("접속할 서버 주소")
            if invalid {
                Label("주소 형식을 확인하세요. 예: user@host:2222", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            } else {
                Text("저장하지 않고 바로 접속합니다. 접속한 뒤 패널 메뉴에서 ‘세션 목록에 저장’을 고를 수 있습니다.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let recent = store.recent
            if !recent.isEmpty {
                Text("최근 접속").font(.headline)
                ForEach(recent) { p in
                    Button {
                        workspace.open(p)
                        dismiss()
                    } label: {
                        Label("\(p.displayName)  —  \(p.address)", systemImage: "server.rack")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("접속", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { focused = true }
    }

    private func connect() {
        if workspace.connectQuick(text) {
            dismiss()
        } else {
            invalid = true
            announce("주소 형식이 올바르지 않습니다")
        }
    }
}

struct QuickConnectField: View {
    @EnvironmentObject var workspace: Workspace
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("빠른 접속: 사용자@서버:포트  (⌘L)", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit(connect)
                .accessibilityLabel("빠른 접속 주소")
                .accessibilityHint("예: root@192.168.0.10 또는 user@host:2222 를 입력하고 Return")
            if !text.isEmpty {
                Button("접속", action: connect)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minWidth: 180, idealWidth: 380, maxWidth: 460)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(invalid ? Color.red : Color.secondary.opacity(0.3)))
        .onChange(of: workspace.quickConnectFocus) { _, v in
            if v { focused = true; workspace.quickConnectFocus = false }
        }
        .help("사용자@서버:포트 형식으로 입력하고 Return. 'ssh -p 2222 user@host' 형식도 됩니다.")
    }

    private func connect() {
        if workspace.connectQuick(text) {
            text = ""
            invalid = false
        } else {
            invalid = true
            announce("주소 형식이 올바르지 않습니다")
        }
    }
}

// MARK: - 상태 표시줄

struct StatusBar: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var transfers: TransferManager
    @Environment(\.uiScale) private var scale

    var body: some View {
        HStack(spacing: 14) {
            if let pane = workspace.focusedPane {
                PaneStatusLabel(pane: pane)
            } else {
                Text("열린 접속창 없음").foregroundStyle(.secondary)
            }
            Spacer()
            if transfers.activeCount > 0 {
                Button {
                    workspace.sidebarMode = .files
                    workspace.showSidebar = true
                } label: {
                    Label("전송 \(transfers.activeCount)건", systemImage: "arrow.up.arrow.down")
                }
                .buttonStyle(.borderless)
                .help("파일 전송 진행 중 — 클릭하면 파일 패널로 이동")
            }
            if let tab = workspace.selectedTab, tab.broadcast != .off {
                Label("브로드캐스트: \(tab.broadcast.label)", systemImage: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.orange)
            }
            if let tab = workspace.selectedTab {
                TabPaneCount(tab: tab, windowTotal: workspace.paneCount)
            }
        }
        .font(.system(size: 11 * scale))
        .padding(.horizontal, 10)
        .frame(height: 24 * scale)
        .background(Color(nsColor: .windowBackgroundColor))
        // .combine 뒤에 라벨을 붙이면 내용이 가려져 ‘상태 표시줄’만 읽힌다. 묶음 이름만 주고 내용은 각각 읽게 한다.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("상태 표시줄")
    }
}

/// 지금 탭의 접속창 수 / 한도 (한도는 탭마다 10개)
struct TabPaneCount: View {
    @ObservedObject var tab: TerminalTab
    let windowTotal: Int

    var body: some View {
        let n = tab.panes.count
        Label("이 탭 접속창 \(n)/\(AppSettings.maxPanes)", systemImage: "square.grid.2x2")
            .foregroundStyle(n >= AppSettings.maxPanes ? Color.red : Color.secondary)
            .help("한 탭에 열 수 있는 접속창은 최대 \(AppSettings.maxPanes)개입니다. 더 필요하면 새 탭(⌘T)에 여세요. (이 창 전체 \(windowTotal)개)")
            .accessibilityLabel("이 탭 접속창 \(n)개, 최대 \(AppSettings.maxPanes)개. 이 창 전체 \(windowTotal)개")
    }
}

struct PaneStatusLabel: View {
    @ObservedObject var pane: TerminalPane
    var body: some View {
        HStack(spacing: 10) {
            Label(pane.status.label, systemImage: pane.status.symbol)
            Text(pane.subtitle).foregroundStyle(.secondary)
            Text("\(pane.cols)×\(pane.rows)").foregroundStyle(.secondary).monospacedDigit()
                .accessibilityLabel("\(pane.cols)열 \(pane.rows)줄")
        }
    }
}

// MARK: - 레이아웃 저장

struct SaveWorkspaceSheet: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var workspaces: WorkspaceStore
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var currentTabOnly = false

    private var targetTabs: [TerminalTab] {
        currentTabOnly ? (workspace.selectedTab.map { [$0] } ?? []) : workspace.tabs
    }
    private var paneTotal: Int { targetTabs.reduce(0) { $0 + $1.panes.count } }
    /// 빠른 접속으로 연 SSH 패널 — 다시 열 때 비밀번호를 물을 수 있다
    private var quickPanes: Int { targetTabs.flatMap(\.panes).filter { $0.profile?.isTemporary == true }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("작업 공간 저장").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text("탭, 분할 모양과 크기, 각 패널의 서버 연결, 브로드캐스트 그룹, 작업 폴더를 저장합니다. 나중에 파일 › 작업 공간 열기나 시작 화면에서 그대로 다시 엽니다.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("이름 (예: 운영 서버 10대)", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
                .accessibilityLabel("작업 공간 이름")
            if workspaces.profile(named: name.trimmingCharacters(in: .whitespaces)) != nil {
                Label("같은 이름의 작업 공간을 덮어씁니다", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Picker("저장 범위", selection: $currentTabOnly) {
                Text("모든 탭 (\(workspace.tabs.count)개)").tag(false)
                Text("지금 탭만").tag(true)
            }
            .pickerStyle(.radioGroup)
            Text("패널 \(paneTotal)개를 저장합니다. 비밀번호는 저장하지 않습니다 — 세션 목록에 저장된 서버는 키체인의 비밀번호로 자동 로그인합니다.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if quickPanes > 0 {
                Label("빠른 접속으로 연 패널 \(quickPanes)개는 다시 열 때 비밀번호를 물을 수 있습니다. 자동 로그인하려면 패널 메뉴에서 ‘세션 목록에 저장’을 먼저 하세요.",
                      systemImage: "key")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || paneTotal == 0)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { name = workspace.tabs.count == 1 ? (workspace.selectedTab?.title ?? "") : "" }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, paneTotal > 0 else { return }
        workspace.saveWorkspace(name: n, currentTabOnly: currentTabOnly)
        dismiss()
    }
}

/// ‘시작할 때 마지막 작업 공간 다시 열기’ — 첫 창이 나타날 때 한 번만. 창이 여러 개였으면 창마다 연다.
@MainActor
enum RestoreOnLaunch {
    private static var done = false
    static func runOnce(_ workspace: Workspace) {
        guard !done else { return }
        done = true
        guard AppSettings.shared.restoreLastWorkspace, workspace.paneCount == 0,
              workspace.workspaces.lastSession.contains(where: { $0.paneCount > 0 }) else { return }
        workspace.restoreLastSession()
    }
}
