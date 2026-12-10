import SwiftUI
import AppKit

/// Design tokens: the values a card, a spacing gap or a severity colour
/// should have, decided once instead of at each of the 8 call sites that
/// used to hand-roll them (`.quaternary.opacity(0.25)` in seven places and
/// `0.22` in an eighth; corner radii of 5, 6 and 8 depending on which view
/// wrote it).
///
/// Nothing here decides whether a number is good or bad — that judgement
/// stays in lib/thresholds.sh, per CLAUDE.md. `Health` still arrives from
/// CLI-derived state; everything below only says which colour draws it.
enum Theme {

    // MARK: - Spacing

    /// A starting scale for new surfaces, not a census of the old ones —
    /// existing views use a wider spread of values (6 and 10 are common)
    /// and were left alone here; this task is the foundation, not a
    /// layout pass. The redesign tasks that build new views reach for
    /// these; retro-fitting old views happens when a view is rebuilt,
    /// not before.
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
    }

    // MARK: - Corner radius

    enum Radius {
        /// The one card radius. Seven of eight hand-rolled cards already
        /// used 8; ExpertPanel's raw-JSON box was the outlier at 6, and
        /// this being the only radius `.cardStyle()` reaches for is what
        /// fixes that drift.
        static let card: CGFloat = 8
        /// The dropdown's row-hover highlight — smaller than a card on
        /// purpose, since it marks an inline hover state, not a
        /// container.
        static let control: CGFloat = 5
        /// The route card and popover container radius from the redesign mockup.
        static let routeCard: CGFloat = 12
        /// Rounded pill badge radius.
        static let pill: CGFloat = 20
        /// Status icon box radius.
        static let statusIcon: CGFloat = 9
    }

    // MARK: - Color tokens

    /// Adaptive colors matching docs/design/hopwatch-menu.mockup.html in
    /// light mode, with a deliberate 3-tier dark-mode slate surface hierarchy
    /// (Canvas `#14161A` < Card `#1E222A` < Elevated Node `#272C36`) and
    /// WCAG AA verified foreground/background contrast ratios.
    enum ColorToken {
        private static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        }

        private static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            }
        }

        static let inkNS = adaptive(light: srgb(0x243248), dark: srgb(0xEDF1F7))
        static let mutedNS = adaptive(light: srgb(0x57657A), dark: srgb(0xAEB7C6))
        static let quietNS = adaptive(light: srgb(0x647185), dark: srgb(0x949FB1))
        static let lineNS = adaptive(light: srgb(0xE3E8EF), dark: srgb(0x343B48))

        /// Tier 1 (Canvas): dropdown and dashboard window backdrops.
        static let dropdownBackgroundNS = adaptive(light: srgb(0xF6F8FB), dark: srgb(0x16191F))
        static let detailBackgroundNS = adaptive(light: srgb(0xFFFFFF), dark: srgb(0x14161A))

        /// Tier 2 (Surface): primary cards, panels, and footers.
        static let cardBackgroundNS = adaptive(light: srgb(0xF8FAFC), dark: srgb(0x1E222A))
        static let footerBackgroundNS = adaptive(light: srgb(0xF5F7FA), dark: srgb(0x191C23))

        /// Tier 3 (Elevated): interactive hop nodes, pills, and floating controls.
        static let nodeBackgroundNS = adaptive(light: srgb(0xFFFFFF), dark: srgb(0x272C36))
        static let neutralWashNS = adaptive(light: srgb(0xEEF1F5), dark: srgb(0x262B35))

        /// Semantic status accents & opaque dark washes (avoids washed-out translucent mud).
        static let blueNS = adaptive(light: srgb(0x2865D9), dark: srgb(0x60A5FA))
        static let blueWashNS = adaptive(light: srgb(0xEDF3FF), dark: srgb(0x192942))

        static let greenNS = adaptive(light: srgb(0x257962), dark: srgb(0x34D399))
        static let greenWashNS = adaptive(light: srgb(0xE9F5EF), dark: srgb(0x163128))

        static let amberNS = adaptive(light: srgb(0x95600F), dark: srgb(0xFBBF24))
        static let amberWashNS = adaptive(light: srgb(0xFFF5E3), dark: srgb(0x322614))

        static let redNS = adaptive(light: srgb(0xAE3E36), dark: srgb(0xF87171))
        static let redWashNS = adaptive(light: srgb(0xFDEBEA), dark: srgb(0x351A1C))

        static let ink = Color(nsColor: inkNS)
        static let muted = Color(nsColor: mutedNS)
        static let quiet = Color(nsColor: quietNS)
        static let line = Color(nsColor: lineNS)
        static let dropdownBackground = Color(nsColor: dropdownBackgroundNS)
        static let cardBackground = Color(nsColor: cardBackgroundNS)
        static let footerBackground = Color(nsColor: footerBackgroundNS)
        static let nodeBackground = Color(nsColor: nodeBackgroundNS)
        static let detailBackground = Color(nsColor: detailBackgroundNS)
        static let blue = Color(nsColor: blueNS)
        static let green = Color(nsColor: greenNS)
        static let greenWash = Color(nsColor: greenWashNS)
        static let amber = Color(nsColor: amberNS)
        static let amberWash = Color(nsColor: amberWashNS)
        static let neutralWash = Color(nsColor: neutralWashNS)
        static let blueWash = Color(nsColor: blueWashNS)
        static let red = Color(nsColor: redNS)
        static let redWash = Color(nsColor: redWashNS)
    }

    // MARK: - Automated WCAG Contrast & Elevation Audit (V3)

    enum Contrast {
        struct AuditCheck: Sendable {
            let label: String
            let ratio: Double
            let minimum: Double
            var passed: Bool { ratio >= minimum }
        }

        static func resolvedSRGB(_ color: NSColor, dark: Bool) -> (r: Double, g: Double, b: Double) {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            var resolved = color
            appearance?.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
            return (
                Double(resolved.redComponent),
                Double(resolved.greenComponent),
                Double(resolved.blueComponent)
            )
        }

        static func relativeLuminance(of color: NSColor, dark: Bool) -> Double {
            let (r, g, b) = resolvedSRGB(color, dark: dark)
            func linearize(_ c: Double) -> Double {
                c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        static func ratio(foreground: NSColor, background: NSColor, dark: Bool) -> Double {
            let l1 = relativeLuminance(of: foreground, dark: dark)
            let l2 = relativeLuminance(of: background, dark: dark)
            let lighter = max(l1, l2)
            let darker = min(l1, l2)
            return (lighter + 0.05) / (darker + 0.05)
        }

        /// Verifies WCAG AA (>= 4.5:1) contrast for primary, muted, quiet, and semantic
        /// foreground tokens on their surfaces in both light and dark modes.
        static func auditTokenContrast() -> [AuditCheck] {
            var checks: [AuditCheck] = []
            for isDark in [false, true] {
                let mode = isDark ? "dark" : "light"
                let pairs: [(String, NSColor, NSColor, Double)] = [
                    ("ink on detailBackground", ColorToken.inkNS, ColorToken.detailBackgroundNS, 4.5),
                    ("ink on cardBackground", ColorToken.inkNS, ColorToken.cardBackgroundNS, 4.5),
                    ("ink on nodeBackground", ColorToken.inkNS, ColorToken.nodeBackgroundNS, 4.5),
                    ("muted on cardBackground", ColorToken.mutedNS, ColorToken.cardBackgroundNS, 4.5),
                    ("muted on dropdownBackground", ColorToken.mutedNS, ColorToken.dropdownBackgroundNS, 4.5),
                    ("muted on nodeBackground", ColorToken.mutedNS, ColorToken.nodeBackgroundNS, 4.5),
                    ("quiet on cardBackground", ColorToken.quietNS, ColorToken.cardBackgroundNS, 4.5),
                    ("green on greenWash", ColorToken.greenNS, ColorToken.greenWashNS, 4.5),
                    ("amber on amberWash", ColorToken.amberNS, ColorToken.amberWashNS, 4.5),
                    ("red on redWash", ColorToken.redNS, ColorToken.redWashNS, 4.5),
                    ("blue on blueWash", ColorToken.blueNS, ColorToken.blueWashNS, 4.5),
                ]
                for (name, fg, bg, minRatio) in pairs {
                    let r = ratio(foreground: fg, background: bg, dark: isDark)
                    checks.append(AuditCheck(label: "[\(mode)] \(name)", ratio: r, minimum: minRatio))
                }
            }
            return checks
        }

        /// Verifies dark mode maintains a strictly monotonic 3-tier surface hierarchy:
        /// Tier 1 Canvas (`detailBackground`) < Tier 2 Card (`cardBackground`) < Tier 3 Node (`nodeBackground`).
        static func darkElevationHierarchyIsDistinct() -> Bool {
            let canvas = relativeLuminance(of: ColorToken.detailBackgroundNS, dark: true)
            let card = relativeLuminance(of: ColorToken.cardBackgroundNS, dark: true)
            let node = relativeLuminance(of: ColorToken.nodeBackgroundNS, dark: true)
            let border = relativeLuminance(of: ColorToken.lineNS, dark: true)
            return canvas < card && card < node && node < border
        }
    }

    /// The opacity every hand-rolled card multiplied `.quaternary` by.
    /// One view (NetworksView) had drifted to 0.22; the other seven used
    /// 0.25, so 0.25 is what `.cardStyle()` uses.
    static let cardOpacity: Double = 0.25

    // MARK: - Fonts

    enum Font {
        /// Menu-bar and dropdown IP addresses: small enough to sit beside
        /// the status dot without crowding it, and monospaced so digits
        /// don't jitter the layout as they change. No built-in semantic
        /// text style is this exact size, so it is named here rather than
        /// left as a bare literal at each call site.
        static let compactMonospace = SwiftUI.Font.system(size: 11, design: .monospaced)

        /// The raw-JSON disclosure in ExpertPanel: dense output where
        /// fitting more of it on screen matters more than matching the
        /// app's normal type scale.
        static let rawJSONMonospace = SwiftUI.Font.system(size: 10, design: .monospaced)
    }
}

// MARK: - Card modifier

extension View {
    /// The one card background+corner-radius definition, replacing every
    /// `.background(.quaternary.opacity(...), in: RoundedRectangle(cornerRadius: ...))`
    /// this app used to hand-roll per view. Deliberately takes no
    /// parameters: a card that needs a different radius needs a named
    /// token and a reason, not an argument.
    func cardStyle() -> some View {
        background(.quaternary.opacity(Theme.cardOpacity),
                   in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    /// Caps a block of running prose at a readable measure.
    ///
    /// Two reasons, one of them structural. The typographic one is
    /// ordinary: a sentence set 700pt wide is hard to track back to the
    /// start of the next line, and these views hold whole paragraphs of
    /// explanation.
    ///
    /// The structural one is why this is a shared modifier rather than a
    /// per-view judgement call. An uncapped `Text` reports its *ideal*
    /// width as the width of the whole sentence on one line, and a
    /// view's ideal width is what `NavigationSplitView` weighs when it
    /// decides whether the sidebar still fits beside the detail. One long
    /// unbroken sentence in a corner of a screen was therefore setting
    /// the width at which the whole window drops its sidebar: measured
    /// offscreen with `NSHostingView`, Trends' ideal width was 699pt, and
    /// 699 of that was the coverage note's prose. None of these views
    /// declares a hard minimum width — they all shrink to zero — so the
    /// ideal is the only number in play.
    ///
    /// The default is a measure, not a magic number: ~560pt is roughly 90
    /// characters at this app's body size, the upper end of what reads
    /// comfortably. Pass a narrower one for captions.
    func proseWidth(_ measure: CGFloat = 560) -> some View {
        frame(maxWidth: measure, alignment: .leading)
    }
}

// MARK: - Severity colour

/// The one place the three health states become a colour, in whichever
/// framework the call site needs it in. Three views and the menu-bar dot
/// used to each make this decision for themselves; a fourth palette was a
/// fourth chance for the dot to disagree with the report it summarises.
extension Health {
    var tint: Color {
        switch self {
        case .healthy:  return .green
        case .warning:  return .yellow
        case .critical: return .red
        case .paused:   return .secondary
        case .checking: return .blue
        }
    }

    /// AppKit form, for the menu-bar dot. See `MenuBarLabel.dot(for:)` for
    /// why that image is rasterised with an explicit `NSColor` rather than
    /// tinted with `tint` above.
    var nsColor: NSColor {
        switch self {
        case .healthy:  return .systemGreen
        case .warning:  return .systemYellow
        case .critical: return .systemRed
        // Not a status colour: a paused dot is furniture, and colouring it
        // would put it back in the same visual family as the three that do
        // mean something. `secondaryLabelColor` reads as "off" in both
        // light and dark menu bars.
        case .paused:   return .secondaryLabelColor
        case .checking: return .systemBlue
        }
    }
}

extension StageResolver.PillTone {
    var color: Color {
        switch self {
        case .green: return Theme.ColorToken.green
        case .amber: return Theme.ColorToken.amber
        case .red:   return Theme.ColorToken.red
        case .blue:  return Theme.ColorToken.blue
        case .muted: return Theme.ColorToken.muted
        }
    }

    var background: Color {
        switch self {
        case .green: return Theme.ColorToken.greenWash
        case .amber: return Theme.ColorToken.amberWash
        case .red:   return Theme.ColorToken.redWash
        case .blue:  return Theme.ColorToken.blueWash
        case .muted: return Theme.ColorToken.neutralWash
        }
    }
}
