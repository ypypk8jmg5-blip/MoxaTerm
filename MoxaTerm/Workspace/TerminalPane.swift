import AppKit
import Darwin
import SwiftTerm
import SwiftUI

/// SwiftTerm 터미널 뷰 + MobaXterm 식 마우스 동작 (선택 시 복사, 우클릭 붙여넣기)
final class MoxaTerminalView: TerminalView {
    var onFocus: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu)?
    /// vim·top·less 처럼 전체 화면(대체 버퍼)을 쓰는 프로그램이 떠 있는가
    private(set) var isFullScreenProgram = false

    nonisolated override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        let alternate = source.isCurrentBufferAlternate
        DispatchQueue.main.async { [weak self] in self?.isFullScreenProgram = alternate }
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onFocus?()
        super.rightMouseDown(with: event)
    }

    /// 마우스 보고 모드(vim 등)가 아닐 때 우클릭이 여기로 온다.
    override func menu(for event: NSEvent) -> NSMenu? {
        let wantsMenu = event.modifierFlags.contains(.control) || !AppSettings.shared.rightClickPaste
        if !wantsMenu, event.type == .rightMouseDown {
            paste(self)
            return nil
        }
        return contextMenuProvider?()
    }
}

/// SwiftTerm LocalProcess 콜백을 메인 액터로 넘겨주는 어댑터
private final class LocalProcessAdapter: LocalProcessDelegate {
    weak var pane: TerminalPane?
    init(_ pane: TerminalPane) { self.pane = pane }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { pane?.handleClosed(exitStatus: exitCode) }
    }
    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated { pane?.handleFailed("\(error)") }
    }
    func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { pane?.handleIncoming(Data(slice)) }
    }
    func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            winsize(ws_row: UInt16(pane?.rows ?? 24), ws_col: UInt16(pane?.cols ?? 80), ws_xpixel: 0, ws_ypixel: 0)
        }
    }
}

