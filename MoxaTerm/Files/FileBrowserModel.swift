import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// SSH 패널 하나에 딸린 SFTP 브라우저 상태
@MainActor
final class FileBrowserModel: ObservableObject {
    weak var pane: TerminalPane?
    let profile: SessionProfile

    @Published private(set) var path = ""
    @Published private(set) var files: [RemoteFile] = []
    @Published private(set) var loading = false
    @Published var errorMessage: String?
    @Published var followTerminal: Bool
    @Published private(set) var editing: [RemoteEditSession] = []

    /// 목록용 연결과 전송용 연결을 나눠 큰 전송 중에도 폴더 이동이 막히지 않게 한다.
    let browseClient: SFTPClient
    let transferClient: SFTPClient
    private var history: [String] = []
    private var started = false

    init(pane: TerminalPane, profile: SessionProfile) {
        self.pane = pane
        self.profile = profile
        self.followTerminal = profile.followTerminalFolder
        let interaction = PromptCenter.interaction(for: profile.id, persist: !profile.isTemporary, owner: pane.workspace?.id)
        browseClient = SFTPClient(config: profile.connectConfig, interaction: interaction, label: "browse")
        transferClient = SFTPClient(config: profile.connectConfig, interaction: interaction, label: "transfer")
    }

    var visibleFiles: [RemoteFile] {
        AppSettings.shared.showHiddenFiles ? files : files.filter { !$0.name.hasPrefix(".") }
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        Task {
            loading = true
            do {
                let start: String
                if let cwd = pane?.remoteCwd, followTerminal {
                    start = cwd
                } else if !profile.startDirectory.isEmpty {
                    let sd = profile.startDirectory
                    start = try await browseClient.run { c in
                        let home = try c.realpath(".")
                        return sd.hasPrefix("~") ? home + sd.dropFirst() : sd
                    }
                } else {
                    start = try await browseClient.run { try $0.realpath(".") }
                }
                await load(start, remember: false)
            } catch {
                started = false
                loading = false
                errorMessage = error.localizedDescription
            }
        }
    }

    func go(to newPath: String) {
        Task { await load(newPath, remember: true) }
    }

    func refresh() {
        Task { await load(path, remember: false) }
    }

    func up() {
        guard path != "/" else { return }
        let parent = (path as NSString).deletingLastPathComponent
        go(to: parent.isEmpty ? "/" : parent)
    }

    func back() {
        guard let prev = history.popLast() else { return }
        Task { await load(prev, remember: false) }
    }

    var canGoBack: Bool { !history.isEmpty }

    func home() {
        Task {
            if let h = try? await browseClient.run({ try $0.realpath(".") }) { await load(h, remember: true) }
        }
    }

    func terminalFolderChanged(_ cwd: String) {
        guard followTerminal, cwd != path, started else { return }
        go(to: cwd)
    }

    func syncToTerminal() {
        if let cwd = pane?.remoteCwd {
            go(to: cwd)
        } else {
            pane?.installFolderTracking()
            followTerminal = true
        }
    }

    /// 파일 패널의 폴더로 터미널도 이동
    func terminalCdHere() {
        pane?.sendText(" cd \(TerminalPane.shellQuote(path))\r")
        if let p = pane { pane?.workspace?.focus(p) }
    }

    private func load(_ newPath: String, remember: Bool) async {
        loading = true
        defer { loading = false }
        do {
            let target = newPath.isEmpty ? "/" : newPath
            let (real, list) = try await browseClient.run { c -> (String, [RemoteFile]) in
                let r = (try? c.realpath(target)) ?? target
                return (r, try c.list(r))
            }
            if remember, !path.isEmpty, path != real { history.append(path) }
            path = real
            files = list
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            announce(error.localizedDescription)
        }
    }

    // MARK: 파일 작업

    private func perform(_ what: String, _ body: @escaping (SFTPClient) throws -> Void) {
        Task {
            do {
                try await browseClient.run(body)
                refresh()
            } catch {
                errorMessage = "\(what): \(error.localizedDescription)"
                announce(errorMessage!)
            }
        }
    }

