import CryptoKit
import Foundation
import SpravaKit

/// What a calendar has coming up, and how that differs from the last time it was read: a repeating event with its next
/// date, however far, and any other event of the next 12 months. One file says it all, so a binder gets one card when
/// something changed and none when nothing did.
struct CalendarListing: Sendable {
    /// What is kept of an event between two reads.
    struct Seen: Codable, Sendable, Equatable {
        var mark: String
        var title: String
        /// The day it was coming up; nil when Sprava could not work it out.
        var next: String?
        /// Set on a repeating event: its next date going by does not mean that it is over.
        var repeats: Bool?
    }

    struct Line: Sendable {
        let key: String
        let seen: Seen
        let text: String
        let sort: String
    }

    static let maximumLines = 5_000
    private static let days = 366

    private(set) var coming: [Line] = []
    /// Events whose next date Sprava cannot tell: named, never dropped.
    private(set) var unclear: [Line] = []
    /// Whether there was more than `maximumLines`; the listing is then of no use.
    private(set) var tooMany = false
    /// The mark of every event in the calendar, coming up or not.
    private var present: [String: String] = [:]
    let today: CalendarDate

    init(_ feed: CalendarFeed, today: CalendarDate, zone: TimeZone) {
        self.today = today
        var replaced = Replaced(feed.events)
        var steps = 2_000_000
        var lines: [String: (line: Line, clear: Bool)] = [:]
        for event in feed.events where !event.cancelled {
            let title = event.title.isEmpty ? "Untitled event" : event.title
            let mark = Self.hash(event.definition.sorted().joined(separator: "\n"))
            let key = Self.hash(event.uid.isEmpty ? mark : event.uid + (event.replacement.map { "\n" + $0 } ?? ""))
            present[key] = mark
            guard let (text, next) = Self.describe(event, replaced: &replaced, today: today, zone: zone, steps: &steps) else { continue }
            // The same event twice in one file: the later one stands.
            let repeats = event.rule != nil || !event.added.isEmpty ? true : nil
            lines[key] = (Line(key: key, seen: Seen(mark: mark, title: title, next: next?.description, repeats: repeats),
                               text: text, sort: text), next != nil)
            guard lines.count <= Self.maximumLines else { tooMany = true; return }
        }
        coming = lines.values.filter(\.clear).map(\.line).sorted { ($0.sort, $0.key) < ($1.sort, $1.key) }
        unclear = lines.values.filter { !$0.clear }.map(\.line).sorted { ($0.sort, $0.key) < ($1.sort, $1.key) }
    }

    /// The dates of repeating events that other events stand in for. Any number of events may share a UID, so the days
    /// under one are worked out once for each zone, and charged, and never for an event that does not repeat.
    private struct Replaced {
        private struct Place: Hashable { let uid: String; let zone: TimeZone }
        private var dates: [String: [CalendarFeed.Moment]] = [:]
        /// The series that another event moves or ends from some date on.
        private(set) var moved: Set<String> = []
        private var known: [Place: Set<CalendarDate>] = [:]

        init(_ events: [CalendarFeed.Event]) {
            for event in events {
                if let date = event.replaces { dates[event.uid, default: []].append(date) }
                if event.replacesLater { moved.insert(event.uid) }
            }
        }

        mutating func days(_ uid: String, in zone: TimeZone, steps: inout Int) -> Set<CalendarDate> {
            guard let all = dates[uid] else { return [] }
            let place = Place(uid: uid, zone: zone)
            if let days = known[place] { return days }
            steps -= all.count
            guard steps >= 0 else { return [] }
            let days = Set(all.map { $0.on(zone).day })
            known[place] = days
            return days
        }
    }

