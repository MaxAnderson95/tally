import SwiftUI
import TallyClient

// The parts every screen is made of.

// Written out because the @Entry macro needs Xcode.
private struct ContentWidthKey: EnvironmentKey { static let defaultValue = Theme.popover.width - 2 * Theme.popoverMargin }

extension EnvironmentValues {
    /// The width of a page between its margins.
    var contentWidth: CGFloat {
        get { self[ContentWidthKey.self] }
        set { self[ContentWidthKey.self] = newValue }
    }
    /// Whether rows have room for every window, as in the settings window.
    var isWide: Bool { contentWidth >= Theme.wideRow }
}

/// A page's content between its margins. Its width is fixed, so a scroll bar that takes space sits in the margin
/// instead of pushing the content out of line with the title.
struct Page<Content: View>: View {
    @Environment(Navigator.self) private var navigator
    @Environment(\.contentWidth) private var width
    @ViewBuilder let content: Content
    var body: some View {
        let isPopover = navigator.surface == .popover
        ScrollView {
            content.frame(width: width, alignment: .leading)
                .padding(.leading, isPopover ? Theme.popoverMargin : Theme.settingsMargin)
                .padding(.top, isPopover ? Theme.popoverMargin : 4).padding(.bottom, isPopover ? Theme.popoverMargin : Theme.settingsMargin)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Pictures

/// An SVG drawing that takes the color around it.
struct Drawing: View {
    let svg: String
    let size: CGFloat
    var body: some View {
        if let image = NSImage(data: Data(svg.utf8)) {
            Image(nsImage: image).resizable().renderingMode(.template).frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

/// The provider logo carries the identity color.
struct Tile: View {
    @Environment(Session.self) private var session
    let provider: Integration
    var subscriptionID: Subscription.ID?
    var color: Color?
    var glyph = Theme.ink
    var size: CGFloat = 30
    private var artwork: Integration { subscriptionID.flatMap { session.state?.artwork(of: $0) } ?? provider }

    var body: some View {
        Drawing(svg: Theme.glyph(artwork), size: size * 0.64).foregroundStyle(glyph)
            .frame(width: size, height: size)
            .background {
                let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                shape.fill(color ?? Theme.sheet).overlay(shape.fill(color == nil ? glyph.opacity(0.09) : .clear))
            }
    }
}

extension Tile {
    /// - Parameter login: The kind of login a row is about, whose mark it carries. Without one, the mark covers all logins.
    init(_ subscription: Subscription, login: Integration? = nil, size: CGFloat = 30) {
        self.init(provider: login ?? subscription.provider, subscriptionID: login == nil ? subscription.id : nil, glyph: Theme.identity(subscription.color), size: size)
    }

    /// A tile that stands for a provider and no account.
    static func neutral(_ provider: Integration, size: CGFloat = 24) -> Tile {
        Tile(provider: provider, color: Theme.raised, glyph: Theme.secondary, size: size)
    }
}

/// Tally's own mark.
struct TallyMark: View {
    var size: CGFloat = 24
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size / 4, style: .continuous)
        ZStack {
            Drawing(svg: Self.svg(Theme.markArms), size: size).foregroundStyle(.white)
            Drawing(svg: Self.svg(Theme.markStem), size: size).foregroundStyle(Color(light: 0x76EFD2, dark: 0x76EFD2))
        }
        .background(Theme.markTile, in: shape).overlay(shape.strokeBorder(Theme.markBorder)).accessibilityHidden(true)
    }
    private static func svg(_ path: String) -> String {
        #"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 32 32"><path d="\#(path)"/></svg>"#
    }
}

/// Twenty slanted strokes, or ten in a narrow space, filled from the left.
struct Meter: View {
    let fraction: Double
    var color = Theme.remaining
    var opacity = 1.0
    var body: some View {
        ZStack {
            Strokes(fraction: 1).fill(Theme.track)
            Strokes(fraction: fraction).fill(color.opacity(opacity)).motion(Theme.meter, value: fraction)
        }
        .frame(height: Theme.meterHeight).accessibilityHidden(true)
    }

    init(fraction: Double, color: Color, opacity: Double = 1) {
        (self.fraction, self.color, self.opacity) = (fraction, color, opacity)
    }

    init(_ reading: WindowReading, isOld: Bool = false) {
        let level = isOld ? .old : reading.level
        let opacity = switch level {
        case .ok: Theme.calmFill
        case .old: Theme.oldFill
        default: 1.0
        }
        self.init(fraction: (reading.left ?? 0) / 100, color: Theme.color(for: level), opacity: opacity)
    }

    private struct Strokes: Shape {
        var fraction: Double
        var animatableData: Double {
            get { fraction }
            set { fraction = newValue }
        }
        func path(in rect: CGRect) -> Path {
            let count = rect.width < 94 ? 10 : 20
            let slant = rect.height * Theme.strokeSlope
            let gaps = CGFloat(count - 1) * Theme.strokeGap + CGFloat(count / 5 - 1) * Theme.strokeGroupGap
            let width = (rect.width - slant - gaps) / CGFloat(count)
            var path = Path()
            // Whole strokes, and at least one while anything is left.
            let filled = fraction > 0 ? min(count, max(1, Int((fraction * Double(count)).rounded()))) : 0
            for index in 0..<filled {
                let x = slant / 2 + CGFloat(index) * (width + Theme.strokeGap) + CGFloat(index / 5) * Theme.strokeGroupGap
                path.addRoundedRect(in: CGRect(x: x, y: 0, width: width, height: rect.height), cornerSize: CGSize(width: 1, height: 1))
            }
            // Leaning around the middle keeps the first and last stroke inside the frame.
            return path.applying(CGAffineTransform(a: 1, b: 0, c: -Theme.strokeSlope, d: 1, tx: slant / 2, ty: 0)).offsetBy(dx: rect.minX, dy: rect.minY)
        }
    }
}

// MARK: Text

/// An account's or machine's name on one line. Addresses keep both ends, and the full name is in the tooltip.
struct Name: View {
    let text: String
    var face = Theme.account
    var color = Theme.ink
    init(_ text: String, _ face: Theme.Face = Theme.account, _ color: Color = Theme.ink) { (self.text, self.face, self.color) = (text, face, color) }
    var body: some View {
        Text(text).face(face, color).lineLimit(1).truncationMode(text.contains("@") ? .middle : .tail).help(text).accessibilityLabel(text)
    }
}

/// Says whether an account is in use, in a shape that also differs without color.
struct UseTag: View {
    let use: AccountUse
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.tagRadius, style: .continuous)
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)).accessibilityHidden(true) }
            Text(use.text).font(Theme.smallStrong.font).monospacedDigit()
        }
        .foregroundStyle(use == .active ? Theme.sheet : use == .idle ? Theme.secondary : Theme.accent).fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 1)
        .background(use == .active ? Theme.remaining : use == .idle ? .clear : Theme.wash, in: shape)
        .overlay { if use == .idle { shape.strokeBorder(Theme.outline) } }
    }
    private var symbol: String? {
        switch use {
        case .active: Theme.Symbol.check
        case .pinned: Theme.Symbol.pin
        case .idle: nil
        }
    }
}