    func join(_ name: String) -> String { path == "/" ? "/" + name : path + "/" + name }

    func makeFolder(_ name: String) {
        guard !name.isEmpty else { return }
        let p = join(name)
        perform("폴더 만들기") { try $0.mkdir(p) }
    }

    func rename(_ file: RemoteFile, to newName: String) {
        guard !newName.isEmpty, newName != file.name else { return }
        let to = join(newName)
        perform("이름 바꾸기") { try $0.rename(file.path, to: to) }
    }

    func delete(_ list: [RemoteFile]) {
        let paths = list.map(\.path)
        perform("삭제") { c in for p in paths { try c.remove(p) } }
    }

    func chmod(_ list: [RemoteFile], mode: UInt32) {
        let paths = list.map(\.path)
        perform("권한 변경") { c in for p in paths { try c.chmod(p, mode: mode) } }
    }

    // MARK: 전송

    /// 세션을 편집하면 패널의 profile 이 바뀐다. 전송 방식은 언제나 지금 값을 쓴다.
    var currentProfile: SessionProfile { pane?.profile ?? profile }

    func upload(_ urls: [URL], into dir: String? = nil) {
        guard let transfers = pane?.workspace?.transfers else { return }
        let target = dir ?? path
        for u in urls {
            let remote = (target == "/" ? "" : target) + "/" + u.lastPathComponent
            let item = TransferItem(direction: .upload, localURL: u, remotePath: remote, client: transferClient, serverName: profile.displayName,
                                    method: currentProfile.transferMethod, streams: currentProfile.parallelStreams)
            item.onComplete = { [weak self] in if self?.path == target { self?.refresh() } }
            transfers.enqueue(item)
        }
    }

    func download(_ list: [RemoteFile], to folder: URL? = nil) {
        guard let transfers = pane?.workspace?.transfers else { return }
        let dest = folder ?? URL(fileURLWithPath: AppSettings.shared.downloadFolder)
        for f in list {
            let local = Self.uniqueURL(dest.appendingPathComponent(f.name))
            let item = TransferItem(direction: .download, localURL: local, remotePath: f.path, client: transferClient, serverName: profile.displayName,
                                    method: currentProfile.transferMethod, streams: currentProfile.parallelStreams)
            transfers.enqueue(item)
        }
    }

    // MARK: 패널 → 패널

    /// 파일을 보낼 수 있는 다른 SSH 패널. 이 창의 패널이 먼저, 다른 창은 그다음.
    func sendTargets() -> [SendTarget] {
        guard let me = pane else { return [] }
        let windows = WorkspaceRegistry.shared.live
        let mine = me.workspace
        let ordered = windows.filter { $0 === mine } + windows.filter { $0 !== mine }
        var result: [SendTarget] = []
        for ws in ordered {
            for tab in ws.tabs {
                for p in tab.panes where p !== me && !p.isLocal {
                    let group = ws !== mine ? "다른 창 · \(tab.title)" : (tab === ws.selectedTab ? "이 탭" : "탭 · \(tab.title)")
                    result.append(SendTarget(pane: p, group: group))
                }
            }
        }
        return result
    }

    /// 받을 폴더의 기본값: 그 패널 터미널의 현재 폴더 → 그 패널 파일 창의 폴더 → 로그인 폴더(~)
    static func defaultDirectory(for target: TerminalPane) -> String {
        if let d = target.currentDirectory, !d.isEmpty { return d }
        if let d = target.files?.path, !d.isEmpty { return d }
        return "~"
    }

    /// 두 세션이 같은 서버의 같은 계정인가 (그러면 서버 안에서 바로 복사한다)
    static func sameServer(_ a: SessionProfile, _ b: SessionProfile) -> Bool {
        let host = { (p: SessionProfile) in p.host.trimmingCharacters(in: .whitespaces).lowercased() }
        return host(a) == host(b) && a.port == b.port && a.username == b.username && !a.host.isEmpty
    }

    /// 이 패널과 target 패널이 같은 서버·같은 계정인가
    func isSameServer(as target: TerminalPane) -> Bool {
        guard let other = target.profile else { return false }
        return Self.sameServer(currentProfile, other)
    }

