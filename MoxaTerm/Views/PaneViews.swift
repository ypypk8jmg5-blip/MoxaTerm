import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 터미널 NSView 호스트

/// 패널의 터미널 NSView 를 화면에 붙인다. 분할 구조가 바뀌어도 같은 NSView 를 옮겨 붙이므로
/// 스크롤백과 연결이 유지된다.
struct TerminalHost: NSViewRepresentable {
    let pane: TerminalPane
    let isFocused: Bool

    final class Coordinator {
        var wasFocused = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> HostContainer {
        let c = HostContainer()
        c.pane = pane
        c.attach()
        return c
    }

    func updateNSView(_ c: HostContainer, context: Context) {
        c.pane = pane
        c.attach()
        // 포커스가 '바뀐 순간'에만 키보드를 가져온다. 매번 가져오면 사이드바를 키보드로 쓸 수 없다.
        if isFocused && !context.coordinator.wasFocused {
            let view = pane.terminalView
            DispatchQueue.main.async {
                if let w = view.window, w.firstResponder !== view { w.makeFirstResponder(view) }
            }
        }
        context.coordinator.wasFocused = isFocused
    }

    final class HostContainer: NSView {
        var pane: TerminalPane?
        /// 화면 구조가 바뀌는 동안 같은 패널의 컨테이너가 잠깐 둘 존재할 수 있다(최대화 전환 등).
        /// 터미널은 '창에 붙어 있는' 컨테이너만 가질 수 있고, 창에서 떨어지는 컨테이너는 넘겨준다.
        private static let live = NSHashTable<HostContainer>.weakObjects()

        override init(frame: NSRect) {
            super.init(frame: frame)
            Self.live.add(self)
        }
        required init?(coder: NSCoder) { fatalError() }

        func attach() {
            guard window != nil, let t = pane?.terminalView else { return }
            if t.superview !== self {
                subviews.forEach { $0.removeFromSuperview() }
                t.removeFromSuperview()
                t.frame = bounds
                t.autoresizingMask = [.width, .height]
                addSubview(t)
                t.needsLayout = true
                t.needsDisplay = true
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                attach()
                return
            }
            guard let pane, let t = subviews.first, t === pane.terminalView else { return }
            t.removeFromSuperview()
            let heir = Self.live.allObjects.first { $0 !== self && $0.pane === pane && $0.window != nil }
            heir?.attach()
        }

        override func layout() {
            super.layout()
            subviews.first?.frame = bounds
            if bounds.width > 50, bounds.height > 30, let pane {
                DispatchQueue.main.async { pane.startIfNeeded() }
            }
        }
    }
}

// MARK: - 분할 트리

struct SplitNodeView: View {
    @ObservedObject var node: SplitNode
    @ObservedObject var tab: TerminalTab

    var body: some View {
        if let pane = node.pane {
            PaneView(pane: pane, tab: tab)
        } else if let a = node.first, let b = node.second {
            GeometryReader { geo in
                let horizontal = node.axis == .horizontal
                let total = horizontal ? geo.size.width : geo.size.height
                let handle: CGFloat = 6
                let firstLen = min(max(80, (total - handle) * node.ratio), max(80, total - handle - 80))
                Group {
                    if horizontal {
                        HStack(spacing: 0) {
                            SplitNodeView(node: a, tab: tab).frame(width: firstLen)
                            SplitHandle(node: node, total: total)
                            SplitNodeView(node: b, tab: tab)
                        }
                    } else {
                        VStack(spacing: 0) {
                            SplitNodeView(node: a, tab: tab).frame(height: firstLen)
                            SplitHandle(node: node, total: total)
                            SplitNodeView(node: b, tab: tab)
                        }
                    }
                }
                .coordinateSpace(name: node.id)
            }
        }
    }
}

/// 분할 경계. 마우스로 끌거나, VoiceOver/키보드로 조절할 수 있다.
struct SplitHandle: View {
    @ObservedObject var node: SplitNode
    let total: CGFloat
    @State private var hovering = false

    var body: some View {
        let horizontal = node.axis == .horizontal
        Rectangle()
            .fill(hovering ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor))
            .frame(width: horizontal ? 6 : nil, height: horizontal ? nil : 6)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside { (horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(node.id))
                    .onChanged { v in
                        let pos = horizontal ? v.location.x : v.location.y
                        node.ratio = min(0.9, max(0.1, pos / max(total, 1)))
                    }
            )
            .onTapGesture(count: 2) { node.ratio = 0.5 }
            .help("끌어서 크기 조절 · 두 번 클릭하면 반반")
            .accessibilityElement()
            .accessibilityLabel(horizontal ? "좌우 분할 경계" : "위아래 분할 경계")
            .accessibilityValue("\(Int(node.ratio * 100))퍼센트")
            .accessibilityAdjustableAction { dir in
                switch dir {
                case .increment: node.ratio = min(0.9, node.ratio + 0.05)
                case .decrement: node.ratio = max(0.1, node.ratio - 0.05)
                @unknown default: break
                }
            }
    }
}

