import AppKit
import SwiftUI

/// 사이드바 ‘열린 창’: 모든 창의 탭과 패널을 한곳에서 보고, 고르면 그 창·탭·패널로 간다.
/// 창이 여럿 흩어져 있어도 여기서 찾고, 탭을 이 창으로 가져오거나 창을 합칠 수 있다.
struct OpenWindowsView: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var registry = WorkspaceRegistry.shared
    @State private var selection: String?

    var body: some View {
        let windows = registry.live
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(windows, id: \.id) { w in
                    WindowSection(window: w, isCurrent: w === workspace)
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first { menu(for: id) }
            } primaryAction: { ids in
                // 두 번 클릭 또는 Return
                if let id = ids.first { go(id) }
            }
            // 마우스로 누르면 바로 가고, 방향키로 고를 때는 키보드를 목록에 남겨 둔다 (Return 으로 이동)
            .onChange(of: selection) { _, id in
                guard let id, let e = NSApp.currentEvent, e.type == .leftMouseDown || e.type == .leftMouseUp else { return }
                go(id)
            }
            .accessibilityLabel("열린 창 목록")
            .accessibilityHint("Return 또는 두 번 클릭으로 그 탭이나 패널로 이동")

            Divider()
            bottomBar(windowCount: windows.count)
        }
    }

    private func bottomBar(windowCount: Int) -> some View {
        HStack(spacing: 8) {
            Button {
                workspace.mergeWindows()
            } label: {
                Label("모든 창을 이 창으로 합치기", systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(windowCount < 2)
            .help("다른 창의 탭을 모두 이 창으로 가져옵니다 (⌃⌘M)")
            Spacer()
            Button {
                WorkspaceRegistry.shared.openNewWindow?()
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .help("새 창 (⌘N)")
            .accessibilityLabel("새 창")
        }
        .buttonStyle(.borderless)
        .padding(8)
    }

    // MARK: 항목 → 동작

    /// 목록 항목 id: "tab:<UUID>" 또는 "pane:<UUID>"
    private enum Item {
        case tab(Workspace, TerminalTab)
        case pane(TerminalPane)
    }

    private func resolve(_ id: String) -> Item? {
        let parts = id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let uuid = UUID(uuidString: String(parts[1])) else { return nil }
        switch parts[0] {
        case "tab": return WorkspaceRegistry.shared.tab(id: uuid).map { .tab($0.0, $0.1) }
        case "pane": return WorkspaceRegistry.shared.pane(id: uuid).map { .pane($0) }
        default: return nil
        }
    }

    private func go(_ id: String) {
        switch resolve(id) {
        case .tab(let w, let tab):
            w.selectTab(tab)
            w.bringToFront()
        case .pane(let pane):
            WorkspaceRegistry.shared.reveal(pane)
        case nil:
            break
        }
    }

    @ViewBuilder
    private func menu(for id: String) -> some View {
        switch resolve(id) {
        case .tab(let w, let tab):
            TabItemMenu(owner: w, tab: tab, here: workspace)
        case .pane(let pane):
            Button("이 패널로 가기") { WorkspaceRegistry.shared.reveal(pane) }
            if let w = pane.workspace, let tab = w.tab(of: pane) {
                if tab.panes.count > 1 {
                    Button("새 탭으로 떼기") { w.breakOutPane(pane) }
                }
                Divider()
                Button("패널 닫기") { w.close(pane) }
            }
        case nil:
            EmptyView()
        }
    }
}

/// 탭 항목의 메뉴 (목록 우클릭)
private struct TabItemMenu: View {
    let owner: Workspace
    let tab: TerminalTab
    /// 이 사이드바가 있는 창
    let here: Workspace

    var body: some View {
        Button("이 탭으로 가기") { owner.selectTab(tab); owner.bringToFront() }
        if owner !== here {
            Button("이 창(\(here.displayName))으로 가져오기") { owner.moveTab(tab, to: here) }
        }
        Button("새 창으로 옮기기") { owner.moveTabToNewWindow(tab) }
            .disabled(owner.tabs.count < 2)
        MoveTabMenu(workspace: owner, tab: tab)
        Divider()
        Button("이름 바꾸기…") { owner.bringToFront(); owner.renamingTab = tab }
        Button("탭 닫기") { owner.closeTab(tab) }
    }
}

/// 창 하나 = 목록의 구역. 창의 탭이 바뀌면 이 구역만 다시 그린다.
private struct WindowSection: View {
    @ObservedObject var window: Workspace
    let isCurrent: Bool
    @EnvironmentObject var here: Workspace

    var body: some View {
        Section {
            if window.tabs.isEmpty {
                Text("열린 탭이 없습니다").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(Array(window.tabs.enumerated()), id: \.element.id) { index, tab in
                TabRow(tab: tab, index: index, selected: window.selectedTab?.id == tab.id)
                    .tag("tab:\(tab.id.uuidString)")
                if tab.panes.count > 1 {
                    ForEach(tab.panes) { pane in
                        PaneRow(pane: pane, focused: tab.focusedPaneID == pane.id)
                            .padding(.leading, 18)
                            .tag("pane:\(pane.id.uuidString)")
                    }
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text(isCurrent ? "\(window.displayName) (이 창)" : window.displayName)
                Spacer()
                Text("탭 \(window.tabs.count) · 접속창 \(window.paneCount)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if !isCurrent {
                    Button("합치기") { here.mergeWindows([window]) }
                        .buttonStyle(.borderless)
                        .help("\(window.displayName)의 탭을 모두 이 창으로 가져옵니다")
                        .accessibilityLabel("\(window.displayName)을 이 창으로 합치기")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(window.displayName)\(isCurrent ? ", 이 창" : ""), 탭 \(window.tabs.count)개, 접속창 \(window.paneCount)개")
            // 목록 머리글 안의 버튼은 VoiceOver 가 따로 누를 수 없으므로 동작으로도 준다
            .accessibilityActions {
                if !isCurrent {
                    Button("이 창으로 합치기") { here.mergeWindows([window]) }
                    Button("이 창으로 가기") { window.bringToFront() }
                }
            }
        }
    }
}

private struct TabRow: View {
    @ObservedObject var tab: TerminalTab
    let index: Int
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            if tab.panes.count == 1, let pane = tab.panes.first {
                StatusIcon(pane: pane)
            } else {
                Image(systemName: "rectangle.split.2x2").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Text(tab.title).lineLimit(1).fontWeight(selected ? .semibold : .regular)
            if tab.broadcast != .off {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.orange)
                    .help("브로드캐스트: \(tab.broadcast.label)")
            }
            Spacer(minLength: 4)
            if tab.panes.count > 1 {
                Text("\(tab.panes.count)/\(AppSettings.maxPanes)").font(.caption).monospacedDigit()
                    .foregroundStyle(tab.panes.count >= AppSettings.maxPanes ? Color.red : Color.secondary)
                    .help("이 탭의 접속창 \(tab.panes.count)개 (탭마다 최대 \(AppSettings.maxPanes)개)")
            }
            if selected {
                Text("보는 중").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = ["탭 \(index + 1): \(tab.title)"]
        if tab.panes.count > 1 { parts.append("패널 \(tab.panes.count)개") }
        else if let p = tab.panes.first { parts.append(p.status.label) }
        if tab.broadcast != .off { parts.append("브로드캐스트 \(tab.broadcast.label)") }
        if selected { parts.append("보는 중") }
        return parts.joined(separator: ", ")
    }
}

private struct PaneRow: View {
    @ObservedObject var pane: TerminalPane
    let focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            GroupChip(group: pane.group)
            StatusIcon(pane: pane)
            Text(pane.title).lineLimit(1).fontWeight(focused ? .semibold : .regular)
            Text(pane.subtitle).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("패널 \(pane.displayName), \(pane.status.label)\(pane.group.map { ", 그룹 \($0 + 1)" } ?? "")\(focused ? ", 선택됨" : "")")
    }
}

/// 연결 상태: 아이콘 모양 + 색 (색만으로 구분하지 않음)
private struct StatusIcon: View {
    @ObservedObject var pane: TerminalPane

    var body: some View {
        Image(systemName: pane.status.symbol)
            .foregroundStyle(color)
            .help(pane.status.label)
            .accessibilityLabel(pane.status.label)
    }

    private var color: Color {
        switch pane.status {
        case .connected: return .green
        case .failed: return .red
        case .disconnected: return .orange
        default: return .secondary
        }
    }
}
