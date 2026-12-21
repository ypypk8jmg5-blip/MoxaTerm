import Foundation

/// 다른 프로그램의 세션 목록 가져오기
enum Importers {
    /// ~/.ssh/config 의 Host 블록 (와일드카드 제외)
    static func sshConfig(at url: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh/config")) -> [SessionProfile] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var result: [SessionProfile] = []
        var current: [SessionProfile] = []

        func flush() {
            result.append(contentsOf: current.filter { !$0.host.isEmpty })
            current = []
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\""))
            switch key {
            case "host":
                flush()
                for alias in value.split(separator: " ") where !alias.contains("*") && !alias.contains("?") && !alias.hasPrefix("!") {
                    var p = SessionProfile()
                    p.name = String(alias)
                    p.host = String(alias)
                    p.folder = "SSH config"
                    current.append(p)
                }
            case "match":
                flush()
            case "hostname":
                for i in current.indices { current[i].host = value }
            case "user":
                for i in current.indices { current[i].username = value }
            case "port":
                for i in current.indices { current[i].port = Int(value) ?? 22 }
            case "identityfile":
                for i in current.indices where current[i].keyPath.isEmpty {
                    current[i].keyPath = value
                    current[i].auth = .auto
                }
            case "forwardx11":
                for i in current.indices { current[i].x11Forwarding = value.lowercased() == "yes" }
            default:
                break
            }
        }
        flush()
        return result
    }

    /// MobaXterm 세션 내보내기 파일 (.mxtsessions, INI 형식).
    /// 예: [Bookmarks_1] / SubRep=운영\DB / ImgNum=41 / web01=#109#0%10.0.0.5%22%root%%-1%-1%...
    static func mobaXterm(at url: URL) -> [SessionProfile] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        // MobaXterm 은 보통 UTF-8(BOM 포함) 또는 CP949 로 저장한다
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue))))
            ?? String(decoding: data, as: UTF8.self)
        var result: [SessionProfile] = []
        var folder = ""
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            if line.hasPrefix("[") { folder = ""; continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eq)...])
            if key == "SubRep" {
                folder = value.replacingOccurrences(of: "\\", with: "/")
                continue
            }
            if key == "ImgNum" { continue }
            // 세션 줄: "#109#0%host%port%user%..." (109 = SSH)
            let segs = value.split(separator: "#", omittingEmptySubsequences: true)
            guard segs.count >= 2, segs[0] == "109" else { continue }
            let fields = segs[1].split(separator: "%", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4, !fields[1].isEmpty else { continue }
            var p = SessionProfile()
            p.name = key
            p.host = fields[1]
            p.port = Int(fields[2]) ?? 22
            p.username = fields[3]
            p.folder = folder.isEmpty ? "MobaXterm" : "MobaXterm/" + folder
            // 14번째 필드 근처에 개인 키 경로가 들어 있다 (Windows 경로이므로 참고용으로만 메모에 남김)
            if let key = fields.first(where: { $0.lowercased().hasSuffix(".ppk") || $0.lowercased().contains("id_rsa") }) {
                p.note = "MobaXterm 키 경로: \(key)"
            }
            result.append(p)
        }
        return result
    }
}
