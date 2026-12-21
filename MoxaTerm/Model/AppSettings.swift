import AppKit
import SwiftTerm
import SwiftUI

/// 앱 설정 (UserDefaults)
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    /// 한 탭에 열 수 있는 접속창(패널) 수. 탭과 창 수에는 제한이 없다.
    static let maxPanes = 10

    private let d = UserDefaults.standard

    @Published var fontName: String { didSet { d.set(fontName, forKey: "fontName") } }
    @Published var fontSize: Double { didSet { d.set(fontSize, forKey: "fontSize") } }
    @Published var themeID: String { didSet { d.set(themeID, forKey: "themeID") } }
    @Published var scrollback: Int { didSet { d.set(scrollback, forKey: "scrollback") } }
    @Published var copyOnSelect: Bool { didSet { d.set(copyOnSelect, forKey: "copyOnSelect") } }
    @Published var rightClickPaste: Bool { didSet { d.set(rightClickPaste, forKey: "rightClickPaste") } }
    @Published var confirmClose: Bool { didSet { d.set(confirmClose, forKey: "confirmClose") } }
    @Published var requireTouchID: Bool { didSet { d.set(requireTouchID, forKey: "requireTouchID") } }
    @Published var keepAliveSeconds: Int { didSet { d.set(keepAliveSeconds, forKey: "keepAlive") } }
    @Published var downloadFolder: String { didSet { d.set(downloadFolder, forKey: "downloadFolder") } }
    @Published var autoShowFiles: Bool { didSet { d.set(autoShowFiles, forKey: "autoShowFiles") } }
    @Published var largeUI: Bool { didSet { d.set(largeUI, forKey: "largeUI") } }
    /// 시작할 때 지난번 종료 직전의 탭·분할·연결을 다시 연다
    @Published var restoreLastWorkspace: Bool { didSet { d.set(restoreLastWorkspace, forKey: "restoreLastWorkspace") } }
    @Published var announceStatus: Bool { didSet { d.set(announceStatus, forKey: "announceStatus") } }
    @Published var showHiddenFiles: Bool { didSet { d.set(showHiddenFiles, forKey: "showHiddenFiles") } }

    private init() {
        d.register(defaults: [
            "fontName": "SF Mono", "fontSize": 13.0, "themeID": "dark", "scrollback": 10000,
            "copyOnSelect": true, "rightClickPaste": true, "confirmClose": true, "requireTouchID": false,
            "keepAlive": 30, "downloadFolder": NSHomeDirectory() + "/Downloads", "autoShowFiles": true,
            "largeUI": false, "restoreLastWorkspace": false, "announceStatus": true, "showHiddenFiles": false,
        ])
        fontName = d.string(forKey: "fontName")!
        fontSize = d.double(forKey: "fontSize")
        themeID = d.string(forKey: "themeID")!
        scrollback = d.integer(forKey: "scrollback")
        copyOnSelect = d.bool(forKey: "copyOnSelect")
        rightClickPaste = d.bool(forKey: "rightClickPaste")
        confirmClose = d.bool(forKey: "confirmClose")
        requireTouchID = d.bool(forKey: "requireTouchID")
        keepAliveSeconds = d.integer(forKey: "keepAlive")
        downloadFolder = d.string(forKey: "downloadFolder")!
        autoShowFiles = d.bool(forKey: "autoShowFiles")
        largeUI = d.bool(forKey: "largeUI")
        restoreLastWorkspace = d.bool(forKey: "restoreLastWorkspace")
        announceStatus = d.bool(forKey: "announceStatus")
        showHiddenFiles = d.bool(forKey: "showHiddenFiles")
    }

    var terminalFont: NSFont {
        let size = CGFloat(fontSize)
        if fontName == "SF Mono" || fontName.isEmpty { return .monospacedSystemFont(ofSize: size, weight: .regular) }
        return NSFont(name: fontName, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    var theme: TerminalTheme { TerminalTheme.all.first { $0.id == themeID } ?? TerminalTheme.all[0] }

    static var monospacedFonts: [String] {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })
        return ["SF Mono"] + families.filter { $0 != "SF Mono" && !$0.hasPrefix(".") }.sorted()
    }

    func zoom(_ delta: Double) {
        fontSize = min(40, max(8, fontSize + delta))
    }
}

