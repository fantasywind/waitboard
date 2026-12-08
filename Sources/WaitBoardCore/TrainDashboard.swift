// The numbers behind the train card's departure dashboard: KPIs, the stacked bars, the account table, the heat map and the state of a member on a train.
// Pure functions over the saved departure log (`TrainRun`); every date is read in the calendar passed in (the user's time zone by default).
import Foundation

public enum TrainDashRange: String, CaseIterable, Identifiable {
    case day, fortnight, month
    public var id: String { rawValue }
    public var days: Int { self == .day ? 1 : self == .fortnight ? 14 : 30 }
    /// 24 hours is read by the hour, longer ranges by the day.
    public var isHourly: Bool { self == .day }
}

/// One bar of the chart: the trains that left in an hour (24 hour range) or a day.
public struct TrainDashBin: Equatable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let start: Date
    public let end: Date
    /// Trains by outcome
    public let counts: [TrainOutcome: Int]
    public let total: Int
    /// PRs sent into main by the trains of this bin that landed
    public let merged: Int
    public let medianDuration: TimeInterval?
    /// Departures per driver account, most first
    public let byDriver: [TrainDashDriverCount]
    /// The bin ended before the first train ever left: the train was not in use yet
    public let beforeLaunch: Bool
}

public struct TrainDashDriverCount: Equatable {
    public let name: String
    public let count: Int
}

public struct TrainDashKPI: Equatable {
    public var departures = 0
    /// Trains that ended
    public var finished = 0
    /// Trains that ended with every member landed
    public var landedTrains = 0
    /// Share of finished trains that landed, whole percent; nil while none has ended
    public var landRate: Int? { finished == 0 ? nil : Int((Double(landedTrains) / Double(finished) * 100).rounded()) }
    public var medianDuration: TimeInterval?
    /// PRs sent into main, counted only from trains that landed
    public var merged = 0
}

public struct TrainDashDriver: Equatable, Identifiable {
    public var id: String { name }
    /// Empty when the log does not name the account
    public let name: String
    public let kpi: TrainDashKPI
    /// Share of all departures in the range
    public let share: Double
}

public struct TrainHeatRow: Equatable, Identifiable {
    public var id: Date { day }
    public let day: Date
    /// Departures per hour of the day, 24 cells
    public let counts: [Int]
}

/// What happened to a PR on a given train.
public enum TrainMemberState: Equatable {
    case landed, removed, onBoard, requeue
}

public enum TrainDashStats {
    /// Every train that landed carries all of its members into main; members of any other train may have merged later on another train, so they never count here.
    public static func mergedPRs(_ run: TrainRun) -> Int { run.outcome == .landed ? run.members.count : 0 }

    public static func memberState(_ run: TrainRun, number: Int) -> TrainMemberState {
        if run.outcome == .landed { return .landed }
        if run.removed.contains(number) { return .removed }
        if run.outcome == .onTheRoad { return .onBoard }
        return .requeue
    }

    /// The account that drove the train; empty when unknown.
    public static func driver(_ run: TrainRun) -> String { run.author ?? "" }

    /// When the first train left: before that the train was not in use.
    public static func activation(_ runs: [TrainRun]) -> Date? { runs.map(\.startedAt).min() }

    /// Accounts that drove a train, the busiest first.
    public static func drivers(_ runs: [TrainRun]) -> [String] {
        let counts = Dictionary(grouping: runs, by: driver).mapValues(\.count)
        return counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
    }

    public static func filter(_ runs: [TrainRun], driver name: String?) -> [TrainRun] {
        guard let name else { return runs }
        return runs.filter { driver($0) == name }
    }

