import Foundation
import SpravaKit

/// The events of an iCalendar file (RFC 5545), read from bytes nobody vouches for. What an event lacks or says badly is
/// kept as missing, so the listing can name the event instead of dropping it; only a file that is not a whole calendar
/// throws. Reading takes time in proportion to the file's size, whatever is in it: nothing about a line is worked out
/// again for each value on it.
struct CalendarFeed: Sendable {
    enum Unreadable: Error { case notACalendar, incomplete }

    /// A day, and for an event with a time its minute and the zone the file gave. A nil zone is the person's own.
    struct Moment: Sendable, Equatable {
        var day: CalendarDate
        var minute: Int?
        var zone: TimeZone?
        /// The zone's name in the file when this Mac does not know it, as Outlook's "Eastern Standard Time". The time
        /// is then the one the file gives, and the listing says whose it is.
        var strange: String?

        /// The same moment on another zone's clock. An all-day date, and a time with no zone, belong to every zone.
        func on(_ other: TimeZone) -> Moment {
            guard let minute, let zone, zone != other else { return self }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day,
                                                                hour: minute / 60, minute: minute % 60)) else { return self }
            calendar.timeZone = other
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            guard let y = c.year, let m = c.month, let d = c.day, let hour = c.hour, let min = c.minute,
                  let there = CalendarDate(year: y, month: m, day: d) else { return self }
            return Moment(day: there, minute: hour * 60 + min, zone: other)
        }
    }

    struct Event: Sendable {
        var uid = ""
        /// Set on an event that replaces one date of a repeating one: that date, as the file has it and as read.
        var replacement: String?
        var replaces: Moment?
        /// Whether it moves every later date too (RANGE=THISANDFUTURE), which few calendars still write.
        var replacesLater = false
        var title = ""
        var place = ""
        var start: Moment?
        var end: Moment?
        /// The length an event gives instead of an end, in minutes.
        var minutes: Int?
        /// The end it gives, or the one its length makes.
        var finish: Moment? {
            if end != nil { return end }
            guard var moment = start, let minutes else { return nil }
            let total = (moment.minute ?? 0) + minutes
            guard let day = moment.day.checkedAdding(days: total / 1_440) else { return nil }
            moment.day = day
            if moment.minute != nil { moment.minute = total % 1_440 }
            return moment
        }
        var rule: String?
        /// Dates added to the repeat, and dates taken out of it.
        var added: [Moment] = []
        var skipped: [Moment] = []
        var cancelled = false
        /// The lines that define the event, as they came: a change in one is a change of the event. The stamps a
        /// server renews on every read are not among them.
        var definition: [String] = []
    }

    private(set) var events: [Event] = []

    init(_ data: Data) throws {
        var open: [String] = []
        var event: Event?
        var whole = false
        for line in Self.lines(data) where !line.isEmpty {
            guard let property = Property(line) else {
                // A line with no colon before any calendar began is a web page or a text file.
                if open.isEmpty { throw Unreadable.notACalendar }
                continue
            }
            switch property.name {
            case "BEGIN":
                let part = property.value.uppercased()
                guard !open.isEmpty || part == "VCALENDAR" else { throw Unreadable.notACalendar }
                guard open.count < 16 else { throw Unreadable.incomplete }
                open.append(part)
                if part == "VEVENT" { event = Event() }
            case "END":
                guard let part = open.popLast(), part == property.value.uppercased() else { throw Unreadable.incomplete }
                if part == "VEVENT", let done = event { events.append(done); event = nil }
                if open.isEmpty { whole = true }
            default:
                guard let part = open.last else { throw Unreadable.notACalendar }
                // An alarm inside an event has a DESCRIPTION and a DURATION of its own, and a time zone a DTSTART.
                if part == "VEVENT" { event?.take(property) }
            }
        }
        // A download that stopped early must not read as a calendar whose later events are gone.
        guard open.isEmpty else { throw Unreadable.incomplete }
        guard whole else { throw Unreadable.notACalendar }
    }

    /// The content lines, unfolded on bytes: a fold may fall inside a character (RFC 5545 §3.1).
    static func lines(_ data: Data) -> [[UInt8]] {
        var bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        var lines: [[UInt8]] = [], line: [UInt8] = []
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 0x0A else { line.append(bytes[i]); i += 1; continue }
            if line.last == 0x0D { line.removeLast() }
            if i + 1 < bytes.count, bytes[i + 1] == 0x20 || bytes[i + 1] == 0x09 { i += 2; continue }
            lines.append(line)
            line = []
            i += 1
        }
        if line.last == 0x0D { line.removeLast() }
        lines.append(line)
        return lines
    }

    /// `NAME;PARAM=value;PARAM="quoted:value":the value`.
    struct Property {
        let name: String
        let parameters: [String: String]
        let value: String

        init?(_ line: [UInt8]) {
            var quoted = false, cuts: [Int] = [], colon: Int?
            for (i, byte) in line.enumerated() {
                if byte == UInt8(ascii: "\"") { quoted.toggle() }
                if quoted { continue }
                if byte == UInt8(ascii: ";") { cuts.append(i) }
                if byte == UInt8(ascii: ":") { colon = i; break }
            }
            guard let colon else { return nil }
            let edges = cuts + [colon]
            name = String(decoding: line[..<edges[0]], as: UTF8.self).uppercased()
            guard !name.isEmpty else { return nil }
            var found: [String: String] = [:]
            for (from, to) in zip(edges, edges.dropFirst()) {
                let pair = String(decoding: line[(from + 1)..<to], as: UTF8.self).split(separator: "=", maxSplits: 1)
                if pair.count == 2 { found[pair[0].uppercased()] = pair[1].trimmingCharacters(in: ["\""]) }
            }
            parameters = found
            value = String(decoding: line[(colon + 1)...], as: UTF8.self)
        }

        /// A TEXT value: `\n`, `\,`, `\;` and `\\` undone, on one line of a bounded length.
        func text(_ limit: Int) -> String { Self.line(value, limit) }

        static func line(_ value: String, _ limit: Int) -> String {
            var out = String.UnicodeScalarView(), escaped = false
            for c in value.unicodeScalars {
                if escaped { out.append(c == "n" || c == "N" ? " " : c); escaped = false }
                else if c == "\\" { escaped = true }
                else { out.append(CharacterSet.controlCharacters.contains(c) ? " " : c) }
            }
            let line = String(out).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line.count <= limit ? line : line.prefix(limit) + "…"
        }

        /// The minutes of a DURATION: `P2W`, `P3D`, `PT1H30M`. Nil for one that is negative or cannot be read.
        var minutes: Int? {
            guard value.utf8.count <= 40, let m = value.uppercased().wholeMatch(
                of: /\+?P(?:(\d{1,5})W)?(?:(\d{1,5})D)?(?:T(?:(\d{1,6})H)?(?:(\d{1,7})M)?(?:\d{1,9}S)?)?/) else { return nil }
            func number(_ part: Substring?) -> Int { part.flatMap { Int($0) } ?? 0 }
            return (number(m.1) * 7 + number(m.2)) * 1_440 + number(m.3) * 60 + number(m.4)
        }

        /// Every date of a DATE or DATE-TIME value; a period counts by its start. One that is no date is left out.
        var moments: [Moment] {
            // No real zone name is near 255 bytes. One this Mac does not know is kept, to show beside the time.
            let name = parameters["TZID"].flatMap { $0.utf8.count <= 255 ? $0 : nil }
            let zone = name.flatMap(TimeZone.init(identifier:))
            let strange = zone == nil ? name.map { Self.line($0, 60) } : nil
            return value.split(separator: ",").compactMap {
                Moment(ical: $0.split(separator: "/", maxSplits: 1).first ?? $0, zone: zone, strange: strange)
            }
        }
    }
}

