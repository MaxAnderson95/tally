import SwiftUI
import TallyClient

/// All of Tally's menu bar item: the pinned accounts side by side, or the tally marks when there is nothing to show.
struct MenuBarLabel: View {
    let state: TallyState?
    let now: Date
    var body: some View {
        let pins = state?.menuBarPins ?? []
        HStack(spacing: 6) {
            if pins.isEmpty { Drawing(svg: Theme.menuGlyph, size: 18).foregroundStyle(.primary).frame(width: 24) }
            ForEach(pins) { subscription in
                PinView(subscription: subscription, artwork: state?.artwork(of: subscription.id) ?? subscription.provider, now: now)
            }
        }
        .padding(.horizontal, 1).frame(height: 24).fixedSize().accessibilityHidden(true)
    }
}

/// A pinned account: its provider in its color, and at most two figures.
private struct PinView: View {
    let subscription: Subscription
    let artwork: Integration
    let now: Date
    var body: some View {
        let lines = PinFigures(subscription, now: now).lines
        HStack(spacing: 2) {
            Drawing(svg: Theme.glyph(artwork), size: 14).foregroundStyle(Theme.identity(subscription.color))
            // Narrow letters and only as wide as the figures: four accounts have to fit between a notch and a few other items.
            VStack(alignment: .leading, spacing: -2) {
                ForEach(lines.indices, id: \.self) { index in
                    let line = lines[index]
                    let isStrong = [.low, .risk].contains(line.level)
                    let sign = Text(line.text.hasSuffix("%") ? "%" : "").font((isStrong ? Theme.pinSignStrong : Theme.pinSign).font)
                    Text("\(line.text.replacing("%", with: ""))\(sign)\(line.warns ? "!" : "")")
                        .font((isStrong ? Theme.pinStrong : Theme.pin).font).monospacedDigit()
                        // The menu bar's own label colors, because its background is not Tally's.
                        .foregroundStyle(line.level == .old && line.text != "API" ? AnyShapeStyle(.primary.opacity(0.65)) : AnyShapeStyle(.primary))
                }
            }
        }
    }
}
