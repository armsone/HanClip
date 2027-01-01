import UIKit

/// 병기스타일 테마 선택값. 앱과 공유 확장이 함께 사용한다.
enum HanClipThemeMode: String, CaseIterable {
    case automatic = "auto"
    case light
    case night
    case ultron

    static let storageKey = "hanClipThemeMode"

    /// 로고를 짧게 눌렀을 때의 순환 순서. 자동은 순환에 넣지 않는다.
    static let quickCycleModes: [HanClipThemeMode] = [.light, .night, .ultron]

    /// 저장된 값에는 이전 테마 이름이 남아 있을 수 있으므로 현재 모드로 정규화한다.
    static func resolvedMode(from rawValue: String?) -> HanClipThemeMode {
        switch rawValue {
        case "friday", "medium", "readableComfort":
            return .light
        case "jarvis", "dark":
            return .night
        default:
            // "automatic", 삭제된 커스텀 테마, 알 수 없는 값은 모두 자동이다.
            return HanClipThemeMode(rawValue: rawValue ?? "") ?? .automatic
        }
    }

    var nextQuickMode: HanClipThemeMode {
        let modes = Self.quickCycleModes
        guard let index = modes.firstIndex(of: self) else { return .light }
        return modes[(index + 1) % modes.count]
    }

    /// 실제로 화면에 칠하는 팔레트. 자동은 별도 팔레트 없이 라이트/나이트 중 하나다.
    var appliedMode: HanClipThemeMode {
        guard self == .automatic else { return self }
        return HanClipSystemAppearance.isDark ? .night : .light
    }

    var isDarkAppearance: Bool {
        appliedMode != .light
    }

    var interfaceStyle: UIUserInterfaceStyle {
        isDarkAppearance ? .dark : .light
    }

    /// 앱 창에 지정하는 값. 자동은 강제 지정을 풀어 기기 OS를 그대로 따른다.
    var windowStyle: UIUserInterfaceStyle {
        self == .automatic ? .unspecified : interfaceStyle
    }

    var displayName: String {
        switch self {
        case .automatic:
            return "자동"
        case .light:
            return "라이트"
        case .night:
            return "나이트"
        case .ultron:
            return "울트론"
        }
    }

    /// 자동일 때는 화면의 밝기 특성을 따라 즉시 다시 칠해지는 동적 색을 돌려준다.
    func color(_ token: KeyPath<HanClipPalette, UIColor>) -> UIColor {
        guard self == .automatic else {
            return HanClipPalette.palette(for: self)[keyPath: token]
        }
        let light = HanClipPalette.light[keyPath: token]
        let night = HanClipPalette.night[keyPath: token]
        return UIColor { traits in
            traits.userInterfaceStyle == .dark ? night : light
        }
    }
}

struct HanClipPalette {
    let background: UIColor
    let card: UIColor
    let surface: UIColor
    let surface2: UIColor
    let text: UIColor
    let muted: UIColor
    let border: UIColor
    let accent: UIColor
    let onAccent: UIColor

    static let light = HanClipPalette(
        background: rgb(0xF7EFE3),
        card: rgb(0xFFFAF1),
        surface: rgb(0xFFFDF8),
        surface2: rgb(0xF0E2CC),
        text: rgb(0x2A1F16),
        muted: rgb(0x725B45),
        border: rgb(0xE8D8C0),
        accent: rgb(0x9A4A12),
        onAccent: rgb(0xFFFFFF)
    )

    static let night = HanClipPalette(
        background: rgb(0x0C1420),
        card: rgb(0x121C2B),
        surface: rgb(0x162337),
        surface2: rgb(0x1C2D44),
        text: rgb(0xE3EDF7),
        muted: rgb(0x8DA2B8),
        border: rgb(0x20324A),
        accent: rgb(0x4CC2E6),
        onAccent: rgb(0x04202B)
    )

    static let ultron = HanClipPalette(
        background: rgb(0x121316),
        card: rgb(0x1A1C20),
        surface: rgb(0x202328),
        surface2: rgb(0x272A30),
        text: rgb(0xE6E7EA),
        muted: rgb(0x8E929B),
        border: rgb(0x2B2E34),
        accent: rgb(0xF2566A),
        onAccent: rgb(0x1A0508)
    )

    static func palette(for mode: HanClipThemeMode) -> HanClipPalette {
        switch mode.appliedMode {
        case .night:
            return night
        case .ultron:
            return ultron
        case .light, .automatic:
            return light
        }
    }

    private static func rgb(_ value: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// 기기 OS의 밝은/어두운 모드. 창이나 호스트 앱이 강제한 외관과 섞이지 않도록 화면에서 읽는다.
enum HanClipSystemAppearance {
    static var isDark: Bool {
        UIScreen.main.traitCollection.userInterfaceStyle == .dark
    }
}

enum HanClipThemeStore {
    private static let appGroup = "group.com.intosharp.hanclip"

    /// 앱의 저장값을 새 선택값으로 옮기고 공유 확장에도 알린다.
    static func migrateStoredSelection() {
        let stored = UserDefaults.standard.string(
            forKey: HanClipThemeMode.storageKey
        )
        save(HanClipThemeMode.resolvedMode(from: stored))
    }

    static func save(_ mode: HanClipThemeMode) {
        UserDefaults.standard.set(
            mode.rawValue,
            forKey: HanClipThemeMode.storageKey
        )
        UserDefaults(suiteName: appGroup)?.set(
            mode.rawValue,
            forKey: HanClipThemeMode.storageKey
        )
    }

    /// 공유 확장에서 읽는 앱의 선택값.
    static var sharedSelection: HanClipThemeMode {
        HanClipThemeMode.resolvedMode(
            from: UserDefaults(suiteName: appGroup)?.string(
                forKey: HanClipThemeMode.storageKey
            )
        )
    }
}
