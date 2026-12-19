import SwiftUI

/// 앱 전체에서 하나만 있는 모델들
@MainActor
final class AppModel: ObservableObject {
    let store = SessionStore()
    let workspaces = WorkspaceStore()
    let workspace: Workspace

    init() {
        workspace = Workspace(store: store, workspaces: workspaces)
    }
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
        Window("MoxaTerm", id: "main") {
            MainView()
                .environmentObject(model.workspace)
                .environmentObject(model.store)
                .environmentObject(model.workspaces)
                .environmentObject(model.workspace.transfers)
                .environmentObject(model.workspace.tunnels)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { appDelegate.workspace = model.workspace }
        }
        .commands { AppCommands(workspace: model.workspace) }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: Workspace?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 다음 실행 때 그대로 다시 열 수 있도록 종료 직전 화면을 기록한다
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        workspace?.rememberLastWorkspace()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.freeCommandW()
        // SwiftUI 가 메뉴를 다시 만들 때마다 되살아나므로 항목이 추가될 때마다 다시 정리한다
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.freeCommandW() }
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
        guard let ws = workspace, AppSettings.shared.confirmClose else { return .terminateNow }
        let live = ws.allPanes.filter { !$0.isLocal && $0.status == .connected }.count
        let transfers = ws.transfers.activeCount
        guard live > 0 || transfers > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "MoxaTerm 을 종료할까요?"
        var lines: [String] = []
        if live > 0 { lines.append("연결된 세션 \(live)개가 끊어집니다.") }
        if transfers > 0 { lines.append("진행 중인 파일 전송 \(transfers)건이 취소됩니다.") }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "종료")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
