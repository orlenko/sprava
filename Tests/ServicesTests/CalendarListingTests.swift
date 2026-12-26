import Foundation
@testable import Services
import SpravaKit
import Testing

/// Reading a calendar and saying what is coming up. Invented calendars only.
struct CalendarListingTests {
    static let toronto = TimeZone(identifier: "America/Toronto")!
    static func day(_ text: String) -> CalendarDate { CalendarDate.strict(text)! }
    static func event(_ uid: String, _ title: String, _ lines: String...) -> String {
        (["BEGIN:VEVENT", "UID:\(uid)", "DTSTAMP:20300101T000000Z", "SUMMARY:\(title)"] + lines + ["END:VEVENT"]).joined(separator: "\r\n")
    }
    static func calendar(_ events: String...) -> Data {
        Data((["BEGIN:VCALENDAR", "VERSION:2.0"] + events + ["END:VCALENDAR", ""]).joined(separator: "\r\n").utf8)
    }
    static func listing(_ data: Data, today: String = "2031-01-10") throws -> CalendarListing {
        CalendarListing(try CalendarFeed(data), today: day(today), zone: toronto)
    }

    @Test func listsNextDatesOfRepeatsAndTheYearsOtherEvents() throws {
        let coming = try Self.listing(Self.calendar(
            Self.event("a", "Sam's birthday", "DTSTART;VALUE=DATE:19800514", "RRULE:FREQ=YEARLY"),
            Self.event("b", "Dinner\\, at last", "DTSTART;TZID=America/Toronto:20310302T190000", "LOCATION:The Example\\nMain Street"),
            Self.event("c", "Lake week", "DTSTART;VALUE=DATE:20310701", "DTEND;VALUE=DATE:20310708"),
            Self.event("d", "Under way", "DTSTART;VALUE=DATE:20310108", "DTEND;VALUE=DATE:20310112"),
            Self.event("e", "Call", "DTSTART:20310215T020000Z"),
            Self.event("f", "Long past", "DTSTART;VALUE=DATE:20250101"),
            Self.event("g", "Too far", "DTSTART;VALUE=DATE:20330101"),
            Self.event("h", "Called off", "DTSTART;VALUE=DATE:20310401", "STATUS:CANCELLED"),
            Self.event("i", "Leap day birthday", "DTSTART;VALUE=DATE:20040229", "RRULE:FREQ=YEARLY"))).coming.map(\.text)
        #expect(coming == [
            "2031-01-08 to 2031-01-11 · Under way",
            // Two in the morning in Greenwich is the evening before in Toronto.
            "2031-02-14 21:00 · Call",
            "2031-03-02 19:00 · Dinner, at last · at The Example Main Street",
            "2031-05-14 · Sam's birthday · every year since 1980",
            "2031-07-01 to 2031-07-07 · Lake week",
            "2032-02-29 · Leap day birthday · every year since 2004",
        ])
    }

    /// An added date keeps the time it was added with, also on a day the rule names too.
    @Test func anAddedDateKeepsItsOwnTime() throws {
        let start = "DTSTART:20310101T140000Z", added = "RDATE:20310201T200000Z,20310115T120000Z"
        func text(_ today: String, _ lines: String...) throws -> [String] {
            try Self.listing(Self.calendar(Self.event("a", "Clinic", ([start] + lines).joined(separator: "\r\n"))), today: today).coming.map(\.text)
        }
        #expect(try text("2031-01-10", added) == ["2031-01-15 07:00 · Clinic · on several dates"])
        #expect(try text("2031-01-20", added) == ["2031-02-01 15:00 · Clinic · on several dates"])
        #expect(try text("2031-01-10", added, "RRULE:FREQ=WEEKLY") == ["2031-01-15 07:00 · Clinic · every week"])
        #expect(try text("2031-01-20", added, "RRULE:FREQ=WEEKLY") == ["2031-01-22 09:00 · Clinic · every week"])
    }

    /// A series moved from some date on is named, not listed on the days it no longer has (RFC 5545 §3.8.4.4).
    @Test(arguments: ["CONFIRMED", "CANCELLED"]) func aSeriesMovedFromADateOnIsUnclear(status: String) throws {
        let found = try Self.listing(Self.calendar(
            Self.event("a", "Choir", "DTSTART;VALUE=DATE:20310106", "RRULE:FREQ=WEEKLY"),
            Self.event("a", "Choir", "RECURRENCE-ID;RANGE=THISANDFUTURE;VALUE=DATE:20310113", "DTSTART;VALUE=DATE:20310114", "STATUS:\(status)")), today: "2031-01-20")
        #expect(found.coming.isEmpty && found.unclear.count == 1)
    }

    /// An event may give its length instead of its end (RFC 5545 §3.8.2.5), before or after its start.
    @Test(arguments: [("DURATION:P3D", "DTSTART;VALUE=DATE:20310109", "2031-01-09 to 2031-01-11"),
                      ("DURATION:P1W", "DTSTART;VALUE=DATE:20310105", "2031-01-05 to 2031-01-11"),
                      ("DURATION:PT26H30M", "DTSTART;TZID=America/Toronto:20310109T230000", "2031-01-09 23:00 to 2031-01-11"),
                      ("DURATION:PT1H", "DTSTART;TZID=America/Toronto:20310110T230000", "2031-01-10 23:00"),
                      ("DURATION:-P3D", "DTSTART;VALUE=DATE:20310110", "2031-01-10")])
    func readsALengthInsteadOfAnEnd(length: String, start: String, shown: String) throws {
        for lines in [[length, start], [start, length]] {
            #expect(try Self.listing(Self.calendar(Self.event("a", "Trip", lines[0], lines[1]))).coming.map(\.text) == ["\(shown) · Trip"])
        }
    }

    /// A repeating event taken away after its last known date is still news: the last file says that it goes on.
    @Test func saysThatARepeatStoppedAlsoAfterItsKnownDate() throws {
        let daily = "DTSTART;VALUE=DATE:20310101", other = Self.event("b", "Other", "DTSTART;VALUE=DATE:20310601")
        func gone(_ before: Data, _ after: Data) throws -> [String] {
            let seen = try Self.listing(before).seen
            return try #require(try Self.listing(after, today: "2031-01-20").changes(since: seen)).gone.map(\.title)
        }
        let on = Self.event("a", "Walk", daily, "RRULE:FREQ=DAILY")
        #expect(try gone(Self.calendar(on, other), Self.calendar(other)) == ["Walk"])
        #expect(try gone(Self.calendar(on, other), Self.calendar(Self.event("a", "Walk", daily, "RRULE:FREQ=DAILY;UNTIL=20310115"), other)) == ["Walk"])
        // One that ran to its own end, and a single event that has been, are over and no news.
        let ending = Self.event("a", "Course", daily, "RRULE:FREQ=DAILY;UNTIL=20310115")
        #expect(try gone(Self.calendar(ending, other), Self.calendar(ending, other)).isEmpty)
        #expect(try gone(Self.calendar(Self.event("c", "Dinner", "DTSTART;VALUE=DATE:20310112"), other), Self.calendar(other)).isEmpty)
    }

    @Test(arguments: [
        ("20200510", "FREQ=YEARLY;BYMONTH=5;BYDAY=2SU", "2031-05-11"),
        ("20201126", "FREQ=YEARLY;BYDAY=4TH;BYMONTH=11", "2031-11-27"),
        ("20200525", "FREQ=YEARLY;BYMONTH=5;BYDAY=-1MO", "2031-05-26"),
        ("20200101", "FREQ=MONTHLY;BYMONTHDAY=-1", "2031-01-31"),
        ("20200131", "FREQ=MONTHLY", "2031-01-31"),
        ("20201231", "FREQ=MONTHLY;INTERVAL=2;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1", "2031-02-28"),
        ("20200113", "FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13", "2031-06-13"),
        // 6 January 2020 was a Monday, and 13 January 2031 is 575 weeks later, an odd number.
        ("20200106", "FREQ=WEEKLY;INTERVAL=2", "2031-01-20"),
        ("20310106", "FREQ=WEEKLY;BYDAY=MO,TH", "2031-01-13"),
        ("20310101", "FREQ=DAILY;INTERVAL=7", "2031-01-15"),
        ("20300110", "FREQ=YEARLY;COUNT=2", "2031-01-10"),
        ("20200101", "FREQ=YEARLY;BYDAY=20MO", "2031-05-19"),
        ("20320601", "FREQ=YEARLY", "2032-06-01"),
        ("20310106", "FREQ=MONTHLY;BYMONTHDAY=1,2,3,4,5,6,7,8,9,10,11,12,13,14;BYDAY=1MO", "2031-02-03"),
        ("20200601", "FREQ=YEARLY;INTERVAL=30", "2050-06-01"),
        ("20200510", "FREQ=YEARLY;BYMONTH=5,5,5;BYDAY=2SU,2SU;BYSETPOS=1,1", "2031-05-11"),
    ])
    func findsTheNextDateOfARule(start: String, rule: String, next: String) throws {
        let found = try Self.listing(Self.calendar(Self.event("a", "Holiday", "DTSTART;VALUE=DATE:\(start)", "RRULE:\(rule)")))
        #expect(found.coming.map(\.seen.next) == [next])
    }

    @Test(arguments: ["FREQ=YEARLY;COUNT=3", "FREQ=YEARLY;UNTIL=20301231", "FREQ=DAILY;UNTIL=20310109T235959Z"])
    func aRepeatThatIsOverIsNotListed(rule: String) throws {
        let found = try Self.listing(Self.calendar(Self.event("a", "Course", "DTSTART;VALUE=DATE:20250101", "RRULE:\(rule)")))
        #expect(found.coming.isEmpty && found.unclear.isEmpty)
    }

    /// A date taken out, and one moved, by its own event (RFC 5545 §3.8.4.4), also when it is named in another zone.
    @Test func honoursDatesTakenOutAndMoved() throws {
        let weekly = ["DTSTART;TZID=America/Toronto:20310106T200000", "RRULE:FREQ=WEEKLY", "EXDATE;TZID=America/Toronto:20310113T200000"]
        let found = try Self.listing(Self.calendar(
            Self.event("a", "Choir", weekly[0], weekly[1], weekly[2]),
            Self.event("a", "Choir, moved", "RECURRENCE-ID:20310121T010000Z", "DTSTART;TZID=America/Toronto:20310122T200000"),
            Self.event("b", "Extra dates", "DTSTART;VALUE=DATE:20300101", "RDATE;VALUE=DATE:20310301,20310201")))
        #expect(found.coming.map(\.text) == ["2031-01-22 20:00 · Choir, moved", "2031-01-27 20:00 · Choir · every week",
                                             "2031-02-01 · Extra dates · on several dates since 2030"])
    }

    /// A day may hold several occurrences: one taken out or moved by its time leaves the others.
    @Test(arguments: [
        (["EXDATE:20310110T090000Z"], ["2031-01-10 15:00 · Visits"]),
        (["EXDATE;VALUE=DATE:20310110"], []),
        (["EXDATE:20310110T090000Z,20310110T150000Z"], []),
    ]) func aTimeTakenOutLeavesTheRestOfItsDay(lines: [String], shown: [String]) throws {
        let start = "DTSTART:20310110T090000Z", added = "RDATE:20310110T150000Z"
        func texts(_ calendar: Data) throws -> [String] {
            try CalendarListing(CalendarFeed(calendar), today: Self.day("2031-01-10"), zone: .gmt).coming
                .map { $0.text.components(separatedBy: " · ").prefix(2).joined(separator: " · ") }
        }
        #expect(try texts(Self.calendar(Self.event("a", "Visits", start, added, lines[0]))) == shown)
        // A replacement takes the place of the one occurrence it names.
        #expect(try texts(Self.calendar(Self.event("a", "Visits", start, added),
                                        Self.event("a", "Visit, moved", "RECURRENCE-ID:20310110T090000Z", "DTSTART:20310112T090000Z")))
                == ["2031-01-10 15:00 · Visits", "2031-01-12 09:00 · Visit, moved"])
    }

    /// A repeat that lasts days is listed until its last day; one that only runs past midnight gives way to tonight's.
    @Test(arguments: [
        ("2031-01-10", ["DTSTART;VALUE=DATE:20310108", "DTEND;VALUE=DATE:20310112", "RRULE:FREQ=YEARLY;COUNT=2"], ["2031-01-08 to 2031-01-11 · Trip · every year"]),
        ("2031-01-12", ["DTSTART;VALUE=DATE:20310108", "DTEND;VALUE=DATE:20310112", "RRULE:FREQ=YEARLY;COUNT=2"], ["2032-01-08 to 2032-01-11 · Trip · every year since 2031"]),
        ("2032-01-11", ["DTSTART;VALUE=DATE:20310108", "DTEND;VALUE=DATE:20310112", "RRULE:FREQ=YEARLY;COUNT=2"], ["2032-01-08 to 2032-01-11 · Trip · every year since 2031"]),
        ("2032-01-12", ["DTSTART;VALUE=DATE:20310108", "DTEND;VALUE=DATE:20310112", "RRULE:FREQ=YEARLY;COUNT=2"], []),
        ("2031-01-10", ["DTSTART;VALUE=DATE:20310102", "DURATION:P3D", "RDATE;VALUE=DATE:20310108"], ["2031-01-08 to 2031-01-10 · Trip · on several dates"]),
        ("2031-01-10", ["DTSTART;TZID=America/Toronto:20310101T200000", "DTEND;TZID=America/Toronto:20310102T060000", "RRULE:FREQ=DAILY"], ["2031-01-10 20:00 · Trip · every day"]),
    ]) func listsARepeatThatIsStillOn(today: String, lines: [String], shown: [String]) throws {
        let found = try Self.listing(Self.calendar(Self.event("a", "Trip", lines[0], lines[1], lines[2])), today: today)
        #expect(found.coming.map(\.text) == shown && found.unclear.isEmpty)
    }

    /// The date taken out was never the one shown before, so only the event's own mark can tell.
    @Test func saysThatALaterDateWasCalledOff() throws {
        let daily = ["DTSTART;VALUE=DATE:20310101", "RRULE:FREQ=DAILY"]
        let first = try Self.listing(Self.calendar(Self.event("a", "Walk", daily[0], daily[1])))
        let excluded = Self.calendar(Self.event("a", "Walk", daily[0], daily[1], "EXDATE;VALUE=DATE:20310111"))
        let cancelled = Self.calendar(Self.event("a", "Walk", daily[0], daily[1]),
                                      Self.event("a", "Walk", "RECURRENCE-ID;VALUE=DATE:20310111", "DTSTART;VALUE=DATE:20310111", "STATUS:CANCELLED"))
        for data in [excluded, cancelled] {
            let next = try Self.listing(data, today: "2031-01-11")
            #expect(try #require(next.changes(since: first.seen)).new.map(\.text) == ["2031-01-12 · Walk · every day"])
            let again = try Self.listing(data, today: "2031-01-13")
            #expect(try #require(again.changes(since: next.seen)).isEmpty)
        }
    }

    /// A replacement whose own date cannot be read stands beside its series, and neither hides the other.
    @Test(arguments: ["some day", ""]) func aReplacementWithNoReadableDateHidesNothing(date: String) throws {
        let series = Self.event("a", "Choir", "DTSTART;VALUE=DATE:20310113", "RRULE:FREQ=WEEKLY")
        let moved = Self.event("a", "Choir, moved", "RECURRENCE-ID:\(date)", "DTSTART;VALUE=DATE:20310114")
        for file in [Self.calendar(series, moved), Self.calendar(moved, series)] {
            #expect(try Self.listing(file).coming.map(\.seen.title) == ["Choir", "Choir, moved"])
        }
    }

    /// What Sprava cannot work out is named in the file, never dropped.
    @Test(arguments: ["DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=YEARLY;BYWEEKNO=20", "DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=HOURLY",
                      "DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=YEARLY;BYMONTHDAY=1;BYDAY=1MO",
                      "DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=30",
                      "DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=YEARLY;INTERVAL=1000;BYMONTH=2;BYMONTHDAY=30",
                      "DTSTART:soon", "DTSTART;VALUE=DATE:20310231", "DTSTART;VALUE=DATE:20250101\r\nRRULE:FREQ=WEEKLY;BYDAY=2MO", "LOCATION:Nowhere"])
    func namesAnEventItCannotDate(lines: String) throws {
        let found = try Self.listing(Self.calendar(Self.event("a", "Odd one", lines)))
        #expect(found.coming.isEmpty && found.unclear.count == 1)
        let text = try #require(found.markdown(name: "Family", changes: nil))
        #expect(text.contains("## Look these up in the calendar\n\n- Odd one"))
    }

    @Test func readsFoldedLinesAlarmsAndZones() throws {
        // The fold falls inside the two bytes of "é".
        var data = Data("BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\nTZID:X\r\nBEGIN:STANDARD\r\nDTSTART:19700101T000000\r\nRRULE:FREQ=YEARLY\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:a\r\nSUMMARY:Caf".utf8)
        data += [0xC3, 0x0D, 0x0A, 0x20, 0xA9]
        data += Data("\r\nDTSTART;TZID=\"Eastern: Invented\":20310201T090000\r\nBEGIN:VALARM\r\nSUMMARY:Alarm\r\nDTSTART:20310101\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR".utf8)
        #expect(try Self.listing(data).coming.map(\.text) == ["2031-02-01 09:00 (Eastern: Invented) · Café"])
    }

    @Test func refusesWhatIsNotAWholeCalendar() throws {
        let whole = String(decoding: Self.calendar(Self.event("a", "One", "DTSTART;VALUE=DATE:20310501")), as: UTF8.self)
        for cut in [40, whole.utf8.count / 2, whole.utf8.count - 6] {
            #expect(throws: CalendarFeed.Unreadable.incomplete) { try CalendarFeed(Data(whole.utf8.prefix(cut))) }
        }
        for text in ["", "<!doctype html>\n<html><a href=\"https://example.invalid\">Sign in</a></html>", "BEGIN:VCARD\nEND:VCARD"] {
            #expect(throws: CalendarFeed.Unreadable.notACalendar) { try CalendarFeed(Data(text.utf8)) }
        }
    }

    /// The kinds of file that cost far more to work out than to send: long series, long lists in a rule, and many events
    /// under one UID, and a long zone name beside many dates. Each ends in seconds.
    @Test(arguments: ["days", "lists", "years", "shared", "bare", "zones", "zone name"]) func hostileFilesEnd(kind: String) throws {
        func repeated(_ value: String) -> String { Array(repeating: value, count: 400).joined(separator: ",") }
        func series(_ i: Int, _ rule: String) -> String { Self.event("\(i)", "Slow", "DTSTART;VALUE=DATE:00010101", "RRULE:\(rule);COUNT=1000000") }
        let events = switch kind {
        case "days": (0..<200).map { series($0, "FREQ=DAILY") }
        case "lists": (0..<200).map { series($0, "FREQ=YEARLY;BYMONTH=\(repeated("1"));BYDAY=\(repeated("MO"))") }
        case "years":
            (0..<200).map { series($0, "FREQ=YEARLY;BYDAY=\((1...53).flatMap { n in ["MO", "TU", "WE"].map { "\(n)\($0)" } }.joined(separator: ","));BYSETPOS=-366") }
        case "bare":
            (0..<20_000).flatMap { _ in
                [Self.event("one", "No date"), Self.event("one", "No repeat", "DTSTART;VALUE=DATE:20310201"),
                 Self.event("one", "Moved", "RECURRENCE-ID:20310101", "DTSTART;VALUE=DATE:20200101")]
            }
        case "zones":
            TimeZone.knownTimeZoneIdentifiers.map { Self.event("one", "Series", "DTSTART;TZID=\($0):20310101T090000", "RRULE:FREQ=DAILY") }
                + (0..<10_000).map { _ in Self.event("one", "Moved", "RECURRENCE-ID:20310101T100000Z", "DTSTART;VALUE=DATE:20200101") }
        case "zone name":
            [Self.event("one", "Series", "DTSTART;VALUE=DATE:20310101", "RRULE:FREQ=DAILY",
                        "EXDATE;TZID=\(String(repeating: "x", count: 1_000_000)):" + Array(repeating: "20200101T0900", count: 70_000).joined(separator: ","))]
        default:
            (0..<4_000).flatMap { i in
                [Self.event("one", "Series", "DTSTART;VALUE=DATE:20310101", "RRULE:FREQ=DAILY"),
                 Self.event("one", "Moved", "RECURRENCE-ID:20310101T\(1000 + i % 1000)00", "DTSTART;VALUE=DATE:20200101")]
            }
        }
        let data = Data((["BEGIN:VCALENDAR"] + events + ["END:VCALENDAR"]).joined(separator: "\r\n").utf8)
        let clock = ContinuousClock(), start = clock.now
        let found = try Self.listing(data)
        #expect(!found.unclear.isEmpty || !found.coming.isEmpty)
        #expect(clock.now - start < .seconds(30))
    }

    @Test func saysWhatChangedAndNothingWhenOnlyTimePassed() throws {
        let sam = Self.event("a", "Sam's birthday", "DTSTART;VALUE=DATE:19800514", "RRULE:FREQ=YEARLY")
        let choir = Self.event("b", "Choir", "DTSTART;VALUE=DATE:20310106", "RRULE:FREQ=WEEKLY")
        let party = Self.event("c", "Party", "DTSTART;VALUE=DATE:20310301")
        let first = try Self.listing(Self.calendar(sam, choir, party))
        #expect(first.changes(since: nil) == nil)
        let start = try #require(first.markdown(name: "Family", changes: nil))
        #expect(start.hasPrefix("# Calendar: Family\n\nRead on 2031-01-10.") && !start.contains("since the last import"))

        // Weeks later the weekly date has moved on, a party has been, and a server has renewed its stamps.
        let renewed = String(decoding: Self.calendar(sam, choir, party), as: UTF8.self).replacingOccurrences(of: "20300101T000000Z", with: "20310601T000000Z")
        let later = try Self.listing(Data(renewed.utf8), today: "2031-06-01")
        let quiet = try #require(later.changes(since: first.seen))
        #expect(quiet.isEmpty && later.markdown(name: "Family", changes: quiet) == nil)

        // A birthday added, a party moved, and a series called off before its next date.
        let changed = try Self.listing(Self.calendar(sam, Self.event("c", "Party", "DTSTART;VALUE=DATE:20310308"),
            Self.event("d", "Kim's birthday", "DTSTART;VALUE=DATE:19900620", "RRULE:FREQ=YEARLY")))
        let news = try #require(changed.changes(since: first.seen))
        #expect(news.new.map(\.seen.title) == ["Party", "Kim's birthday"] && news.gone.map(\.title) == ["Choir"])
        let text = try #require(changed.markdown(name: "Family", changes: news))
        #expect(text.contains("## New or changed since the last import\n\n- 2031-03-08 · Party\n"))
        #expect(text.contains("## No longer coming up\n\n- 2031-01-13 · Choir\n"))
        // The file still lists the whole year, so the newest one is enough to plan from.
        #expect(text.contains("## Coming up") && text.components(separatedBy: "Sam's birthday").count == 2)
    }
}
