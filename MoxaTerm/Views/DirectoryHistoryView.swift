import AppKit
import SwiftUI

/// 패널 제목을 누르면 뜨는 창: 이 탭의 패널들이 이동한 폴더 기록. 고르면 이 패널이 그 폴더로 이동(cd)한다.
/// 기록은 탭의 모든 패널이 함께 쓴다 (TerminalTab.directoryHistory).
struct DirectoryHistoryView: View {
    @ObservedObject var pane: TerminalPane
    @ObservedObject var tab: TerminalTab
    let close: () -> Void
    @EnvironmentObject var workspace: Workspace
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("이 탭에서 이동한 폴더").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(tab.directoryHistory.count)개").foregroundStyle(.secondary).font(.caption)
            }
            Text("누르면 ‘\(pane.displayName)’ 패널이 그 폴더로 이동합니다. 기록은 이 탭의 모든 패널이 함께 씁니다.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if tab.directoryHistory.isEmpty {
                emptyState
            } else {
                // 줄마다 단추: 마우스·VoiceOver·전체 키보드 접근(Tab 후 Space) 모두 같은 동작
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(tab.directoryHistory) { visit in
                            Button { go(visit) } label: { VisitRow(visit: visit, pane: pane) }
                                .buttonStyle(VisitButtonStyle())
                                .contextMenu {
                                    Button("이 폴더로 이동") { go(visit) }
                                    Button("경로 복사") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(visit.path, forType: .string)
                                    }
                                }
                        }
                    }
                }
                .frame(height: min(listHeight, 340))
                .accessibilityLabel("이동한 폴더 목록")
            }

            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("기록 지우기") { tab.clearDirectoryHistory() }
                    .disabled(tab.directoryHistory.isEmpty)
                Spacer()
                Button("닫기", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
        .frame(width: 440)
        // 반투명 팝오버는 어두운 터미널 위에서 검은 글자가 묻힌다: 불투명하게
        .presentationBackground(Color(nsColor: .windowBackgroundColor))
    }

    /// 다른 서버의 폴더는 ‘… 의 폴더’ 줄이 하나 더 있어 키가 크다
    private var listHeight: CGFloat {
        tab.directoryHistory.reduce(0) { $0 + ($1.origin == pane.origin ? 38 : 53) }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("아직 기록이 없습니다.").foregroundStyle(.secondary)
            if !pane.isLocal && pane.currentDirectory == nil {
                Text("서버 패널은 셸이 폴더를 알려 줘야 기록됩니다. 아래 단추로 ‘폴더 따라가기’ 연동을 넣으면 cd 할 때마다 기록됩니다.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Button("셸에 폴더 따라가기 연동 넣기") { pane.installFolderTracking() }
                    .disabled(pane.status != .connected)
            } else {
                Text("이 탭의 패널에서 cd 로 폴더를 옮기면 여기에 쌓입니다.").font(.callout)
            }
        }
        .padding(.vertical, 6)
    }

    private func go(_ v: DirectoryVisit) {
        if pane.status != .connected {
            message = "‘\(pane.displayName)’ 패널이 연결되어 있지 않습니다."
        } else if pane.changeDirectory(to: v.path) {
            close()
            workspace.focus(pane)
        } else {
            message = "실행 중인 프로그램이 있어 이동하지 않았습니다. 프로그램을 끝낸 뒤 다시 고르세요."
        }
    }
}

/// 줄 단추: 마우스를 올리면 밝게, 누르는 동안 더 밝게
private struct VisitButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverRow(pressed: configuration.isPressed) { configuration.label }
    }
}

private struct HoverRow<Content: View>: View {
    let pressed: Bool
    @ViewBuilder let content: () -> Content
    @State private var hovering = false
    var body: some View {
        content()
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(Color.accentColor.opacity(pressed ? 0.3 : (hovering ? 0.15 : 0))))
            .onHover { hovering = $0 }
    }
}

private struct VisitRow: View {
    let visit: DirectoryVisit
    @ObservedObject var pane: TerminalPane

    private var sameOrigin: Bool { visit.origin == pane.origin }
    private var isHere: Bool { sameOrigin && visit.path == pane.currentDirectory }

    /// 폴더 이름 (루트는 /)
    private var name: String {
        let n = (visit.path as NSString).lastPathComponent
        return n.isEmpty ? "/" : n
    }

    /// 로컬 폴더는 홈을 ~ 로 줄여 보여 준다
    private var shown: String {
        let home = NSHomeDirectory()
        if visit.origin == "이 Mac", visit.path == home || visit.path.hasPrefix(home + "/") { return "~" + visit.path.dropFirst(home.count) }
        return visit.path
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isHere ? "folder.fill" : "folder")
                .foregroundStyle(isHere ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.body.weight(isHere ? .semibold : .regular)).lineLimit(1)
                Text(shown).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
                if !sameOrigin {
                    // 다른 서버(또는 로컬)의 폴더: 이 패널에는 없을 수 있다 — 아이콘과 글자로 알림
                    Label("\(visit.origin) 의 폴더", systemImage: "arrow.triangle.branch")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 4)
            if isHere { Text("지금 위치").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 2)
        .help(visit.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(visit.path)\(sameOrigin ? "" : ", \(visit.origin)의 폴더")\(isHere ? ", 지금 위치" : "")")
        .accessibilityHint("이 폴더로 이동")
    }
}