// MARK: - 패널

struct PaneView: View {
    @ObservedObject var pane: TerminalPane
    @ObservedObject var tab: TerminalTab
    @EnvironmentObject var workspace: Workspace
    @State private var dropTargeted = false
    @State private var fileDropTargeted = false

    private var isFocused: Bool { tab.focusedPaneID == pane.id || tab.panes.count == 1 }
    private var receives: Bool { tab.receivesBroadcast(pane) }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(pane: pane, tab: tab, isFocused: isFocused, receives: receives, dropTargeted: $dropTargeted)
            ZStack(alignment: .bottom) {
                TerminalHost(pane: pane, isFocused: isFocused)
                    .accessibilityLabel("터미널 \(pane.displayName)")
                if case .disconnected(let msg) = pane.status {
                    DisconnectedBanner(pane: pane, message: msg)
                } else if case .failed(let msg) = pane.status {
                    DisconnectedBanner(pane: pane, message: msg)
                }
            }
            .overlay {
                if fileDropTargeted {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.08))
                        .overlay(Text(fileDropHint).padding(8).background(.regularMaterial, in: Capsule()).padding(8))
                        .allowsHitTesting(false)
                }
            }
            // 다른 패널의 파일 창에서 끌어 온 파일을 이 패널의 현재 폴더로 보낸다 (확인 창이 열린다)
            .onDrop(of: pane.isLocal ? [] : [.moxaRemoteFile], isTargeted: $fileDropTargeted) { providers in
                RemoteFileDrag.load(providers) { drags in workspace.requestSend(drags, to: pane) }
                return true
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(borderColor, lineWidth: isFocused && tab.panes.count > 1 ? 2 : (receives ? 2 : 0))
                .allowsHitTesting(false)
        )
        .contentShape(Rectangle())
    }

    private var fileDropHint: String {
        if RemoteFileDrag.current == pane.id { return "같은 패널의 파일입니다" }
        return "여기에 놓으면 \(pane.displayName):\(FileBrowserModel.defaultDirectory(for: pane)) 로 보냅니다"
    }

    private var borderColor: Color {
        if receives { return .orange }
        return isFocused ? .accentColor : .clear
    }
}

struct PaneHeader: View {
    @ObservedObject var pane: TerminalPane
    @ObservedObject var tab: TerminalTab
    let isFocused: Bool
    let receives: Bool
    @Binding var dropTargeted: Bool
    @EnvironmentObject var workspace: Workspace
    /// 좁은 패널에서는 제목이 잘리지 않도록 보조 정보와 버튼을 줄인다(메뉴와 단축키로는 계속 쓸 수 있다)
    @State private var width: CGFloat = 1000
    @Environment(\.uiScale) private var scale
    private var compact: Bool { width < 420 * scale }
    private var tiny: Bool { width < 300 * scale }

