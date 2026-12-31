import AppKit

/// 만든 사람 · 저장소 링크 · 사용한 오픈 소스. ‘MoxaTerm에 관하여’ 창과 도움말 메뉴에서 쓴다.
enum AboutInfo {
    static let author = "ypypk8jmg5-blip"
    static let repository = URL(string: "https://github.com/ypypk8jmg5-blip/MoxaTerm")!
    static let issues = URL(string: "https://github.com/ypypk8jmg5-blip/MoxaTerm/issues")!

    /// 화면에 보여 주는 버전. 예: "1.4.0 (23)" — 괄호 안은 빌드 번호. 값은 project.yml 과 release.sh 에서 온다.
    static let version: String = {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String else { return short }
        return "\(short) (\(build))"
    }()

    /// 함께 배포되는 오픈 소스 (이름, 라이선스, 주소)
    static let thirdParty: [(String, String, String)] = [
        ("SwiftTerm", "MIT", "https://github.com/migueldeicaza/SwiftTerm"),
        ("libssh2", "BSD-3-Clause", "https://libssh2.org"),
        ("OpenSSL", "Apache-2.0", "https://openssl.org"),
    ]

    static func showPanel() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()])
    }

    private static func credits() -> NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 4
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor, .paragraphStyle: center,
        ]
        let small: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: center,
        ]
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "만든 사람: \(author)\n", attributes: body))
        var link = body
        link[.link] = repository
        s.append(NSAttributedString(string: "github.com/\(author)/MoxaTerm", attributes: link))
        s.append(NSAttributedString(string: "\n\n함께 쓰는 오픈 소스\n", attributes: small))
        for (name, license, url) in thirdParty {
            var l = small
            l[.link] = URL(string: url)
            s.append(NSAttributedString(string: name, attributes: l))
            s.append(NSAttributedString(string: " (\(license))\n", attributes: small))
        }
        return s
    }
}
