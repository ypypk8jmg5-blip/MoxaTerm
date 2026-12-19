import AppKit
import Combine
import SwiftUI

enum SidebarMode: String, CaseIterable, Identifiable {
    case sessions, files, tunnels
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sessions: return "세션"
        case .files: return "파일"
        case .tunnels: return "터널"
        }
    }
    var symbol: String {
        switch self {
        case .sessions: return "server.rack"
        case .files: return "folder"
        case .tunnels: return "point.3.connected.trianglepath.dotted"
        }
    }
}

enum OpenPlacement {
    case newTab
    case split(SplitAxis)
}

/// 창 하나의 전체 상태: 탭, 패널, 브로드캐스트
@MainActor
final class Workspace: ObservableObject {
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
    @Published var showSaveLayout = false

    let store: SessionStore
    let layouts: LayoutStore
    let tunnels: TunnelManager
    let transfers = TransferManager()
    private var cancellables: Set<AnyCancellable> = []

    init(store: SessionStore, layouts: LayoutStore) {
        self.store = store
        self.layouts = layouts
        self.tunnels = TunnelManager()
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
    var remainingSlots: Int { AppSettings.maxPanes - paneCount }

    // MARK: - 열기

    /// 접속창 한도(10개)를 넘으면 알리고 false
    private func ensureCapacity(_ needed: Int = 1) -> Bool {
        if paneCount + needed <= AppSettings.maxPanes { return true }
        let alert = NSAlert()
        alert.messageText = "접속창은 최대 \(AppSettings.maxPanes)개까지 열 수 있습니다"
        alert.informativeText = needed > 1
            ? "지금 \(paneCount)개가 열려 있어 \(needed)개를 더 열 수 없습니다. 사용하지 않는 패널을 닫은 뒤 다시 시도하세요. (남은 자리: \(max(0, remainingSlots))개)"
            : "지금 \(paneCount)개가 열려 있습니다. 사용하지 않는 패널을 닫은 뒤 다시 시도하세요."
        alert.alertStyle = .informational
        alert.runModal()
        return false
    }

    private func makePane(_ profile: SessionProfile?) -> TerminalPane {
        let pane = TerminalPane(profile: profile)
        pane.workspace = self
        return pane
    }

    @discardableResult
    func open(_ profile: SessionProfile?, placement: OpenPlacement = .newTab) -> TerminalPane? {
        guard ensureCapacity() else { return nil }
        let pane = makePane(profile)
        switch placement {
        case .newTab:
            addTab(TerminalTab(root: SplitNode(pane: pane)))
        case .split(let axis):
            if let tab = selectedTab, let focused = tab.focusedPane {
                tab.split(focused, axis: axis, with: pane)
            } else {
                addTab(TerminalTab(root: SplitNode(pane: pane)))
            }
        }
        focus(pane)
        objectWillChange.send()
        return pane
    }

    /// 여러 세션을 한 탭에 격자로 연다 (Terminator 레이아웃 / MobaXterm 폴더 열기)
    func openGrid(_ profiles: [SessionProfile?], title: String? = nil) {
        guard !profiles.isEmpty else { return }
        var list = profiles
        if paneCount + list.count > AppSettings.maxPanes {
            let room = remainingSlots
            guard room > 0 else { _ = ensureCapacity(list.count); return }
            let alert = NSAlert()
            alert.messageText = "\(list.count)개 중 \(room)개만 열 수 있습니다"
            alert.informativeText = "접속창은 최대 \(AppSettings.maxPanes)개입니다. 앞에서부터 \(room)개를 열까요?"
            alert.addButton(withTitle: "\(room)개 열기")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            list = Array(list.prefix(room))
        }
        let panes = list.map(makePane)
        let tab = TerminalTab(root: TerminalTab.grid(panes))
        tab.customTitle = title
        addTab(tab)
        if let first = panes.first { focus(first) }
        announce("\(panes.count)개 패널을 격자로 열었습니다")
    }

    func openLayout(_ layout: SavedLayout) {
        guard ensureCapacity(layout.root.paneCount) else { return }
        var created: [TerminalPane] = []
        func build(_ n: LayoutNode) -> SplitNode {
            switch n {
            case .pane(let pid, let group):
                let profile = pid.flatMap { store.profile($0) }
                let p = makePane(profile)
                p.group = group
                created.append(p)
                return SplitNode(pane: p)
            case .split(let axis, let ratio, let a, let b):
                return SplitNode(axis: axis, first: build(a), second: build(b), ratio: CGFloat(ratio))
            }
        }
        let tab = TerminalTab(root: build(layout.root))
        tab.customTitle = layout.name
        addTab(tab)
        if let f = created.first { focus(f) }
    }

    func saveCurrentLayout(name: String) {
        guard let tab = selectedTab else { return }
        layouts.add(SavedLayout(name: name, root: tab.root.layoutNode()))
        announce("레이아웃 \(name) 저장됨")
    }

    private func addTab(_ tab: TerminalTab) {
        tab.panes.forEach { $0.workspace = self }
        tabs.append(tab)
        selectedTabID = tab.id
    }

    func split(_ pane: TerminalPane? = nil, axis: SplitAxis) {
        guard let pane = pane ?? focusedPane, let tab = tab(of: pane) else {
            open(nil)
            return
        }
        guard ensureCapacity() else { return }
        // Terminator 처럼 같은 종류의 터미널을 하나 더 연다 (SSH 면 같은 서버에 새 연결)
        let newPane = makePane(pane.profile)
        newPane.group = pane.group
        tab.split(pane, axis: axis, with: newPane)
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

    private func closeTabNow(_ tab: TerminalTab) {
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
