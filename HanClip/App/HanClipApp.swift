import Combine
import SwiftUI
import UIKit

enum HanClipTheme {
    static var primary: Color {
        Color(uiColor: primaryUIColor)
    }

    static var secondary: Color {
        Color(uiColor: secondaryUIColor)
    }

    /// 강조색(primary) 면 위의 글자색.
    static var onPrimary: Color {
        color(\.onAccent)
    }

    static var onSecondary: Color {
        color(\.onAccent)
    }

    static func previewColors(
        for mode: HanClipThemeMode
    ) -> (primary: Color, secondary: Color)? {
        guard mode != .automatic else { return nil }
        return (
            Color(uiColor: mode.color(\.accent)),
            Color(uiColor: mode.color(\.muted))
        )
    }

    static var primaryUIColor: UIColor {
        selectedMode.color(\.accent)
    }

    static var secondaryUIColor: UIColor {
        selectedMode.color(\.muted)
    }

    // 영상 제작물은 화면 밝기 특성과 무관하게 지금 적용 중인 팔레트의 고정색을 쓴다.
    static var outputPrimaryUIColor: UIColor {
        HanClipPalette.palette(for: selectedMode).accent
    }

    static var outputSecondaryUIColor: UIColor {
        HanClipPalette.palette(for: selectedMode).muted
    }

    static var outputBackgroundUIColor: UIColor {
        HanClipPalette.palette(for: selectedMode).background
    }

    /// 달력의 토요일 표시색.
    static var lightSecondary: Color {
        Color(uiColor: saturdayUIColor)
    }

    private static var selectedMode: HanClipThemeMode {
        HanClipThemeMode.resolvedMode(
            from: UserDefaults.standard.string(
                forKey: HanClipThemeMode.storageKey
            )
        )
    }

    private static func color(
        _ token: KeyPath<HanClipPalette, UIColor>
    ) -> Color {
        Color(uiColor: selectedMode.color(token))
    }

    private static let saturdayUIColor = UIColor(
        red: 0.0 / 255.0,
        green: 126.0 / 255.0,
        blue: 129.0 / 255.0,
        alpha: 1
    )

    static var background: Color {
        color(\.background)
    }

    static var backgroundWithBlack: Color {
        color(\.background)
    }

    static var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [backgroundWithBlack, background],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static var text: Color {
        color(\.text)
    }

    static var defaultTextBlack: Color {
        Color(uiColor: black90)
    }

    static var primaryText: Color {
        text.opacity(
            selectedMode.isDarkAppearance
                ? 0.92
                : 0.88
        )
    }

    static var secondaryText: Color {
        color(\.muted)
    }

    static var mutedIcon: Color {
        text.opacity(
            selectedMode.isDarkAppearance
                ? 0.52
                : 0.46
        )
    }

    static var panelFill: Color {
        color(\.card)
    }

    static var browserDownloadPanelFill: Color {
        color(\.card)
    }

    static var panelStroke: Color {
        color(\.border)
    }

    static var groupFill: Color {
        color(\.surface)
    }

    static var childFill: Color {
        color(\.surface2)
    }

    static var separator: Color {
        color(\.border)
    }

    private static let black90 = UIColor(
        red: 26.0 / 255.0,
        green: 26.0 / 255.0,
        blue: 26.0 / 255.0,
        alpha: 1
    )
}

/// 켜 둔 화면에서 기기의 밝은/어두운 모드가 바뀌거나 앱으로 돌아오면 화면을 다시 계산한다.
@MainActor
final class HanClipSystemAppearanceObserver: ObservableObject {
    static let shared = HanClipSystemAppearanceObserver()

    @Published private(set) var isDark = HanClipSystemAppearance.isDark

    private var activation: AnyCancellable?

    private init() {
        activation = NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
    }

    func observe(_ windowScene: UIWindowScene) {
        // 장면의 특성은 창에 강제한 외관의 영향을 받지 않아 수동 테마 중의 OS 변경도 알 수 있다.
        windowScene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (_: UIWindowScene, _: UITraitCollection) in
            HanClipSystemAppearanceObserver.shared.refresh()
        }
        refresh()
    }

    private func refresh() {
        let current = HanClipSystemAppearance.isDark
        if current != isDark {
            isDark = current
        }
    }
}

/// 선택한 테마의 밝기를 창 전체(시트 포함)에 지정한다.
struct HanClipWindowAppearance: UIViewRepresentable {
    let style: UIUserInterfaceStyle

    func makeUIView(context: Context) -> StyleView {
        StyleView()
    }

    func updateUIView(_ view: StyleView, context: Context) {
        view.style = style
    }

