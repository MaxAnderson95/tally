import SwiftUI
import TallyClient

/// What OpenCode recorded, over a period, on one machine or all.
struct ActivityPane: View {
    @Environment(Session.self) private var session
    @Environment(\.contentWidth) private var contentWidth
    let state: TallyState
    @State private var machine = ""
    @State var range = ActivityRange.week
    @State var grouping = ActivitySummary.Grouping.provider
    @State private var reports: [Activity]?
    @State private var errors: [String] = []

    private var isWide: Bool { contentWidth >= Theme.wideActivity }
    private var machines: [Machine] { state.machines.filter { machine.isEmpty || $0.id == machine } }

    var body: some View {
        PaneTitle("Activity") {
            Select(label: "Machine", options: [.init(value: "", title: "All machines")] + state.machines.map { .init(value: $0.id, title: $0.name) }, value: $machine)
            RefreshButton()
        }
        Page {
            VStack(alignment: .leading, spacing: 20) {
                Segments(label: "Period", options: ActivityRange.allCases, title: \.rawValue, value: $range)
                ForEach(errors, id: \.self) { Advice($0) }
                if let reports {
                    let shown = reports.filter { report in machines.contains { $0.id == report.machineId } }
                    if shown.isEmpty {
                        Note("No machines available", face: Theme.body)
                    } else {
                        let summary = ActivitySummary(shown, range: range, now: session.now)
                        Panel { ActivityOverview(summary: summary, isWide: isWide).padding(16) }
                        Titled(title: "Breakdown") {
                            Select(label: "Group by", options: ActivitySummary.Grouping.allCases.map { .init(value: $0, title: $0.rawValue) }, value: $grouping)
                        } content: {
                            Panel { ActivityTable(summary: summary, grouping: grouping, isWide: isWide) }
                        }
                    }
                } else {
                    Note("Reading activity…", face: Theme.body)
                }
            }
        }
        .task(id: Trigger(machines: machines.map { "\($0.id) \($0.connection.rawValue)" }, isLost: session.isLost, refreshes: session.refreshes)) {
            guard !session.isLost else { return }
            // The server scans again every two minutes at most.
            while !Task.isCancelled {
                await read()
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }

    private struct Trigger: Equatable { let machines: [String], isLost: Bool, refreshes: Int }

    private func read() async {
        let machines = machines, tally = session.tally
        var reports: [Activity] = [], errors: [String] = []
        await withTaskGroup(of: (Int, Result<Activity, any Error>).self) { group in
            for (index, machine) in machines.enumerated() {
                group.addTask { do { return (index, .success(try await tally.activity(on: machine.id))) } catch { return (index, .failure(error)) } }
            }
            var results: [(Int, Result<Activity, any Error>)] = []
            for await result in group { results.append(result) }
            for (index, result) in results.sorted(by: { $0.0 < $1.0 }) {
                switch result {
                case .success(let report): reports.append(report)
                case .failure(let error): errors.append("\(machines[index].name): \(error.localizedDescription)")
                }
            }
        }
        guard !Task.isCancelled else { return }
        (self.reports, self.errors) = (reports, errors)
    }
}

private struct ActivityOverview: View {
    @Environment(\.contentWidth) private var contentWidth
    let summary: ActivitySummary
    let isWide: Bool
    /// How many days ago the inspected day was.
    @State private var inspected: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isWide {
                HStack(alignment: .bottom, spacing: 0) {
                    tokens.frame(width: (contentWidth - 32) * 3 / 7, alignment: .leading)
                    Hairline(vertical: true).frame(height: 38)
                    requests.padding(.leading, 20).frame(maxWidth: .infinity, alignment: .leading)
                    Hairline(vertical: true).frame(height: 38)
                    cost.padding(.leading, 20).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                tokens
                HStack(spacing: 0) {
                    requests.frame(maxWidth: .infinity, alignment: .leading)
                    Hairline(vertical: true).frame(height: 38)
                    cost.padding(.leading, 16).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if summary.days.count > 1 {
                Hairline()
                chart
            }
            Note("API price estimate only. " + (summary.total.unpriced > 0 ? "Excludes \(summary.total.unpriced.formatted()) unpriced \(summary.total.unpriced == 1 ? "request" : "requests"). " : "")
                 + "Days follow each machine’s local time.")
        }
        .onChange(of: summary.days.count) { inspected = nil }
    }

    private var tokens: some View { figure("Total tokens", summary.total.tokenText, Theme.total) }
    private var requests: some View { figure("Requests", summary.total.requestText, Theme.subtotal) }
    private var cost: some View { figure("Est. API cost", summary.total.costText, Theme.subtotal) }

    private func figure(_ label: String, _ value: String, _ face: Theme.Face) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).face(Theme.small, Theme.secondary)
            Text(value).face(face).fixedSize().textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private var chart: some View {
        let days = summary.days
        let index = days.firstIndex { $0.ago == inspected } ?? days.count - 1
        let day = days[index]
        let most = max(1, days.map(\.total.tokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(summary.label(daysAgo: day.ago)).face(Theme.body, Theme.secondary)
                Text("\(day.total.tokenText) tokens").face(Theme.strong, Theme.accent)
            }
            .accessibilityHidden(true)
            GeometryReader { space in
                let width = space.size.width / CGFloat(days.count)
                ZStack(alignment: .bottomLeading) {
                    VStack(spacing: 0) {
                        ForEach(0..<4, id: \.self) { _ in Hairline(); Spacer(minLength: 0) }
                        Hairline()
                    }
                    UnevenRoundedRectangle(topLeadingRadius: 6, topTrailingRadius: 6).fill(Theme.focus.opacity(0.06)).frame(width: width).offset(x: width * CGFloat(index))
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(days, id: \.ago) { day in
                            Bar(share: day.total.tokens / most, isStriped: days.count <= 7).fill(day.ago == days[index].ago ? Theme.focus : Theme.bar)
                                .motion(Theme.meter, value: day.total.tokens / most)
                                .frame(width: min(54, width * 0.68)).frame(maxWidth: .infinity)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase { inspect(point.x, width) }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged { inspect($0.location.x, width) })
            }
            .frame(height: 124)
            .focusable().onMoveCommand { direction in
                if direction == .left { move(from: index, by: -1) } else if direction == .right { move(from: index, by: 1) }
            }
            .accessibilityElement().accessibilityLabel("Daily tokens")
            .accessibilityValue("\(summary.label(daysAgo: day.ago)): \(day.total.tokenText) tokens")
            .accessibilityAdjustableAction { move(from: index, by: $0 == .increment ? 1 : -1) }
            HStack {
                Text(summary.label(daysAgo: days[0].ago))
                Spacer()
                Text("Today")
            }
            .face(Theme.small, Theme.secondary).accessibilityHidden(true)
        }
    }

    private func inspect(_ x: CGFloat, _ width: CGFloat) {
        let ago = summary.days[min(summary.days.count - 1, max(0, Int(x / width)))].ago
        if ago != inspected { inspected = ago }
    }

    private func move(from index: Int, by offset: Int) {
        if summary.days.indices.contains(index + offset) { inspected = summary.days[index + offset].ago }
    }
}

/// A bar that stands on the baseline, cut into slanted strokes when there is room for them.
private struct Bar: Shape {
    var share: Double
    let isStriped: Bool
    var animatableData: Double {
        get { share }
        set { share = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let bar = CGRect(x: rect.minX, y: rect.maxY - rect.height * share, width: rect.width, height: rect.height * share)
        let shape = UnevenRoundedRectangle(topLeadingRadius: min(4, bar.height), topTrailingRadius: min(4, bar.height)).path(in: bar)
        guard isStriped else { return shape }
        var strokes = Path()
        let lean = rect.height * Theme.strokeSlope
        for x in stride(from: rect.minX - lean, to: rect.maxX + lean, by: 6) {
            strokes.addLines([CGPoint(x: x, y: rect.maxY), CGPoint(x: x + lean, y: rect.minY), CGPoint(x: x + lean + 4, y: rect.minY), CGPoint(x: x + 4, y: rect.maxY)])
            strokes.closeSubpath()
        }
        return shape.intersection(strokes)
    }
}

private struct ActivityTable: View {
    let summary: ActivitySummary
    let grouping: ActivitySummary.Grouping
    let isWide: Bool

    var body: some View {
        if summary.total.requests == 0 {
            Note("No requests in this period", face: Theme.body).padding(14)
        } else {
            if isWide {
                Columns {
                    Text(grouping.rawValue)
                    Text("Token share")
                    Text("Tokens")
                    Text("Requests")
                    Text("Est. USD")
                }
                .face(Theme.smallStrong, Theme.secondary).padding(.horizontal, 14).frame(height: 34).background(Theme.raised).accessibilityHidden(true)
                Hairline()
            }
            let rows = summary.rows(by: grouping)
            ForEach(rows) { row in
                if row.id != rows.first?.id { Hairline() }
                let share = summary.total.tokens > 0 ? row.total.tokens / summary.total.tokens : 0
                let percent = share.formatted(.percent.precision(.fractionLength(1)))
                Group {
                    if isWide {
                        Columns {
                            name(row)
                            HStack(spacing: 8) {
                                ShareBar(share: share).frame(maxWidth: .infinity)
                                Text(percent).face(Theme.small, Theme.secondary).fixedSize().frame(width: 42, alignment: .trailing)
                            }
                            .padding(.leading, 12)
                            Text(row.total.tokenText)
                            Text(row.total.requestText)
                            Text(row.total.costText)
                        }
                        .face(Theme.body).padding(.horizontal, 14).frame(minHeight: 40)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                name(row)
                                Spacer(minLength: 8)
                                Text("\(percent) of tokens").face(Theme.small, Theme.secondary).fixedSize()
                            }
                            HStack(spacing: 0) {
                                fact("Tokens", row.total.tokenText, .leading)
                                fact("Requests", row.total.requestText, .trailing)
                                fact("Est. USD", row.total.costText, .trailing)
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.title): \(percent) of tokens, \(row.total.tokenText) tokens, \(row.total.requestText) requests, \(row.total.costText)")
            }
        }
    }

    private func name(_ row: ActivitySummary.Row) -> some View {
        HStack(spacing: 8) {
            if let provider = row.provider, provider.isKnown { Tile.neutral(provider) }
            Name(row.title, Theme.strong)
        }
    }

    private func fact(_ label: String, _ value: String, _ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 1) {
            Text(label).face(Theme.small, Theme.secondary)
            Text(value).face(Theme.strong).fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }
}

/// The table's columns: 30% for the name, 22% for the share and 16% for each figure.
private struct Columns: Layout {
    private static let shares: [CGFloat] = [0.3, 0.22, 0.16, 0.16, 0.16]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 580
        let heights = zip(subviews, Self.shares).map { $0.sizeThatFits(.init(width: width * $1, height: nil)).height }
        return CGSize(width: width, height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (index, (view, share)) in zip(subviews, Self.shares).enumerated() {
            let width = bounds.width * share
            // Names start at the leading edge, figures end at the trailing one.
            view.place(at: CGPoint(x: index == 0 ? x : x + width, y: bounds.midY), anchor: index == 0 ? .leading : .trailing, proposal: .init(width: width, height: nil))
            x += width
        }
    }
}

/// A part of the whole in the strokes of a meter, without its groups.
private struct ShareBar: View {
    let share: Double
    var body: some View {
        ZStack {
            Strokes(share: 1).fill(Theme.track)
            Strokes(share: share).fill(Theme.secondary).motion(Theme.meter, value: share)
        }
        .frame(height: 10)
    }

    private struct Strokes: Shape {
        var share: Double
        var animatableData: Double {
            get { share }
            set { share = newValue }
        }
        func path(in rect: CGRect) -> Path {
            let lean = rect.height * Theme.strokeSlope
            let end = rect.minX + (rect.width - lean) * share
            var path = Path()
            for x in stride(from: rect.minX, to: end, by: 6) {
                let width = min(4, end - x)
                path.addLines([CGPoint(x: x, y: rect.maxY), CGPoint(x: x + lean, y: rect.minY), CGPoint(x: x + lean + width, y: rect.minY), CGPoint(x: x + width, y: rect.maxY)])
                path.closeSubpath()
            }
            return path
        }
    }
}