extension CalendarFeed.Moment {
    /// `20270514`, `20270514T190000`, or `20270514T230000Z`, which is in no zone but its own.
    init?(ical text: Substring, zone: TimeZone? = nil, strange: String? = nil) {
        let s = Array(text.utf8)
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= s.count else { return nil }
            return s[range].reduce(Int?.some(0)) { sum, c in
                guard let sum, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c) else { return nil }
                return sum * 10 + Int(c - UInt8(ascii: "0"))
            }
        }
        guard let year = number(0..<4), let month = number(4..<6), let date = number(6..<8),
              let day = CalendarDate(year: year, month: month, day: date) else { return nil }
        if s.count == 8 { self.init(day: day, minute: nil, zone: nil); return }
        guard s[8] == UInt8(ascii: "T"), let hour = number(9..<11), let minute = number(11..<13),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        let greenwich = s.last == UInt8(ascii: "Z")
        self.init(day: day, minute: hour * 60 + minute, zone: greenwich ? .gmt : zone, strange: greenwich ? nil : strange)
    }
}

private extension CalendarFeed.Event {
    mutating func take(_ p: CalendarFeed.Property) {
        switch p.name {
        case "UID": uid = p.value; return
        case "RECURRENCE-ID":
            (replacement, replaces) = (p.value, p.moments.first)
            replacesLater = p.parameters["RANGE"]?.uppercased() == "THISANDFUTURE"
            return
        // Taken out of the repeat; the listing sees it when the next date moves.
        case "EXDATE": skipped += p.moments; return
        case "STATUS": cancelled = p.value.uppercased() == "CANCELLED"; return
        case "SUMMARY": title = p.text(200)
        case "LOCATION": place = p.text(120)
        case "DTSTART": start = p.moments.first
        case "DTEND": end = p.moments.first
        case "DURATION": minutes = p.minutes
        case "RRULE": rule = p.value
        case "RDATE": added += p.moments
        default: return
        }
        definition.append("\(p.name);\(p.parameters["TZID"] ?? ""):\(p.value)")
    }
}