    final class StyleView: UIView {
        var style = UIUserInterfaceStyle.unspecified {
            didSet { apply() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func apply() {
            window?.overrideUserInterfaceStyle = style
        }
    }
}

/// 병기스타일 공통 테마 아이콘(24×24 벡터).
struct HanClipThemeIcon: View {
    let mode: HanClipThemeMode

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 24, y: size.height / 24)
            let ink = GraphicsContext.Shading.color(HanClipTheme.primary)
            func stroke(_ path: Path, width: CGFloat = 1.7) {
                context.stroke(
                    path,
                    with: ink,
                    style: StrokeStyle(
                        lineWidth: width,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            }
            func circle(_ radius: CGFloat) -> Path {
                Path(
                    ellipseIn: CGRect(
                        x: 12 - radius,
                        y: 12 - radius,
                        width: radius * 2,
                        height: radius * 2
                    )
                )
            }

            switch mode {
            case .automatic:
                stroke(circle(8))
                var half = Path()
                half.addArc(
                    center: CGPoint(x: 12, y: 12),
                    radius: 8,
                    startAngle: .degrees(-90),
                    endAngle: .degrees(90),
                    clockwise: true
                )
                half.closeSubpath()
                context.fill(half, with: ink)
            case .light:
                var hexagon = Path()
                hexagon.addLines([
                    CGPoint(x: 12, y: 3),
                    CGPoint(x: 19.8, y: 7.5),
                    CGPoint(x: 19.8, y: 16.5),
                    CGPoint(x: 12, y: 21),
                    CGPoint(x: 4.2, y: 16.5),
                    CGPoint(x: 4.2, y: 7.5)
                ])
                hexagon.closeSubpath()
                stroke(hexagon)
                context.fill(circle(3), with: ink)
                var rays = Path()
                for (from, to) in [
                    (CGPoint(x: 12, y: 9), CGPoint(x: 12, y: 6.5)),
                    (CGPoint(x: 12, y: 17.5), CGPoint(x: 12, y: 15)),
                    (CGPoint(x: 9, y: 12), CGPoint(x: 6.5, y: 12)),
                    (CGPoint(x: 17.5, y: 12), CGPoint(x: 15, y: 12))
                ] {
                    rays.move(to: from)
                    rays.addLine(to: to)
                }
                stroke(rays, width: 1.4)
            case .night:
                let outer = circle(9)
                    .applying(
                        CGAffineTransform(translationX: 12, y: 12)
                            .rotated(by: -80 * .pi / 180)
                            .translatedBy(x: -12, y: -12)
                    )
                context.stroke(
                    outer,
                    with: ink,
                    style: StrokeStyle(
                        lineWidth: 1.7,
                        lineCap: .round,
                        dash: [15.4, 3.45]
                    )
                )
                stroke(circle(5), width: 1.4)
                context.fill(circle(1.7), with: ink)
            case .ultron:
                var shape = Path()
                shape.move(to: CGPoint(x: 6, y: 4))
                shape.addLine(to: CGPoint(x: 6, y: 13))
                shape.addArc(
                    center: CGPoint(x: 12, y: 13),
                    radius: 6,
                    startAngle: .degrees(180),
                    endAngle: .degrees(0),
                    clockwise: true
                )
                shape.addLine(to: CGPoint(x: 18, y: 4))
                stroke(shape)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

enum HanClipTypography {
    static let screenTitle = Font.system(
        .title3,
        design: .default,
        weight: .semibold
    )
    static let modalTitle = Font.system(
        .headline,
        design: .default,
        weight: .semibold
    )
    static let sectionTitle = Font.system(
        .subheadline,
        design: .default,
        weight: .semibold
    )
    static let body = Font.system(.body, design: .default, weight: .regular)
    static let denseBody = Font.system(
        .callout,
        design: .default,
        weight: .regular
    )
    static let rowTitle = Font.system(
        .callout,
        design: .default,
        weight: .semibold
    )
    static let secondary = Font.system(
        .subheadline,
        design: .default,
        weight: .regular
    )
    static let metadata = Font.system(
        .footnote,
        design: .default,
        weight: .regular
    )
    static let metadataEmphasis = Font.system(
        .footnote,
        design: .default,
        weight: .medium
    )
    static let caption = Font.system(
        .caption,
        design: .default,
        weight: .medium
    )
    static let badge = Font.system(
        .caption,
        design: .default,
        weight: .semibold
    )
    static let primaryNumber = Font.system(
        .title2,
        design: .rounded,
        weight: .semibold
    ).monospacedDigit()
    static let compactNumber = Font.system(
        .footnote,
        design: .monospaced,
        weight: .medium
    ).monospacedDigit()
    static let primaryCTA = Font.system(
        .headline,
        design: .default,
        weight: .semibold
    )

    static func uiFont(
        textStyle: UIFont.TextStyle,
        weight: UIFont.Weight
    ) -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: textStyle
        )
        let font = UIFont.systemFont(
            ofSize: descriptor.pointSize,
            weight: weight
        )
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: font)
    }
}

enum HanClipQuickAction: Equatable {
    case open
    case aiShot
    case photo
    case quick
    case calendar
    case files
    case search

    init?(url: URL) {
        guard url.scheme == "hanclip" else { return nil }

        let actionName = url.host ?? url.pathComponents.dropFirst().first
        switch actionName {
        case "open":
            self = .open
        case "aishot":
            self = .aiShot
        case "photo":
            self = .photo
        case "quick":
            self = .quick
        case "calendar":
            self = .calendar
        case "files":
            self = .files
        case "search":
            self = .search
        default:
            return nil
        }
    }

