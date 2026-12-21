import AppKit

/// Finder 서비스: 폴더(또는 파일)를 고르고 우클릭 › 서비스 ›
///   · ‘MoxaTerm에서 새 탭 열기’ — 앞에 있는 창에 그 폴더의 로컬 셸 탭을 연다
///   · ‘새 MoxaTerm 창 열기’   — 새 창을 열고 그 폴더의 로컬 셸 탭을 연다
/// 파일을 고르면 그 파일이 든 폴더에서 연다. 여러 개를 고르면 폴더마다 탭을 하나씩 연다.
/// 메뉴 이름과 받는 자료 형식은 Info.plist 의 NSServices (project.yml) 에 있다.
@MainActor
final class FinderService: NSObject {
    static let shared = FinderService()

    /// 앱을 켜는 중이라 아직 창이 없을 때 받은 요청 — 창이 나타나면 넘겨준다
    private var pending: [[String]] = []

    /// 앱이 켜질 때 한 번 등록한다. 포트 이름은 Info.plist 의 NSPortName 과 같아야 한다.
    func register() {
        let services = Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]]
        let port = services?.first?["NSPortName"] as? String
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "MoxaTerm")
        NSRegisterServicesProvider(self, port)
        NSApp.servicesProvider = self
        // 설치 직후에도 Finder 메뉴에 바로 나타나도록 서비스 목록을 새로 읽게 한다
        NSUpdateDynamicServices()
    }

    // MARK: 서비스 메시지 (NSMessage 이름과 같아야 한다)

    @objc func openTabHere(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>?) {
        handle(pboard, newWindow: false, error: error)
    }

    @objc func openWindowHere(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>?) {
        handle(pboard, newWindow: true, error: error)
    }

    private func handle(_ pboard: NSPasteboard, newWindow: Bool, error: AutoreleasingUnsafeMutablePointer<NSString>?) {
        let dirs = Self.directories(from: pboard)
        guard !dirs.isEmpty else {
            error?.pointee = "열 폴더를 찾지 못했습니다" as NSString
            return
        }
        let registry = WorkspaceRegistry.shared
        // 앞에 있는 창이 비어 있으면(막 켠 직후 등) 새 창을 또 만들지 않고 그 창을 쓴다
        if let w = registry.current, !newWindow || w.tabs.isEmpty {
            w.openLocalTabs(in: dirs)
            w.bringToFront()
        } else if let open = registry.openNewWindow {
            // 새 창이 나타나면 takePending() 으로 가져간다
            pending.append(dirs)
            open()
            NSApp.activate()
        } else {
            // 앱을 막 켜는 중: 첫 창이 나타나면 그 창에서 연다.
            // 서비스가 앱을 켠 경우 SwiftUI 는 첫 창을 만들지 않으므로, 잠시 기다려도 창이 없으면 직접 연다.
            pending.append(dirs)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.pending.isEmpty, WorkspaceRegistry.shared.live.isEmpty else { return }
                Self.pressNewWindowMenu()
                NSApp.activate()
            }
        }
    }

    /// 파일 › 새 창 (AppCommands) 을 누른다 — 아직 창이 하나도 없어 openWindow 를 쓸 수 없을 때
    private static func pressNewWindowMenu() {
        for top in NSApp.mainMenu?.items ?? [] {
            guard let menu = top.submenu,
                  let i = menu.items.firstIndex(where: { $0.title == "새 창" && $0.isEnabled }) else { continue }
            menu.performActionForItem(at: i)
            return
        }
    }

    /// 새로 나타난 창이 열어야 할 폴더들 (없으면 nil)
    func takePending() -> [String]? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    /// 붙여넣기판의 파일 URL → 폴더 경로 (파일이면 든 폴더). 같은 폴더는 한 번만.
    static func directories(from pboard: NSPasteboard) -> [String] {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        var seen = Set<String>()
        var result: [String] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            // 앱 꾸러미(.app)처럼 폴더지만 보통 파일로 다루는 것은 든 폴더에서 연다
            let isPackage = NSWorkspace.shared.isFilePackage(atPath: url.path)
            let dir = isDir.boolValue && !isPackage ? url.path : url.deletingLastPathComponent().path
            if seen.insert(dir).inserted { result.append(dir) }
        }
        return result
    }
}

extension Workspace {
    /// 폴더마다 로컬 셸 탭을 하나씩 연다 (Finder 서비스)
    func openLocalTabs(in directories: [String]) {
        var first: TerminalPane?
        for dir in directories {
            guard let pane = open(nil) else { continue }
            // 셸은 패널이 화면에 놓인 뒤에 시작하므로 여기서 정한 폴더에서 열린다
            pane.restoreDirectory = dir
            if first == nil { first = pane }
        }
        if let first { focus(first) }
        let name = directories.count == 1 ? (directories[0] as NSString).lastPathComponent : "폴더 \(directories.count)개"
        announce("\(name)에서 로컬 셸을 열었습니다")
    }
}