/// Text that wraps.
struct Note: View {
    let text: String
    var color = Theme.secondary
    var face = Theme.small
    init(_ text: String, _ color: Color = Theme.secondary, face: Theme.Face = Theme.small) { (self.text, self.color, self.face) = (text, color, face) }
    var body: some View { Text(unbroken).face(face, color).lineSpacing(1).fixedSize(horizontal: false, vertical: true) }
    /// Word joiners keep a command such as /claude-login on one line.
    private var unbroken: String {
        text.replacing(/\ \/[a-z-]+/) { $0.output.replacing("/", with: "/\u{2060}").replacing("-", with: "-\u{2060}") }
    }
}

/// Something that needs attention, on a tint of its own color.
struct Advice: View {
    let text: String
    var color = Theme.warning
    init(_ text: String, _ color: Color = Theme.warning) { (self.text, self.color) = (text, color) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Theme.Symbol.alert).font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
            Note(text, color)
        }
        .foregroundStyle(color).padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .background(Theme.sheet, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}

// MARK: Surfaces

struct Hairline: View {
    var vertical = false
    var body: some View { Theme.edge.frame(width: vertical ? 1 : nil, height: vertical ? nil : 1).accessibilityHidden(true) }
}

/// A group on its own sheet, or only outlined when it matters less.
struct Panel<Content: View>: View {
    var isQuiet = false
    @ViewBuilder let content: Content
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading).clipShape(shape)
            .background {
                if !isQuiet {
                    shape.fill(Theme.sheet).shadow(color: Theme.shadow.opacity(0.06), radius: 1, y: 1).shadow(color: Theme.shadow.opacity(0.1), radius: 8, y: 6)
                }
            }
            .overlay(shape.strokeBorder(Theme.edge))
    }
}

