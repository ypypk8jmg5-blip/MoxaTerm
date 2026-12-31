import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        VStack(spacing: 0) {
            Picker("사이드바", selection: $workspace.sidebarMode) {
                ForEach(SidebarMode.allCases) { m in
                    Label(m.label, systemImage: m.symbol).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            .help("세션 ⌘⌥1 · 파일 ⌘⌥2 · 터널 ⌘⌥3 · 열린 창 ⌘⌥4")
            .accessibilityLabel("사이드바 보기 선택")

            switch workspace.sidebarMode {
            case .sessions: SessionListView()
            case .files: FilePanelContainer()
            case .tunnels: TunnelListView()
            case .windows: OpenWindowsView()
            }
        }
    }
}

// MARK: - 세션 목록

struct SessionListView: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var store: SessionStore
    @Environment(\.uiScale) private var scale
    @State private var search = ""
    @State private var selection: Set<UUID> = []
    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renamingFolder: String?
    @State private var renameText = ""
    @State private var importMessage: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("세션 검색 (이름·주소·폴더)", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityLabel("세션 검색")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("검색어 지우기")
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .padding(.horizontal, 8)
            .padding(.bottom, 6)

            List(selection: $selection) {
                if search.isEmpty {
                    if !store.recent.isEmpty {
                        Section("최근 접속") {
                            ForEach(store.recent) { p in
                                SessionRow(profile: p).tag(p.id)
                            }
                        }
                    }
                    Section("모든 세션") {
                        FolderContents(path: "", renamingFolder: $renamingFolder, renameText: $renameText)
                    }
                    if store.profiles.isEmpty {
                        Text("저장된 세션이 없습니다.\n아래 ‘＋’ 버튼이나 ⌘⇧N 으로 추가하세요.")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Section("검색 결과 \(filtered.count)개") {
                        ForEach(filtered) { p in
                            SessionRow(profile: p, showFolder: true).tag(p.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: UUID.self) { ids in
                sessionMenu(ids)
            } primaryAction: { ids in
                // 두 번 클릭 또는 Return
                openSelected(ids, grid: ids.count > 1)
            }
            .accessibilityHint("Return 또는 두 번 클릭으로 접속")

            Divider()
            bottomBar
        }
        .alert("새 폴더", isPresented: $showNewFolder) {
            TextField("폴더 이름 (예: 운영/DB)", text: $newFolderName)
            Button("만들기") { store.addFolder(newFolderName); newFolderName = "" }
            Button("취소", role: .cancel) { newFolderName = "" }
        }
        .alert("폴더 이름 바꾸기", isPresented: Binding(get: { renamingFolder != nil }, set: { if !$0 { renamingFolder = nil } })) {
            TextField("새 이름", text: $renameText)
            Button("바꾸기") { if let f = renamingFolder { store.renameFolder(f, to: renameText) }; renamingFolder = nil }
            Button("취소", role: .cancel) { renamingFolder = nil }
        }
        .alert(importMessage ?? "", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("확인") { importMessage = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .moxaFocusSearch)) { _ in searchFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: .moxaImportSSHConfig)) { _ in importSSHConfig() }
        .onReceive(NotificationCenter.default.publisher(for: .moxaImportMobaXterm)) { _ in importMobaXterm() }
    }

    private var filtered: [SessionProfile] {
        let q = search.lowercased()
        return store.profiles.filter {
            $0.displayName.lowercased().contains(q) || $0.host.lowercased().contains(q)
                || $0.username.lowercased().contains(q) || $0.folder.lowercased().contains(q) || $0.note.lowercased().contains(q)
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 아래 막대의 아이콘 버튼 — 글자 모양이 아니라 네모 전체를 누를 수 있게
    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13 * scale))
            .frame(width: 24 * scale, height: 22 * scale)
            .contentShape(Rectangle())
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            Button { workspace.newSession() } label: { barIcon("plus") }
                .help("새 세션 (⌘⇧N)").accessibilityLabel("새 세션")
            Button { showNewFolder = true } label: { barIcon("folder.badge.plus") }
                .help("새 폴더").accessibilityLabel("새 폴더")
            Menu {
                Button("~/.ssh/config 에서 가져오기") { importSSHConfig() }
                Button("MobaXterm 세션 파일(.mxtsessions) 가져오기…") { importMobaXterm() }
            } label: {
                barIcon("square.and.arrow.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28 * scale)
            .help("다른 프로그램에서 세션 가져오기")
            .accessibilityLabel("세션 가져오기")
            Spacer()
            if !selection.isEmpty {
                Button {
                    openSelected(selection, grid: selection.count > 1)
                } label: {
                    Label(selection.count > 1 ? "\(selection.count)개 격자로 열기" : "접속", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(scale > 1 ? .regular : .small)
                .help(selection.count > 1 ? "선택한 세션을 격자로 엽니다 (탭마다 최대 \(AppSettings.maxPanes)개, 넘으면 탭을 나눔)" : "선택한 세션에 접속 (Return)")
            }
        }
        .buttonStyle(.borderless)
        .padding(8)
    }

    @ViewBuilder
    private func sessionMenu(_ ids: Set<UUID>) -> some View {
        let list = ids.compactMap { store.profile($0) }
        if list.count == 1, let p = list.first {
            Button("새 탭으로 접속") { workspace.open(p) }
            Button("오른쪽에 분할해서 접속") { workspace.open(p, placement: .split(.horizontal)) }
            Button("아래에 분할해서 접속") { workspace.open(p, placement: .split(.vertical)) }
            Divider()
            Button("편집…") { workspace.editingProfile = p }
            Button("복제") { _ = store.duplicate(p) }
            if Keychain.has(p.id, kind: .password) || Keychain.has(p.id, kind: .passphrase) {
                Button("저장된 비밀번호 지우기") {
                    Keychain.delete(p.id)
                    CredentialCache.shared.clear(p.id)
                    announce("저장된 비밀번호를 지웠습니다")
                }
            }
            Button("주소 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("ssh " + (p.port == 22 ? "" : "-p \(p.port) ") + (p.username.isEmpty ? p.host : "\(p.username)@\(p.host)"), forType: .string)
            }
        } else if list.count > 1 {
            Button(list.count > AppSettings.maxPanes ? "\(list.count)개를 격자로 열기 (탭 \((list.count + AppSettings.maxPanes - 1) / AppSettings.maxPanes)개)" : "\(list.count)개를 한 탭에 격자로 열기") { workspace.openGrid(list) }
            Button("\(list.count)개를 각각 새 탭으로 열기") { list.forEach { workspace.open($0) } }
        }
        if !list.isEmpty {
            Menu("폴더로 이동") {
                Button("최상위") { store.move(ids, toFolder: "") }
                ForEach(store.allFolders, id: \.self) { f in
                    Button(f) { store.move(ids, toFolder: f) }
                }
            }
            Divider()
            Button("삭제…", role: .destructive) { confirmDelete(list) }
        }
    }

    private func openSelected(_ ids: Set<UUID>, grid: Bool) {
        let list = store.profiles.filter { ids.contains($0.id) }
        if grid { workspace.openGrid(list) } else if let p = list.first {
            if p.folder == LinkShareLink.folder { workspace.openInLinkShareTab(p) } else { workspace.open(p) }
        }
    }

    private func confirmDelete(_ list: [SessionProfile]) {
        let alert = NSAlert()
        alert.messageText = list.count == 1 ? "‘\(list[0].displayName)’ 세션을 삭제할까요?" : "세션 \(list.count)개를 삭제할까요?"
        alert.informativeText = "저장된 비밀번호도 키체인에서 함께 지워집니다. 되돌릴 수 없습니다."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "삭제")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn {
            store.delete(Set(list.map(\.id)))
            selection.subtract(list.map(\.id))
        }
    }

    private func importSSHConfig() {
        let list = Importers.sshConfig()
        let n = store.importProfiles(list)
        importMessage = list.isEmpty ? "~/.ssh/config 에서 가져올 호스트를 찾지 못했습니다." : "\(n)개 세션을 가져왔습니다. (중복 \(list.count - n)개 제외)"
    }

    private func importMobaXterm() {
        let panel = NSOpenPanel()
        panel.title = "MobaXterm 세션 파일 선택"
        panel.message = "MobaXterm → Sessions → Export sessions 로 만든 .mxtsessions 파일을 고르세요."
        panel.allowedContentTypes = [UTType(filenameExtension: "mxtsessions") ?? .data, .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let list = Importers.mobaXterm(at: url)
        let n = store.importProfiles(list)
        importMessage = list.isEmpty ? "SSH 세션을 찾지 못했습니다." : "\(n)개 세션을 가져왔습니다. (중복 \(list.count - n)개 제외)\n비밀번호는 가져오지 않으므로 처음 접속할 때 입력하세요."
    }
}

/// 폴더 하나의 하위 폴더 + 세션
struct FolderContents: View {
    let path: String
    @Binding var renamingFolder: String?
    @Binding var renameText: String
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        ForEach(childFolders, id: \.self) { folder in
            FolderDisclosure(path: folder, renamingFolder: $renamingFolder, renameText: $renameText)
        }
        ForEach(store.sessions(inFolder: path)) { p in
            SessionRow(profile: p).tag(p.id)
        }
    }

    private var childFolders: [String] {
        store.allFolders.filter {
            let parent = ($0 as NSString).deletingLastPathComponent
            return parent == path && $0 != path
        }
    }
}

struct FolderDisclosure: View {
    let path: String
    @Binding var renamingFolder: String?
    @Binding var renameText: String
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var workspace: Workspace
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            FolderContents(path: path, renamingFolder: $renamingFolder, renameText: $renameText)
        } label: {
            let count = store.sessions(inFolder: path, recursive: true).count
            Label {
                HStack {
                    Text((path as NSString).lastPathComponent)
                    Spacer()
                    Text("\(count)").foregroundStyle(.secondary).font(.caption)
                }
            } icon: {
                Image(systemName: "folder.fill").foregroundStyle(.blue)
            }
            .accessibilityLabel("폴더 \((path as NSString).lastPathComponent), 세션 \(count)개")
            .contextMenu {
                let list = store.sessions(inFolder: path, recursive: true)
                Button(list.count > AppSettings.maxPanes
                       ? "폴더 전체를 격자로 열기 (\(list.count)개, 탭 \((list.count + AppSettings.maxPanes - 1) / AppSettings.maxPanes)개)"
                       : "폴더 전체를 한 탭에 격자로 열기 (\(list.count)개)") {
                    workspace.openGrid(list, title: (path as NSString).lastPathComponent)
                }
                .disabled(list.isEmpty)
                Button("이 폴더에 새 세션…") { workspace.newSession(folder: path) }
                Button("이름 바꾸기…") { renameText = path; renamingFolder = path }
                Divider()
                Button("폴더 삭제 (세션은 위 폴더로 이동)", role: .destructive) { store.deleteFolder(path) }
            }
        }
    }
}

struct SessionRow: View {
    let profile: SessionProfile
    var showFolder = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
                .foregroundStyle(profile.colorTag.map { BroadcastGroup.colors[min($0, BroadcastGroup.colors.count - 1)] } ?? .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(profile.displayName).lineLimit(1)
                Text(showFolder && !profile.folder.isEmpty ? "\(profile.folder) · \(profile.address)" : profile.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if Keychain.has(profile.id, kind: .password) || profile.auth == .agent || profile.auth == .publicKey {
                Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary)
                    .help("자동 로그인 준비됨")
                    .accessibilityLabel("자동 로그인")
            }
        }
        .padding(.vertical, 2)
        .help(profile.note.isEmpty ? profile.address : profile.note)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(profile.displayName), \(profile.address)")
    }
}

extension Notification.Name {
    static let moxaFocusSearch = Notification.Name("moxaFocusSearch")
    static let moxaImportSSHConfig = Notification.Name("moxaImportSSHConfig")
    static let moxaImportMobaXterm = Notification.Name("moxaImportMobaXterm")
}
