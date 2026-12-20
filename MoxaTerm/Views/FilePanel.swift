import SwiftUI
import UniformTypeIdentifiers

/// 사이드바 '파일' 탭: 선택한 SSH 패널의 서버 파일을 보여 준다 (MobaXterm 의 SFTP 사이드바)
struct FilePanelContainer: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        VStack(spacing: 0) {
            if let pane = workspace.focusedPane, let model = pane.files {
                FilePanel(model: model, pane: pane)
                    .id(pane.id)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "folder.badge.questionmark").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("SSH 패널을 선택하면\n그 서버의 파일이 여기에 보입니다.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            }
            TransferListView()
        }
    }
}

struct FilePanel: View {
    @ObservedObject var model: FileBrowserModel
    @ObservedObject var pane: TerminalPane
    @ObservedObject var settings = AppSettings.shared
    @EnvironmentObject var workspace: Workspace
    @Environment(\.uiScale) private var scale
    @State private var selection: Set<RemoteFile.ID> = []
    @State private var pathText = ""
    @State private var dropTargeted = false
    @State private var sortOrder = [KeyPathComparator(\RemoteFile.name, comparator: .localizedStandard)]

    // 입력 창
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: RemoteFile?
    @State private var renameText = ""
    @State private var chmodTargets: [RemoteFile] = []
    @State private var chmodText = ""
    @State private var deleteTargets: [RemoteFile] = []

