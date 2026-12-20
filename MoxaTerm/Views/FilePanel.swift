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
    @State private var sendRequest: SendRequest?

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
                        .overlay(Text("여기에 놓으면 \(model.path) 로 올립니다").padding(8).background(.regularMaterial, in: Capsule()))
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                model.upload(files)
                return true
            } isTargeted: { dropTargeted = $0 }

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
        .sheet(item: $sendRequest) { req in
            SendToPaneSheet(request: req) { dir, overwrite in
                model.send(req.files, to: req.target.pane, directory: dir, overwrite: overwrite)
            }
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
                if f.isDirectory {
                    TableRow(f)
                } else {
                    TableRow(f).itemProvider { model.provideFileForDrag(f, client: model.transferClient) }
                }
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

    /// 다른 패널로 보내기 ▸ (이 탭 / 다른 탭 / 다른 창으로 묶어 보인다)
    @ViewBuilder
    private func sendMenu(_ list: [RemoteFile]) -> some View {
        let targets = model.sendTargets()
        Menu("다른 패널로 보내기") {
            if targets.isEmpty {
                Text("보낼 수 있는 다른 SSH 패널이 없습니다")
            } else {
                let groups = targets.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
                ForEach(groups, id: \.self) { g in
                    Section(g) {
                        ForEach(targets.filter { $0.group == g }) { t in
                            Button(t.label) { sendRequest = SendRequest(files: list, target: t) }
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
                    .help(item.relay == nil ? "전송 방식: \(item.method.label)" : "Mac 을 거쳐 서버에서 서버로 보냅니다")
                    .accessibilityLabel(item.relay == nil ? "전송 방식 \(item.method.label)" : "Mac 중계")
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
            if let n = item.notice {
                Label(n, systemImage: "info.circle").font(.caption2).foregroundStyle(.orange).lineLimit(2)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor)))
    }

    private var methodBadge: String {
        if item.relay != nil { return "중계" }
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
            if let made = item.resultPath { return "\(total) 완료 · \(item.route):\(made)" }
            return "\(total) 완료 · \(item.route)"
        case .failed(let m): return "실패: \(m)"
        case .cancelled: return "취소됨"
        }
    }
}

/// 다른 패널로 보낼 파일과 받을 패널
struct SendRequest: Identifiable {
    let id = UUID()
    let files: [RemoteFile]
    let target: SendTarget
}

/// 보내기 전 확인: 무엇을 어디로 보내는지 보여 주고 받을 폴더와 같은 이름 처리를 고른다
struct SendToPaneSheet: View {
    let request: SendRequest
    let onSend: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directory = ""
    @State private var overwrite = false
    @FocusState private var focused: Bool

    private var sourceName: String { request.files.first.map { ($0.path as NSString).deletingLastPathComponent } ?? "" }
    private var what: String {
        request.files.count == 1 ? request.files[0].name : "\(request.files[0].name) 외 \(request.files.count - 1)개"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("다른 패널로 보내기").font(.title3.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("보낼 것").foregroundStyle(.secondary)
                    Text(what).lineLimit(2).textSelection(.enabled)
                }
                GridRow {
                    Text("받는 서버").foregroundStyle(.secondary)
                    Text(request.target.pane.displayName + "  (" + (request.target.pane.profile?.address ?? "") + ")")
                }
                GridRow {
                    Text("받을 폴더").foregroundStyle(.secondary)
                    TextField("예: /home/user 또는 ~", text: $directory)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .focused($focused)
                        .frame(minWidth: 320)
                        .accessibilityLabel("받을 폴더")
                        .accessibilityHint("받는 서버의 폴더 경로. 물결표는 로그인 폴더입니다.")
                }
            }
            Toggle("같은 이름이 있으면 덮어쓰기 (끄면 ‘이름 (1)’로 저장)", isOn: $overwrite)
            Text("Mac 을 거쳐 서버에서 서버로 바로 옮깁니다. 이 Mac 에는 파일이 남지 않고, 비밀번호는 서버로 보내지 않습니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("보내기") {
                    onSend(directory, overwrite)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(directory.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            directory = FileBrowserModel.defaultDirectory(for: request.target.pane)
            focused = true
        }
    }
}
