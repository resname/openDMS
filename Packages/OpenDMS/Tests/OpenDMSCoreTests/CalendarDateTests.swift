import Foundation
import OpenDMSCore
import Testing

@Test func rejectsImpossibleDates() {
    #expect(CalendarDate(iso: "2026-02-30") == nil)
    #expect(CalendarDate(iso: "2026-03-14")?.iso == "2026-03-14")
    #expect(CalendarDate(iso: "14.03.2026") == nil)
    #expect(CalendarDate(year: 2026, month: 2, day: 30) == nil)
}

@Test(arguments: [
    "", "2026-3-14", "2026-03-14T00:00:00Z", " 2026-03-14", "2026-13-01", "2026-00-10",
    "2026-04-31", "2026-04-00", "+026-04-01", "0000-01-01", "２０２６-03-14",
])
func rejectsMalformedISODates(text: String) {
    #expect(CalendarDate(iso: text) == nil)
}

@Test(arguments: [(2024, true), (2000, true), (2026, false), (1900, false)])
func knowsLeapYears(year: Int, isLeap: Bool) {
    #expect((CalendarDate(year: year, month: 2, day: 29) != nil) == isLeap)
}

@Test func keepsItsPartsAndPadsThem() throws {
    let date = try #require(CalendarDate(year: 987, month: 3, day: 4))
    #expect((date.year, date.month, date.day) == (987, 3, 4))
    #expect(date.iso == "0987-03-04")
}

@Test func ordersByYearThenMonthThenDay() throws {
    let dates = try ["2026-02-01", "2025-12-31", "2026-01-31", "2026-01-02"].map {
        try #require(CalendarDate(iso: $0))
    }
    #expect(dates.sorted().map(\.iso) == ["2025-12-31", "2026-01-02", "2026-01-31", "2026-02-01"])
}

@Test func codesAsAnISOStringAndRejectsImpossibleOnes() throws {
    let date = try #require(CalendarDate(iso: "2026-03-14"))
    let data = try JSONEncoder().encode([date])
    #expect(String(decoding: data, as: UTF8.self) == #"["2026-03-14"]"#)
    #expect(try JSONDecoder().decode([CalendarDate].self, from: data) == [date])
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode([CalendarDate].self, from: Data(#"["2026-02-30"]"#.utf8))
    }
}

@Test(arguments: [
    ("2026-03-14T23:30:00Z", "Europe/Berlin", "2026-03-15"), ("2026-03-14T23:30:00Z", "America/New_York", "2026-03-14"),
    ("2026-06-30T21:59:59Z", "Europe/Berlin", "2026-06-30"), ("2026-06-30T22:00:00Z", "Europe/Berlin", "2026-07-01"),
])
func knowsTheDayOfAMomentInATimeZone(moment: String, zone: String, day: String) throws {
    let date = CalendarDate(try Date(moment, strategy: .iso8601), in: try #require(TimeZone(identifier: zone)))
    #expect(date.iso == day)
}
