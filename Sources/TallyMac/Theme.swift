import SwiftUI
import TallyClient

/// Everything that decides how Tally looks: colors, type, sizes, motion and drawings, from docs/design.md. Views take
/// every one of these from here, so a change of style is a change to this file.
enum Theme {
    // MARK: Colors

    static let page = Color(light: 0xEEF3FA, dark: 0x090F1B)
    static let sheet = Color(light: 0xFFFFFF, dark: 0x131C2C)
    static let raised = Color(light: 0xF3F7FD, dark: 0x1A2538)
    static let ink = Color(light: 0x182640, dark: 0xF2F6FF)
    static let secondary = Color(light: 0x485A73, dark: 0xBACBE3)
    static let edge = Color(light: 0xDCE4F0, dark: 0x263349)
    static let outline = Color(light: 0xB3C1D7, dark: 0x576C8C)
    /// Around a dialog, whose dark sheet is close to the backdrop behind it.
    static let dialogEdge = Color(light: 0xDCE4F0, dark: 0x576C8C)
    static let accent = Color(light: 0x214FC3, dark: 0xA6C5FF)
    static let wash = Color(light: 0xE4ECFF, dark: 0x293E68)
    static let warning = Color(light: 0xA62934, dark: 0xFF9B9B)
    static let track = Color(light: 0xE1E7F1, dark: 0x2F3C54)
    static let remaining = Color(light: 0x087668, dark: 0x6BE1C7)
    static let risk = Color(light: 0x935407, dark: 0xFFCA69)
    static let focus = Color(light: 0x365DCC, dark: 0x8FB4FF)
    /// 56% Secondary on Sheet.
    static let bar = Color(light: 0x99A3AF, dark: 0x717E93)
    static let backdrop = Color(.sRGB, red: 5 / 255, green: 22 / 255, blue: 34 / 255, opacity: 0.5)
    static let shadow = Color(light: 0x102649, dark: 0x000000)

    /// Tells the accounts of one provider apart. It never signals usage.
    static let identities: [(name: String, color: Color)] = [
        ("Monochrome", ink), ("Blue", focus), ("Magenta", Color(light: 0xAE2387, dark: 0xFF8CDB)),
        ("Citron", Color(light: 0x767506, dark: 0xE1E968)), ("Violet", Color(light: 0x724BBC, dark: 0xC4A3FF)),
        ("Sky", Color(light: 0x00749F, dark: 0x57D3FF)),
    ]
    static func identity(_ index: Int) -> Color { identities.indices.contains(index) ? identities[index].color : ink }

    static func color(for level: WindowReading.Level) -> Color {
        switch level {
        case .ok: remaining
        case .risk: risk
        case .low: warning
        case .old: secondary
        }
    }

    // MARK: Type

    struct Face {
        var size: CGFloat
        var weight: Font.Weight
        /// In thousandths of the size.
        var tracking: CGFloat = 0
        var design = Font.Design.default
        var width = Font.Width.standard
        var font: Font { .system(size: size, weight: weight, design: design).width(width) }
    }

    static let pageTitle = Face(size: 24, weight: .bold, tracking: -25)
    static let heading = Face(size: 17, weight: .bold, tracking: -25)
    static let subheading = Face(size: 14, weight: .bold, tracking: -10)
    static let account = Face(size: 14, weight: .bold, tracking: -10)
    static let quota = Face(size: 17, weight: .semibold, tracking: -40)
    static let quotaStrong = Face(size: 17, weight: .bold, tracking: -40)
    static let line = Face(size: 14, weight: .semibold, tracking: -30)
    static let lineStrong = Face(size: 14, weight: .bold, tracking: -30)
    static let body = Face(size: 13, weight: .medium)
    static let strong = Face(size: 13, weight: .semibold)
    static let small = Face(size: 12, weight: .medium)
    static let smallStrong = Face(size: 12, weight: .semibold)
    static let total = Face(size: 30, weight: .bold, tracking: -40)
    static let subtotal = Face(size: 18, weight: .semibold, tracking: -30)
    static let code = Face(size: 22, weight: .semibold, design: .monospaced)
    static let pin = Face(size: 11, weight: .semibold, width: .condensed)
    static let pinStrong = Face(size: 11, weight: .heavy, width: .condensed)
    /// The percent sign after a pin's figure.
    static let pinSign = Face(size: 8, weight: .semibold, width: .condensed)
    static let pinSignStrong = Face(size: 8, weight: .heavy, width: .condensed)

