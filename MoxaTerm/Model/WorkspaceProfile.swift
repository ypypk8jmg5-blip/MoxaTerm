import Foundation
import SwiftUI

/// 작업 공간 프로필: 열려 있던 탭·분할 배치·각 패널의 연결을 통째로 저장해 두었다가 그대로 다시 연다.
/// 비밀번호는 여기에 넣지 않는다. 저장된 세션은 키체인의 비밀번호로 자동 로그인하고,
/// 빠른 접속으로 연 연결은 다시 열 때 비밀번호를 묻는다(키 인증이면 묻지 않음).
struct WorkspaceProfile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var tabs: [TabSnapshot]
    var selectedTab: Int = 0
    var savedAt = Date()

    var paneCount: Int { tabs.reduce(0) { $0 + $1.root.paneCount } }

    /// ‘탭 2개 · 패널 5개’
    var summary: String {
        tabs.count == 1 ? "패널 \(paneCount)개" : "탭 \(tabs.count)개 · 패널 \(paneCount)개"
    }
}

struct TabSnapshot: Codable, Hashable {
    /// 사용자가 붙인 탭 이름 (없으면 자동)
    var title: String?
    var root: LayoutNode
    var broadcast: String = BroadcastMode.off.rawValue
    /// 패널 순서(왼쪽 위부터) 기준 번호
    var focusedPane: Int = 0
    var zoomedPane: Int?
    /// 이 탭의 패널들이 이동한 폴더 (최근 것부터). 예전 파일에는 없다.
    var directories: [DirectoryVisit]?
}

/// 탭의 패널이 이동한 폴더 하나. 탭의 모든 패널이 같은 기록을 함께 쓴다.
struct DirectoryVisit: Codable, Hashable, Identifiable {
    var path: String
    /// 어디의 폴더인가: 로컬 셸이면 "이 Mac", SSH 면 user@host
    var origin: String
    var id: String { origin + "\u{0}" + path }
}

/// workspaces.json — 이름 붙여 저장한 작업 공간들과, 마지막으로 종료할 때의 작업 공간
@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var saved: [WorkspaceProfile] = []
    @Published private(set) var last: WorkspaceProfile?
    /// 종료 직전 창마다의 화면 (창이 하나면 [last])
    @Published private(set) var lastSession: [WorkspaceProfile] = []

    private let url = AppPaths.support.appendingPathComponent("workspaces.json")
    private let legacyURL = AppPaths.support.appendingPathComponent("layouts.json")

    private struct FileFormat: Codable {
        var version = 1
        var saved: [WorkspaceProfile]
        var last: WorkspaceProfile?
        var lastSession: [WorkspaceProfile]?
    }

    init() {
        load()
        migrateLegacyLayouts()
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601   // decoder 와 같은 형식이어야 다시 읽힌다
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            let file = try Self.decoder.decode(FileFormat.self, from: data)
            saved = file.saved
            last = file.last
            lastSession = file.lastSession ?? (file.last.map { [$0] } ?? [])
        } catch {
            // 다음 저장이 덮어쓰기 전에 원본을 남겨 둔다
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("workspaces.unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: url, to: backup)
            NSLog("MoxaTerm: workspaces.json 을 읽지 못했습니다 (\(error)). 백업: \(backup.path)")
        }
    }

    /// 예전 ‘탭 레이아웃’(layouts.json)은 탭 하나짜리 작업 공간으로 옮긴다
    private func migrateLegacyLayouts() {
        guard let data = try? Data(contentsOf: legacyURL),
              let old = try? JSONDecoder().decode([LegacySavedLayout].self, from: data), !old.isEmpty else { return }
        for l in old where !saved.contains(where: { $0.name == l.name }) {
            saved.append(WorkspaceProfile(id: l.id, name: l.name, tabs: [TabSnapshot(title: l.name, root: l.root)]))
        }
        save()
        try? FileManager.default.moveItem(at: legacyURL, to: legacyURL.appendingPathExtension("migrated"))
    }

    private func save() {
        guard let data = try? Self.encoder.encode(FileFormat(saved: saved, last: last, lastSession: lastSession)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    func profile(named name: String) -> WorkspaceProfile? { saved.first { $0.name == name } }

    /// 같은 이름이 있으면 덮어쓴다 (id 는 유지)
    func add(_ w: WorkspaceProfile) {
        var w = w
        if let i = saved.firstIndex(where: { $0.name == w.name }) {
            w.id = saved[i].id
            saved[i] = w
        } else {
            saved.append(w)
        }
        save()
    }

    func delete(_ id: UUID) {
        saved.removeAll { $0.id == id }
        save()
    }

    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let i = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[i].name = name
        save()
    }

    func setLastSession(_ list: [WorkspaceProfile]) {
        lastSession = list
        last = list.first
        save()
    }

    /// 마지막 작업 공간 요약: ‘창 2개 · 패널 7개’
    var lastSummary: String {
        let panes = lastSession.reduce(0) { $0 + $1.paneCount }
        return lastSession.count > 1 ? "창 \(lastSession.count)개 · 패널 \(panes)개" : (last?.summary ?? "")
    }
}
