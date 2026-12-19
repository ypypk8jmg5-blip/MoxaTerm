import Foundation

/// 저장해 두고 여러 연결에 붙여 쓰는 접속 후 스크립트
struct StartupScript: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// 한 줄에 명령 하나. 빈 줄과 # 으로 시작하는 줄은 보내지 않는다.
    var body: String

    var lineCount: Int { Self.commands(from: body).count }

    /// 셸에 보낼 줄만 골라낸다 (zsh 는 기본으로 대화형 셸의 # 주석을 명령으로 해석하므로 빼고 보낸다)
    static func commands(from text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
            .filter {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return !t.isEmpty && !t.hasPrefix("#")
            }
    }
}

/// scripts.json — 스크립트 보관함. 패널(접속 시)과 설정 화면이 함께 쓰므로 하나만 둔다.
@MainActor
final class ScriptStore: ObservableObject {
    static let shared = ScriptStore()

    @Published private(set) var scripts: [StartupScript] = []
    private let url = AppPaths.support.appendingPathComponent("scripts.json")

    private init() {
        if let data = try? Data(contentsOf: url) {
            do {
                scripts = try JSONDecoder().decode([StartupScript].self, from: data)
            } catch {
                let backup = url.deletingLastPathComponent()
                    .appendingPathComponent("scripts.unreadable-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.copyItem(at: url, to: backup)
                NSLog("MoxaTerm: scripts.json 을 읽지 못했습니다 (\(error)). 백업: \(backup.path)")
            }
        } else {
            // 처음 실행: 바로 써 볼 수 있는 예시
            scripts = [
                StartupScript(name: "서버 상태 보기", body: "# 접속하자마자 서버 상태를 한눈에\nuname -srm\nuptime\ndf -h / | tail -1"),
                StartupScript(name: "tmux 이어서 열기", body: "# 끊겼던 작업을 그대로 이어 갑니다 (tmux 가 있어야 함)\ntmux attach 2>/dev/null || tmux new"),
            ]
            save()
        }
    }

    private func save() {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(scripts) else { return }
        try? data.write(to: url, options: .atomic)
    }

    func script(_ id: UUID) -> StartupScript? { scripts.first { $0.id == id } }

    func upsert(_ s: StartupScript) {
        if let i = scripts.firstIndex(where: { $0.id == s.id }) { scripts[i] = s } else { scripts.append(s) }
        save()
    }

    func delete(_ id: UUID) {
        scripts.removeAll { $0.id == id }
        save()
    }

    func move(from: IndexSet, to: Int) {
        scripts.move(fromOffsets: from, toOffset: to)
        save()
    }

    /// 세션에 붙인 스크립트들과 세션 전용 명령을 실행 순서대로 펼친다
    func commands(for profile: SessionProfile) -> [String] {
        var out: [String] = []
        for id in profile.startupScriptIDs {
            if let s = script(id) { out += StartupScript.commands(from: s.body) }
        }
        out += StartupScript.commands(from: profile.startupScript)
        return out
    }
}