    // MARK: Sizes

    static let panelRadius: CGFloat = 17
    static let controlRadius: CGFloat = 9
    static let tagRadius: CGFloat = 6
    static let controlHeight: CGFloat = 30
    /// The button that opens the chooser, which rows keep free for it.
    static let anotherWidth: CGFloat = 164
    static let popover = CGSize(width: 416, height: 620)
    static let toolbarHeight: CGFloat = 52
    static let footerHeight: CGFloat = 44
    static let settings = CGSize(width: 840, height: 620)
    static let settingsMinimum = CGSize(width: 680, height: 480)
    static let sidebarWidth: CGFloat = 164
    static let popoverMargin: CGFloat = 12
    static let settingsMargin: CGFloat = 24
    static let sheetWidth: CGFloat = 420
    /// The panel width from which rows put the limits beside the account instead of below it.
    static let wideRow: CGFloat = 560
    static let wideActivity: CGFloat = 580

    // MARK: Meter

    static let meterHeight: CGFloat = 12
    static let strokeSlope = tan(14 * CGFloat.pi / 180)
    static let strokeGap: CGFloat = 1.5
    static let strokeGroupGap: CGFloat = 3
    /// How much of the color an ordinary allowance uses. A low or predicted shortfall uses all of it.
    static let calmFill = 0.8
    static let oldFill = 0.5
    /// A disabled control that has no shape of its own.
    static let disabled = 0.45

    // MARK: Motion

