import AppKit

/// LinkShare(내 컴퓨터끼리 잇는 프로그램)에서 ‘SSH 연결’을 누르면 오는 요청
///   moxaterm://connect?host=192.168.0.10&port=22&user=sam&name=작업실
/// 주소 형식은 Info.plist 의 CFBundleURLTypes (project.yml) 에 있다.
///
/// 웹페이지도 이런 주소를 열 수 있다. 그래서 LinkShare 폴더에 없는 서버는 (다른 폴더에 저장돼 있어도) 먼저 확인을 받고,
/// 주소·포트·사용자·이름 말고는(비밀번호, 키, 명령) 받지 않는다.
@MainActor
final class LinkShareLink: NSObject {
    static let shared = LinkShareLink()
    /// 세션 목록의 폴더 이름이자 탭 이름. 이 폴더의 세션은 모두 이 탭 하나에 모인다.
    nonisolated static let folder = "LinkShare"

    /// 앱을 켜는 중이라 아직 창이 없을 때 받은 요청
    private var pending: [SessionProfile] = []

    func register() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(received(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func received(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text), let p = Self.parse(url) else { return }
        // 확인 창이 떠 있는 동안 보낸 프로그램이 기다리지 않도록 다음 차례로 미룬다
        DispatchQueue.main.async { self.handle(p) }
    }

    private func handle(_ p: SessionProfile) {
        let registry = WorkspaceRegistry.shared
        if let w = registry.current {
            NSApp.activate()
            w.openFromLinkShare(p)
            return
        }
        pending.append(p)
        if let open = registry.openNewWindow {
            open()
            NSApp.activate()
            return
        }
        // 앱을 막 켜는 중: 주소가 앱을 켠 경우 첫 창이 없을 수 있다 (FinderService 와 같은 처리)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !self.pending.isEmpty, WorkspaceRegistry.shared.live.isEmpty else { return }
            FinderService.pressNewWindowMenu()
            NSApp.activate()
        }
    }

    /// 새로 나타난 창이 열어야 할 접속들
    func takePending() -> [SessionProfile] {
        defer { pending = [] }
        return pending
    }

    nonisolated static func parse(_ url: URL) -> SessionProfile? {
        guard url.scheme?.lowercased() == "moxaterm", url.host?.lowercased() == "connect",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: "^(?:\(pattern))$", options: .regularExpression) != nil }
        let host = value("host"), user = value("user"), portText = value("port")
        // 앞에 - 가 오는 값은 ssh 명령의 옵션으로 읽힐 수 있어 받지 않는다
        guard matches(host, "[A-Za-z0-9:][A-Za-z0-9.:_%-]{0,252}"),
              matches(user, "[\\p{L}\\p{N}_][\\p{L}\\p{N}_.-]{0,63}"),
              let port = portText.isEmpty ? 22 : Int(portText), (1...65535).contains(port) else { return nil }
        var p = SessionProfile()
        p.host = host
        p.port = port
        p.username = user
        // 이름은 확인 창에 보이므로 줄바꿈·방향 바꿈 같은 보이지 않는 글자를 뺀다
        let hidden = CharacterSet.controlCharacters.union(.newlines)
        p.name = String(String.UnicodeScalarView(value("name").unicodeScalars.filter { !hidden.contains($0) }).prefix(64))
            .trimmingCharacters(in: .whitespaces)
        p.folder = folder
        return p
    }

    enum Match: Equatable {
        /// LinkShare 폴더에 있다: 전에 확인을 받았으므로 묻지 않는다
        case saved(SessionProfile)
        /// 사용자가 다른 폴더에 저장해 둔 서버. 저장된 비밀번호와 ‘접속 후 실행’이 쓰이므로 매번 확인을 받는다
        case savedElsewhere(SessionProfile)
        /// LinkShare 폴더에 같은 기기가 있지만 주소가 다르다 (공유기가 IP 를 바꾼 경우)
        case moved(SessionProfile)
        case unknown
    }

    nonisolated static func match(_ p: SessionProfile, in profiles: [SessionProfile]) -> Match {
        let same = profiles.filter { $0.host.lowercased() == p.host.lowercased() && $0.port == p.port && $0.username == p.username }
        if let s = same.first(where: { $0.folder == folder }) { return .saved(s) }
        if let s = same.first { return .savedElsewhere(s) }
        if !p.name.isEmpty, let s = profiles.first(where: { $0.folder == folder && $0.name == p.name && $0.username == p.username }) {
            return .moved(s)
        }
        return .unknown
    }
}

extension Workspace {
    func openFromLinkShare(_ request: SessionProfile) {
        switch LinkShareLink.match(request, in: store.profiles) {
        case .saved(let p):
            openInLinkShareTab(p)
        case .savedElsewhere(let p):
            guard ask("저장된 서버 ‘\(p.displayName)’에 접속할까요?", "\(p.address)\n\n이 세션에 저장된 로그인 정보와 ‘접속 후 실행’ 설정을 그대로 씁니다. LinkShare에서 직접 누른 것이 아니면 취소하세요.") else { return }
            openInLinkShareTab(p)
        case .moved(var p):
            guard ask("‘\(p.displayName)’의 주소가 바뀌었습니다", "예전 주소: \(p.address)\n새 주소: \(request.address)\n\nLinkShare에서 직접 누른 것이 맞으면 접속하세요.") else { return }
            p.host = request.host
            p.port = request.port
            store.upsert(p)
            openInLinkShareTab(p)
        case .unknown:
            guard ask("‘\(request.displayName)’에 SSH로 접속할까요?", "\(request.address)\n\n세션 목록의 LinkShare 폴더에 저장되어, 다음부터는 묻지 않고 접속합니다. LinkShare에서 직접 누른 것이 아니면 취소하세요.") else { return }
            store.upsert(request)
            openInLinkShareTab(request)
        }
    }

    /// LinkShare 탭 하나에 모아 연다. 이미 열려 있는 기기면 그 패널로 간다.
    @discardableResult
    func openInLinkShareTab(_ profile: SessionProfile) -> TerminalPane? {
        // 다른 창에 LinkShare 탭이 있으면 그 창을 쓴다
        let windows = [self] + WorkspaceRegistry.shared.live.filter { $0 !== self }
        for w in windows {
            for tab in w.tabs where tab.customTitle == LinkShareLink.folder {
                w.bringToFront()
                if let pane = tab.panes.first(where: { $0.profile?.id == profile.id }) {
                    w.focus(pane)
                    if tab.zoomedPaneID != nil { tab.zoomedPaneID = pane.id }
                    if !pane.status.isAlive {
                        pane.profile = profile   // 주소가 바뀌었을 수 있다
                        pane.reconnect()
                    }
                    return pane
                }
                // 가장 넓은 패널을 긴 쪽으로 나눈다
                let largest = tab.root.frames().max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }
                guard let (target, rect) = largest else { continue }
                w.focus(target)
                return w.open(profile, placement: .split(rect.width * 1.5 >= rect.height ? .horizontal : .vertical))
            }
        }
        let pane = open(profile)
        pane.flatMap(tab(of:))?.customTitle = LinkShareLink.folder
        return pane
    }

    private func ask(_ title: String, _ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "접속")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
