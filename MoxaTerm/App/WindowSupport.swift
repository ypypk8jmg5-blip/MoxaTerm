import AppKit
import SwiftUI

/// 열려 있는 창(작업 공간)들. 창마다 탭·패널·파일 패널이 따로 있고, 세션 목록·스크립트·터널은 함께 쓴다.
@MainActor
final class WorkspaceRegistry: ObservableObject {
    static let shared = WorkspaceRegistry()

    private final class Weak { weak var value: Workspace?; init(_ v: Workspace) { value = v } }
    private var entries: [Weak] = []
    /// 가장 최근에 앞에 있던 창 (메뉴 명령이 포커스를 못 찾을 때 대신 쓴다)
    private weak var recent: Workspace?
    private var nextNumber = 1

    /// 새 창을 여는 동작 (SwiftUI 의 openWindow 를 첫 창이 넘겨 준다). Dock 메뉴 등 뷰 밖에서 쓴다.
    var openNewWindow: (() -> Void)?

    /// 시작할 때 다시 열 창들 (첫 창 다음부터). 새 창이 나타날 때마다 하나씩 가져간다.
    private var pendingRestores: [WorkspaceProfile] = []

    /// 지금 열려 있는 창의 작업 공간 (만든 순서)
    var live: [Workspace] {
        entries.removeAll { $0.value == nil || $0.value!.isClosed }
        return entries.compactMap(\.value)
    }

    func register(_ w: Workspace) -> Int {
        entries.append(Weak(w))
        if recent == nil { recent = w }
        defer { nextNumber += 1 }
        windowsChanged()
        return nextNumber
    }

    /// 창이 열리거나 닫힘 — 열린 창 목록과 창 제목을 다시 그린다
    func windowsChanged() {
        // 뷰를 그리는 도중(StateObject 생성)에 불릴 수 있으므로 다음 차례로 미룬다
        DispatchQueue.main.async { self.objectWillChange.send() }
    }

    /// 탭 찾기 (열린 창 목록에서 고른 항목)
    func tab(id: UUID) -> (Workspace, TerminalTab)? {
        for w in live { if let t = w.tabs.first(where: { $0.id == id }) { return (w, t) } }
        return nil
    }

    /// 패널이 있는 창을 앞으로 가져와 그 패널에 키보드를 준다
    func reveal(_ pane: TerminalPane) {
        guard let w = pane.workspace, !w.isClosed else { return }
        w.focus(pane)
        w.bringToFront()
    }

    // MARK: 탭을 새 창으로

    /// 새 창이 나타나면 넘겨받을 탭 (탭을 새 창으로 옮기기)
    private var pendingTabs: [TerminalTab] = []
    func queueTab(_ tab: TerminalTab) { pendingTabs.append(tab) }
    func takePendingTab() -> TerminalTab? { pendingTabs.isEmpty ? nil : pendingTabs.removeFirst() }

    func activated(_ w: Workspace) { recent = w }

    /// 모든 창에서 패널 찾기 (다른 창에서 끌어 온 파일의 원래 패널)
    func pane(id: UUID) -> TerminalPane? {
        for w in live { for t in w.tabs { if let p = t.panes.first(where: { $0.id == id }) { return p } } }
        return nil
    }

    /// 메뉴 명령의 대상: 포커스된 창 → 최근 창 → 아무 창
    var current: Workspace? {
        if let r = recent, !r.isClosed { return r }
        return live.first
    }

    /// 백그라운드에서 온 확인 창을 띄울 창: 요청한 창이 닫혔으면 첫 창
    func promptHost(for owner: UUID?) -> UUID? {
        let ws = live
        if let owner, ws.contains(where: { $0.id == owner }) { return owner }
        return ws.first?.id
    }

    // MARK: 마지막 작업 공간 (여러 창)

    func queueRestores(_ list: [WorkspaceProfile]) { pendingRestores = list }

    func takePendingRestore() -> WorkspaceProfile? {
        pendingRestores.isEmpty ? nil : pendingRestores.removeFirst()
    }

    var hasPendingRestores: Bool { !pendingRestores.isEmpty }

    /// 앱이 종료되는 중: 창이 하나씩 닫혀도 ‘마지막 작업 공간’을 덮어쓰지 않는다
    private(set) var isTerminating = false

    /// 종료가 확정되면 창이 닫히기 전에 모든 창을 기록한다
    func prepareForTermination() {
        guard !isTerminating else { return }
        rememberAll()
        isTerminating = true
    }

    /// 모든 창의 화면을 ‘마지막 작업 공간’으로 기록한다 (종료할 때, 마지막 창을 닫을 때)
    func rememberAll() {
        guard !isTerminating else { return }
        let ws = live
        guard let store = ws.first?.workspaces else { return }
        let snaps = ws.compactMap { $0.snapshot(name: "마지막 작업 공간") }
        store.setLastSession(snaps)
    }
}

/// 창이 닫히기 전에 연결이 있으면 묻는다. SwiftUI 가 쓰는 원래 delegate 에 나머지는 그대로 넘긴다.
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    weak var original: NSWindowDelegate?
    weak var workspace: Workspace?

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original?.responds(to: aSelector) == true ? original : nil
    }

    @MainActor
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let original, original.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))),
           original.windowShouldClose?(sender) == false {
            return false
        }
        return workspace?.confirmCloseWindow() ?? true
    }
}

/// 이 뷰가 놓인 NSWindow 를 붙잡아 닫기 확인을 끼워 넣는다
struct WindowAccessor: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> NSView { Probe(workspace: workspace) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        let workspace: Workspace
        private let guardian = WindowCloseGuard()
        private var observers: [NSObjectProtocol] = []

        init(workspace: Workspace) {
            self.workspace = workspace
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // macOS 의 창 되살리기는 끈다: 창 수와 내용은 ‘마지막 작업 공간’이 정한다 (둘이 겹치면 빈 창이 생긴다)
            window.isRestorable = false
            // 창 자체를 macOS 탭으로 묶지 않는다: 탭은 창 안의 MoxaTerm 탭 하나로만 관리한다
            window.tabbingMode = .disallowed
            workspace.window = window
            install(on: window)
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = [
                NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // SwiftUI 가 delegate 를 다시 바꿔 놓았을 수 있으므로 앞에 올 때마다 확인한다
                        self.install(on: window)
                        WorkspaceRegistry.shared.activated(self.workspace)
                    }
                },
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.workspace.shutdown() }
                },
            ]
        }

        private func install(on window: NSWindow) {
            guard window.delegate !== guardian else { return }
            guardian.original = window.delegate
            guardian.workspace = workspace
            window.delegate = guardian
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