    private static func curve(_ seconds: Double) -> Animation { .timingCurve(0.23, 1, 0.32, 1, duration: seconds) }
    static let press = curve(0.1)
    static let release = curve(0.15)
    static let toggle = curve(0.15)
    static let meter = curve(0.18)
    static let appear = curve(0.2)
    static let entranceSeconds = 0.17
    static let revealSeconds = 0.2
    static let entranceCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.23, y: 1), endControlPoint: UnitPoint(x: 0.32, y: 1))

    // MARK: Symbols

    enum Symbol {
        static let refresh = "arrow.clockwise"
        static let back = "chevron.left"
        static let next = "chevron.right"
        static let down = "chevron.down"
        static let up = "chevron.up"
        static let close = "xmark"
        static let check = "checkmark"
        static let pin = "pin.fill"
        static let plus = "plus"
        static let alert = "exclamationmark.triangle"
        static let clock = "clock"
        static let grip = "line.3.horizontal"
        static let connected = "wifi"
        static let offline = "wifi.slash"
        static let general = "gearshape"
        static let accounts = "person.crop.rectangle.stack"
        static let activity = "chart.bar"
        static let machines = "laptopcomputer.and.iphone"
        static func machine(_ icon: MachineIcon) -> String {
            switch icon {
            case .laptop: "laptopcomputer"
            case .desktop: "desktopcomputer"
            case .mini: "macmini"
            case .workstation: "macstudio"
            case .cloud: "cloud"
            default: "server.rack"
            }
        }
    }

    // MARK: Drawings

    /// The menu bar image, the same as assets/brand/TallyTemplate.svg.
    static let menuGlyph = """
        <svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 18 18">
          <path fill="none" stroke="black" stroke-width="1.8" stroke-linecap="round" d="M3 3v12M7 3v12M11 3v12M15 3v12M1.5 13 16.5 5"/>
        </svg>
        """
    /// Four strokes and the crossing slash on the 32-unit app tile.
    static let markArms = "M6 8a1.5 1.5 0 0 1 3 0v16a1.5 1.5 0 0 1-3 0ZM11.67 8a1.5 1.5 0 0 1 3 0v16a1.5 1.5 0 0 1-3 0ZM17.33 8a1.5 1.5 0 0 1 3 0v16a1.5 1.5 0 0 1-3 0ZM23 8a1.5 1.5 0 0 1 3 0v16a1.5 1.5 0 0 1-3 0Z"
    static let markStem = "M4.25 20.2 26.25 9.2a1.68 1.68 0 0 1 1.5 3l-22 11a1.68 1.68 0 0 1-1.5-3Z"
    static let markTile = Color(light: 0x233759, dark: 0x233759)
    static let markBorder = Color(light: 0x233759, dark: 0x607599)

    /// Provider artwork with the same optical bounds as web/src/logos.json.
    static func glyph(_ provider: Integration) -> String {
        let (bounds, path) = switch provider {
        case Subscription.antigravityProvider:
            ("0 0 24 24", "M2 22L10 2H14L22 22H17.5L16 18H8L6.5 22ZM9.5 14H14.5L12 7Z")
        case .anthropic:
            ("4 5 32 32", "M26.9568 9.88184H22.1265L30.7753 31.7848H35.4917L26.9568 9.88184ZM13.028 9.88184L4.4917 31.7848H9.32203L11.2305 27.1793H20.2166L22.0126 31.6724H26.8444L18.0832 9.88184H13.028ZM12.5783 23.1361L15.4987 15.3853L18.5315 23.1361H12.5783Z")
        case .openAI:
            ("3 3 34 34", "M32.8377 17.282C33.2127 16.25 33.3072 15.218 33.2127 14.1875C33.1197 13.1571 32.7447 12.1251 32.2752 11.1876C31.4322 9.78209 30.2127 8.6571 28.8072 8.0001C27.3072 7.34461 25.7127 7.15711 24.1197 7.53211C23.3698 6.78212 22.5253 6.12512 21.5878 5.65713C20.6503 5.18913 19.5253 5.00013 18.4948 5.00013C16.8851 4.99074 15.3125 5.48246 13.9948 6.40712C12.6824 7.34311 11.7449 8.6571 11.2754 10.1571C10.1504 10.4376 9.21289 10.9071 8.27539 11.4696C7.4324 12.1251 6.77541 12.9696 6.21291 13.8126C5.36992 15.2195 5.08792 16.8125 5.27542 18.407C5.46399 19.9968 6.11605 21.496 7.1504 22.718C6.79608 23.7086 6.66795 24.7659 6.77541 25.8124C6.86991 26.8444 7.2449 27.8749 7.7129 28.8124C8.55739 30.2194 9.77538 31.3444 11.1824 31.9999C12.6824 32.6569 14.2753 32.8444 15.8698 32.4694C16.6198 33.2194 17.4628 33.8749 18.4003 34.3444C19.3378 34.8139 20.4628 34.9999 21.4948 34.9999C23.1043 35.0097 24.6769 34.5185 25.9947 33.5944C27.3072 32.6569 28.2447 31.3444 28.7127 29.8444C29.7719 29.6432 30.7682 29.1934 31.6197 28.5319C32.4627 27.8749 33.2127 27.1249 33.6822 26.1874C34.5251 24.7819 34.8071 23.1875 34.6196 21.5945C34.4322 20 33.8697 18.5015 32.8377 17.282ZM21.5878 33.0304C20.0878 33.0304 18.9628 32.5609 17.9323 31.7179C17.9323 31.7179 18.0253 31.6234 18.1198 31.6234L24.1197 28.1554C24.2862 28.0803 24.4196 27.9469 24.4947 27.7804C24.5698 27.636 24.6021 27.4731 24.5877 27.3109V18.875L27.1197 20.375V27.3124C27.1455 28.0547 27.0215 28.7945 26.755 29.4878C26.4885 30.181 26.085 30.8134 25.5687 31.3473C25.0523 31.8811 24.4337 32.3054 23.7497 32.5949C23.0658 32.8843 22.3305 33.0314 21.5878 33.0304ZM9.49488 27.8749C8.83789 26.7499 8.55739 25.4374 8.83789 24.125C8.83789 24.125 8.93239 24.2195 9.02539 24.2195L15.0253 27.6874C15.1693 27.7638 15.3325 27.7966 15.4948 27.7819C15.6823 27.7819 15.8698 27.7819 15.9628 27.6874L23.2753 23.4695V26.3749L17.1823 29.9374C16.5506 30.3042 15.8527 30.5427 15.1287 30.6393C14.4046 30.7358 13.6686 30.6884 12.9629 30.4999C11.4629 30.1249 10.2449 29.1874 9.49488 27.8749ZM7.9004 14.8445C8.56239 13.7234 9.58826 12.8627 10.8074 12.4056V19.532C10.8074 19.718 10.8074 19.907 10.9004 20C10.9755 20.1665 11.1089 20.2998 11.2754 20.375L18.5878 24.5944L16.0573 26.0944L10.0574 22.625C9.41842 22.2639 8.85742 21.7797 8.40684 21.2004C7.95627 20.6211 7.62506 19.9582 7.4324 19.25C7.05741 17.8445 7.1504 16.157 7.9004 14.8445ZM28.6197 19.625L21.3073 15.407L23.8377 13.9071L29.8377 17.375C30.7752 17.9375 31.5252 18.6875 31.9947 19.625C32.4642 20.5625 32.7447 21.5945 32.6502 22.7195C32.5603 23.7755 32.1699 24.7837 31.5252 25.6249C30.8697 26.4694 30.0252 27.1249 28.9947 27.4999V20.375C28.9947 20.1875 28.9947 20 28.9002 19.907C28.9002 19.907 28.8072 19.718 28.6197 19.625ZM31.1502 15.875C31.1502 15.875 31.0572 15.782 30.9627 15.782L24.9627 12.3126C24.7752 12.2196 24.6822 12.2196 24.4947 12.2196C24.3072 12.2196 24.1197 12.2196 24.0252 12.3126L16.7128 16.532V13.6251L22.8073 10.0626C23.7448 9.50009 24.7752 9.31259 25.9002 9.31259C26.9322 9.31259 27.9627 9.68759 28.9002 10.3446C29.7447 11.0001 30.4947 11.8446 30.8697 12.7821C31.2447 13.7196 31.3377 14.8445 31.1502 15.875ZM15.4003 21.125L12.8699 19.625V12.5946C12.8699 11.5626 13.1503 10.4376 13.7128 9.59459C14.2753 8.6571 15.1198 8.0001 16.0573 7.53211C17.0127 7.05249 18.0956 6.88812 19.1503 7.06261C20.1823 7.15711 21.2128 7.62511 22.0573 8.2821C22.0573 8.2821 21.9628 8.3751 21.8698 8.3751L15.8698 11.8446C15.7033 11.9197 15.57 12.0531 15.4948 12.2196C15.4003 12.4071 15.4003 12.5001 15.4003 12.6876V21.125ZM16.7128 18.125L19.9948 16.25L23.2753 18.125V21.875L19.9948 23.75L16.7128 21.875V18.125Z")
        case .xAI:
            ("3 3 34 34", "M12.4579 15.6036L26.1529 35H20.0656L6.37059 15.6036H12.4579ZM12.4524 26.3764L15.4974 30.6909L12.4551 35H6.36377L12.4524 26.3764ZM33.6365 7.15727V35H28.647V14.2236L33.6365 7.15727ZM33.6365 5L20.0656 24.2205L17.0206 19.9073L27.5451 5H33.6365Z")
        case .openCodeGo:
            ("2.2 2 20 20", "M19.4004 21H5V3H19.4004V6.59961H8.59961V17.4004H15.7998V13.7998H12.2002V10.2002H19.4004V21Z")
        case .openCode:
            ("2 2 20 20", "M8.40005 17.4H19.2001V21H4.80005V13.8H8.40005V17.4ZM15.6001 10.2V13.8H8.40005V10.2H15.6001ZM19.2001 10.2H15.6001V6.6H4.80005V3H19.2001V10.2Z")
        default:
            ("0 0 24 24", "")
        }
        return #"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="\#(bounds)"><path d="\#(path)"/></svg>"#
    }
}

extension Color {
    init(light: Int, dark: Int) {
        func color(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        let light = color(light), dark = color(dark)
        self.init(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]).map { [.darkAqua, .vibrantDark].contains($0) } == true ? dark : light })
    }
}

extension View {
    func face(_ face: Theme.Face, _ color: Color = Theme.ink) -> some View {
        font(face.font).tracking(face.size * face.tracking / 1000).monospacedDigit().foregroundStyle(color)
    }

    /// Animates a change of `value`, or makes it at once under Reduce Motion.
    func motion(_ animation: Animation, value: some Equatable) -> some View { modifier(CalmMotion(animation: animation, value: value)) }
}

private struct CalmMotion<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: Value
    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : animation, value: value) }
}

/// Follow the system, or always one look.
enum Appearance: String, CaseIterable, Identifiable {
    case system = "System", dark = "Dark", light = "Light"

    var id: Self { self }
    var symbol: String { self == .system ? "display" : self == .dark ? "moon" : "sun.max" }
    var next: Self { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % 3] }
    var appKit: NSAppearance? { self == .system ? nil : NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
}
