import SwiftUI

/// 앱 전체에서 하나만 있는 모델들. 창(Workspace)은 창마다 따로 만든다.
@MainActor
final class AppModel: ObservableObject {
    let store = SessionStore()
    let workspaces = WorkspaceStore()
    /// 포트 포워딩은 창과 상관없이 앱 전체에서 하나로 관리한다 (같은 로컬 포트를 두 창이 열지 않게)
    let tunnels = TunnelManager()
    /// 창이 없을 때 메뉴 명령이 가리킬 빈 작업 공간 (목록에 넣지 않음)
    lazy var fallback = Workspace(store: store, workspaces: workspaces, tunnels: tunnels, register: false)
}

@main
struct MoxaTermApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()

    init() {
        LibSSH2.initialize()
        SelfTest.runIfRequested()
    }

    var body: some Scene {
        // 창을 여러 개 띄울 수 있다 (⌘N). 창마다 탭·분할·파일 패널이 따로 있다.
        WindowGroup("MoxaTerm", id: "main") {
            WindowRoot(model: model)
        }
        .commands { AppCommands(fallback: model.fallback) }

        Settings {
            SettingsView()
        }
    }
}

/// 창 하나의 뿌리: 이 창만의 Workspace 를 만든다
struct WindowRoot: View {
    let model: AppModel
    @StateObject private var workspace: Workspace
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel) {
        self.model = model
        _workspace = StateObject(wrappedValue: Workspace(store: model.store, workspaces: model.workspaces, tunnels: model.tunnels))
    }

    var body: some View {
        MainView()
            .environmentObject(workspace)
            .environmentObject(model.store)
            .environmentObject(model.workspaces)
            .environmentObject(workspace.transfers)
            .environmentObject(model.tunnels)
            .focusedSceneObject(workspace)
            .background(WindowAccessor(workspace: workspace))
            .frame(minWidth: 900, minHeight: 560)
            .onAppear {
                let registry = WorkspaceRegistry.shared
                registry.openNewWindow = { openWindow(id: "main") }
                if let tab = registry.takePendingTab() {
                    workspace.adoptPendingTab(tab)
                } else if let pending = registry.takePendingRestore() {
                    workspace.restore(pending)
                } else {
                    RestoreOnLaunch.runOnce(workspace)
                }
                // Finder 서비스로 연 폴더 (앱을 켜면서 받았거나 ‘새 MoxaTerm 창 열기’)
                if let dirs = FinderService.shared.takePending() {
                    workspace.openLocalTabs(in: dirs)
                }
                let links = LinkShareLink.shared.takePending()
                if !links.isEmpty {
                    // 창이 다 그려진 뒤에 확인 창을 띄운다
                    DispatchQueue.main.async { links.forEach(workspace.openFromLinkShare) }
                }
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 다음 실행 때 그대로 다시 열 수 있도록 종료 직전 화면을 기록한다
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        WorkspaceRegistry.shared.prepareForTermination()
    }

    /// Dock 아이콘 오른쪽 클릭 › 새 창
    @MainActor
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "새 창") { WorkspaceRegistry.shared.openNewWindow?() })
        return menu
    }

    /// 창들을 macOS 탭으로 합치는 시스템 기능(윈도우 › 모든 윈도우 병합)은 끈다.
    /// MoxaTerm 은 창 안에 자체 탭이 있어 두 겹의 탭이 생기기 때문이다. 대신 윈도우 › 모든 창을 이 창으로 합치기.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Finder › 서비스 › MoxaTerm에서 새 탭 열기 / 새 MoxaTerm 창 열기
        MainActor.assumeIsolated {
            FinderService.shared.register()
            LinkShareLink.shared.register()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.freeCommandW()
        // SwiftUI 가 메뉴를 다시 만들 때마다 되살아나므로 항목이 추가될 때마다 다시 정리한다
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.freeCommandW() }
        }
        // 강제 종료된 뒤에는 macOS 가 ‘열린 창 0개’ 상태를 복원해 창 없이 켜질 수 있다: 그러면 직접 연다
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                guard WorkspaceRegistry.shared.live.isEmpty else { return }
                FinderService.pressNewWindowMenu()
            }
        }
    }

    /// ⌘W 는 Terminator 처럼 ‘패널 닫기’로 쓴다. 시스템의 ‘닫기’(창 전체 닫기)에도 ⌘W 가 붙어 있어
    /// 메뉴에 같은 단축키가 두 번 보이고 어느 쪽이 실행될지 헷갈리므로, 창 닫기 쪽의 단축키를 뗀다.
    @MainActor
    static func freeCommandW() {
        guard let menu = NSApp.mainMenu else { return }
        for top in menu.items {
            for item in top.submenu?.items ?? []
            where item.action == #selector(NSWindow.performClose(_:)) && item.keyEquivalent == "w"
                && item.keyEquivalentModifierMask == .command {
                item.keyEquivalent = ""
            }
        }
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = terminateReply()
        if reply == .terminateNow { WorkspaceRegistry.shared.prepareForTermination() }
        return reply
    }

    @MainActor
    private func terminateReply() -> NSApplication.TerminateReply {
        guard AppSettings.shared.confirmClose else { return .terminateNow }
        let windows = WorkspaceRegistry.shared.live
        let live = windows.reduce(0) { $0 + $1.liveConnectionCount }
        let transfers = windows.reduce(0) { $0 + $1.transfers.activeCount }
        guard live > 0 || transfers > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "MoxaTerm 을 종료할까요?"
        var lines: [String] = []
        if live > 0 { lines.append(windows.count > 1 ? "창 \(windows.count)개의 연결된 세션 \(live)개가 끊어집니다." : "연결된 세션 \(live)개가 끊어집니다.") }
        if transfers > 0 { lines.append("진행 중인 파일 전송 \(transfers)건이 취소됩니다.") }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "종료")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