/// 터미널 패널 하나 = 접속창 하나 (SSH 또는 로컬 셸)
@MainActor
final class TerminalPane: NSObject, ObservableObject, Identifiable {
    enum Status: Equatable {
        case idle, connecting, connected
        case disconnected(String)
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "대기"
            case .connecting: return "연결 중"
            case .connected: return "연결됨"
            case .disconnected: return "연결 끊김"
            case .failed: return "연결 실패"
            }
        }
        var symbol: String {
            switch self {
            case .idle: return "circle.dotted"
            case .connecting: return "arrow.triangle.2.circlepath"
            case .connected: return "checkmark.circle.fill"
            case .disconnected: return "bolt.horizontal.circle"
            case .failed: return "exclamationmark.triangle.fill"
            }
        }
        var isAlive: Bool { self == .connected || self == .connecting }
    }

    let id = UUID()
    @Published var profile: SessionProfile?
    @Published var title: String
    @Published private(set) var status: Status = .idle
    /// Terminator 식 브로드캐스트 그룹 (0..5, nil = 그룹 없음)
    @Published var group: Int?
    /// 터미널이 OSC 7 로 알려 준 현재 폴더
    @Published private(set) var remoteCwd: String?
    /// 작업 공간을 복원할 때 이 폴더에서 시작한다 (세션의 시작 폴더보다 우선)
    var restoreDirectory: String?
    @Published private(set) var cols = 80
    @Published private(set) var rows = 24

    let terminalView: MoxaTerminalView
    weak var workspace: Workspace?

    private var ssh: SSHShellConnection?
    private var local: LocalProcess?
    private var localAdapter: LocalProcessAdapter?
    private var log: FileHandle?
    private var pendingStartupCommands: [String] = []
    private var started = false
    /// 탭의 폴더 기록에 마지막으로 넣은 폴더 (같은 폴더를 거듭 넣지 않게)
    private var lastRecordedDirectory: String?
    /// 로컬 셸은 출력이 멎은 뒤 셸의 현재 폴더를 읽어 본다 (zsh/bash/fish 모두 같은 방법)
    private var directoryCheck: DispatchWorkItem?

    /// SFTP 브라우저 (SSH 패널에서 처음 열 때 만든다)
    private(set) lazy var files: FileBrowserModel? = profile.map { FileBrowserModel(pane: self, profile: $0) }

    var isLocal: Bool { profile == nil }
    var displayName: String { profile?.displayName ?? "로컬 셸" }
    var subtitle: String { profile?.address ?? (ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") }

    init(profile: SessionProfile?) {
        self.profile = profile
        self.title = profile?.displayName ?? "로컬 셸"
        var options = TerminalOptions.default
        options.scrollback = AppSettings.shared.scrollback
        options.screenReaderMode = NSWorkspace.shared.isVoiceOverEnabled
        terminalView = MoxaTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), font: nil, options: options)
        super.init()
        terminalView.terminalDelegate = self
        terminalView.optionAsMetaKey = true
        terminalView.onFocus = { [weak self] in
            guard let self else { return }
            self.workspace?.focus(self, makeFirstResponder: false)
        }
        terminalView.contextMenuProvider = { [weak self] in self?.makeContextMenu() ?? NSMenu() }
        applyAppearance()
        updateAccessibility()
    }

    func applyAppearance() {
        let s = AppSettings.shared
        terminalView.font = s.terminalFont
        s.theme.apply(to: terminalView)
    }

    private func updateAccessibility() {
        terminalView.setAccessibilityLabel("터미널 \(displayName), \(status.label)")
    }

    // MARK: - 시작 / 종료

    /// 뷰가 화면에 배치된 뒤 호출 (크기를 알아야 pty 크기를 정할 수 있음)
    func startIfNeeded() {
        guard !started else { return }
        started = true
        connect()
    }

    func connect() {
        if let profile {
            connectSSH(profile)
        } else {
            startLocal()
        }
    }

    private var localStartDirectory: String {
        var isDir: ObjCBool = false
        if let d = restoreDirectory, FileManager.default.fileExists(atPath: d, isDirectory: &isDir), isDir.boolValue {
            return d
        }
        return NSHomeDirectory()
    }

    /// 지금 작업 폴더. 로컬 셸은 셸 프로세스에서 직접 읽고, SSH 는 폴더 따라가기(OSC 7)로 알려진 값을 쓴다.
    var currentDirectory: String? {
        if isLocal {
            guard let pid = local?.shellPid, pid > 0 else { return nil }
            var info = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
            return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
        }
        return remoteCwd
    }

    private func startLocal() {
        let adapter = LocalProcessAdapter(self)
        localAdapter = adapter
        let proc = LocalProcess(delegate: adapter, dispatchQueue: .main)
        local = proc
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "MoxaTerm"
        if env["LANG"] == nil { env["LANG"] = "ko_KR.UTF-8" }
        proc.startProcess(executable: shell, args: [], environment: env.map { "\($0.key)=\($0.value)" },
                          execName: "-" + (shell as NSString).lastPathComponent,
                          currentDirectory: localStartDirectory)
        setStatus(.connected)
    }

    private func connectSSH(_ profile: SessionProfile) {
        setStatus(.connecting)
        terminalView.feed(text: "\u{1b}[2m\(profile.address) 에 연결하는 중…\u{1b}[0m\r\n")
        let requireTouchID = AppSettings.shared.requireTouchID
        let conn = SSHShellConnection(
            config: profile.connectConfig,
            interaction: PromptCenter.interaction(for: profile.id, persist: !profile.isTemporary, owner: workspace?.id),
            cols: cols, rows: rows, keepAlive: AppSettings.shared.keepAliveSeconds)
        conn.onData = { [weak self] data in self?.handleIncoming(data) }
        conn.onState = { [weak self] state in self?.handleSSHState(state) }
        conn.onNotice = { [weak self] message in
            self?.terminalView.feed(text: "\r\n\u{1b}[33m⚠ \(message)\u{1b}[0m\r\n")
            announce(message)
        }
        ssh = conn
        // 접속 직후 순서: 시작 폴더 → 폴더 따라가기 연동 → 접속 후 스크립트 → (작업 공간 복원이면) 저장 당시 폴더
        pendingStartupCommands = []
        if !profile.startDirectory.isEmpty {
            pendingStartupCommands.append(" cd \(Self.shellQuote(profile.startDirectory))")
        }
        if profile.followTerminalFolder {
            pendingStartupCommands.append(Self.folderTrackingSnippet)
        }
        pendingStartupCommands += ScriptStore.shared.commands(for: profile)
        if let dir = restoreDirectory, !dir.isEmpty, dir != profile.startDirectory {
            pendingStartupCommands.append(" cd \(Self.shellQuote(dir))")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            PromptCenter.loadStoredSecrets(for: profile, requireTouchID: requireTouchID)
            conn.start()
        }
        openLogIfNeeded()
    }

    private func handleSSHState(_ state: SSHShellConnection.State) {
        switch state {
        case .connecting:
            setStatus(.connecting)
        case .connected:
            setStatus(.connected)
            if let p = profile, !p.isTemporary { workspace?.store.markConnected(p.id) }
            if !pendingStartupCommands.isEmpty {
                let cmds = pendingStartupCommands
                pendingStartupCommands = []
                // 로그인 메시지와 프롬프트가 나온 뒤 보낸다
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    for c in cmds { self?.sendRaw(Data((c + "\r").utf8)) }
                }
            }
            workspace?.paneDidConnect(self)
        case .closed(let code):
            handleClosed(exitStatus: code)
        case .failed(let msg):
            handleFailed(msg)
        }
    }

    func handleClosed(exitStatus: Int32?) {
        ssh = nil
        local = nil
        let msg = exitStatus.map { "종료 코드 \($0)" } ?? "연결 종료"
        terminalView.feed(text: "\r\n\u{1b}[7m [\(msg)] Enter 또는 R 키: 다시 연결 · ⌘W: 닫기 \u{1b}[0m\r\n")
        setStatus(.disconnected(msg))
        closeLog()
    }

    func handleFailed(_ message: String) {
        ssh = nil
        local = nil
        terminalView.feed(text: "\r\n\u{1b}[31m✖ \(message)\u{1b}[0m\r\n\u{1b}[7m Enter 또는 R 키: 다시 시도 · ⌘W: 닫기 \u{1b}[0m\r\n")
        setStatus(.failed(message))
        closeLog()
    }

    func reconnect() {
        guard !status.isAlive else { return }
        terminalView.feed(text: "\r\n")
        connect()
    }

    func disconnect() {
        ssh?.close()
        local?.terminate()
        ssh = nil
        local = nil
        files?.shutdown()
        closeLog()
    }

    private func setStatus(_ s: Status) {
        guard s != status else { return }
        status = s
        updateAccessibility()
        switch s {
        case .connected: announce("\(displayName) 연결됨")
        case .disconnected: announce("\(displayName) 연결 끊김")
        case .failed(let m): announce("\(displayName) 연결 실패. \(m)")
        default: break
        }
        workspace?.objectWillChange.send()
    }

    // MARK: - 데이터

    func handleIncoming(_ data: Data) {
        terminalView.feed(byteArray: ArraySlice([UInt8](data)))
        log?.write(data)
        if isLocal { scheduleDirectoryCheck() }
    }

    // MARK: - 이동한 폴더 기록 (탭이 함께 씀)

    /// 이 패널의 폴더가 어디의 것인가: 로컬이면 "이 Mac", SSH 면 user@host
    var origin: String { profile?.address ?? "이 Mac" }

    private func scheduleDirectoryCheck() {
        directoryCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let dir = self.currentDirectory else { return }
            self.noteDirectory(dir)
        }
        directoryCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func noteDirectory(_ path: String) {
        guard !path.isEmpty, path != lastRecordedDirectory else { return }
        lastRecordedDirectory = path
        workspace?.tab(of: self)?.recordDirectory(path, origin: origin)
    }

    /// 셸이 아닌 프로그램이 앞에서 돌고 있는가. 로컬은 프로세스로 정확히 알고,
    /// SSH 는 vim·top 처럼 전체 화면(대체 버퍼)을 쓰는 것만 알 수 있다.
    var isRunningProgram: Bool {
        if terminalView.isFullScreenProgram { return true }
        guard let local, local.childfd >= 0, local.shellPid > 0 else { return false }
        let fg = tcgetpgrp(local.childfd)
        return fg > 0 && fg != local.shellPid
    }

    /// 이 패널을 그 폴더로 옮긴다: 입력 중이던 줄을 지우고 cd. 프로그램이 돌고 있으면 보내지 않고 false.
    @discardableResult
    func changeDirectory(to path: String) -> Bool {
        guard status == .connected, !isRunningProgram else { return false }
        // ^U 로 입력 중이던 줄을 지우고, 앞의 공백은 셸 히스토리에 남지 않게 하기 위함
        sendText("\u{15} cd -- \(Self.shellQuote(path))\r")
        announce("\(displayName): \((path as NSString).lastPathComponent) 폴더로 이동")
        return true
    }

    /// 사용자가 입력한 값을 이 패널의 서버로 보낸다 (브로드캐스트와 무관)
    /// 저장된 스크립트를 지금 이 패널에서 실행한다 (접속되어 있을 때)
    func runScript(_ script: StartupScript) {
        guard status.isAlive else { return }
        for c in StartupScript.commands(from: script.body) { sendRaw(Data((c + "\r").utf8)) }
        announce("\(displayName)에서 \(script.name) 실행")
    }

    func sendRaw(_ data: Data) {
        if let ssh {
            ssh.send(data)
        } else if let local {
            local.send(data: ArraySlice([UInt8](data)))
        }
    }

    func sendText(_ text: String) { sendRaw(Data(text.utf8)) }

    // MARK: - 로그

    private func openLogIfNeeded() {
        guard let p = profile, p.logOutput, log == nil else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let safe = p.displayName.replacingOccurrences(of: "/", with: "_")
        let url = AppPaths.logs.appendingPathComponent("\(safe)_\(fmt.string(from: Date())).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        log = try? FileHandle(forWritingTo: url)
    }

    private func closeLog() {
        try? log?.close()
        log = nil
    }

    // MARK: - 폴더 따라가기

    /// bash/zsh 프롬프트마다 OSC 7 로 현재 폴더를 알려 주게 한다. 앞의 공백은 히스토리에 남지 않게 하기 위함.
    static let folderTrackingSnippet =
        #" __mx7(){ printf '\033]7;file://%s%s\007' "${HOSTNAME:-$HOST}" "$PWD"; }; if [ -n "$ZSH_VERSION" ]; then precmd_functions+=(__mx7); else PROMPT_COMMAND="__mx7${PROMPT_COMMAND:+;$PROMPT_COMMAND}"; fi; clear; __mx7"#

    func installFolderTracking() {
        guard status == .connected, !isLocal else { return }
        sendText(Self.folderTrackingSnippet + "\r")
    }

    static func shellQuote(_ s: String) -> String {
        if s == "~" { return "~" }
        if s.hasPrefix("~/") { return "~/" + shellQuote(String(s.dropFirst(2))) }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 메뉴

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        func item(_ title: String, _ action: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, action: action)
            menu.addItem(i)
        }
        item("복사") { [weak self] in self?.terminalView.copy(self as Any) }
        item("붙여넣기") { [weak self] in self?.terminalView.paste(self as Any) }
        item("모두 선택") { [weak self] in self?.terminalView.selectAll(nil) }
        menu.addItem(.separator())
        item("오른쪽으로 분할") { [weak self] in self.map { $0.workspace?.split($0, axis: .horizontal) } }
        item("아래로 분할") { [weak self] in self.map { $0.workspace?.split($0, axis: .vertical) } }
        item("패널 최대화/복원") { [weak self] in self.map { $0.workspace?.toggleZoom($0) } }
        if (workspace?.tab(of: self)?.panes.count ?? 0) > 1 {
            item("새 탭으로 떼기") { [weak self] in self.map { $0.workspace?.breakOutPane($0) } }
        }
        menu.addItem(.separator())
        let groupMenu = NSMenu()
        for g in [nil] + (0..<BroadcastGroup.count).map(Optional.some) {
            let i = ClosureMenuItem(title: BroadcastGroup.name(g)) { [weak self] in self?.group = g; self?.workspace?.objectWillChange.send() }
            i.state = group == g ? .on : .off
            groupMenu.addItem(i)
        }
        let groupItem = NSMenuItem(title: "브로드캐스트 그룹", action: nil, keyEquivalent: "")
        groupItem.submenu = groupMenu
        menu.addItem(groupItem)
        let scripts = ScriptStore.shared.scripts
        if status.isAlive, !scripts.isEmpty {
            let scriptMenu = NSMenu()
            for sc in scripts {
                scriptMenu.addItem(ClosureMenuItem(title: sc.name) { [weak self] in self?.runScript(sc) })
            }
            let scriptItem = NSMenuItem(title: "스크립트 실행", action: nil, keyEquivalent: "")
            scriptItem.submenu = scriptMenu
            menu.addItem(scriptItem)
        }
        if !status.isAlive {
            item("다시 연결") { [weak self] in self?.reconnect() }
        }
        menu.addItem(.separator())
        item("패널 닫기") { [weak self] in self.map { $0.workspace?.close($0) } }
        return menu
    }
}

