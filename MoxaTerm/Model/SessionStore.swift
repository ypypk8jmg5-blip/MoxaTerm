import Foundation
import SwiftUI

/// 세션 목록 (Application Support/MoxaTerm/sessions.json)
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var profiles: [SessionProfile] = []
    @Published var extraFolders: [String] = []

    private let url = AppPaths.support.appendingPathComponent("sessions.json")

    private struct FileFormat: Codable {
        var version = 1
        var profiles: [SessionProfile]
        var folders: [String]
    }

    init() {
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601   // save() 와 같은 형식
        do {
            let file = try dec.decode(FileFormat.self, from: data)
            profiles = file.profiles
            extraFolders = file.folders
        } catch {
            // 다음 저장이 빈 목록으로 덮어쓰기 전에 원본을 옆에 남겨 둔다
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = url.deletingLastPathComponent().appendingPathComponent("sessions.unreadable-\(stamp).json")
            try? FileManager.default.copyItem(at: url, to: backup)
            NSLog("MoxaTerm: sessions.json 을 읽지 못했습니다 (\(error)). 백업: \(backup.path)")
        }
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(FileFormat(profiles: profiles, folders: extraFolders)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func profile(_ id: UUID) -> SessionProfile? { profiles.first { $0.id == id } }

    func upsert(_ p: SessionProfile) {
        var p = p
        p.isTemporary = false
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
        save()
    }

    func add(contentsOf list: [SessionProfile]) {
        profiles.append(contentsOf: list)
        save()
    }

    func delete(_ ids: Set<UUID>) {
        for id in ids { Keychain.delete(id); CredentialCache.shared.clear(id) }
        profiles.removeAll { ids.contains($0.id) }
        save()
    }

    func duplicate(_ p: SessionProfile) -> SessionProfile {
        var copy = p
        copy.id = UUID()
        copy.name = p.displayName + " 사본"
        copy.lastConnected = nil
        upsert(copy)
        return copy
    }

    func markConnected(_ id: UUID) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].lastConnected = Date()
        save()
    }

    func move(_ ids: Set<UUID>, toFolder folder: String) {
        for i in profiles.indices where ids.contains(profiles[i].id) { profiles[i].folder = folder }
        save()
    }

    func addFolder(_ path: String) {
        let p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !p.isEmpty, !allFolders.contains(p) else { return }
        extraFolders.append(p)
        save()
    }

    func renameFolder(_ old: String, to new: String) {
        let new = new.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        for i in profiles.indices {
            let f = profiles[i].folder
            if f == old { profiles[i].folder = new }
            else if f.hasPrefix(old + "/") { profiles[i].folder = new + f.dropFirst(old.count) }
        }
        extraFolders = extraFolders.map { $0 == old ? new : ($0.hasPrefix(old + "/") ? new + $0.dropFirst(old.count) : $0) }
        save()
    }

    func deleteFolder(_ folder: String) {
        // 폴더만 지우고 안의 세션은 상위 폴더로 옮긴다
        let parent = (folder as NSString).deletingLastPathComponent
        for i in profiles.indices where profiles[i].folder == folder || profiles[i].folder.hasPrefix(folder + "/") {
            profiles[i].folder = parent
        }
        extraFolders.removeAll { $0 == folder || $0.hasPrefix(folder + "/") }
        save()
    }

    var allFolders: [String] {
        var set = Set(extraFolders)
        for p in profiles where !p.folder.isEmpty {
            var parts: [String] = []
            for comp in p.folder.split(separator: "/") {
                parts.append(String(comp))
                set.insert(parts.joined(separator: "/"))
            }
        }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var recent: [SessionProfile] {
        profiles.filter { $0.lastConnected != nil }
            .sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
            .prefix(5).map { $0 }
    }

    func sessions(inFolder folder: String, recursive: Bool = false) -> [SessionProfile] {
        profiles.filter { recursive ? ($0.folder == folder || $0.folder.hasPrefix(folder + "/")) : $0.folder == folder }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    // MARK: 가져오기

    /// 반환: 새로 추가된 개수 (같은 호스트·사용자·포트는 건너뜀)
    @discardableResult
    func importProfiles(_ list: [SessionProfile]) -> Int {
        let existing = Set(profiles.map { "\($0.username)@\($0.host):\($0.port)" })
        let new = list.filter { !existing.contains("\($0.username)@\($0.host):\($0.port)") }
        add(contentsOf: new)
        return new.count
    }
}

// MARK: - 저장된 레이아웃 (Terminator 의 layouts)

struct SavedLayout: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var root: LayoutNode
}

indirect enum LayoutNode: Codable, Hashable {
    /// profileID == nil 이면 로컬 셸
    case pane(profileID: UUID?, group: Int?)
    case split(axis: SplitAxis, ratio: Double, first: LayoutNode, second: LayoutNode)

    var paneCount: Int {
        switch self {
        case .pane: return 1
        case .split(_, _, let a, let b): return a.paneCount + b.paneCount
        }
    }
}

enum SplitAxis: String, Codable {
    /// 좌우로 나란히
    case horizontal
    /// 위아래로
    case vertical
}

@MainActor
final class LayoutStore: ObservableObject {
    @Published private(set) var layouts: [SavedLayout] = []
    private let url = AppPaths.support.appendingPathComponent("layouts.json")

    init() {
        if let data = try? Data(contentsOf: url), let l = try? JSONDecoder().decode([SavedLayout].self, from: data) {
            layouts = l
        }
    }

    func add(_ l: SavedLayout) {
        layouts.removeAll { $0.name == l.name }
        layouts.append(l)
        save()
    }

    func delete(_ id: UUID) {
        layouts.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(layouts) { try? data.write(to: url, options: .atomic) }
    }
}