    private var selectedFiles: [RemoteFile] { model.files.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                table
                if model.loading && model.files.isEmpty {
                    ProgressView("불러오는 중…")
                }
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .overlay(Text(dropHint).padding(8).background(.regularMaterial, in: Capsule()))
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            // Finder 의 파일은 올리고, 다른 패널의 파일 창에서 끈 원격 파일은 이 폴더로 보낸다
            .onDrop(of: [.moxaRemoteFile, .fileURL], isTargeted: $dropTargeted) { providers in
                if RemoteFileDrag.hasRemoteFiles(providers) {
                    RemoteFileDrag.load(providers) { drags in
                        guard let first = drags.first, first.pane != pane.id else { return }
                        workspace.requestSend(drags, to: pane, directory: model.path)
                    }
                    return true
                }
                loadFileURLs(providers) { urls in if !urls.isEmpty { model.upload(urls) } }
                return true
            }

            if let err = model.errorMessage {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.caption).textSelection(.enabled)
                    Spacer()
                    Button { model.errorMessage = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("오류 메시지 닫기")
                }
                .padding(8)
                .background(Color.orange.opacity(0.12))
            }
            if !model.editing.isEmpty {
                editingList
            }
        }
        .onAppear {
            model.startIfNeeded()
            pathText = model.path
        }
        .onChange(of: model.path) { _, p in pathText = p; selection = [] }
        .onChange(of: workspace.sendSelectionTick) { _, _ in
            guard pane === workspace.focusedPane else { return }
            if selectedFiles.isEmpty {
                model.errorMessage = "보낼 파일이나 폴더를 파일 목록에서 먼저 고르세요."
                announce("보낼 파일을 먼저 고르세요")
            } else {
                openSend(selectedFiles)
            }
        }
        .alert("새 폴더", isPresented: $showNewFolder) {
            TextField("폴더 이름", text: $newFolderName)
            Button("만들기") { model.makeFolder(newFolderName); newFolderName = "" }
            Button("취소", role: .cancel) { newFolderName = "" }
        }
        .alert("이름 바꾸기", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("새 이름", text: $renameText)
            Button("바꾸기") { if let f = renameTarget { model.rename(f, to: renameText) }; renameTarget = nil }
            Button("취소", role: .cancel) { renameTarget = nil }
        }
        .alert("권한 바꾸기 (8진수, 예: 755)", isPresented: Binding(get: { !chmodTargets.isEmpty }, set: { if !$0 { chmodTargets = [] } })) {
            TextField("755", text: $chmodText)
            Button("적용") {
                if let mode = UInt32(chmodText, radix: 8), mode <= 0o7777 { model.chmod(chmodTargets, mode: mode) }
                chmodTargets = []
            }
            Button("취소", role: .cancel) { chmodTargets = [] }
        }
        .confirmationDialog(deleteTargets.count == 1 ? "‘\(deleteTargets.first?.name ?? "")’을(를) 서버에서 삭제할까요?" : "\(deleteTargets.count)개 항목을 서버에서 삭제할까요?",
                            isPresented: Binding(get: { !deleteTargets.isEmpty }, set: { if !$0 { deleteTargets = [] } })) {
            Button("삭제 (되돌릴 수 없음)", role: .destructive) { model.delete(deleteTargets); deleteTargets = [] }
            Button("취소", role: .cancel) { deleteTargets = [] }
        } message: {
            Text("폴더는 안의 내용까지 모두 지워집니다.")
        }
    }

    // MARK: 머리말

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "server.rack").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(model.profile.displayName).font(.headline).lineLimit(1)
                Spacer()
                if model.loading { ProgressView().controlSize(.small).accessibilityLabel("불러오는 중") }
            }
            HStack(spacing: 4) {
                TextField("경로", text: $pathText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { model.go(to: pathText) }
                    .accessibilityLabel("현재 경로")
                    .accessibilityHint("경로를 입력하고 Return 으로 이동")
            }
            HStack(spacing: 2) {
                ToolButton("chevron.backward", "뒤로") { model.back() }.disabled(!model.canGoBack)
                ToolButton("arrow.up", "상위 폴더") { model.up() }
                ToolButton("house", "홈 폴더") { model.home() }
                ToolButton("arrow.clockwise", "새로 고침") { model.refresh() }
                Divider().frame(height: 16)
                ToolButton("folder.badge.plus", "새 폴더") { showNewFolder = true }
                ToolButton("square.and.arrow.up", "올리기 (파일 선택)") { model.uploadChoosingFiles() }
                ToolButton("square.and.arrow.down", "선택 항목 내려받기 (다운로드 폴더)") { model.download(selectedFiles) }
                    .disabled(selection.isEmpty)
                ToolButton("arrow.left.arrow.right", "선택 항목을 다른 패널로 보내기… (⌘⌥T)") { openSend(selectedFiles) }
                    .disabled(selection.isEmpty)
                Spacer()
                Toggle(isOn: Binding(get: { model.followTerminal }, set: { on in
                    model.followTerminal = on
                    if on { model.syncToTerminal() }
                })) {
                    Image(systemName: "link").font(.system(size: 13 * scale))
                        .frame(width: 22 * scale, height: 22 * scale)
                        .contentShape(Rectangle())
                }
                .toggleStyle(.button)
                .help("터미널의 현재 폴더 따라가기 (처음 켤 때 셸에 연동 코드를 넣습니다)")
                .accessibilityLabel("터미널 폴더 따라가기")
                Menu {
                    Button("터미널을 이 폴더로 이동 (cd)") { model.terminalCdHere() }
                    Button("터미널의 현재 폴더로 이동") { model.syncToTerminal() }
                    Divider()
                    Toggle("숨김 파일 보기", isOn: $settings.showHiddenFiles)
                    Button("경로 복사") { copy(model.path) }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 13 * scale))
                        .accessibilityLabel("파일 패널 메뉴")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26 * scale)
                .help("파일 패널 메뉴")
                .accessibilityLabel("파일 패널 메뉴")
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
    }

    // MARK: 표

    private var table: some View {
        Table(of: RemoteFile.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("이름", value: \.name, comparator: .localizedStandard) { f in
                HStack(spacing: 6) {
                    Image(systemName: f.isDirectory ? "folder.fill" : (f.isSymlink ? "link" : icon(for: f.name)))
                        .foregroundStyle(f.isDirectory ? Color.blue : Color.secondary)
                        .accessibilityHidden(true)
                    Text(f.name).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(f.isDirectory ? "폴더" : "파일") \(f.name)")
            }
            .width(min: 120, ideal: 180)
            TableColumn("크기", value: \.size) { f in
                Text(f.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 50, ideal: 70)
            TableColumn("수정일", value: \.sortDate) { f in
                Text(f.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "")
                    .foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 120)
            TableColumn("권한") { f in
                Text(f.permissionString).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 80)
        } rows: {
            ForEach(sortedFiles) { f in
                // 다른 패널(터미널 화면이나 다른 창의 파일 창)로 끌어 보낼 수 있다. 파일은 Finder 로도 끌어낼 수 있다.
                TableRow(f).itemProvider { model.dragProvider(for: f) }
            }
        }
        .contextMenu(forSelectionType: RemoteFile.ID.self) { ids in
            contextMenu(ids)
        } primaryAction: { ids in
            guard ids.count == 1, let f = model.files.first(where: { ids.contains($0.id) }) else { return }
            if f.isDirectory { model.go(to: f.path) } else { model.edit(f) }
        }
        // 표(NSTableView)는 키 입력을 직접 먹으므로 onKeyPress 로는 Delete 가 오지 않는다.
        // onDeleteCommand 는 Delete 키와 편집 › 삭제 메뉴 모두에 반응한다.
        .onDeleteCommand {
            guard !selection.isEmpty else { return }
            deleteTargets = selectedFiles
        }
        .accessibilityLabel("\(model.path) 의 파일 목록")
        .accessibilityHint("Return 또는 두 번 클릭: 폴더는 열고, 파일은 편집기로 엽니다")
    }

    private var sortedFiles: [RemoteFile] {
        let list = model.visibleFiles
        let dirs = list.filter(\.isDirectory).sorted(using: sortOrder)
        let files = list.filter { !$0.isDirectory }.sorted(using: sortOrder)
        return dirs + files
    }

    /// 도구 단추: 받는 패널은 확인 창에서 고른다 (처음엔 이 탭의 첫 패널)
    private func openSend(_ list: [RemoteFile]) {
        guard !list.isEmpty else { return }
        guard let first = model.sendTargets().first else {
            model.errorMessage = "보낼 수 있는 다른 SSH 패널이 없습니다. 패널을 나누거나 다른 서버에 접속하세요."
            return
        }
        workspace.sendRequest = SendRequest(source: model, files: list, target: first.pane)
    }

    private var dropHint: String {
        if RemoteFileDrag.current == pane.id { return "같은 패널의 파일입니다" }
        return "여기에 놓기 → \(model.profile.displayName):\(model.path)"
    }

    /// 다른 패널로 보내기 ▸ (이 탭 / 다른 탭 / 다른 창으로 묶어 보인다)
    @ViewBuilder
    private func sendMenu(_ list: [RemoteFile]) -> some View {
        let targets = model.sendTargets()
        Menu("다른 패널로 보내기") {
            if targets.isEmpty {
                Text("보낼 수 있는 다른 SSH 패널이 없습니다")
            } else {
                let bgroups = SendGroup.groups(in: targets)
                if !bgroups.isEmpty {
                    Section("브로드캐스트 그룹 전체") {
                        ForEach(bgroups) { g in
                            Button("\(g.title) — 패널 \(g.panes.count)개") {
                                workspace.sendRequest = SendRequest(source: model, files: list, targets: g.panes)
                            }
                        }
                    }
                }
                let groups = targets.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
                ForEach(groups, id: \.self) { g in
                    Section(g) {
                        ForEach(targets.filter { $0.group == g }) { t in
                            Button(t.label) { workspace.sendRequest = SendRequest(source: model, files: list, target: t.pane) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func contextMenu(_ ids: Set<RemoteFile.ID>) -> some View {
        let list = model.files.filter { ids.contains($0.id) }
        if list.count == 1, let f = list.first {
            if f.isDirectory {
                Button("열기") { model.go(to: f.path) }
            } else {
                Button("편집기로 열기 (저장하면 자동 업로드)") { model.edit(f) }
            }
        }
        if !list.isEmpty {
            Button("다운로드 폴더로 내려받기") { model.download(list) }
            Button("다른 곳에 내려받기…") { model.downloadChoosingFolder(list) }
            sendMenu(list)
            Divider()
            if list.count == 1, let f = list.first {
                Button("이름 바꾸기…") { renameText = f.name; renameTarget = f }
            }
            Button("권한 바꾸기…") {
                chmodText = String(list[0].permissions & 0o777, radix: 8)
                chmodTargets = list
            }
            Button("경로 복사") { copy(list.map(\.path).joined(separator: "\n")) }
            Divider()
            Button("삭제…", role: .destructive) { deleteTargets = list }
        } else {
            Button("새 폴더…") { showNewFolder = true }
            Button("여기에 올리기…") { model.uploadChoosingFiles() }
            Button("새로 고침") { model.refresh() }
        }
    }

    private var editingList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("편집 중인 파일").font(.caption.bold()).foregroundStyle(.secondary)
            ForEach(model.editing) { s in
                EditingRow(session: s) { model.stopEditing(s) }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08))
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private func icon(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "txt", "md", "log", "conf", "cfg", "ini", "yml", "yaml", "json", "xml": return "doc.text"
        case "sh", "py", "js", "ts", "go", "rs", "c", "h", "java", "rb", "php", "swift": return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "gif", "svg", "webp": return "photo"
        case "zip", "gz", "tgz", "tar", "bz2", "xz", "7z": return "archivebox"
        default: return "doc"
        }
    }
}

struct EditingRow: View {
    @ObservedObject var session: RemoteEditSession
    let stop: () -> Void
    var body: some View {
        HStack {
            Image(systemName: "pencil").accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(session.name).font(.caption)
                Text(session.status).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("열기") { session.open() }.controlSize(.small)
            Button("그만") { stop() }.controlSize(.small)
                .help("자동 업로드 멈추기")
        }
        .accessibilityElement(children: .combine)
    }
}

struct ToolButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    init(_ symbol: String, _ label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }
    @Environment(\.uiScale) private var scale
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13 * scale))
                .frame(width: 22 * scale, height: 22 * scale)
                .contentShape(Rectangle())
        }
            .help(label)
            .accessibilityLabel(label)
    }
}

extension RemoteFile {
    var sortDate: Date { modified ?? .distantPast }
}

// MARK: - 전송 목록

struct TransferListView: View {
    @EnvironmentObject var transfers: TransferManager

    var body: some View {
        if !transfers.items.isEmpty {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Text("전송 (\(transfers.activeCount)건 진행 중)").font(.caption.bold())
                    Spacer()
                    Button("완료 항목 지우기") { transfers.clearFinished() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(transfers.items.reversed()) { item in
                            TransferRow(item: item)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 180)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("파일 전송 목록")
        }
    }
}

struct TransferRow: View {
    @ObservedObject var item: TransferItem
    @EnvironmentObject var transfers: TransferManager

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Image(systemName: directionSymbol)
                    .foregroundStyle(directionColor)
                    .accessibilityLabel(directionLabel)
                Text(item.name).font(.caption).lineLimit(1)
                Spacer()
                Text(methodBadge)
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                    .foregroundStyle(.secondary)
                    .help(item.relay == nil ? "전송 방식: \(item.method.label)" : "서버에서 서버로 보내는 길: \(methodBadge)")
                    .accessibilityLabel(item.relay == nil ? "전송 방식 \(item.method.label)" : "보내는 길 \(methodBadge)")
                switch item.state {
                case .queued, .running:
                    Button { item.cancel(); transfers.objectWillChange.send() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                        .help("취소")
                        .accessibilityLabel("\(item.name) 전송 취소")
                case .done:
                    if item.direction == .download, let url = item.localURL {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.borderless)
                            .help("Finder 에서 보기")
                            .accessibilityLabel("Finder 에서 보기")
                    }
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("완료")
                case .failed, .cancelled:
                    Button("다시") { transfers.retry(item) }.controlSize(.mini)
                }
            }
            if item.state == .running || item.state == .queued {
                ProgressView(value: item.fraction)
                    .accessibilityLabel("\(item.name) 진행률")
                    .accessibilityValue("\(Int(item.fraction * 100))퍼센트")
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            ForEach(Array(item.results.enumerated()), id: \.offset) { _, r in
                Label("\(r.server): \(r.text)", systemImage: r.ok ? "checkmark" : "xmark")
                    .font(.caption2)
                    .foregroundStyle(r.ok ? Color.secondary : Color.red)
                    .lineLimit(1)
                    .help("\(r.server): \(r.text)")
            }
            if let n = item.notice {
                // 잘 된 일(비교 일치, 직접·병렬로 보냄)은 초록, 바뀌거나 안 된 일은 주황
                ForEach(Array(n.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    let good = Self.isGoodNews(String(line))
                    Label(String(line), systemImage: good ? "checkmark.seal" : "info.circle")
                        .font(.caption2)
                        .foregroundStyle(good ? Color.green : Color.orange)
                        .lineLimit(3)
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor)))
    }

    static func isGoodNews(_ line: String) -> Bool {
        ["sha256 일치", "서버끼리 직접 보냈습니다", "쌍으로 나눠 보냈습니다", "바로 복사했습니다"].contains { line.contains($0) }
    }

    private var methodBadge: String {
        if let r = item.relay {
            if let v = item.via { return item.relays.count > 1 ? "\(v) ×\(item.relays.count)대" : v }
            if item.relays.count > 1 { return "동시 \(item.relays.count)대" }
            if r.sameServer { return "같은 서버" }
            if r.directAddress != nil { return "직접→중계" }
            return item.options.streams > 1 ? "중계·병렬×\(item.options.streams)" : "중계"
        }
        return item.method == .parallel ? "병렬×\(item.streams)" : item.method.shortLabel
    }

    private var directionSymbol: String {
        switch item.direction {
        case .upload: return "arrow.up.circle"
        case .download: return "arrow.down.circle"
        case .relay: return "arrow.left.arrow.right.circle"
        }
    }
    private var directionColor: Color {
        switch item.direction {
        case .upload: return .blue
        case .download: return .green
        case .relay: return .purple
        }
    }
    private var directionLabel: String {
        switch item.direction {
        case .upload: return "올리기"
        case .download: return "내려받기"
        case .relay: return "다른 서버로 보내기, \(item.route)"
        }
    }

    private var detail: String {
        let done = ByteCountFormatter.string(fromByteCount: item.doneBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
        switch item.state {
        case .queued: return "대기 중 · \(item.route)"
        case .running:
            return "\(done) / \(total) · \(item.speedText)" + (item.relay != nil ? " · \(item.route)" : "")
                + (item.currentFile.isEmpty ? "" : " · \(item.currentFile)")
        case .done:
            if item.skipped { return "건너뜀 · 같은 이름이 있음 · \(item.route)" }
            var size = item.totalBytes > 0 ? "\(total) " : ""
            if item.relays.count > 1, item.totalBytes > 0 {
                let each = ByteCountFormatter.string(fromByteCount: item.totalBytes / Int64(item.relays.count), countStyle: .file)
                size = "\(each) × \(item.relays.count)대 "
            }
            if let made = item.resultPath, item.relays.count <= 1 { return "\(size)완료 · \(item.route):\(made)" }
            return "\(size)완료 · \(item.route)"
        case .failed(let m): return "실패: \(m)"
        case .cancelled: return "취소됨"
        }
    }
}

/// Finder 에서 끌어 온 파일들의 주소 (끝나면 메인 스레드에서 completion)
func loadFileURLs(_ providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
    let group = DispatchGroup()
    let lock = NSLock()
    var urls: [URL] = []
    for p in providers where p.canLoadObject(ofClass: URL.self) {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let url, url.isFileURL { lock.withLock { urls.append(url) } }
            group.leave()
        }
    }
    group.notify(queue: .main) {
        let list = lock.withLock { urls }
        MainActor.assumeIsolated { completion(list) }
    }
}

/// 다른 패널로 보낼 파일과 받을 패널(들)
struct SendRequest: Identifiable {
    let id = UUID()
    let source: FileBrowserModel
    let files: [RemoteFile]
    /// 처음에 골라 둘 받는 패널들 (그룹 전체로 보내면 여러 개)
    let targets: [TerminalPane]
    /// 받을 폴더를 정해서 연 경우 (파일 창에 놓기). 없으면 받는 패널의 현재 폴더.
    var directory: String? = nil

    var target: TerminalPane { targets[0] }

    init(source: FileBrowserModel, files: [RemoteFile], target: TerminalPane, directory: String? = nil) {
        self.init(source: source, files: files, targets: [target], directory: directory)
    }

    init(source: FileBrowserModel, files: [RemoteFile], targets: [TerminalPane], directory: String? = nil) {
        self.source = source
        self.files = files
        self.targets = targets
        self.directory = directory
    }
}

/// 받는 패널 묶음: 브로드캐스트 그룹 (같은 탭 안 같은 색)
struct SendGroup: Identifiable {
    let id: String
    let title: String
    let panes: [TerminalPane]

    /// targets 에서 같은 탭·같은 그룹인 패널끼리 묶는다 (2개 이상인 것만)
    @MainActor static func groups(in targets: [SendTarget]) -> [SendGroup] {
        var order: [String] = []
        var map: [String: (title: String, panes: [TerminalPane])] = [:]
        for t in targets {
            guard let g = t.pane.group else { continue }
            let key = "\(t.group)|\(g)"
            if map[key] == nil {
                order.append(key)
                map[key] = ("\(BroadcastGroup.name(g)) · \(t.group)", [])
            }
            map[key]!.panes.append(t.pane)
        }
        return order.compactMap { k in
            guard let v = map[k], v.panes.count >= 2 else { return nil }
            return SendGroup(id: k, title: v.title, panes: v.panes)
        }
    }
}

/// 보내기 전 확인: 무엇을 어디로 보내는지 보여 주고, 받는 패널(여러 개 가능)·폴더·같은 이름 처리·전송 선택지를 고른다.
/// 받을 폴더가 있는지, 같은 이름이 있는지를 받는 서버마다 미리 확인해 보여 준다.
struct SendToPaneSheet: View {
    let request: SendRequest
    /// 전송 목록을 둘 곳 (확인 창을 띄운 창)
    let transfers: TransferManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("relayConflictPolicy") private var conflict: ConflictPolicy = .rename
    @AppStorage("relayVerify") private var verify = false
    @AppStorage("relayDirect") private var direct = false
    @State private var parallel = false
    @State private var targets: [SendTarget] = []
    @State private var selected: [UUID] = []
    @State private var directory = ""
    @State private var directAddress = ""
    @State private var checks: [UUID: DestinationCheck] = [:]
    @FocusState private var folderFocused: Bool

    private var chosen: [TerminalPane] {
        selected.compactMap { id in targets.first { $0.id == id }?.pane }
    }
    private var single: TerminalPane? { chosen.count == 1 ? chosen[0] : nil }
    private var allSameServer: Bool { !chosen.isEmpty && chosen.allSatisfy { request.source.isSameServer(as: $0) } }
    private var anySameServer: Bool { chosen.contains { request.source.isSameServer(as: $0) } }
    private var what: String {
        request.files.count == 1 ? request.files[0].name : "\(request.files[0].name) 외 \(request.files.count - 1)개"
    }
    private var streams: Int { max(2, request.source.currentProfile.parallelStreams) }
    private var canSend: Bool {
        guard !chosen.isEmpty, !directory.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if chosen.contains(where: { if case .missing = checks[$0.id] { return true }; return false }) { return false }
        if direct, single?.profile != nil, !allSameServer, RelayEngine.parseAddress(directAddress) == nil { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("다른 패널로 보내기").font(.title3.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("보낼 것").foregroundStyle(.secondary)
                    Text("\(what)  (\(request.source.profile.displayName))").lineLimit(2).textSelection(.enabled)
                }
                GridRow(alignment: .top) {
                    Text("받는 패널").foregroundStyle(.secondary)
                    targetList
                }
                GridRow {
                    Text("받을 폴더").foregroundStyle(.secondary)
                    TextField("예: /home/user 또는 ~", text: $directory)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .focused($folderFocused)
                        .frame(minWidth: 340)
                        .accessibilityLabel("받을 폴더")
                        .accessibilityHint(chosen.count > 1
                                           ? "모든 받는 서버에 같은 경로로 보냅니다. 물결표는 각 서버의 로그인 폴더입니다."
                                           : "받는 서버의 폴더 경로. 물결표는 로그인 폴더입니다.")
                }
                GridRow(alignment: .top) {
                    Color.clear.frame(width: 1, height: 1)
                    checkLines
                }
            }
            Picker("같은 이름이 있으면", selection: $conflict) {
                ForEach(ConflictPolicy.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .accessibilityHint("고른 방법은 다음 보내기에도 그대로 씁니다")
            options
            Text(explanation)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(chosen.count > 1 ? "\(chosen.count)대에 보내기" : "보내기") { send() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSend)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear(perform: setUp)
        .onChange(of: selected) { old, new in
            // 받는 패널이 하나에서 다른 하나로 바뀌면 그 패널의 현재 폴더로, 여러 개면 각자의 로그인 폴더(~)
            guard !old.isEmpty, request.directory == nil else { return }
            let panes = chosen
            if panes.count == 1 {
                directory = FileBrowserModel.defaultDirectory(for: panes[0])
            } else if panes.count > 1 {
                let dirs = Set(panes.map { FileBrowserModel.defaultDirectory(for: $0) })
                directory = dirs.count == 1 ? dirs.first! : "~"
            }
            if let p = single?.profile { directAddress = FileBrowserModel.directAddress(for: p) }
        }
        .task(id: "\(selected.map(\.uuidString).joined())|\(directory)") {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let names = request.files.map(\.name)
            var result: [UUID: DestinationCheck] = [:]
            for p in chosen { result[p.id] = .checking }
            checks = result
            await withTaskGroup(of: (UUID, DestinationCheck).self) { group in
                for p in chosen {
                    group.addTask { @MainActor in (p.id, await FileBrowserModel.checkDestination(p, directory: directory, names: names)) }
                }
                for await (id, c) in group where !Task.isCancelled { checks[id] = c }
            }
        }
    }

    private func setUp() {
        targets = request.source.sendTargets()
        for t in request.targets.reversed() where !targets.contains(where: { $0.id == t.id }) {
            targets.insert(SendTarget(pane: t, group: "놓은 패널"), at: 0)
        }
        selected = request.targets.map(\.id)
        let dirs = Set(request.targets.map { FileBrowserModel.defaultDirectory(for: $0) })
        directory = request.directory ?? (dirs.count == 1 ? dirs.first! : "~")
        parallel = request.source.currentProfile.transferMethod == .parallel
            || request.targets.contains { $0.profile?.transferMethod == .parallel }
        if let p = request.targets.first?.profile { directAddress = FileBrowserModel.directAddress(for: p) }
        folderFocused = true
    }

    private func send() {
        if direct, let p = single?.profile, !allSameServer { FileBrowserModel.setDirectAddress(directAddress, for: p) }
        request.source.send(request.files, to: chosen, directory: directory, conflict: conflict, direct: direct && !allSameServer,
                            verify: verify, parallel: parallel && chosen.count == 1, via: transfers)
        dismiss()
    }

    // MARK: 받는 패널 고르기

    @ViewBuilder private var targetList: some View {
        let groups = SendGroup.groups(in: targets)
        VStack(alignment: .leading, spacing: 6) {
            if !groups.isEmpty {
                HStack(spacing: 6) {
                    ForEach(groups) { g in
                        Button("\(g.title) 전체 (\(g.panes.count))") { selected = g.panes.map(\.id) }
                            .controlSize(.small)
                            .accessibilityHint("이 브로드캐스트 그룹의 패널 \(g.panes.count)개에 한꺼번에 보냅니다")
                    }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(targets) { t in
                        Toggle(isOn: Binding(
                            get: { selected.contains(t.id) },
                            set: { on in
                                if on { if !selected.contains(t.id) { selected.append(t.id) } } else { selected.removeAll { $0 == t.id } }
                            })) {
                            HStack(spacing: 6) {
                                if let g = t.pane.group {
                                    Circle().fill(BroadcastGroup.colors[g]).frame(width: 8, height: 8)
                                        .accessibilityHidden(true)
                                }
                                Text(t.pane.displayName)
                                Text(t.group).foregroundStyle(.secondary).font(.caption)
                                if request.source.isSameServer(as: t.pane) {
                                    Text("같은 서버").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("\(t.pane.displayName), \(t.group)" + (t.pane.group.map { ", \(BroadcastGroup.name($0))" } ?? ""))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: targets.count > 5 ? 130 : nil)
            .fixedSize(horizontal: false, vertical: targets.count <= 5)
            Text(chosen.isEmpty ? "받는 패널을 하나 이상 고르세요" : "\(chosen.count)개 선택")
                .font(.caption).foregroundStyle(chosen.isEmpty ? .red : .secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("받는 패널, 여러 개를 고를 수 있습니다")
    }

    // MARK: 전송 선택지

    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 쓸 수 없을 때(여러 대, 같은 서버)는 꺼진 것으로 보인다
            let parallelUsable = chosen.count == 1 && !allSameServer
            Toggle("큰 파일은 연결 \(streams)쌍으로 나눠 보내기 (병렬)",
                   isOn: Binding(get: { parallel && parallelUsable }, set: { parallel = $0 }))
                .disabled(!parallelUsable)
                .help("32MB 이상인 파일을 구간으로 나눠, 보내는 서버와 받는 서버에 연결을 여러 개씩 열어 동시에 옮깁니다. 받는 패널이 하나일 때만 씁니다.")
            Toggle("서버끼리 직접 보내기 (가능하면)", isOn: $direct)
                .disabled(allSameServer)
                .help("보내는 서버에서 tar | ssh 로 받는 서버에 바로 보냅니다. 보내는 서버가 받는 서버에 키로 이미 접속할 수 있을 때만 됩니다.")
            if direct && !allSameServer {
                if single != nil {
                    HStack {
                        Text("보내는 서버에서 본 주소").font(.caption).foregroundStyle(.secondary)
                        TextField("user@host:port", text: $directAddress)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .frame(maxWidth: 260)
                            .accessibilityLabel("보내는 서버에서 받는 서버로 접속할 주소")
                            .accessibilityHint("사용자@호스트:포트. 비워 두면 세션 주소를 씁니다.")
                    }
                    .padding(.leading, 20)
                    if RelayEngine.parseAddress(directAddress) == nil {
                        Text("주소는 사용자@호스트 또는 사용자@호스트:포트 형식으로 적어 주세요").font(.caption).foregroundStyle(.red)
                            .padding(.leading, 20)
                    }
                } else {
                    Text("각 서버의 세션 주소(또는 전에 고친 주소)로 접속합니다").font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 20)
                }
            }
            Toggle("보낸 뒤 내용 비교 (sha256)", isOn: $verify)
                .help("보낸 뒤 원본과 받은 것의 sha256 을 서버에서 계산해 파일마다 비교합니다. 다르면 실패로 표시합니다.")
        }
    }

    private var explanation: String {
        var lines: [String] = []
        if allSameServer {
            lines.append("같은 서버의 같은 계정이라 서버 안에서 바로 복사합니다 (cp -a). 네트워크로 옮기지 않습니다.")
        } else {
            if chosen.count > 1 {
                lines.append("원본을 한 번만 읽어 \(chosen.count)대에 동시에 씁니다. 가장 느린 서버 속도에 맞춰 진행하고, 한 대가 실패해도 나머지는 계속합니다.")
            }
            if direct {
                lines.append("서버끼리 직접 보내기가 안 되면(키가 없음, 접속 불가 등) 자동으로 Mac 을 거쳐 보냅니다.")
            }
            lines.append("Mac 을 거칠 때 이 Mac 에는 파일이 남지 않습니다. 비밀번호와 키는 어느 서버로도 보내지 않습니다.")
            if anySameServer { lines.append("같은 서버인 패널은 서버 안에서 복사합니다.") }
        }
        return lines.joined(separator: " ")
    }

    // MARK: 받을 폴더 확인

    @ViewBuilder private var checkLines: some View {
        let panes = chosen
        if panes.count == 1, let c = checks[panes[0].id] {
            checkLine(c, server: nil)
        } else if panes.count > 1 {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(panes, id: \.id) { p in
                    checkLine(checks[p.id] ?? .checking, server: p.displayName)
                }
            }
        } else if panes.count == 1 {
            checkLine(.checking, server: nil)
        }
    }

    @ViewBuilder private func checkLine(_ check: DestinationCheck, server: String?) -> some View {
        let who = server.map { "\($0): " } ?? ""
        switch check {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("\(who)받을 폴더 확인 중…").foregroundStyle(.secondary)
            }
            .font(.caption)
        case .missing(let dir):
            Label("\(who)받을 폴더가 없습니다: \(dir)", systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.caption)
        case .failed(let msg):
            Label("\(who)받을 폴더를 확인하지 못했습니다: \(msg)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.caption)
        case .ready(let dir, let names):
            if names.isEmpty {
                Label("\(who)같은 이름 없음 · \(dir)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.caption)
            } else {
                let shown = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " 외 \(names.count - 3)개" : "")
                Label("\(who)같은 이름이 \(names.count)개 있습니다: \(shown)" + (server == nil ? " — 아래에서 처리 방법을 고르세요" : ""),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