/// A heading above a panel, with an optional control at its end.
struct Titled<Content: View, Accessory: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).face(Theme.heading).accessibilityAddTraits(.isHeader)
                if let count { Text(count.formatted()).face(Theme.small, Theme.secondary) }
                Spacer(minLength: 8)
                accessory
            }
            content
        }
    }
}

extension Titled where Accessory == EmptyView {
    init(_ title: String, count: Int? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, count: count, accessory: { EmptyView() }, content: content)
    }
}

/// A label, what it means, and its control at the end.
struct SettingRow<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let control: Control
    init(_ title: String, note: String? = nil, @ViewBuilder control: () -> Control) { (self.title, self.note, self.control) = (title, note, control()) }
    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).face(Theme.strong)
                if let note { Note(note) }
            }
            Spacer(minLength: 0)
            control.layoutPriority(1)
        }
        .frame(minHeight: Theme.controlHeight)
    }
}

/// A part of a panel that opens in place.
struct Disclosure<Content: View>: View {
    let title: String
    @State var isOpen = false
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isOpen.toggle() } label: {
                HStack(spacing: 8) {
                    Text(title).face(Theme.strong)
                    Spacer(minLength: 0)
                    Chevron(isOpen: isOpen)
                }
                .padding(.horizontal, 14).frame(minHeight: 44)
            }
            .buttonStyle(RowStyle()).accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            if isOpen { VStack(alignment: .leading, spacing: 14) { content }.padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14) }
        }
    }
}

/// Points down, and up while its section is open.
struct Chevron: View {
    let isOpen: Bool
    var body: some View {
        Image(systemName: Theme.Symbol.down).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            .rotationEffect(.degrees(isOpen ? 180 : 0)).motion(Theme.toggle, value: isOpen).frame(width: 14).accessibilityHidden(true)
    }
}

// MARK: Controls

struct WakeFailoverButton: View {
    @Environment(Session.self) private var session
    let machine: Machine
    let rule: Failover
    @State private var waking = false

    var body: some View {
        Button {
            waking = true
            Task {
                await session.perform("Failover awake") { try await session.tally.wakeFailover(for: rule.integration, on: machine.id) }
                waking = false
            }
        } label: {
            ZStack {
                Text("Wake now").opacity(waking ? 0 : 1)
                Text("Waking…").opacity(waking ? 1 : 0)
            }
        }
        .buttonStyle(.tally).disabled(waking || !session.canChangeFailover(on: machine))
        .accessibilityLabel("Wake now for \(rule.integration.name) failover on \(machine.name)")
    }
}

/// Buttons with a visible shape.
struct TallyButtonStyle: ButtonStyle {
    enum Kind { case plain, primary, destructive, quiet }
    var kind = Kind.plain
    var fills = false
    func makeBody(configuration: Configuration) -> some View { Look(kind: kind, fills: fills, configuration: configuration) }

    private struct Look: View {
        let kind: Kind
        let fills: Bool
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovers = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            configuration.label.face(Theme.strong, foreground).lineLimit(1)
                .padding(.horizontal, kind == .quiet ? 8 : 12).frame(maxWidth: fills ? .infinity : nil, minHeight: Theme.controlHeight)
                .background(background, in: shape).overlay(shape.strokeBorder(border)).contentShape(shape)
                .modifier(Pressable(isPressed: configuration.isPressed, radius: Theme.controlRadius)).onHover { hovers = $0 && isEnabled }
        }
        private var foreground: Color {
            guard isEnabled else { return Theme.secondary.opacity(kind == .quiet ? Theme.disabled : 1) }
            return switch kind {
            case .primary: Theme.sheet
            case .destructive: Theme.warning
            case .quiet: hovers ? Theme.accent : Theme.secondary
            case .plain: hovers ? Theme.accent : Theme.ink
            }
        }
        private var background: Color {
            switch kind {
            case .primary: isEnabled ? hovers ? Theme.ink : Theme.accent : Theme.track
            case .quiet: hovers ? Theme.raised : .clear
            case .plain, .destructive: hovers || !isEnabled ? Theme.raised : Theme.sheet
            }
        }
        private var border: Color { [.plain, .destructive].contains(kind) ? isEnabled ? Theme.outline : Theme.edge : .clear }
    }
}

extension ButtonStyle where Self == TallyButtonStyle {
    static var tally: Self { Self() }
    static func tally(_ kind: TallyButtonStyle.Kind, fills: Bool = false) -> Self { Self(kind: kind, fills: fills) }
}

/// A whole row that acts as one button.
struct RowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }
    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovers = false
        var body: some View {
            configuration.label.background(hovers || configuration.isPressed ? Theme.raised : .clear).contentShape(Rectangle())
                .overlay { if isFocused { RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Theme.focus, lineWidth: 2).padding(3) } }
                .focusEffectDisabled().onHover { hovers = $0 && isEnabled }
        }
    }
}