    init?(shortcutItem: UIApplicationShortcutItem) {
        switch shortcutItem.type {
        case "com.intosharp.hanclip.aishot":
            self = .aiShot
        case "com.intosharp.hanclip.photo":
            self = .photo
        case "com.intosharp.hanclip.quick":
            self = .quick
        case "com.intosharp.hanclip.calendar":
            self = .calendar
        case "com.intosharp.hanclip.files":
            self = .files
        case "com.intosharp.hanclip.search":
            self = .search
        default:
            return nil
        }
    }
}

struct HanClipGlassPanelModifier: ViewModifier {
    let cornerRadius: CGFloat
    var fillOpacity: Double = 0.035
    var strokeOpacity: Double = 0.22
    var shadowOpacity: Double = 0.08

    func body(content: Content) -> some View {
        content
            .background(
                .ultraThinMaterial,
                in: RoundedRectangle(
                    cornerRadius: cornerRadius,
                    style: .continuous
                )
            )
            .background(
                LinearGradient(
                    colors: [
                        Color.white.opacity(fillOpacity),
                        HanClipTheme.secondary.opacity(fillOpacity)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(
                    cornerRadius: cornerRadius,
                    style: .continuous
                )
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: cornerRadius,
                    style: .continuous
                )
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.48),
                            HanClipTheme.primary.opacity(strokeOpacity)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
            .shadow(
                color: HanClipTheme.secondary.opacity(shadowOpacity),
                radius: 12,
                y: 6
            )
    }
}

extension View {
    func hanClipMinimumTapTarget(
        _ size: CGFloat = 44
    ) -> some View {
        frame(minWidth: size, minHeight: size)
            .contentShape(Rectangle())
    }

    func hanClipGlassPanel(
        cornerRadius: CGFloat,
        fillOpacity: Double = 0.035,
        strokeOpacity: Double = 0.22,
        shadowOpacity: Double = 0.08
    ) -> some View {
        modifier(
            HanClipGlassPanelModifier(
                cornerRadius: cornerRadius,
                fillOpacity: fillOpacity,
                strokeOpacity: strokeOpacity,
                shadowOpacity: shadowOpacity
            )
        )
    }
}

@MainActor
final class HanClipQuickActionRouter: ObservableObject {
    static let shared = HanClipQuickActionRouter()

    @Published var pendingAction: HanClipQuickAction?

    func handle(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        guard let action = HanClipQuickAction(shortcutItem: shortcutItem)
        else { return false }

        pendingAction = action
        return true
    }

    func handle(_ url: URL) -> Bool {
        guard let action = HanClipQuickAction(url: url) else { return false }

        pendingAction = action
        return true
    }

    func clear(_ action: HanClipQuickAction) {
        if pendingAction == action {
            pendingAction = nil
        }
    }
}

final class HanClipAppDelegate: NSObject, UIApplicationDelegate {
    let quickActionRouter = HanClipQuickActionRouter.shared
    static var supportedOrientationMask: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        return Self.supportedOrientationMask
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [
            UIApplication.LaunchOptionsKey: Any
        ]?
    ) -> Bool {
        if let shortcutItem = launchOptions?[.shortcutItem]
            as? UIApplicationShortcutItem {
            return !quickActionRouter.handle(shortcutItem)
        }

        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let url = options.urlContexts.first?.url {
            _ = quickActionRouter.handle(url)
        }

        if let shortcutItem = options.shortcutItem {
            _ = quickActionRouter.handle(shortcutItem)
        }

        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = HanClipSceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(quickActionRouter.handle(shortcutItem))
    }
}

final class HanClipSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        if let windowScene = scene as? UIWindowScene {
            HanClipSystemAppearanceObserver.shared.observe(windowScene)
        }

        if let url = connectionOptions.urlContexts.first?.url {
            _ = HanClipQuickActionRouter.shared.handle(url)
        }
    }

    func scene(
        _ scene: UIScene,
        openURLContexts URLContexts: Set<UIOpenURLContext>
    ) {
        guard let url = URLContexts.first?.url else { return }
        _ = HanClipQuickActionRouter.shared.handle(url)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(
            HanClipQuickActionRouter.shared.handle(shortcutItem)
        )
    }
}

@main
struct HanClipApp: App {
    @UIApplicationDelegateAdaptor(HanClipAppDelegate.self)
    private var appDelegate
    @StateObject private var purchaseManager =
        CopyrightPurchaseManager.shared

    init() {
        // 첫 화면을 그리기 전에 이전 저장값을 옮긴다.
        HanClipThemeStore.migrateStoredSelection()
    }

    var body: some Scene {
        WindowGroup {
            EditorView()
                .environmentObject(appDelegate.quickActionRouter)
                .environmentObject(purchaseManager)
                .tint(HanClipTheme.primary)
                .foregroundStyle(HanClipTheme.text)
                .background(HanClipTheme.backgroundGradient)
        }
    }
}