    /// The event's line and its next day; a nil day when its rule or its date cannot be read; nil when it has nothing
    /// coming up.
    private static func describe(_ event: CalendarFeed.Event, replaced: inout Replaced, today: CalendarDate,
                                 zone: TimeZone, steps: inout Int) -> (String, CalendarDate?)? {
        let title = event.title.isEmpty ? "Untitled event" : event.title
        let place = event.place.isEmpty ? "" : " · at \(event.place)"
        guard let start = event.start else { return ("\(title) · its date cannot be read", nil) }
        if event.replacement == nil, event.rule != nil || !event.added.isEmpty, replaced.moved.contains(event.uid) {
            return ("\(title) · from \(start.day) · its later dates were changed in a way Sprava does not follow", nil)
        }
        let own = start.zone ?? zone
        func here(_ day: CalendarDate) -> CalendarFeed.Moment { .init(day: day, minute: start.minute, zone: start.zone, strange: start.strange).on(zone) }
        func clock(_ moment: CalendarFeed.Moment) -> String {
            guard let minute = moment.minute else { return moment.day.description }
            let (h, m) = (minute / 60, minute % 60)
            return "\(moment.day) \(h < 10 ? "0" : "")\(h):\(m < 10 ? "0" : "")\(m)\(moment.strange.map { " (\($0))" } ?? "")"
        }

        guard event.rule != nil || !event.added.isEmpty else {
            let first = start.on(zone)
            let last = lastDay(event.finish?.on(zone), after: first)
            guard last >= today, first.day <= today.adding(days: days) else { return nil }
            return ("\(clock(first))\(last > first.day ? " to \(last)" : "") · \(title)\(place)", first.day)
        }

        let standins = event.replacement == nil ? replaced.days(event.uid, in: own, steps: &steps) : []
        guard steps >= 0 else { return ("\(title) · from \(start.day) · next date not worked out", nil) }
        let gone = Set(event.skipped.map { $0.on(own).day })
        // The day before today where the event is may be today here. Asking a zone is slow, so it is asked last.
        let near = today.adding(days: -2)
        func wanted(_ day: CalendarDate) -> Bool { day >= near && !gone.contains(day) && !standins.contains(day) && here(day).day >= today }
        // An added date has a time of its own. The start has the time of every date the rule makes.
        var words = "on several dates"
        var next = ([start] + event.added).map { $0.on(own) }
            .filter { !gone.contains($0.day) && !standins.contains($0.day) && $0.on(zone).day >= today }
            .min { ($0.day, $0.minute ?? 0) < ($1.day, $1.minute ?? 0) }
        if let text = event.rule {
            guard let rule = CalendarRule(text) else {
                return ("\(title) · from \(start.day) · repeats by a rule Sprava cannot read: \(text.prefix(200))", nil)
            }
            words = rule.words
            switch rule.next(start: start, floor: near, steps: &steps, where: wanted) {
            case .day(let day):
                let made = CalendarFeed.Moment(day: day, minute: start.minute, zone: start.zone, strange: start.strange)
                if next.map({ (day, start.minute ?? 0) < ($0.day, $0.minute ?? 0) }) ?? true { next = made }
            case .ended: break
            case .unknown: return ("\(title) · from \(start.day) · \(words), next date not worked out", nil)
            }
        }
        guard let next else { return nil }
        let since = start.day.year < next.day.year ? " since \(start.day.year)" : ""
        let shown = next.on(zone)
        return ("\(clock(shown)) · \(title) · \(words)\(since)\(place)", shown.day)
    }

    /// An all-day event ends on the day before its end date, and one that ends at midnight on the day before too.
    private static func lastDay(_ end: CalendarFeed.Moment?, after start: CalendarFeed.Moment) -> CalendarDate {
        guard let end, end.day > start.day else { return start.day }
        return (end.minute ?? 0) == 0 ? end.day.adding(days: -1) : end.day
    }

    // MARK: - What changed

    struct Changes: Sendable {
        /// Lines that are new, say something else, or have a next date moved before it came.
        var new: [Line] = []
        /// What was still to come, or still repeating, and is not any more. One that ran to the end it always had is over,
        /// not gone.
        var gone: [Seen] = []
        var isEmpty: Bool { new.isEmpty && gone.isEmpty }
    }

    /// Against what the last read left; nil on the first one. A date that simply went by is no change.
    func changes(since seen: [String: Seen]?) -> Changes? {
        guard let seen else { return nil }
        var out = Changes()
        let lines = coming + unclear
        for line in lines {
            guard let old = seen[line.key], old.mark == line.seen.mark else { out.new.append(line); continue }
            if old.next != line.seen.next, old.next.map({ $0 >= today.description }) ?? true { out.new.append(line) }
        }
        let now = Set(lines.map(\.key))
        out.gone = seen.filter { key, old in
            !now.contains(key) && ((old.next ?? "9999") >= today.description || (old.repeats == true && present[key] != old.mark))
        }.map(\.value)
            .sorted { ($0.next ?? "9999", $0.title) < ($1.next ?? "9999", $1.title) }
        return out
    }

    var seen: [String: Seen] { Dictionary((coming + unclear).map { ($0.key, $0.seen) }, uniquingKeysWith: { $1 }) }

    /// The file, or nil when there is nothing to say.
    func markdown(name: String, changes: Changes?) -> String? {
        if let changes { guard !changes.isEmpty else { return nil } } else if coming.isEmpty && unclear.isEmpty { return nil }
        var parts = ["# Calendar: \(name)",
                     "Read on \(today). A repeating event is listed with its next date, any other event when it is within 12 months."]
        func section(_ title: String, _ lines: [String]) {
            if !lines.isEmpty { parts.append("## \(title)\n\n" + lines.map { "- \($0)" }.joined(separator: "\n")) }
        }
        if let changes {
            section("New or changed since the last import", changes.new.map(\.text))
            section("No longer coming up", changes.gone.map { "\($0.next ?? "No date") · \($0.title)" })
        }
        section("Coming up", coming.map(\.text))
        section("Look these up in the calendar", unclear.map(\.text))
        return parts.joined(separator: "\n\n") + "\n"
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}