/// The press and the focus ring that every button shares.
private struct Pressable: ViewModifier {
    @Environment(\.isFocused) private var isFocused
    let isPressed: Bool
    let radius: CGFloat
    func body(content: Content) -> some View {
        content.scaleEffect(isPressed ? 0.97 : 1).motion(isPressed ? Theme.press : Theme.release, value: isPressed)
            .overlay { if isFocused { RoundedRectangle(cornerRadius: radius + 3, style: .continuous).strokeBorder(Theme.focus, lineWidth: 2).padding(-4) } }
            .focusEffectDisabled()
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 30
    let action: () -> Void
    init(_ symbol: String, _ label: String, size: CGFloat = 30, action: @escaping () -> Void) {
        (self.symbol, self.label, self.size, self.action) = (symbol, label, size, action)
    }
    var body: some View {
        Button(action: action) { Image(systemName: symbol) }.buttonStyle(Style(size: size)).help(label).accessibilityLabel(label)
    }

    private struct Style: ButtonStyle {
        let size: CGFloat
        func makeBody(configuration: Configuration) -> some View { Look(size: size, configuration: configuration) }
    }
    private struct Look: View {
        let size: CGFloat
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovers = false
        var body: some View {
            configuration.label.font(.system(size: size > 26 ? 14 : 11, weight: .semibold))
                .foregroundStyle(hovers ? Theme.accent : Theme.secondary).opacity(isEnabled ? 1 : Theme.disabled)
                .frame(width: size, height: size)
                .background(hovers ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.controlRadius)).contentShape(Rectangle())
                .modifier(Pressable(isPressed: configuration.isPressed, radius: Theme.controlRadius)).onHover { hovers = $0 && isEnabled }
        }
    }
}

struct TallySwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            // Off must differ in more than shade: in dark mode the accent and the secondary color are close.
            // The outline is a second capsule, because a stroked one is drawn with square ears at its ends.
            Capsule().fill(configuration.isOn ? Theme.accent : Theme.secondary)
                .overlay { Capsule().fill(configuration.isOn ? Theme.accent : Theme.raised).padding(1.5) }.frame(width: 40, height: 24)
                .overlay(alignment: .leading) {
                    Circle().fill(configuration.isOn ? Theme.sheet : Theme.secondary).frame(width: 18, height: 18).offset(x: configuration.isOn ? 19 : 3).motion(Theme.toggle, value: configuration.isOn)
                }
        }
        .buttonStyle(Style()).accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
    private struct Style: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }
    }
    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        var body: some View { configuration.label.opacity(isEnabled ? 1 : 0.5).modifier(Pressable(isPressed: false, radius: 12)) }
    }
}

/// A switch without a visible label of its own.
struct Switch: View {
    let label: String
    @Binding var isOn: Bool
    init(_ label: String, isOn: Binding<Bool>) { (self.label, _isOn) = (label, isOn) }
    var body: some View { Toggle(label, isOn: $isOn).toggleStyle(TallySwitch()) }
}

extension Binding where Value: Sendable {
    /// Shows a value that only a command can change.
    @MainActor static func command(_ value: Value, _ change: @escaping @MainActor (Value) -> Void) -> Binding {
        Binding(get: { value }, set: { new in change(new) })
    }
}

/// A choice from a native menu.
struct Select<Value: Hashable>: View {
    struct Option { let value: Value; let title: String; var isEnabled = true }
    let label: String
    /// Shown while the value matches no option.
    var prompt = "Choose"
    let options: [Option]
    @Binding var value: Value
    var fills = false
    var body: some View {
        Menu {
            ForEach(options, id: \.value) { option in
                Toggle(option.title, isOn: Binding(get: { value == option.value }, set: { _ in value = option.value })).disabled(!option.isEnabled)
            }
        } label: {
            HStack(spacing: 8) {
                Text(options.first { $0.value == value }?.title ?? prompt)
                if fills { Spacer(minLength: 0) }
                Image(systemName: Theme.Symbol.down).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.secondary)
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.tally(.plain, fills: fills)).fixedSize(horizontal: !fills, vertical: true)
        .accessibilityLabel(label).accessibilityValue(options.first { $0.value == value }?.title ?? prompt)
    }
}