    /// 선택한 파일·폴더를 다른 패널(여러 개일 수 있음)의 서버로 보낸다.
    /// 같은 서버면 서버 안 복사, 직접 보내기를 고르면 서버끼리, 나머지는 Mac 을 거쳐 중계한다.
    /// 받는 패널이 여러 개면 원본을 한 번만 읽어 모두에게 동시에 쓴다. 전송 목록은 manager(보통 확인 창을 띄운 창) 에 들어간다.
    func send(_ list: [RemoteFile], to targets: [TerminalPane], directory: String, conflict: ConflictPolicy,
              direct: Bool = false, verify: Bool = false, parallel: Bool? = nil, via manager: TransferManager? = nil) {
        guard let transfers = manager ?? pane?.workspace?.transfers else { return }
        let ready = targets.filter { $0.files != nil && $0.profile != nil }
        guard !ready.isEmpty else { return }
        let relays = ready.map { t in
            let p = t.profile!
            return TransferItem.RelayTarget(client: t.files!.transferClient, directory: directory, serverName: p.displayName,
                                            method: p.transferMethod, conflict: conflict, sameServer: isSameServer(as: t),
                                            directAddress: direct ? Self.directAddress(for: p) : nil)
        }
        let useParallel = parallel ?? (currentProfile.transferMethod == .parallel || ready.contains { $0.profile?.transferMethod == .parallel })
        let options = TransferItem.RelayOptions(streams: useParallel ? max(2, currentProfile.parallelStreams) : 1, verify: verify)
        for f in list {
            let item = TransferItem(relayFrom: f.path, client: transferClient, serverName: profile.displayName,
                                    method: currentProfile.transferMethod, to: relays, options: options)
            // 받는 패널의 파일 창이 그 폴더를 보고 있으면 새로 고친다
            // 받는 패널의 파일 창을 새로 고친다 (보고 있는 폴더에 새 항목이 생겼을 수 있음)
            let views = ready.compactMap { $0.files }.map { WeakBox($0) }
            item.onComplete = { [weak item] in
                guard item?.resultPath != nil else { return }
                views.forEach { $0.value?.refresh() }
            }
            transfers.enqueue(item)
        }
        let names = list.count == 1 ? "‘\(list[0].name)’" : "\(list.count)개 항목"
        let whom = ready.count == 1 ? ready[0].displayName : "\(ready.count)개 패널"
        announce("\(names)을(를) \(whom)(으)로 보냅니다")
    }

    /// 한 패널로 보내기 (예전 API)
    func send(_ list: [RemoteFile], to target: TerminalPane, directory: String, conflict: ConflictPolicy, via manager: TransferManager? = nil) {
        send(list, to: [target], directory: directory, conflict: conflict, via: manager)
    }

    // MARK: 서버끼리 직접 보낼 때의 주소

    /// 보내는 서버에서 본 받는 서버의 주소. 고친 적이 있으면 그것, 없으면 세션의 user@host:port.
    /// (Mac 에서는 127.0.0.1 로 붙는 서버도 다른 서버에서는 다른 주소일 수 있어 고칠 수 있게 한다)
    static func directAddress(for p: SessionProfile) -> String {
        if let saved = UserDefaults.standard.dictionary(forKey: "relayDirectAddress")?[p.id.uuidString] as? String, !saved.isEmpty {
            return saved
        }
        return "\(p.username)@\(p.host)" + (p.port == 22 ? "" : ":\(p.port)")
    }

    static func setDirectAddress(_ address: String, for p: SessionProfile) {
        var d = UserDefaults.standard.dictionary(forKey: "relayDirectAddress") ?? [:]
        let t = address.trimmingCharacters(in: .whitespaces)
        let plain = "\(p.username)@\(p.host)" + (p.port == 22 ? "" : ":\(p.port)")
        if t.isEmpty || t == plain { d.removeValue(forKey: p.id.uuidString) } else { d[p.id.uuidString] = t }
        UserDefaults.standard.set(d, forKey: "relayDirectAddress")
    }

