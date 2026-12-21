import AppKit
import Combine
import SwiftUI

enum SidebarMode: String, CaseIterable, Identifiable {
    case sessions, files, tunnels, windows
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sessions: return "세션"
        case .files: return "파일"
        case .tunnels: return "터널"
        case .windows: return "열린 창"
        }
    }
    var symbol: String {
        switch self {
        case .sessions: return "server.rack"
        case .files: return "folder"
        case .tunnels: return "point.3.connected.trianglepath.dotted"
        case .windows: return "macwindow.on.rectangle"
        }
    }
}

enum OpenPlacement {
    case newTab
    case split(SplitAxis)
}

/// 창 하나의 전체 상태: 탭, 패널, 브로드캐스트. 창마다 하나씩 있다.
@MainActor
final class Workspace: ObservableObject {
    let id = UUID()
    /// 창 번호 (창 1, 창 2 …). 열린 창 목록과 창 제목에 쓴다.
    private(set) var number = 0
    /// 이 작업 공간이 그려진 창 (앞으로 가져오기·닫기에 쓴다)
    weak var window: NSWindow?
    /// 창이 닫혀 정리가 끝남
    private(set) var isClosed = false
    @Published var tabs: [TerminalTab] = []
    @Published var selectedTabID: UUID?
    @Published var sidebarMode: SidebarMode = .sessions
    @Published var showSidebar = true
    /// 세션 편집 시트
    @Published var editingProfile: SessionProfile?
    @Published var quickConnectFocus = false
    /// ⌘L — 도구 막대가 좁아 입력칸이 숨겨져도 늘 쓸 수 있는 빠른 접속 창
    @Published var showQuickConnect = false
    @Published var showShortcuts = false
    /// 메뉴 ‘선택한 파일을 다른 패널로 보내기’ (⌘⌥T) — 보이는 파일 창이 받아서 확인 창을 연다
    @Published var sendSelectionTick = 0
    @Published var showSaveWorkspace = false
    /// 다른 패널로 보내기 확인 창 (메뉴·끌어놓기·도구 단추에서 연다. 놓은 창에 뜬다)
    @Published var sendRequest: SendRequest?
    /// 탭 이름 바꾸기 창
    @Published var renamingTab: TerminalTab?
    /// 이동한 폴더 기록 창을 띄운 패널 (패널 제목 누르기, 패널 › 이동한 폴더 ⌘⇧H)
    @Published var historyPaneID: UUID?

    let store: SessionStore
    let workspaces: WorkspaceStore
    let tunnels: TunnelManager
    let transfers = TransferManager()
    private var cancellables: Set<AnyCancellable> = []