    var body: some View {
        HStack(spacing: 6) {
            GroupChip(group: pane.group)
            statusIcon
            // 제목을 누르면 이 탭에서 이동한 폴더 기록 → 고르면 이 패널이 그 폴더로 이동
            Button {
                workspace.focus(pane, makeFirstResponder: false)
                workspace.historyPaneID = workspace.historyPaneID == pane.id ? nil : pane.id
            } label: {
                HStack(spacing: 4) {
                    Text(pane.title)
                        .font(.system(size: 12 * scale, weight: isFocused ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !compact {
                        Text(pane.subtitle)
                            .font(.system(size: 11 * scale))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8 * scale, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .help("누르면 이 탭에서 이동한 폴더를 보고 그 폴더로 이동합니다 (⌘⇧H)")
            .accessibilityLabel("\(pane.title), 이동한 폴더 보기")
            .popover(isPresented: Binding(get: { workspace.historyPaneID == pane.id },
                                          set: { if !$0, workspace.historyPaneID == pane.id { workspace.historyPaneID = nil } }),
                     arrowEdge: .bottom) {
                DirectoryHistoryView(pane: pane, tab: tab) { workspace.historyPaneID = nil }
                    .environmentObject(workspace)
            }
            Spacer(minLength: 4)
            if receives {
                Group {
                    if compact {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    } else {
                        Label("입력 공유", systemImage: "dot.radiowaves.left.and.right")
                    }
                }
                .font(.system(size: 11 * scale, weight: .semibold))
                .foregroundStyle(.orange)
                .help("브로드캐스트: 이 패널도 입력을 함께 받습니다")
                .accessibilityLabel("입력 공유 중")
            }
            if !tiny {
                HeaderButton(symbol: "rectangle.split.2x1", label: "오른쪽으로 분할 (⌘D)") { workspace.split(pane, axis: .horizontal) }
                HeaderButton(symbol: "rectangle.split.1x2", label: "아래로 분할 (⌘⇧D)") { workspace.split(pane, axis: .vertical) }
                if tab.panes.count > 1 {
                    HeaderButton(symbol: tab.zoomedPaneID == pane.id ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 label: tab.zoomedPaneID == pane.id ? "원래 크기로 (⌘⇧↩)" : "패널 최대화 (⌘⇧↩)") { workspace.toggleZoom(pane) }
                }
            }
            Menu {
                Button("오른쪽으로 분할 (⌘D)") { workspace.split(pane, axis: .horizontal) }
                Button("아래로 분할 (⌘⇧D)") { workspace.split(pane, axis: .vertical) }
                if tab.panes.count > 1 {
                    Button(tab.zoomedPaneID == pane.id ? "원래 크기로 (⌘⇧↩)" : "패널 최대화 (⌘⇧↩)") { workspace.toggleZoom(pane) }
                    Button("새 탭으로 떼기 (⌘⌥B)") { workspace.breakOutPane(pane) }
                }
                Divider()
                Picker("브로드캐스트 그룹", selection: Binding(get: { pane.group }, set: { pane.group = $0; workspace.objectWillChange.send() })) {
                    Text("그룹 없음").tag(Int?.none)
                    ForEach(0..<BroadcastGroup.count, id: \.self) { g in
                        Text(BroadcastGroup.name(g)).tag(Int?.some(g))
                    }
                }
                if !pane.status.isAlive {
                    Button("다시 연결") { pane.reconnect() }
                }
                if !pane.isLocal {
                    Button("셸에 폴더 따라가기 연동 넣기") { pane.installFolderTracking() }
                }
                if let p = pane.profile, p.isTemporary {
                    Button("세션 목록에 저장…") { workspace.editingProfile = p }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 12 * scale))
                    .accessibilityLabel("패널 메뉴")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22 * scale)
            .help("패널 메뉴: 브로드캐스트 그룹, 다시 연결 등")
            .accessibilityLabel("패널 메뉴")
            HeaderButton(symbol: "xmark", label: "패널 닫기 (⌘W)") { workspace.close(pane) }
        }
        .padding(.horizontal, 8)
        .frame(height: 26 * scale)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { width = g.size.width }
                .onChange(of: g.size.width) { _, w in width = w }
        })
        .background(headerBackground)
        .contentShape(Rectangle())
        .onTapGesture { workspace.focus(pane) }
        .draggable(pane.id.uuidString)
        .dropDestination(for: String.self) { items, _ in
            guard let s = items.first, let other = tab.panes.first(where: { $0.id.uuidString == s }), other !== pane else { return false }
            tab.swap(other, pane)
            announce("패널 위치를 바꿨습니다")
            return true
        } isTargeted: { dropTargeted = $0 }
        .help("제목 막대를 다른 패널의 제목 막대로 끌면 위치가 바뀝니다")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pane.displayName) 패널, \(pane.status.label)\(pane.group.map { ", 그룹 \($0 + 1)" } ?? "")\(isFocused ? ", 선택됨" : "")")
    }

    private var headerBackground: some View {
        Group {
            if dropTargeted { Color.accentColor.opacity(0.35) }
            else if let g = pane.group { BroadcastGroup.colors[g].opacity(isFocused ? 0.35 : 0.2) }
            else { Color(nsColor: isFocused ? .selectedContentBackgroundColor : .windowBackgroundColor).opacity(isFocused ? 0.35 : 1) }
        }
    }

    @ViewBuilder private var statusIcon: some View {
        if pane.status == .connecting {
            ProgressView().controlSize(.mini).frame(width: 14)
                .accessibilityLabel("연결 중")
        } else {
            Image(systemName: pane.status.symbol)
                .foregroundStyle(statusColor)
                .font(.system(size: 11))
                .help(pane.status.label)
                .accessibilityLabel(pane.status.label)
        }
    }

    private var statusColor: Color {
        switch pane.status {
        case .connected: return .green
        case .failed: return .red
        case .disconnected: return .orange
        default: return .secondary
        }
    }
}

/// 그룹 표시: 색 + 숫자 (색만으로 구분하지 않음)
struct GroupChip: View {
    let group: Int?
    var body: some View {
        if let g = group {
            Text("\(g + 1)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(Circle().fill(BroadcastGroup.colors[g]))
                .help(BroadcastGroup.name(g))
                .accessibilityLabel(BroadcastGroup.name(g))
        }
    }
}

struct HeaderButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @Environment(\.uiScale) private var scale
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11 * scale))
                .frame(width: 20 * scale, height: 20 * scale)
                .contentShape(Rectangle())   // 글자 모양이 아니라 네모 전체를 누를 수 있게
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct DisconnectedBanner: View {
    @ObservedObject var pane: TerminalPane
    let message: String
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(.orange)
            Text(message).lineLimit(2)
            Spacer()
            Button("다시 연결") { pane.reconnect() }
                .help("다시 연결 (⌘R 또는 터미널에서 Enter)")
            Button("닫기") { workspace.close(pane) }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pane.displayName) \(pane.status.label): \(message)")
    }
}

