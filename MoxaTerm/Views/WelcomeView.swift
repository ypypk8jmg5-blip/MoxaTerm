import SwiftUI

/// 열린 탭이 없을 때 보이는 시작 화면. 처음 쓰는 사람도 바로 할 일을 찾을 수 있게 큰 버튼으로 보여 준다.
struct WelcomeView: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var workspaces: WorkspaceStore
    @State private var address = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("MoxaTerm").font(.system(size: 34, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text("SSH 터미널 · SFTP 파일 전송 · 화면 분할을 한 창에서")
                        .font(.title3).foregroundStyle(.secondary)
                    Text("버전 \(AboutInfo.version)")
                        .font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                // 빠른 접속
                VStack(alignment: .leading, spacing: 8) {
                    Text("바로 접속").font(.headline).accessibilityAddTraits(.isHeader)
                    HStack {
                        TextField("사용자@서버:포트", text: $address, prompt: Text(verbatim: "예: root@192.168.0.10  또는  user@example.com:2222"))
                            .textFieldStyle(.roundedBorder)
                            .font(.title3)
                            .focused($focused)
                            .onSubmit(connect)
                            .accessibilityLabel("접속할 서버 주소")
                        Button("접속", action: connect)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(address.isEmpty)
                    }
                    if invalid {
                        Label("주소 형식을 확인하세요. 예: user@host 또는 user@host:2222", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                }

                // 큰 버튼
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                    BigButton(symbol: "plus.rectangle.on.rectangle", title: "새 세션 만들기", detail: "서버 정보를 저장하고 자동 로그인", shortcut: "⌘⇧N") {
                        workspace.newSession()
                    }
                    BigButton(symbol: "terminal", title: "이 Mac 의 터미널", detail: "로컬 셸 열기", shortcut: "⌘T") {
                        workspace.open(nil)
                    }
                    BigButton(symbol: "doc.text.magnifyingglass", title: "~/.ssh/config 가져오기", detail: "이미 쓰던 SSH 설정을 세션으로", shortcut: nil) {
                        workspace.sidebarMode = .sessions
                        workspace.showSidebar = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .moxaImportSSHConfig, object: nil) }
                    }
                    BigButton(symbol: "square.and.arrow.down", title: "MobaXterm 가져오기", detail: ".mxtsessions 파일에서", shortcut: nil) {
                        workspace.sidebarMode = .sessions
                        workspace.showSidebar = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .moxaImportMobaXterm, object: nil) }
                    }
                }

                if !store.recent.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("최근 접속").font(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(store.recent) { p in
                            Button { workspace.open(p) } label: {
                                HStack {
                                    Image(systemName: "server.rack")
                                    VStack(alignment: .leading) {
                                        Text(p.displayName).font(.body.weight(.medium))
                                        Text(p.address).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let d = p.lastConnected {
                                        Text(d.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .padding(10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                            .accessibilityLabel("\(p.displayName)에 접속, \(p.address)")
                        }
                    }
                }

                if !workspaces.saved.isEmpty || workspaces.last != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("작업 공간").font(.headline).accessibilityAddTraits(.isHeader)
                        Text("저장해 둔 탭·분할 배치와 연결을 그대로 다시 엽니다.")
                            .font(.callout).foregroundStyle(.secondary)
                        if let last = workspaces.last {
                            WorkspaceRow(profile: last, isLast: true)
                        }
                        ForEach(workspaces.saved) { w in
                            WorkspaceRow(profile: w, isLast: false)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("알아두면 편한 기능").font(.headline).accessibilityAddTraits(.isHeader)
                    Tip(keys: "⌘D / ⌘⇧D", text: "지금 패널을 오른쪽 / 아래로 나눠 같은 서버에 하나 더 접속")
                    Tip(keys: "⌘⌥ + 방향키", text: "옆 패널로 이동")
                    Tip(keys: "⌘⌥A", text: "이 탭의 모든 패널에 같은 명령 입력 (브로드캐스트)")
                    Tip(keys: "⌘⇧↩", text: "지금 패널만 크게 보기 / 되돌리기")
                    Tip(keys: "Finder 우클릭", text: "서비스 › MoxaTerm에서 새 탭 열기 — 그 폴더에서 바로 터미널")
                    Tip(keys: "⌘/", text: "모든 단축키 보기")
                    Text("한 탭에는 접속창을 최대 \(AppSettings.maxPanes)개까지 열 수 있습니다. 탭 수에는 제한이 없습니다.")
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            .padding(36)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear { focused = true }
    }

    private func connect() {
        if workspace.connectQuick(address) { address = ""; invalid = false } else { invalid = true }
    }
}

struct BigButton: View {
    let symbol: String
    let title: String
    let detail: String
    let shortcut: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor)
                    Spacer()
                    if let shortcut {
                        Text(shortcut).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .accessibilityLabel(title)
        .accessibilityHint(detail + (shortcut.map { ", 단축키 \($0)" } ?? ""))
    }
}

struct Tip: View {
    let keys: String
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(keys).font(.callout.monospaced()).frame(width: 120, alignment: .leading)
            Text(text).font(.callout)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 시작 화면의 작업 공간 한 줄: 누르면 열기, 메뉴로 이름 바꾸기·삭제
struct WorkspaceRow: View {
    let profile: WorkspaceProfile
    let isLast: Bool
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var workspaces: WorkspaceStore
    @State private var confirmDelete = false
    @State private var renaming = false
    @State private var newName = ""

    private var title: String { isLast ? "마지막 작업 공간 (종료 직전)" : profile.name }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack {
                    Image(systemName: isLast ? "clock.arrow.circlepath" : "rectangle.split.2x2")
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        Text("\(summary) · \(profile.savedAt.formatted(.relative(presentation: .named)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            .help("이 배치와 연결을 다시 엽니다")
            .accessibilityLabel("\(title) 열기, \(summary)")
            .contextMenu { menuItems }
            .accessibilityActions { menuItems }
        }
        .confirmationDialog("‘\(profile.name)’ 작업 공간을 지울까요?", isPresented: $confirmDelete) {
            Button("삭제", role: .destructive) { workspaces.delete(profile.id) }
        } message: {
            Text("저장된 배치만 지워집니다. 세션 목록과 서버에는 영향이 없습니다.")
        }
        .alert("작업 공간 이름 바꾸기", isPresented: $renaming) {
            TextField("새 이름", text: $newName)
            Button("바꾸기") { workspaces.rename(profile.id, to: newName) }
            Button("취소", role: .cancel) {}
        }
    }

    /// 마지막 작업 공간은 창이 여러 개였으면 창마다 다시 연다
    private func open() {
        if isLast { workspace.restoreLastSession() } else { workspace.restore(profile) }
    }

    private var summary: String { isLast ? workspaces.lastSummary : profile.summary }

    @ViewBuilder private var menuItems: some View {
        Button("열기", action: open)
        if !isLast {
            Button("이름 바꾸기…") { newName = profile.name; renaming = true }
            Button("삭제…", role: .destructive) { confirmDelete = true }
        } else {
            Button("이름 붙여 저장…") {
                var copy = profile
                copy.id = UUID()
                copy.name = "작업 공간 \(profile.savedAt.formatted(date: .abbreviated, time: .shortened))"
                workspaces.add(copy)
            }
        }
    }
}
