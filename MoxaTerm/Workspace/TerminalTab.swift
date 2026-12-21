import SwiftUI

/// 분할 트리의 노드. 잎(leaf)이면 패널 하나, 아니면 두 자식을 axis 방향으로 나눈다.
@MainActor
final class SplitNode: ObservableObject, Identifiable {
    let id = UUID()
    @Published var pane: TerminalPane?
    @Published var axis: SplitAxis = .horizontal
    @Published var first: SplitNode?
    @Published var second: SplitNode?
    @Published var ratio: CGFloat = 0.5
    weak var parent: SplitNode?

    init(pane: TerminalPane) {
        self.pane = pane
    }

    init(axis: SplitAxis, first: SplitNode, second: SplitNode, ratio: CGFloat = 0.5) {
        self.axis = axis
        self.first = first
        self.second = second
        self.ratio = ratio
        first.parent = self
        second.parent = self
    }

    var isLeaf: Bool { pane != nil }

    func leaves() -> [TerminalPane] {
        if let pane { return [pane] }
        return (first?.leaves() ?? []) + (second?.leaves() ?? [])
    }

    func find(_ target: TerminalPane) -> SplitNode? {
        if pane === target { return self }
        return first?.find(target) ?? second?.find(target)
    }

    /// 단위 사각형(0~1) 안에서 각 패널이 차지하는 영역
    func frames(in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [(TerminalPane, CGRect)] {
        if let pane { return [(pane, rect)] }
        guard let first, let second else { return [] }
        let (a, b): (CGRect, CGRect)
        if axis == .horizontal {
            a = CGRect(x: rect.minX, y: rect.minY, width: rect.width * ratio, height: rect.height)
            b = CGRect(x: rect.minX + rect.width * ratio, y: rect.minY, width: rect.width * (1 - ratio), height: rect.height)
        } else {
            a = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * ratio)
            b = CGRect(x: rect.minX, y: rect.minY + rect.height * ratio, width: rect.width, height: rect.height * (1 - ratio))
        }
        return first.frames(in: a) + second.frames(in: b)
    }

    /// 같은 방향 분할이 이어진 경우 칸 수에 비례해 나눈다 (Terminator 의 '균등 분할')
    func equalize() {
        guard let first, let second else { return }
        first.equalize()
        second.equalize()
        let w1 = CGFloat(first.weight(along: axis)), w2 = CGFloat(second.weight(along: axis))
        ratio = w1 / (w1 + w2)
    }

    private func weight(along a: SplitAxis) -> Int {
        guard !isLeaf, let first, let second, axis == a else { return 1 }
        return first.weight(along: a) + second.weight(along: a)
    }

    func layoutNode() -> LayoutNode {
        if let pane {
            let profile = pane.profile
            return .pane(profileID: profile?.isTemporary == true ? nil : profile?.id,
                         group: pane.group,
                         connection: profile,          // 비밀번호는 SessionProfile 에 없다
                         directory: pane.currentDirectory)
        }
        return .split(axis: axis, ratio: Double(ratio), first: first!.layoutNode(), second: second!.layoutNode())
    }
}

enum BroadcastMode: String, CaseIterable, Identifiable {
    case off, group, all
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "끔"
        case .group: return "같은 그룹에만"
        case .all: return "이 탭의 모든 패널"
        }
    }
}

enum FocusDirection { case left, right, up, down }

/// 탭 하나 = 분할된 패널 묶음
@MainActor
final class TerminalTab: ObservableObject, Identifiable {
    let id = UUID()
    @Published var root: SplitNode
    @Published var focusedPaneID: UUID?
    @Published var zoomedPaneID: UUID?
    @Published var broadcast: BroadcastMode = .off
    @Published var customTitle: String?
    /// 이 탭의 패널들이 이동한 폴더 (최근 것부터). 패널 제목을 누르면 보이고, 고르면 그 패널이 그 폴더로 이동한다.
    @Published private(set) var directoryHistory: [DirectoryVisit] = []
    static let historyLimit = 30

    /// 폴더 이동을 기록한다. 같은 곳은 맨 앞으로 옮긴다.
    func recordDirectory(_ path: String, origin: String) {
        let visit = DirectoryVisit(path: path, origin: origin)
        if directoryHistory.first == visit { return }
        directoryHistory.removeAll { $0 == visit }
        directoryHistory.insert(visit, at: 0)
        if directoryHistory.count > Self.historyLimit { directoryHistory.removeLast(directoryHistory.count - Self.historyLimit) }
    }

    func clearDirectoryHistory() { directoryHistory.removeAll() }

    /// 작업 공간을 다시 열 때 저장해 둔 기록을 되살린다
    func restoreDirectoryHistory(_ list: [DirectoryVisit]) {
        directoryHistory = Array(list.prefix(Self.historyLimit))
    }

    init(root: SplitNode) {
        self.root = root
        focusedPaneID = root.leaves().first?.id
    }

    var panes: [TerminalPane] { root.leaves() }

