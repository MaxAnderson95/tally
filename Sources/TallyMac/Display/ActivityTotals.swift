import Foundation
import TallyClient

// Sums of recorded activity. It follows web/src/activity.ts.

enum ActivityRange: String, CaseIterable, Identifiable {
    case today = "Today", yesterday = "Yesterday", week = "7 days", month = "30 days"

    var id: Self { self }
    /// How many days ago the range starts and ends.
    var days: ClosedRange<Int> {
        switch self {
        case .today: 0...0
        case .yesterday: 1...1
        case .week: 0...6
        case .month: 0...29
        }
    }
}

struct ActivityTotal: Equatable {
    var requests = 0
    var tokens = 0.0
    var cost = 0.0
    var unpriced = 0

    static func += (total: inout Self, entry: Activity.Entry) {
        let tokens = entry.tokens
        total.requests += entry.requests
        total.tokens += tokens.input + tokens.output + tokens.reasoning + tokens.cacheRead + tokens.cacheWrite
        total.cost += entry.estimatedCost
        total.unpriced += entry.unpricedRequests
    }

    var tokenText: String { tokens.formatted(.number.precision(.fractionLength(0))) }
    var requestText: String { requests.formatted() }
    var costText: String { unpriced > 0 && unpriced == requests ? "Unpriced" : cost.formatted(.currency(code: "USD")) }
}

struct ActivitySummary {
    struct Row: Identifiable {
        let id: String
        let title: String
        /// Whose glyph the row shows. A day has none.
        let provider: Integration?
        let total: ActivityTotal
    }

    enum Grouping: String, CaseIterable, Identifiable {
        case provider = "Provider", model = "Model", day = "Day"
        var id: Self { self }
    }

    let total: ActivityTotal
    let providers: [Row]
    let models: [Row]
    /// The range's days, oldest first.
    let days: [(ago: Int, total: ActivityTotal)]
    private let timezone: TimeZone
    private let now: Date

    init(_ activities: [Activity], range: ActivityRange, now: Date) {
        var total = ActivityTotal()
        var providers: [Integration: (total: ActivityTotal, models: [String: ActivityTotal])] = [:]
        var days = Array(repeating: ActivityTotal(), count: 30)
        for activity in activities {
            // Each machine's days follow its own clock.
            let today = Self.dayNumber(now, in: TimeZone(identifier: activity.timezone) ?? .current)
            for day in activity.days {
                guard let number = Self.dayNumber(day.date) else { continue }
                let ago = today - number
                for entry in day.entries {
                    if days.indices.contains(ago) { days[ago] += entry }
                    guard range.days.contains(ago) else { continue }
                    total += entry
                    providers[entry.provider, default: (ActivityTotal(), [:])].total += entry
                    providers[entry.provider]!.models[entry.model, default: ActivityTotal()] += entry
                }
            }
        }
        let byCost = { (a: Row, b: Row) in
            a.total.cost != b.total.cost ? a.total.cost > b.total.cost
                : a.total.tokens != b.total.tokens ? a.total.tokens > b.total.tokens : a.title < b.title
        }
        self.total = total
        self.providers = providers.map { Row(id: $0.rawValue, title: $0.name, provider: $0, total: $1.total) }.sorted(by: byCost)
        models = self.providers.flatMap { provider in
            providers[provider.provider!]!.models.map { Row(id: "\(provider.id)/\($0)", title: $0, provider: provider.provider, total: $1) }
        }.sorted(by: byCost)
        self.days = range.days.reversed().map { ($0, days[$0]) }
        timezone = activities.first.flatMap { TimeZone(identifier: $0.timezone) } ?? .current
        self.now = now
    }

    func rows(by grouping: Grouping) -> [Row] {
        switch grouping {
        case .provider: providers
        case .model: models
        case .day: days.reversed().map { Row(id: String($0.ago), title: label(daysAgo: $0.ago), provider: nil, total: $0.total) }
        }
    }

    func label(daysAgo ago: Int) -> String {
        let date = Date(timeIntervalSince1970: Double(Self.dayNumber(now, in: timezone) - ago) * 86400 + 43200)
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = .gmt
        return date.formatted(style)
    }

    /// Days since 1970 on the calendar of a time zone.
    private static func dayNumber(_ date: Date, in zone: TimeZone) -> Int {
        Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400).rounded(.down))
    }

    private static func dayNumber(_ date: String) -> Int? {
        (try? Date(date, strategy: .iso8601.year().month().day())).map { dayNumber($0, in: .gmt) }
    }
}