/// A few choices side by side.
struct Segments<Value: Hashable & Identifiable>: View {
    let label: String
    let options: [Value]
    let title: (Value) -> String
    @Binding var value: Value
    var body: some View {
        HStack(spacing: 0) {
            ForEach(options) { option in
                Button(title(option)) { value = option }.buttonStyle(Style(isSelected: option == value))
                    .accessibilityAddTraits(option == value ? .isSelected : [])
            }
        }
        .padding(3).background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.edge))
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
    private struct Style: ButtonStyle {
        let isSelected: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.face(Theme.strong, isSelected ? Theme.sheet : Theme.secondary).padding(.horizontal, 12).frame(height: 28)
                .background(isSelected ? Theme.ink : .clear, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                .contentShape(Rectangle()).modifier(Pressable(isPressed: configuration.isPressed, radius: Theme.controlRadius))
        }
    }
}

/// One of a few pictures to choose from.
struct ChoiceStyle: ButtonStyle {
    let isSelected: Bool
    func makeBody(configuration: Configuration) -> some View { Look(isSelected: isSelected, configuration: configuration) }
    private struct Look: View {
        let isSelected: Bool
        let configuration: ButtonStyleConfiguration
        @State private var hovers = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            configuration.label.face(isSelected ? Theme.strong : Theme.body, isSelected ? Theme.accent : Theme.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
                .background(isSelected ? Theme.wash : hovers ? Theme.raised : Theme.sheet, in: shape)
                .overlay(shape.strokeBorder(isSelected ? Theme.accent : Theme.outline, lineWidth: isSelected ? 2 : 1)).contentShape(shape)
                .modifier(Pressable(isPressed: configuration.isPressed, radius: Theme.controlRadius)).onHover { hovers = $0 }
        }
    }
}

/// A text field in Tally's own frame.
struct Entry: View {
    let label: String
    var prompt = ""
    @Binding var text: String
    var alignment = TextAlignment.leading
    @FocusState private var isFocused: Bool
    init(_ label: String, prompt: String = "", text: Binding<String>, alignment: TextAlignment = .leading) {
        (self.label, self.prompt, _text, self.alignment) = (label, prompt, text, alignment)
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        TextField(label, text: $text, prompt: Text(prompt).foregroundStyle(Theme.secondary.opacity(0.7))).labelsHidden().textFieldStyle(.plain)
            .face(Theme.body).multilineTextAlignment(alignment).focused($isFocused).autocorrectionDisabled()
            .padding(.horizontal, 10).frame(height: Theme.controlHeight).background(Theme.sheet, in: shape)
            .overlay(shape.strokeBorder(isFocused ? Theme.focus : Theme.outline, lineWidth: isFocused ? 2 : 1)).accessibilityLabel(label)
    }
}

/// A native time field in the frame of an `Entry`.
struct TimeEntry: View {
    let label: String
    @Binding var date: Date
    init(_ label: String, date: Binding<Date>) { (self.label, _date) = (label, date) }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        Picker(label: label, date: $date).fixedSize().padding(.horizontal, 8).frame(height: Theme.controlHeight)
            .background(Theme.sheet, in: shape).overlay(shape.strokeBorder(Theme.outline))
    }

    // SwiftUI's own field cannot leave out its bezel.
    private struct Picker: NSViewRepresentable {
        let label: String
        @Binding var date: Date

        func makeNSView(context: Context) -> NSDatePicker {
            let picker = NSDatePicker()
            picker.datePickerStyle = .textField
            picker.datePickerElements = .hourMinute
            picker.isBezeled = false
            picker.isBordered = false
            picker.drawsBackground = false
            picker.font = .monospacedDigitSystemFont(ofSize: Theme.body.size, weight: .medium)
            picker.textColor = NSColor(Theme.ink)
            picker.setAccessibilityLabel(label)
            picker.target = context.coordinator
            picker.action = #selector(Coordinator.changed)
            return picker
        }

        func updateNSView(_ picker: NSDatePicker, context: Context) {
            context.coordinator.date = $date
            if picker.dateValue != date { picker.dateValue = date }
        }

        func makeCoordinator() -> Coordinator { Coordinator(date: $date) }

        @MainActor final class Coordinator: NSObject {
            var date: Binding<Date>
            init(date: Binding<Date>) { self.date = date }
            @objc func changed(_ picker: NSDatePicker) { date.wrappedValue = picker.dateValue }
        }
    }
}

/// A control under its label.
struct Labeled<Control: View>: View {
    let label: String
    @ViewBuilder let control: Control
    init(_ label: String, @ViewBuilder control: () -> Control) { (self.label, self.control) = (label, control()) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).face(Theme.strong).accessibilityHidden(true)
            control
        }
    }
}