/// 상태 변화를 VoiceOver 로 읽어 준다.
@MainActor
func announce(_ message: String) {
    guard AppSettings.shared.announceStatus else { return }
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                         userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
}

// MARK: - 터미널 색 테마

struct TerminalTheme: Identifiable {
    var id: String
    var name: String
    var foreground: NSColor
    var background: NSColor
    var cursor: NSColor
    var selection: NSColor
    var ansi: [NSColor]  // 16색

    static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    static let all: [TerminalTheme] = [
        TerminalTheme(
            id: "dark", name: "어두운 기본", foreground: hex(0xE6E6E6), background: hex(0x1B1D21),
            cursor: hex(0xF5C542), selection: hex(0x3E5A80),
            ansi: [0x1B1D21, 0xF0605D, 0x8BD46A, 0xF3C566, 0x5CA8F5, 0xC88BEB, 0x58C9D8, 0xD9D9D9,
                   0x6B7280, 0xFF8582, 0xA9E58C, 0xFFDA8A, 0x8CC4FF, 0xDDB0F5, 0x86E2EE, 0xFFFFFF].map(hex)),
        TerminalTheme(
            id: "light", name: "밝은 기본", foreground: hex(0x1F2328), background: hex(0xFFFFFF),
            cursor: hex(0x0969DA), selection: hex(0xB6D7FF),
            ansi: [0x24292F, 0xCF222E, 0x116329, 0x7D4E00, 0x0550AE, 0x8250DF, 0x1B7C83, 0x6E7781,
                   0x57606A, 0xA40E26, 0x1A7F37, 0x633C01, 0x218BFF, 0xA475F9, 0x3192AA, 0x8C959F].map(hex)),
        TerminalTheme(
            id: "contrast", name: "고대비 (저시력용)", foreground: hex(0xFFFFFF), background: hex(0x000000),
            cursor: hex(0xFFFF00), selection: hex(0x0000CC),
            ansi: [0x000000, 0xFF5555, 0x55FF55, 0xFFFF55, 0x7FB2FF, 0xFF77FF, 0x55FFFF, 0xFFFFFF,
                   0xBBBBBB, 0xFF8888, 0x88FF88, 0xFFFF99, 0xAACCFF, 0xFFAAFF, 0x99FFFF, 0xFFFFFF].map(hex)),
        TerminalTheme(
            id: "solarized", name: "Solarized Dark", foreground: hex(0x93A1A1), background: hex(0x002B36),
            cursor: hex(0x93A1A1), selection: hex(0x073642),
            ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                   0x586E75, 0xCB4B16, 0x93A1A1, 0x839496, 0x6C71C4, 0xD33682, 0x93A1A1, 0xFDF6E3].map(hex)),
    ]

    @MainActor
    func apply(to view: TerminalView) {
        view.nativeForegroundColor = foreground
        view.nativeBackgroundColor = background
        view.caretColor = cursor
        view.selectedTextBackgroundColor = selection
        let colors = ansi.map { c -> SwiftTerm.Color in
            let rgb = c.usingColorSpace(.sRGB) ?? c
            return SwiftTerm.Color(red: UInt16(rgb.redComponent * 65535), green: UInt16(rgb.greenComponent * 65535),
                                   blue: UInt16(rgb.blueComponent * 65535))
        }
        view.installColors(colors)
    }
}

// MARK: - 큰 화면 요소

/// ‘큰 버튼과 컨트롤’을 켰을 때 직접 그린 작은 요소(패널 제목 막대, 탭, 상태 표시줄 등)를 키우는 배율.
/// 시스템 컨트롤은 controlSize 로 커지지만, 직접 크기를 정한 요소는 이 값을 곱해야 함께 커진다.
private struct UIScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }

extension EnvironmentValues {
    var uiScale: CGFloat {
        get { self[UIScaleKey.self] }
        set { self[UIScaleKey.self] = newValue }
    }
}
