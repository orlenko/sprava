import Foundation
import SpravaKit

/// The part of an RRULE (RFC 5545 §3.3.10) that names days: daily to yearly, with an interval, an end, and the BYMONTH,
/// BYMONTHDAY, BYDAY and BYSETPOS a holiday such as "the second Sunday of May" uses. `init` is nil for any other part,
/// so a rule is never followed halfway to a wrong date.
struct CalendarRule: Sendable {
    enum Frequency: String, Sendable { case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY" }
    struct Weekday: Sendable, Hashable { let nth: Int?; let weekday: Int }
    enum Answer: Equatable { case day(CalendarDate), ended, unknown }

    let frequency: Frequency
    private(set) var interval = 1
    private var count: Int?
    private var until: CalendarFeed.Moment?
    private var months: [Int] = []
    private var monthDays: [Int] = []
    private var weekdays: [Weekday] = []
    private var positions: [Int] = []
    private var weekStart = 0

    /// Monday is 0; day 0 of `CalendarDate`, 0001-01-01, was one.
    private static let names = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]
    static func weekday(_ day: CalendarDate) -> Int { day.dayNumber % 7 }

    init?(_ text: String) {
        var fields: [String: String] = [:]
        for part in text.uppercased().split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, fields.updateValue(String(pair[1]), forKey: String(pair[0])) == nil else { return nil }
        }
        guard let frequency = fields.removeValue(forKey: "FREQ").flatMap(Frequency.init) else { return nil }
        self.frequency = frequency
        func numbers(_ list: String, _ range: ClosedRange<Int>) -> [Int]? {
            let all = list.split(separator: ",").map { Int($0) }
            guard !all.isEmpty, all.count <= 400, all.allSatisfy({ $0.map { $0 != 0 && range.contains($0) } ?? false }) else { return nil }
            // A value given twice names nothing more, and must cost nothing more.
            return Array(Set(all.compactMap { $0 }))
        }
        for (name, value) in fields {
            switch name {
            case "INTERVAL": guard let n = numbers(value, 1...10_000), n.count == 1 else { return nil }; interval = n[0]
            case "COUNT": guard let n = numbers(value, 1...1_000_000), n.count == 1 else { return nil }; count = n[0]
            case "UNTIL": guard let end = CalendarFeed.Moment(ical: value[...]) else { return nil }; until = end
            case "BYMONTH": guard let n = numbers(value, 1...12) else { return nil }; months = n
            case "BYMONTHDAY": guard let n = numbers(value, -31...31) else { return nil }; monthDays = n
            case "BYSETPOS": guard let n = numbers(value, -366...366) else { return nil }; positions = n
            case "WKST": guard let i = Self.names.firstIndex(of: value) else { return nil }; weekStart = i
            case "BYDAY":
                for item in value.split(separator: ",") {
                    guard let weekday = Self.names.firstIndex(of: String(item.suffix(2))) else { return nil }
                    let nth = item.dropLast(2)
                    if nth.isEmpty { weekdays.append(.init(nth: nil, weekday: weekday)); continue }
                    guard let n = Int(nth), n != 0, (-53...53).contains(n) else { return nil }
                    weekdays.append(.init(nth: n, weekday: weekday))
                }
                guard (1...400).contains(weekdays.count) else { return nil }
                weekdays = Array(Set(weekdays))
            default: return nil
            }
        }
        // "The second Sunday" has a meaning in a month or a year only.
        if frequency == .daily || frequency == .weekly, weekdays.contains(where: { $0.nth != nil }) { return nil }
        if frequency == .weekly, !monthDays.isEmpty { return nil }
        // "The first Monday" of the year or of each month: with days of the month and no month, the RFC does not say.
        if frequency == .yearly, months.isEmpty, !monthDays.isEmpty, weekdays.contains(where: { $0.nth != nil }) { return nil }
    }

    /// "every year", "every 2 weeks".
    var words: String {
        let unit = switch frequency { case .daily: "day"; case .weekly: "week"; case .monthly: "month"; case .yearly: "year" }
        return interval == 1 ? "every \(unit)" : "every \(interval) \(unit)s"
    }

    /// The first occurrence `wanted` accepts, of a series that starts at `start`, whose own day always counts as the
    /// first. A rule with no COUNT is entered shortly before `floor`, the first day the caller wants, and is over when
    /// ten years and eight rounds of its interval past it bring nothing: 29 February is at most eight years away. A rule
    /// that names no real date ends there too, as unknown. `steps` is what is left for the whole file, and a period is
    /// charged for the days it has to look at, so no rule and no number of them can hold the reader.
    func next(start: CalendarFeed.Moment, floor: CalendarDate, steps: inout Int, where wanted: (CalendarDate) -> Bool) -> Answer {
        let end = start.zone.flatMap { until?.on($0) } ?? until
        func past(_ day: CalendarDate) -> Bool {
            guard let end else { return false }
            if day == end.day, let last = end.minute, let minute = start.minute { return minute > last }
            return day > end.day
        }
        if wanted(start.day) { return .day(start.day) }
        var made = 1
        let cost = self.cost
        let unit = switch frequency { case .daily: 1; case .weekly: 7; case .monthly: 31; case .yearly: 366 }
        let last = max(floor, start.day).dayNumber + 3_660 + 8 * interval * unit
        var k = 0
        if count == nil { k = max(0, periods(from: start.day, to: floor) / interval - 1) }
        while true {
            steps -= cost
            guard steps >= 0 else { return .unknown }
            guard let (first, days) = period(k, start: start.day) else { return .unknown }
            guard first.dayNumber <= last else { return past(first) ? .ended : .unknown }
            for day in days where day > start.day {
                if past(day) { return .ended }
                made += 1
                if let count, made > count { return .ended }
                if wanted(day) { return .day(day) }
            }
            if past(first) { return .ended }
            k += 1
        }
    }

    /// About how many days one period looks at.
    private var cost: Int {
        let month = 1 + monthDays.count + 5 * weekdays.count
        let days = switch frequency {
        case .daily: 1 + monthDays.count + weekdays.count
        case .weekly: 7 + weekdays.count
        case .monthly: month
        case .yearly: months.isEmpty && monthDays.isEmpty ? 1 + 53 * weekdays.count : (months.isEmpty ? 12 : months.count) * month
        }
        return days + positions.count
    }

    private func periods(from start: CalendarDate, to floor: CalendarDate) -> Int {
        switch frequency {
        case .daily: start.days(to: floor)
        case .weekly: start.days(to: floor) / 7
        case .monthly: (floor.year - start.year) * 12 + floor.month - start.month
        case .yearly: floor.year - start.year
        }
    }

    /// The first day of the `k`th day, week, month or year of the series, and its occurrences in order; nil past 9999.
    private func period(_ k: Int, start: CalendarDate) -> (first: CalendarDate, days: [CalendarDate])? {
        let step = k * interval
        var first: CalendarDate, days: [CalendarDate]
        switch frequency {
        case .daily:
            guard let day = start.checkedAdding(days: step) else { return nil }
            let fits = (weekdays.isEmpty || weekdays.contains { $0.weekday == Self.weekday(day) })
                && (monthDays.isEmpty || monthDays.contains { Self.day($0, of: day) == day })
            (first, days) = (day, fits ? [day] : [])
        case .weekly:
            let offset = (Self.weekday(start) - weekStart + 7) % 7
            guard let week = start.checkedAdding(days: step * 7 - offset) else {
                // The very first week of year 1 may begin before it.
                return k == 0 ? (start, []) : nil
            }
            let wanted = weekdays.isEmpty ? [Self.weekday(start)] : weekdays.map(\.weekday)
            (first, days) = (week, (0..<7).compactMap { week.checkedAdding(days: $0) }.filter { wanted.contains(Self.weekday($0)) })
        case .monthly:
            let index = start.year * 12 + start.month - 1 + step
            guard let month = CalendarDate(year: index / 12, month: index % 12 + 1, day: 1) else { return nil }
            (first, days) = (month, inMonth(month, start: start))
        case .yearly:
            guard let year = CalendarDate(year: start.year + step, month: 1, day: 1),
                  let end = CalendarDate(year: year.year, month: 12, day: 31) else { return nil }
            first = year
            if months.isEmpty, monthDays.isEmpty, !weekdays.isEmpty {
                days = byWeekday(from: year, to: end)
            } else {
                let wanted = !months.isEmpty ? months : (monthDays.isEmpty ? [start.month] : Array(1...12))
                days = wanted.flatMap { month in
                    CalendarDate(year: year.year, month: month, day: 1).map { inMonth($0, start: start) } ?? []
                }
            }
        }
        if !months.isEmpty { days.removeAll { !months.contains($0.month) } }
        days = Array(Set(days)).sorted()
        if !positions.isEmpty {
            let all = days
            days = Set(positions.map { $0 > 0 ? $0 - 1 : all.count + $0 }).sorted().filter(all.indices.contains).map { all[$0] }
        }
        return (first, days)
    }

    private func inMonth(_ first: CalendarDate, start: CalendarDate) -> [CalendarDate] {
        let named = weekdays.isEmpty ? [] : byWeekday(from: first, to: Self.day(-1, of: first) ?? first)
        if !monthDays.isEmpty {
            let days = monthDays.compactMap { Self.day($0, of: first) }
            return weekdays.isEmpty ? days : days.filter(Set(named).contains)
        }
        if !weekdays.isEmpty { return named }
        // A month with no such day has no occurrence, as the calendar apps show it.
        return Self.day(start.day, of: first).map { [$0] } ?? []
    }

    private func byWeekday(from first: CalendarDate, to last: CalendarDate) -> [CalendarDate] {
        weekdays.flatMap { item -> [CalendarDate] in
            let lead = (item.weekday - Self.weekday(first) + 7) % 7
            let all = stride(from: first.dayNumber + lead, through: last.dayNumber, by: 7).map(CalendarDate.init(dayNumber:))
            guard let nth = item.nth else { return all }
            let i = nth > 0 ? nth - 1 : all.count + nth
            return all.indices.contains(i) ? [all[i]] : []
        }
    }

    /// The `n`th day of `month`'s month, from the end when negative.
    private static func day(_ n: Int, of month: CalendarDate) -> CalendarDate? {
        let length = CalendarDate.daysIn(month: month.month, year: month.year)
        return CalendarDate(year: month.year, month: month.month, day: n > 0 ? n : length + n + 1)
    }
}