    init(store: SessionStore, workspaces: WorkspaceStore, tunnels: TunnelManager, register: Bool = true) {
        self.store = store
        self.workspaces = workspaces
        self.tunnels = tunnels
        if register { number = WorkspaceRegistry.shared.register(self) } else { isClosed = true }
        // 글꼴 · 테마 변경을 모든 패널에 반영
        AppSettings.shared.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.allPanes.forEach { $0.applyAppearance() } }
            .store(in: &cancellables)
    }

    // MARK: - 조회

    var selectedTab: TerminalTab? { tabs.first { $0.id == selectedTabID } ?? tabs.first }
    var focusedPane: TerminalPane? { selectedTab?.focusedPane }
    var allPanes: [TerminalPane] { tabs.flatMap(\.panes) }
    var paneCount: Int { allPanes.count }
    var displayName: String { "창 \(number)" }

    // MARK: - 열기

    /// 분할로 패널을 더 넣을 자리
    private enum SplitRoom { case fits, newTab, cancel }

    /// 접속창 한도는 탭마다 10개다. 탭이 꽉 찼으면 새 탭에 열지 묻는다. (새 탭에는 언제나 열 수 있다)
    private func roomToSplit(_ tab: TerminalTab) -> SplitRoom {
        let count = tab.panes.count
        if count < AppSettings.maxPanes { return .fits }
        let alert = NSAlert()
        alert.messageText = "한 탭에는 접속창을 최대 \(AppSettings.maxPanes)개까지 열 수 있습니다"
        alert.informativeText = "이 탭에는 이미 \(count)개가 열려 있습니다. 새 탭에 열거나, 사용하지 않는 패널을 닫은 뒤 다시 나누세요."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "새 탭에 열기")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn ? .newTab : .cancel
    }

    private func makePane(_ profile: SessionProfile?) -> TerminalPane {
        let pane = TerminalPane(profile: profile)
        pane.workspace = self
        return pane
    }

    @discardableResult
    func open(_ profile: SessionProfile?, placement: OpenPlacement = .newTab) -> TerminalPane? {
        var target: (TerminalTab, TerminalPane)?
        if case .split = placement, let tab = selectedTab, let focused = tab.focusedPane {
            switch roomToSplit(tab) {
            case .fits: target = (tab, focused)
            case .newTab: target = nil
            case .cancel: return nil
            }
        }
        let pane = makePane(profile)
        if case .split(let axis) = placement, let (tab, focused) = target {
            tab.split(focused, axis: axis, with: pane)
        } else {
            addTab(TerminalTab(root: SplitNode(pane: pane)))
        }
        focus(pane)
        objectWillChange.send()
        return pane
    }

    /// 여러 세션을 한 탭에 격자로 연다 (Terminator 레이아웃 / MobaXterm 폴더 열기).
    /// 한 탭에는 접속창이 10개까지라 그보다 많으면 10개씩 탭을 나눠 연다.
    func openGrid(_ profiles: [SessionProfile?], title: String? = nil) {
        guard !profiles.isEmpty else { return }
        let size = AppSettings.maxPanes
        let chunks = stride(from: 0, to: profiles.count, by: size).map { Array(profiles[$0..<min($0 + size, profiles.count)]) }
        if chunks.count > 1 {
            let alert = NSAlert()
            alert.messageText = "세션 \(profiles.count)개를 탭 \(chunks.count)개에 나눠 열까요?"
            alert.informativeText = "한 탭에는 접속창을 최대 \(size)개까지 열 수 있어, \(size)개씩 격자로 나눠 엽니다."
            alert.addButton(withTitle: "탭 \(chunks.count)개로 열기")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        var firstPane: TerminalPane?
        var firstTab: TerminalTab?
        for (i, chunk) in chunks.enumerated() {
            let panes = chunk.map(makePane)
            let tab = TerminalTab(root: TerminalTab.grid(panes))
            tab.customTitle = chunks.count > 1 ? "\(title ?? "격자") \(i + 1)/\(chunks.count)" : title
            addTab(tab)
            if firstPane == nil { firstPane = panes.first; firstTab = tab }
        }
        // 나눠 열었으면 첫 탭을 보여 준다
        if let firstTab { selectTab(firstTab) }
        if let firstPane { focus(firstPane) }
        announce(chunks.count > 1 ? "\(profiles.count)개 패널을 탭 \(chunks.count)개에 격자로 열었습니다"
                                  : "\(profiles.count)개 패널을 격자로 열었습니다")
    }

    // MARK: - 작업 공간 프로필 (화면 배치 + 연결 저장 / 복원)

    /// 지금 화면을 작업 공간 프로필로 만든다
    func snapshot(name: String, currentTabOnly: Bool = false) -> WorkspaceProfile? {
        let list: [TerminalTab] = currentTabOnly ? (selectedTab.map { [$0] } ?? []) : tabs
        guard !list.isEmpty else { return nil }
        let selected = currentTabOnly ? 0 : (tabs.firstIndex { $0.id == selectedTab?.id } ?? 0)
        return WorkspaceProfile(name: name, tabs: list.map { $0.snapshot() }, selectedTab: selected)
    }

    func saveWorkspace(name: String, currentTabOnly: Bool) {
        guard let w = snapshot(name: name, currentTabOnly: currentTabOnly) else { return }
        workspaces.add(w)
        announce("작업 공간 \(name) 저장됨, \(w.summary)")
    }

    /// 저장해 둔 ‘마지막 작업 공간’을 연다. 창이 여러 개였으면 나머지는 새 창으로 연다.
    func restoreLastSession() {
        let list = workspaces.lastSession
        guard let first = list.first else { return }
        restore(first)
        let rest = Array(list.dropFirst())
        guard !rest.isEmpty, let open = WorkspaceRegistry.shared.openNewWindow else { return }
        WorkspaceRegistry.shared.queueRestores(rest)
        rest.forEach { _ in open() }
    }

    // MARK: - 창 닫기

    /// 이 창에서 연결된 세션 수 (로컬 셸 제외)
    var liveConnectionCount: Int { allPanes.filter { !$0.isLocal && $0.status == .connected }.count }

    /// 창의 닫기 버튼 · 파일 › 닫기: 연결이나 전송이 있으면 묻는다
    func confirmCloseWindow() -> Bool {
        let live = liveConnectionCount
        let active = transfers.activeCount
        guard AppSettings.shared.confirmClose, live > 0 || active > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "이 창을 닫을까요?"
        var lines: [String] = []
        if live > 0 { lines.append("이 창의 연결된 세션 \(live)개가 끊어집니다.") }
        if active > 0 { lines.append("진행 중인 파일 전송 \(active)건이 취소됩니다.") }
        if WorkspaceRegistry.shared.live.count > 1 { lines.append("다른 창은 그대로 남습니다.") }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "닫기")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 창이 닫힐 때: 이 창의 연결·전송을 정리한다. 마지막 창이면 다음 실행용으로 화면을 기록해 둔다.
    func shutdown() {
        guard !isClosed else { return }
        if WorkspaceRegistry.shared.live.count == 1 { WorkspaceRegistry.shared.rememberAll() }
        isClosed = true
        WorkspaceRegistry.shared.windowsChanged()
        transfers.items.forEach { $0.cancel() }
        for tab in tabs {
            tab.panes.forEach { $0.disconnect(); $0.terminalView.removeFromSuperview() }
        }
        tabs.removeAll()
        selectedTabID = nil
    }

    /// 저장한 배치대로 탭과 패널을 만들고 각 패널을 다시 연결한다
    func restore(_ w: WorkspaceProfile) {
        let needed = w.paneCount
        guard needed > 0 else { return }
        var replace = false
        if paneCount > 0 {
            let alert = NSAlert()
            alert.messageText = "‘\(w.name)’ 작업 공간을 열까요? (\(w.summary))"
            alert.informativeText = "지금 열린 탭 \(tabs.count)개 옆에 탭으로 추가하거나, 지금 탭을 모두 닫고 열 수 있습니다."
            alert.addButton(withTitle: "추가로 열기")
            alert.addButton(withTitle: "지금 탭을 닫고 열기")
            alert.addButton(withTitle: "취소")
            switch alert.runModal() {
            case .alertFirstButtonReturn: replace = false
            case .alertSecondButtonReturn: replace = true
            default: return
            }
        }
        if replace { closeAllNow() }

        func build(_ n: LayoutNode) -> SplitNode {
            switch n {
            case .pane(let pid, let group, let connection, let directory):
                // 저장된 세션이 있으면 그것을(편집 내용·키체인 비밀번호 반영), 없으면 저장 당시 접속 정보로 연다
                var profile: SessionProfile?
                if let pid, let p = store.profile(pid) {
                    profile = p
                } else if var c = connection {
                    c.isTemporary = true
                    profile = c
                }
                let pane = makePane(profile)
                pane.group = group
                pane.restoreDirectory = directory
                return SplitNode(pane: pane)
            case .split(let axis, let ratio, let a, let b):
                return SplitNode(axis: axis, first: build(a), second: build(b), ratio: CGFloat(ratio))
            }
        }

        var created: [TerminalTab] = []
        for snap in w.tabs {
            let tab = TerminalTab(root: build(snap.root))
            tab.customTitle = snap.title
            tab.broadcast = BroadcastMode(rawValue: snap.broadcast) ?? .off
            if let dirs = snap.directories { tab.restoreDirectoryHistory(dirs) }
            let list = tab.panes
            if list.indices.contains(snap.focusedPane) { tab.focusedPaneID = list[snap.focusedPane].id }
            if let z = snap.zoomedPane, list.indices.contains(z) { tab.zoomedPaneID = list[z].id }
            addTab(tab)
            created.append(tab)
        }
        let selected = created.indices.contains(w.selectedTab) ? created[w.selectedTab] : created.first
        if let selected { selectTab(selected) }
        objectWillChange.send()
        announce("작업 공간 \(w.name) 을 열었습니다. \(w.summary)")
    }

    /// 확인 없이 모든 탭을 닫는다 (작업 공간을 바꿔 열 때 — 사용자가 이미 고른 경우)
    private func closeAllNow() {
        for tab in tabs {
            tab.panes.forEach { $0.disconnect(); $0.terminalView.removeFromSuperview() }
        }
        tabs.removeAll()
        selectedTabID = nil
        objectWillChange.send()
    }

    fileprivate func addTab(_ tab: TerminalTab) {
        tab.panes.forEach { $0.workspace = self }
        tabs.append(tab)
        selectedTabID = tab.id
    }

    func split(_ pane: TerminalPane? = nil, axis: SplitAxis) {
        guard let pane = pane ?? focusedPane, let tab = tab(of: pane) else {
            open(nil)
            return
        }
        // Terminator 처럼 같은 종류의 터미널을 하나 더 연다 (SSH 면 같은 서버에 새 연결)
        let room = roomToSplit(tab)
        guard room != .cancel else { return }
        let newPane = makePane(pane.profile)
        newPane.group = pane.group
        if room == .newTab {
            addTab(TerminalTab(root: SplitNode(pane: newPane)))
        } else {
            tab.split(pane, axis: axis, with: newPane)
        }
        focus(newPane)
        objectWillChange.send()
    }

    func paneDidConnect(_ pane: TerminalPane) {
        if AppSettings.shared.autoShowFiles, pane === focusedPane, !pane.isLocal, sidebarMode == .sessions, showSidebar {
            sidebarMode = .files
        }
        objectWillChange.send()
    }

    // MARK: - 닫기

    func tab(of pane: TerminalPane) -> TerminalTab? {
        tabs.first { $0.root.find(pane) != nil }
    }

    func close(_ pane: TerminalPane? = nil) {
        guard let pane = pane ?? focusedPane, let tab = tab(of: pane) else { return }
        if AppSettings.shared.confirmClose, !pane.isLocal, pane.status == .connected {
            let alert = NSAlert()
            alert.messageText = "\(pane.displayName) 연결을 닫을까요?"
            alert.informativeText = "실행 중인 작업이 있으면 중단됩니다."
            alert.addButton(withTitle: "닫기")
            alert.addButton(withTitle: "취소")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "다시 묻지 않기"
            let r = alert.runModal()
            if alert.suppressionButton?.state == .on { AppSettings.shared.confirmClose = false }
            guard r == .alertFirstButtonReturn else { return }
        }
        pane.disconnect()
        pane.terminalView.removeFromSuperview()
        if tab.remove(pane) {
            closeTabNow(tab)
        } else if let next = tab.focusedPane {
            focus(next)
        }
        objectWillChange.send()
    }

    func closeTab(_ tab: TerminalTab) {
        let live = tab.panes.filter { !$0.isLocal && $0.status == .connected }
        if AppSettings.shared.confirmClose, !live.isEmpty {
            let alert = NSAlert()
            alert.messageText = "탭을 닫을까요?"
            alert.informativeText = "연결된 세션 \(live.count)개가 끊어집니다."
            alert.addButton(withTitle: "닫기")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        tab.panes.forEach { $0.disconnect(); $0.terminalView.removeFromSuperview() }
        closeTabNow(tab)
    }

    fileprivate func closeTabNow(_ tab: TerminalTab) {
        let idx = tabs.firstIndex { $0.id == tab.id } ?? 0
        tabs.removeAll { $0.id == tab.id }
        if selectedTabID == tab.id {
            selectedTabID = tabs.isEmpty ? nil : tabs[min(idx, tabs.count - 1)].id
        }
        if let p = focusedPane { focus(p) }
        objectWillChange.send()
    }

    // MARK: - 포커스

    func focus(_ pane: TerminalPane, makeFirstResponder: Bool = true) {
        guard let tab = tab(of: pane) else { return }
        if selectedTabID != tab.id { selectedTabID = tab.id }
        if tab.focusedPaneID != pane.id {
            tab.focusedPaneID = pane.id
            objectWillChange.send()
        }
        if makeFirstResponder {
            DispatchQueue.main.async {
                pane.terminalView.window?.makeFirstResponder(pane.terminalView)
            }
        }
    }

    func selectTab(_ tab: TerminalTab) {
        selectedTabID = tab.id
        if let p = tab.focusedPane { focus(p) }
    }

    func selectTab(index: Int) {
        guard index < tabs.count else { return }
        selectTab(tabs[index])
    }

    func cycleTab(_ delta: Int) {
        guard let cur = selectedTab, let i = tabs.firstIndex(where: { $0.id == cur.id }), !tabs.isEmpty else { return }
        selectTab(tabs[(i + delta + tabs.count) % tabs.count])
    }

    func moveFocus(_ dir: FocusDirection) {
        guard let tab = selectedTab, let pane = tab.focusedPane else { return }
        if let next = tab.neighbor(of: pane, dir) {
            if tab.zoomedPaneID != nil { tab.zoomedPaneID = next.id }
            focus(next)
            announce("\(next.displayName) 패널")
        } else {
            NSSound.beep()
        }
    }

    func toggleZoom(_ pane: TerminalPane? = nil) {
        guard let pane = pane ?? focusedPane, let tab = tab(of: pane) else { return }
        tab.zoomedPaneID = tab.zoomedPaneID == pane.id ? nil : pane.id
        focus(pane)
        announce(tab.zoomedPaneID == nil ? "모든 패널 보기" : "\(pane.displayName) 패널 최대화")
    }

    // MARK: - 브로드캐스트

    func setBroadcast(_ mode: BroadcastMode) {
        guard let tab = selectedTab else { return }
        tab.broadcast = mode
        if mode == .group, tab.focusedPane?.group == nil {
            tab.focusedPane?.group = 0
        }
        objectWillChange.send()
        announce("입력 브로드캐스트: \(mode.label)")
    }

    func route(from pane: TerminalPane, data: Data) {
        guard let tab = tab(of: pane) else { pane.sendRaw(data); return }
        for target in tab.broadcastTargets(from: pane) {
            target.sendRaw(data)
        }
    }

    // MARK: - 기타

    func reconnectFocused() { focusedPane?.reconnect() }

    func findInFocused() {
        guard let view = focusedPane?.terminalView else { return }
        let item = NSMenuItem()
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        view.performFindPanelAction(item)
    }

    func clearFocused() {
        focusedPane?.terminalView.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
    }

    func newSession(folder: String = "") {
        var p = SessionProfile()
        p.folder = folder
        editingProfile = p
    }

    func connectQuick(_ text: String) -> Bool {
        guard var p = SessionProfile.parseQuick(text) else { return false }
        p.name = p.address
        open(p)
        return true
    }
}

// MARK: - 패널 → 패널 보내기

extension Workspace {
    /// 끌어 온 원격 파일을 target 패널로 보내는 확인 창을 이 창에 연다. directory 가 없으면 받는 패널의 현재 폴더.
    func requestSend(_ drags: [RemoteFileDrag], to target: TerminalPane, directory: String? = nil) {
        guard let first = drags.first,
              let source = WorkspaceRegistry.shared.pane(id: first.pane), source !== target,
              let model = source.files, target.profile != nil, !target.isLocal else { return }
        let files = drags.filter { $0.pane == first.pane }.map { d in
            model.files.first { $0.path == d.path }
                ?? RemoteFile(name: (d.path as NSString).lastPathComponent, path: d.path, isDirectory: d.isDirectory,
                              isSymlink: false, size: 0, modified: nil, permissions: 0)
        }
        sendRequest = SendRequest(source: model, files: files, target: target, directory: directory)
    }
}

// MARK: - 창 관리 (탭을 다른 창으로 옮기기 · 창 합치기)

extension Workspace {
    /// 이 창을 앞으로 가져온다 (최소화돼 있으면 되살린다)
    func bringToFront() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// 다른 창에서 온 탭을 받는다. 연결과 스크롤백은 그대로다.
    fileprivate func adoptTab(_ tab: TerminalTab, select: Bool = true) {
        let previous = selectedTabID
        addTab(tab)
        if !select { selectedTabID = previous ?? tab.id }
        if select, let p = tab.focusedPane { focus(p) }
        objectWillChange.send()
    }

    /// 탭을 다른 창으로 옮긴다. 연결과 스크롤백은 그대로다.
    @discardableResult
    func moveTab(_ tab: TerminalTab, to target: Workspace, reveal: Bool = true) -> Bool {
        guard target !== self, !target.isClosed, tabs.contains(where: { $0.id == tab.id }) else { return false }
        // 접속창 한도는 탭마다라서 탭을 통째로 옮기는 데는 제한이 없다
        closeTabNow(tab)
        target.adoptTab(tab)
        if reveal { target.bringToFront() }
        announce("‘\(tab.title)’ 탭을 \(target.displayName)로 옮겼습니다")
        closeIfEmptied()
        return true
    }

    /// 탭을 떼어 새 창으로 옮긴다 (탭이 하나뿐인 창에서는 할 일이 없다)
    func moveTabToNewWindow(_ tab: TerminalTab? = nil) {
        guard let tab = tab ?? selectedTab, tabs.contains(where: { $0.id == tab.id }) else { return }
        guard tabs.count > 1 else {
            NSSound.beep()
            announce("탭이 하나뿐이라 이미 혼자 있는 창입니다")
            return
        }
        guard let open = WorkspaceRegistry.shared.openNewWindow else { return }
        closeTabNow(tab)
        WorkspaceRegistry.shared.queueTab(tab)
        open()
    }

    /// 새 창이 나타나면서 넘겨받은 탭 (moveTabToNewWindow)
    func adoptPendingTab(_ tab: TerminalTab) {
        adoptTab(tab)
        announce("‘\(tab.title)’ 탭을 새 창 \(displayName)로 옮겼습니다")
    }

    /// 분할된 패널 하나를 떼어 이 창의 새 탭으로 만든다
    func breakOutPane(_ pane: TerminalPane? = nil) {
        guard let pane = pane ?? focusedPane, let tab = tab(of: pane), tab.panes.count > 1 else {
            NSSound.beep()
            announce("분할된 패널만 새 탭으로 뗄 수 있습니다")
            return
        }
        _ = tab.remove(pane)
        addTab(TerminalTab(root: SplitNode(pane: pane)))
        focus(pane)
        objectWillChange.send()
        announce("\(pane.displayName) 패널을 새 탭으로 뗐습니다")
    }

    /// 다른 창들의 탭을 모두 이 창으로 가져온다 (접속창 한도는 탭마다라서 모두 들어온다).
    func mergeWindows(_ sources: [Workspace]? = nil) {
        let others = (sources ?? WorkspaceRegistry.shared.live).filter { $0 !== self && !$0.isClosed }
        guard !others.isEmpty else {
            NSSound.beep()
            announce("합칠 다른 창이 없습니다")
            return
        }
        var moved = 0
        var kept: [Workspace] = []
        for w in others {
            for tab in w.tabs {
                w.closeTabNow(tab)
                adoptTab(tab, select: false)
                moved += 1
            }
            if !w.closeIfEmptied() { kept.append(w) }
        }
        bringToFront()
        var message = moved > 0 ? "탭 \(moved)개를 \(displayName)로 합쳤습니다" : "옮긴 탭이 없습니다"
        if !kept.isEmpty {
            message += ". 파일 전송 중인 창 \(kept.count)개는 전송이 끝날 때까지 남겨 둡니다"
        }
        announce(message)
    }

    /// 다른 창으로 탭을 다 내보내 빈 창이 되었으면 닫는다. 파일 전송이 진행 중이면 그대로 둔다. 닫았으면 true.
    @discardableResult
    fileprivate func closeIfEmptied() -> Bool {
        guard tabs.isEmpty, transfers.activeCount == 0, let window,
              WorkspaceRegistry.shared.live.count > 1 else { return false }
        window.close()
        return true
    }
}