// MARK: - TerminalViewDelegate

extension TerminalPane: TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        cols = newCols
        rows = newRows
        ssh?.resize(cols: newCols, rows: newRows)
        if let local {
            var ws = winsize(ws_row: UInt16(newRows), ws_col: UInt16(newCols), ws_xpixel: 0, ws_ypixel: 0)
            local.updateWindowSize(&ws)
        }
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        self.title = title.isEmpty ? displayName : title
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory else { return }
        // file://host/path 또는 /path
        var path = directory
        if let url = URL(string: directory), url.scheme == "file" {
            path = url.path
        }
        remoteCwd = path.removingPercentEncoding ?? path
        files?.terminalFolderChanged(remoteCwd!)
        noteDirectory(remoteCwd!)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // 끊긴 패널에서 Enter / R → 다시 연결
        if !status.isAlive {
            if data.count == 1, [13, 114, 82].contains(data.first!) { reconnect() }
            return
        }
        workspace?.route(from: self, data: Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let s = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func selectionFinished(source: TerminalView) {
        guard AppSettings.shared.copyOnSelect, let s = source.getSelection(), !s.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
    }

    func bell(source: TerminalView) {
        NSSound.beep()
    }
}

/// 클로저로 동작하는 메뉴 항목
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// Terminator 식 브로드캐스트 그룹. 색 + 번호를 같이 보여 준다 (색맹 사용자 배려).
enum BroadcastGroup {
    static let count = 6
    static let colors: [SwiftUI.Color] = [.red, .orange, .green, .blue, .purple, .pink]
    static let colorNames = ["빨강", "주황", "초록", "파랑", "보라", "분홍"]
    static func name(_ g: Int?) -> String {
        guard let g else { return "그룹 없음" }
        return "그룹 \(g + 1) (\(colorNames[g]))"
    }
}