    func snapshot() -> TabSnapshot {
        let list = panes
        return TabSnapshot(title: customTitle,
                           root: root.layoutNode(),
                           broadcast: broadcast.rawValue,
                           focusedPane: list.firstIndex { $0.id == focusedPaneID } ?? 0,
                           zoomedPane: list.firstIndex { $0.id == zoomedPaneID },
                           directories: directoryHistory.isEmpty ? nil : directoryHistory)
    }
    var focusedPane: TerminalPane? { panes.first { $0.id == focusedPaneID } ?? panes.first }
    var zoomedPane: TerminalPane? { panes.first { $0.id == zoomedPaneID } }

    var title: String { customTitle ?? automaticTitle }

    /// 이름을 따로 정하지 않았을 때의 탭 이름 (포커스된 패널 이름)
    var automaticTitle: String {
        let list = panes
        guard let f = focusedPane else { return "빈 탭" }
        return list.count == 1 ? f.displayName : "\(f.displayName) 외 \(list.count - 1)"
    }

    func split(_ pane: TerminalPane, axis: SplitAxis, with newPane: TerminalPane) {
        guard let leaf = root.find(pane) else { return }
        let a = SplitNode(pane: pane)
        let b = SplitNode(pane: newPane)
        leaf.pane = nil
        leaf.axis = axis
        leaf.ratio = 0.5
        leaf.first = a
        leaf.second = b
        a.parent = leaf
        b.parent = leaf
        focusedPaneID = newPane.id
        zoomedPaneID = nil
    }

    /// 패널을 트리에서 뺀다. 탭이 비면 true.
    func remove(_ pane: TerminalPane) -> Bool {
        guard let leaf = root.find(pane) else { return panes.isEmpty }
        if zoomedPaneID == pane.id { zoomedPaneID = nil }
        guard let parent = leaf.parent else { return true }
        let sibling = parent.first === leaf ? parent.second! : parent.first!
        // 형제의 내용을 부모로 끌어올린다
        parent.pane = sibling.pane
        parent.axis = sibling.axis
        parent.ratio = sibling.ratio
        parent.first = sibling.first
        parent.second = sibling.second
        parent.first?.parent = parent
        parent.second?.parent = parent
        if focusedPaneID == pane.id { focusedPaneID = parent.leaves().first?.id }
        return false
    }

    func swap(_ a: TerminalPane, _ b: TerminalPane) {
        guard let na = root.find(a), let nb = root.find(b), na !== nb else { return }
        na.pane = b
        nb.pane = a
    }

    func equalize() { root.equalize() }

    func neighbor(of pane: TerminalPane, _ dir: FocusDirection) -> TerminalPane? {
        let frames = root.frames()
        guard let me = frames.first(where: { $0.0 === pane })?.1 else { return nil }
        let center = CGPoint(x: me.midX, y: me.midY)
        let candidates = frames.filter { other in
            guard other.0 !== pane else { return false }
            let r = other.1
            switch dir {
            case .left: return r.maxX <= me.minX + 0.001 && r.minY < me.maxY && r.maxY > me.minY
            case .right: return r.minX >= me.maxX - 0.001 && r.minY < me.maxY && r.maxY > me.minY
            case .up: return r.maxY <= me.minY + 0.001 && r.minX < me.maxX && r.maxX > me.minX
            case .down: return r.minY >= me.maxY - 0.001 && r.minX < me.maxX && r.maxX > me.minX
            }
        }
        return candidates.min { a, b in
            hypot(a.1.midX - center.x, a.1.midY - center.y) < hypot(b.1.midX - center.x, b.1.midY - center.y)
        }?.0
    }

    /// 브로드캐스트 대상 (보낸 패널 포함)
    func broadcastTargets(from pane: TerminalPane) -> [TerminalPane] {
        switch broadcast {
        case .off: return [pane]
        case .all: return panes.filter { $0.status == .connected }
        case .group:
            guard let g = pane.group else { return [pane] }
            return panes.filter { $0.group == g && $0.status == .connected }
        }
    }

    func receivesBroadcast(_ pane: TerminalPane) -> Bool {
        switch broadcast {
        case .off: return false
        case .all: return true
        case .group:
            guard let g = focusedPane?.group else { return false }
            return pane.group == g
        }
    }

    /// n개 패널을 격자로 배치한 트리 (행 단위로 쌓는다)
    static func grid(_ panes: [TerminalPane]) -> SplitNode {
        let n = panes.count
        let cols = Int(ceil(sqrt(Double(n))))
        let rowCount = Int(ceil(Double(n) / Double(cols)))
        var rows: [[TerminalPane]] = []
        var i = 0
        for r in 0..<rowCount {
            // 남은 패널을 남은 행에 고르게
            let remainingRows = rowCount - r
            let take = Int(ceil(Double(n - i) / Double(remainingRows)))
            rows.append(Array(panes[i..<min(n, i + take)]))
            i += take
        }
        func chain(_ nodes: [SplitNode], _ axis: SplitAxis) -> SplitNode {
            if nodes.count == 1 { return nodes[0] }
            let head = nodes[0]
            let rest = chain(Array(nodes.dropFirst()), axis)
            return SplitNode(axis: axis, first: head, second: rest, ratio: 1 / CGFloat(nodes.count))
        }
        let rowNodes = rows.map { chain($0.map { SplitNode(pane: $0) }, .horizontal) }
        return chain(rowNodes, .vertical)
    }
}