// MARK: - 탭

struct TabContentView: View {
    @ObservedObject var tab: TerminalTab

    var body: some View {
        if let z = tab.zoomedPane {
            PaneView(pane: z, tab: tab)
        } else {
            SplitNodeView(node: tab.root, tab: tab)
        }
    }
}

struct TabBar: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                        TabButton(tab: tab, index: index, selected: workspace.selectedTab?.id == tab.id)
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
            Button {
                workspace.open(nil)
            } label: {
                Image(systemName: "plus").frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("새 로컬 터미널 탭 (⌘T)")
            .accessibilityLabel("새 로컬 터미널 탭")
            .padding(.trailing, 6)
        }
        .frame(height: 32)
        .background(Color(nsColor: .underPageBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("탭 목록")
    }
}

struct TabButton: View {
    @ObservedObject var tab: TerminalTab
    let index: Int
    let selected: Bool
    @EnvironmentObject var workspace: Workspace
    @State private var hovering = false
    @Environment(\.uiScale) private var scale

    var body: some View {
        HStack(spacing: 6) {
            if index < 9 {
                Text("\(index + 1)")
                    .font(.system(size: 10 * scale, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            if tab.broadcast != .off {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.orange).font(.system(size: 10 * scale))
                    .accessibilityLabel("브로드캐스트 켜짐")
            }
            Text(tab.title).lineLimit(1).font(.system(size: 12 * scale, weight: selected ? .semibold : .regular))
            if tab.panes.count > 1 {
                Text("\(tab.panes.count)").font(.system(size: 10 * scale)).padding(.horizontal, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.2)))
                    .accessibilityLabel("패널 \(tab.panes.count)개")
            }
            Button {
                workspace.closeTab(tab)
            } label: {
                Image(systemName: "xmark").font(.system(size: 9 * scale, weight: .bold))
                    .frame(width: 16 * scale, height: 16 * scale)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .opacity(hovering || selected ? 1 : 0.3)
            .help("탭 닫기 (⌘⇧W)")
            .accessibilityLabel("\(tab.title) 탭 닫기")
        }
        .padding(.horizontal, 10)
        .frame(height: 26 * scale)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color(nsColor: .controlBackgroundColor) : (hovering ? Color.secondary.opacity(0.1) : .clear)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor.opacity(0.6) : .clear))
        .onHover { hovering = $0 }
        .onTapGesture { workspace.selectTab(tab) }
        .contextMenu {
            Button("이름 바꾸기…") { workspace.renamingTab = tab }
            Divider()
            Button("새 창으로 옮기기") { workspace.moveTabToNewWindow(tab) }
                .disabled(workspace.tabs.count < 2)
            MoveTabMenu(workspace: workspace, tab: tab)
            Divider()
            Button("탭 닫기") { workspace.closeTab(tab) }
        }
        .help(index < 9 ? "⌘\(index + 1) · 우클릭: 이름 바꾸기, 다른 창으로 옮기기" : tab.title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("탭 \(index + 1): \(tab.title)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.selectTab(tab) }
        // 묶인 요소 안의 닫기 버튼은 VoiceOver 로 따로 누를 수 없으므로 동작으로 제공한다
        .accessibilityAction(named: "탭 닫기") { workspace.closeTab(tab) }
        .accessibilityAction(named: "이름 바꾸기") { workspace.renamingTab = tab }
        .accessibilityAction(named: "새 창으로 옮기기") { workspace.moveTabToNewWindow(tab) }
        .accessibilityValue(tab.panes.count > 1 ? "패널 \(tab.panes.count)개" : "")
    }
}