    func downloadChoosingFolder(_ list: [RemoteFile]) {
        let panel = NSOpenPanel()
        panel.title = "내려받을 폴더 선택"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: AppSettings.shared.downloadFolder)
        if panel.runModal() == .OK, let url = panel.url { download(list, to: url) }
    }

    func uploadChoosingFiles() {
        let panel = NSOpenPanel()
        panel.title = "올릴 파일 또는 폴더 선택"
        panel.message = "\(profile.displayName):\(path) 로 올립니다"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    static func uniqueURL(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for i in 2..<1000 {
            let name = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            let u = url.deletingLastPathComponent().appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return url
    }

    /// 파일 목록에서 끌기: 다른 패널(같은 앱)에는 ‘어느 패널의 어느 경로’만, Finder 에는 받아 둔 파일을 넘긴다
    func dragProvider(for file: RemoteFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = file.name
        RemoteFileDrag.current = pane?.id
        if let id = pane?.id, let data = try? JSONEncoder().encode(RemoteFileDrag(pane: id, path: file.path, isDirectory: file.isDirectory)) {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.moxaRemoteFile.identifier, visibility: .ownProcess) { done in
                done(data, nil)
                return nil
            }
        }
        if !file.isDirectory { Self.addFinderRepresentation(provider, file: file, client: transferClient) }
        return provider
    }

    /// Finder 로 끌어내기: 임시 폴더에 받아서 파일을 넘긴다 (전송 클라이언트를 이용해 블로킹)
    nonisolated private static func addFinderRepresentation(_ provider: NSItemProvider, file: RemoteFile, client: SFTPClient) {
        provider.registerFileRepresentation(forTypeIdentifier: "public.data", fileOptions: [], visibility: .all) { completion in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let local = dir.appendingPathComponent(file.name)
            Task {
                do {
                    try await client.run { c in try c.download(file.path, to: local, progress: { _ in }, cancelled: { false }) }
                    completion(local, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
    }

    // MARK: 원격 편집

    func edit(_ file: RemoteFile) {
        guard !file.isDirectory else { go(to: file.path); return }
        if let existing = editing.first(where: { $0.remotePath == file.path }) {
            existing.open()
            return
        }
        let session = RemoteEditSession(remotePath: file.path, client: transferClient, serverName: profile.displayName)
        session.onUploaded = { [weak self] in self?.refresh() }
        editing.append(session)
        session.start()
    }

    func stopEditing(_ s: RemoteEditSession) {
        s.stop()
        editing.removeAll { $0 === s }
    }

    func shutdown() {
        editing.forEach { $0.stop() }
        editing = []
        browseClient.disconnect()
        transferClient.disconnect()
    }
}

/// 원격 파일을 로컬 편집기로 열고, 저장할 때마다 서버로 다시 올린다.
@MainActor
final class RemoteEditSession: ObservableObject, Identifiable {
    let id = UUID()
    let remotePath: String
    let client: SFTPClient
    let serverName: String
    let localURL: URL
    var onUploaded: (() -> Void)?

    @Published private(set) var status = "내려받는 중…"
    private var timer: Timer?
    private var lastModified: Date?
    private var uploading = false

    init(remotePath: String, client: SFTPClient, serverName: String) {
        self.remotePath = remotePath
        self.client = client
        self.serverName = serverName
        let dir = AppPaths.editCache.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        localURL = dir.appendingPathComponent((remotePath as NSString).lastPathComponent)
    }

    var name: String { (remotePath as NSString).lastPathComponent }

    func start() {
        let remote = remotePath, local = localURL
        Task {
            do {
                try await client.run { c in try c.download(remote, to: local, progress: { _ in }, cancelled: { false }) }
                lastModified = modDate()
                status = "편집 중 — 저장하면 자동으로 올립니다"
                open()
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.check() }
                }
            } catch {
                status = "열기 실패: \(error.localizedDescription)"
            }
        }
    }

    func open() {
        // 연결된 앱이 없으면(확장자 없는 설정 파일 등) 텍스트 편집기로 연다
        if NSWorkspace.shared.urlForApplication(toOpen: localURL) != nil {
            NSWorkspace.shared.open(localURL)
        } else if let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([localURL], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func modDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate]) as? Date
    }

    private func check() {
        guard !uploading, let m = modDate(), m != lastModified else { return }
        lastModified = m
        uploading = true
        status = "올리는 중…"
        let remote = remotePath, local = localURL
        Task {
            do {
                try await client.run { c in
                    let mode = (try? c.stat(remote)).map { Int($0.permissions & 0o7777) } ?? 0o644
                    try c.upload(local, to: remote, mode: mode, progress: { _ in }, cancelled: { false })
                }
                let f = DateFormatter()
                f.timeStyle = .medium
                status = "\(f.string(from: Date())) 에 서버에 저장됨"
                announce("\(name) 서버에 저장됨")
                onUploaded?()
            } catch {
                status = "올리기 실패: \(error.localizedDescription)"
                announce("\(name) 올리기 실패")
            }
            uploading = false
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

/// ‘다른 패널로 보내기’ 메뉴의 한 줄
final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ v: T) { value = v }
}

struct SendTarget: Identifiable {
    let pane: TerminalPane
    /// 메뉴에서 묶어 보일 이름: ‘이 탭’, ‘탭 · 이름’, ‘다른 창 · 이름’
    let group: String
    var id: UUID { pane.id }

    /// 예: test-02 — /home/user02
    @MainActor var label: String {
        "\(pane.displayName) — \(FileBrowserModel.defaultDirectory(for: pane))"
    }
}

/// 파일 목록에서 끌어 온 항목 (같은 앱 안에서만 쓰는 끌기 자료)
struct RemoteFileDrag: Codable, Hashable {
    let pane: UUID
    let path: String
    let isDirectory: Bool

    /// 지금(마지막으로) 끌기 시작한 패널. 놓을 곳 안내에 쓴다 (같은 패널에는 놓지 않음).
    @MainActor static var current: UUID?

    /// 놓인 항목들에서 원격 파일 끌기 자료를 꺼낸다 (끝나면 메인 스레드에서 completion)
    static func load(_ providers: [NSItemProvider], completion: @escaping @MainActor ([RemoteFileDrag]) -> Void) {
        let type = UTType.moxaRemoteFile.identifier
        let group = DispatchGroup()
        let lock = NSLock()
        var result: [RemoteFileDrag] = []
        for p in providers where p.hasItemConformingToTypeIdentifier(type) {
            group.enter()
            p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                if let data, let d = try? JSONDecoder().decode(RemoteFileDrag.self, from: data) {
                    lock.withLock { result.append(d) }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let list = lock.withLock { result }
            MainActor.assumeIsolated { completion(list) }
        }
    }

    static func hasRemoteFiles(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { $0.hasItemConformingToTypeIdentifier(UTType.moxaRemoteFile.identifier) }
    }
}

extension UTType {
    /// MoxaTerm 파일 창에서 끈 원격 파일 (Info.plist 의 UTExportedTypeDeclarations)
    static let moxaRemoteFile = UTType(exportedAs: "com.moxaterm.remote-file", conformingTo: .data)
}

/// 받는 폴더 미리 보기 (보내기 확인 창)
enum DestinationCheck: Equatable {
    case checking
    case ready(directory: String, conflicts: [String])
    case missing(String)
    case failed(String)
}

extension FileBrowserModel {
    /// target 패널의 서버에서 받을 폴더가 있는지, 같은 이름이 있는지 본다 (목록용 연결 사용)
    static func checkDestination(_ target: TerminalPane, directory: String, names: [String]) async -> DestinationCheck {
        guard let client = target.files?.browseClient else { return .failed("SSH 패널이 아닙니다") }
        do {
            return try await client.run { c in
                let dir = try RelayEngine.resolve(directory, on: c)
                guard c.exists(dir), SFTPClient.isDir(try c.stat(dir)) else { return .missing(dir) }
                return .ready(directory: dir, conflicts: names.filter { c.lexists(RelayEngine.join(dir, $0)) })
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