    /// First instant a range covers: the start of the hour 23 hours back (24 hours), or the start of the day `days - 1` days back.
    public static func start(_ range: TrainDashRange, now: Date, calendar: Calendar = .current) -> Date {
        if range.isHourly {
            let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            return calendar.date(byAdding: .hour, value: -23, to: hour) ?? hour.addingTimeInterval(-23 * 3600)
        }
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(range.days - 1), to: today) ?? today
    }

    /// The trains that left inside the range.
    public static func departed(_ runs: [TrainRun], range: TrainDashRange, now: Date, calendar: Calendar = .current) -> [TrainRun] {
        let from = start(range, now: now, calendar: calendar)
        return runs.filter { $0.startedAt >= from && $0.startedAt <= now.addingTimeInterval(60) }.sorted { ($0.startedAt, $0.number) < ($1.startedAt, $1.number) }
    }

    /// The trains the timeline draws: those out at any moment of the range, oldest first.
    public static func overlapping(_ runs: [TrainRun], range: TrainDashRange, now: Date, calendar: Calendar = .current) -> [TrainRun] {
        let from = start(range, now: now, calendar: calendar)
        return runs.filter { ($0.endedAt ?? now) >= from && $0.startedAt <= now.addingTimeInterval(60) }.sorted { ($0.startedAt, $0.number) < ($1.startedAt, $1.number) }
    }

    public static func kpi(_ runs: [TrainRun]) -> TrainDashKPI {
        let done = runs.filter { $0.endedAt != nil }
        var k = TrainDashKPI()
        k.departures = runs.count
        k.finished = done.count
        k.landedTrains = done.filter { $0.outcome == .landed }.count
        k.medianDuration = median(done.compactMap(\.duration))
        k.merged = runs.reduce(0) { $0 + mergedPRs($1) }
        return k
    }

    /// Departures per day since the train was in use (at most over the range).
    public static func perDay(_ count: Int, range: TrainDashRange, now: Date, activation: Date?, calendar: Calendar = .current) -> Double {
        let from = start(range, now: now, calendar: calendar)
        let used = activation.map { max(from, calendar.startOfDay(for: $0)) } ?? from
        return Double(count) / max(1, now.timeIntervalSince(used) / 86400)
    }

    /// Bars for the range, oldest first. `runs` is what the chart shows (already narrowed to an account); `activation` is when the first train ever left.
    public static func bins(_ runs: [TrainRun], range: TrainDashRange, now: Date, activation: Date?, calendar: Calendar = .current) -> [TrainDashBin] {
        let from = start(range, now: now, calendar: calendar)
        let unit: Calendar.Component = range.isHourly ? .hour : .day
        let count = range.isHourly ? 24 : range.days
        let edges = (0...count).map { calendar.date(byAdding: unit, value: $0, to: from) ?? from }
        let launch = activation.map { calendar.startOfDay(for: $0) }
        var members = [[TrainRun]](repeating: [], count: count)
        for r in runs where r.startedAt >= from {
            let index = (0..<count).last { edges[$0] <= r.startedAt } ?? 0
            members[index].append(r)
        }
        return (0..<count).map { i in
            let rs = members[i]
            let byDriver = Dictionary(grouping: rs, by: driver).map { TrainDashDriverCount(name: $0.key, count: $0.value.count) }.sorted { ($0.count, $1.name) > ($1.count, $0.name) }
            return TrainDashBin(index: i, start: edges[i], end: edges[i + 1], counts: Dictionary(grouping: rs, by: \.outcome).mapValues(\.count), total: rs.count,
                                merged: rs.reduce(0) { $0 + mergedPRs($1) }, medianDuration: median(rs.compactMap(\.duration)), byDriver: byDriver,
                                beforeLaunch: launch.map { edges[i + 1] <= $0 } ?? false)
        }
    }

    /// One row per account for the range (busiest first), the share being of all departures given.
    public static func driverTable(_ runs: [TrainRun]) -> [TrainDashDriver] {
        drivers(runs).map { name in
            let mine = runs.filter { driver($0) == name }
            return TrainDashDriver(name: name, kpi: kpi(mine), share: runs.isEmpty ? 0 : Double(mine.count) / Double(runs.count))
        }
    }

    /// The last 7 days (oldest first, ending with today) by hour of the day.
    public static func heat(_ runs: [TrainRun], now: Date, calendar: Calendar = .current) -> [TrainHeatRow] {
        let today = calendar.startOfDay(for: now)
        let days = (0..<7).reversed().map { calendar.date(byAdding: .day, value: -$0, to: today) ?? today }
        var grid = [Date: [Int]](uniqueKeysWithValues: days.map { ($0, [Int](repeating: 0, count: 24)) })
        for r in runs where r.startedAt <= now {
            let day = calendar.startOfDay(for: r.startedAt)
            guard grid[day] != nil else { continue }
            grid[day]![calendar.component(.hour, from: r.startedAt)] += 1
        }
        return days.map { TrainHeatRow(day: $0, counts: grid[$0] ?? []) }
    }

    /// Where a train sits on the timeline as fractions of the range (a train still out ends at `now`).
    public static func segment(_ run: TrainRun, from: Date, now: Date) -> (start: Double, end: Double) {
        let span = max(1, now.timeIntervalSince(from))
        let s = max(run.startedAt, from).timeIntervalSince(from) / span
        let e = min(run.endedAt ?? now, now).timeIntervalSince(from) / span
        return (min(1, max(0, s)), min(1, max(0, e)))
    }

    /// The train on the road, or the one that left last.
    public static func currentRun(_ runs: [TrainRun]) -> TrainRun? {
        let newest = { (xs: [TrainRun]) in xs.max { ($0.startedAt, $0.number) < ($1.startedAt, $1.number) } }
        return newest(runs.filter { $0.outcome == .onTheRoad }) ?? newest(runs)
    }

    /// The train the last tab opens until one is picked: the last one that ended.
    public static func defaultSelection(_ runs: [TrainRun]) -> TrainRun? {
        runs.filter { $0.endedAt != nil }.max { ($0.startedAt, $0.number) < ($1.startedAt, $1.number) } ?? currentRun(runs)
    }
}
