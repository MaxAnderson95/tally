import SwiftUI
import TallyClient

/// A pinned account in the menu bar: its provider in its color, and at most two figures.
struct PinView: View {
    let subscription: Subscription
    let artwork: Integration
    let now: Date
    var body: some View {
        let lines = PinFigures(subscription, now: now).lines
        HStack(spacing: 4) {
            Drawing(svg: Theme.glyph(artwork), size: 16).foregroundStyle(Theme.identity(subscription.color))
            VStack(spacing: -2) {
                ForEach(lines.indices, id: \.self) { index in
                    let line = lines[index]
                    HStack(spacing: 0) {
                        Text(line.text).frame(width: 34, alignment: .trailing)
                        Text("!").opacity(line.warns ? 1 : 0).frame(width: 5)
                    }
                    .font((([.low, .risk].contains(line.level)) ? Theme.pinStrong : Theme.pin).font).monospacedDigit()
                    // The menu bar's own label colors, because its background is not Tally's.
                    .foregroundStyle(line.level == .old && line.text != "API" ? AnyShapeStyle(.primary.opacity(0.65)) : AnyShapeStyle(.primary))
                }
            }
        }
        .padding(.horizontal, 4).fixedSize().frame(height: 24).accessibilityHidden(true)
    }
}
