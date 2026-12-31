import OpenDMSCore
import Testing

private func date(_ iso: String) throws -> CalendarDate { try #require(CalendarDate(iso: iso)) }

@Test(arguments: [
    "14.03.2026", "14.3.2026", "14.03.26", "14. 03. 2026", "14. März 2026", "14. Marz 2026", "14 Mrz 2026",
    "14.März 2026", "2026-03-14", "14/03/2026", "14-03-2026", "14 March 2026", "March 14, 2026",
    "14. MÄRZ 2026", "14. Ma\u{308}rz 2026", "14.\u{A0}März\u{202F}2026", "14 Mar. 2026", "14th March 2026", "March 14th 2026",
])
func findsCommonNotations(notation: String) throws {
    for text in [notation, "Köln, \(notation)", "Datum:\(notation).", "(\(notation))", "Bonn\n\(notation)\nRechnung 4711"] {
        #expect(DateNotations.occurs(try date("2026-03-14"), in: text), "\(text)")
    }
}

@Test(arguments: [
    // Next to other values.
    ("01.03.2026-14.03.2026", "2026-03-14"), ("2026-03-14/2026-03-20", "2026-03-14"), ("13./14.03.2026", "2026-03-14"),
    ("10.-14. März 2026", "2026-03-14"), ("1. 14.03.2026 Miete", "2026-03-14"), ("14.03.26 14:32", "2026-03-14"),
    ("Seite 2 14.03.2026", "2026-03-14"), ("14. März\n2026", "2026-03-14"), ("14 March\r\n2026 Invoice", "2026-03-14"),
    ("14.03.2026um 10 Uhr", "2026-03-14"), ("14. März 2026um", "2026-03-14"), ("14/03/2026Bonn", "2026-03-14"),
    ("2026-03-14T10:00", "2026-03-14"), ("Rechnungsnummer\n14.03.26\nBonn", "2026-03-14"), ("Kundennummer:\n14.03.2026", "2026-03-14"),
    // Days and months with one digit.
    ("4.3.2026", "2026-03-04"), ("04.03.2026", "2026-03-04"), ("4. März 2026", "2026-03-04"), ("Nr. 25 04.03.2026", "2026-03-04"),
    // Two digits mean the years from 1950 to 2049.
    ("14.03.98", "1998-03-14"), ("14.03.20 14:32", "2020-03-14"), ("14.03.05", "2005-03-14"),
    ("24. Dez. 2025", "2025-12-24"), ("1. Jänner 2026", "2026-01-01"), ("Oct 5, 2026", "2026-10-05"),
])
func findsADateAmongOthers(text: String, iso: String) throws { #expect(DateNotations.occurs(try date(iso), in: text)) }

@Test(arguments: [
    ("114.03.2026", "2026-03-14"), ("14.03.2027", "2026-03-14"), ("4.03.2026", "2026-03-14"), ("März 2026", "2026-03-14"),
    ("14.03.2026", "2026-03-04"), ("14. März 2026", "2026-03-04"), ("", "2026-03-14"),
    // Inside a longer number.
    ("14.03.20261", "2026-03-14"), ("3.14.03.2026", "2026-03-14"), ("14.03.2026.7", "2026-03-14"),
    ("4711-2026-03-14", "2026-03-14"), ("RE-2026-03-14", "2026-03-14"), ("2026-03-14-22", "2026-03-14"), ("12026-03-14", "2026-03-14"),
    ("7/14/03/2026", "2026-03-14"), ("0228-14-03-2026", "2026-03-14"),
    ("AZ/14/03/2026", "2026-03-14"), ("14/03/2026/7", "2026-03-14"), ("14/03/20267", "2026-03-14"), ("114/03/2026", "2026-03-14"),
    ("RE-14-03-2026", "2026-03-14"), ("14-03-2026-7", "2026-03-14"), ("14-03-20267", "2026-03-14"), ("114-03-2026", "2026-03-14"),
    ("14.03.2026A7", "2026-03-14"), ("2026-03-14T1", "2026-03-14"), ("2026-03-14A", "2026-03-14"),
    ("Abschnitt 1.4 März 2026", "2026-03-04"),
    ("4711-14.03.26", "2026-03-14"), ("RE-14.03.26", "2026-03-14"), ("Artikel-Nr.: 14.03.26", "2026-03-14"), ("14.03.26.10", "2026-03-14"), ("14.03.26,50 EUR", "2026-03-14"), ("14.03.2026,50", "2026-03-14"),
    ("28.07. 26,45", "2026-07-28"), ("28.07. 26 Stück", "2026-07-28"),
    // Two digits do not say which century an unlikely year is in.
    ("14.03.26", "1926-03-14"), ("14.03.98", "2098-03-14"), ("14.03.26", "2014-03-26"),
    // A year of which only the start was read, or that was torn apart.
    ("14.03.2026", "2020-03-14"), ("14.03.20Z6", "2020-03-14"), ("14.03.20 26", "2020-03-14"), ("14.03.202", "2020-03-14"),
    // A day whose first digit was misread or torn off.
    ("l4.03.2026", "2026-03-04"), ("I4.03.2026", "2026-03-04"), ("1 4.03.2026", "2026-03-04"), ("l 4. März 2026", "2026-03-04"),
    // Day and month are not exchanged.
    ("03/04/2026", "2026-03-04"), ("04.03.2026", "2026-04-03"),
    // Two lines or words that only look like a date together.
    ("Seite 14\nMärz 2026", "2026-03-14"), ("14. Juli 2026", "2026-06-14"), ("14 Marz2 2026", "2026-03-14"),
    ("14.03.\n2026", "2026-03-14"), ("14.\nMärz 2026", "2026-03-14"), ("March 14,\n2026", "2026-03-14"),
    ("14. März\n2026/00392", "2026-03-14"), ("14. März\n2026 EUR", "2026-03-14"), ("14. März\n\n2026", "2026-03-14"),
    // A number below its label.
    ("Artikel-Nr.:\n14.03.26", "2026-03-14"), ("Artikelnummer\n14.03.26 rot", "2026-03-14"),
    // Years without four digits.
    ("14.03.26", "0026-03-14"), ("14.03.926", "0926-03-14"), ("März 14 2026", "2026-03-14"),
])
func doesNotTakeSomethingElseForADate(text: String, iso: String) throws {
    #expect(!DateNotations.occurs(try date(iso), in: text))
}

@Test(arguments: [
    "für 2025", "2025", "Bescheid 2025.", "(2025)", "Jahr:2025", "31.12.2025", "01.01.2025-31.12.2025", "2025-12-31", "31/12/2025",
    "März 2025", "14. 03. 2025", "Kontoauszug 7/2025", "Winter 2024/2025", "Winter 2025/26", "2025/2026", "2025-2026",
    "2023 2024 2025", "2024 2025 2026", "Grundsteuer 2025 201,15", "Kundennummer 4711\n2025", "2025, 12 Monate",
    "Kundennummer 2025\nBescheid für 2025", "Q1/2025", "Q4 2025", "Jahr 2025 100 EUR", "Abrechnung 2025 12 Monate",
    "Kundennummer\n31.12.2025", "31.12.2025um",
])
func findsAYear(text: String) { #expect(YearFinder.occurs(2025, in: text)) }

@Test func aYearHasFourDigits() {
    #expect(!YearFinder.occurs(25, in: "25"))
    #expect(!YearFinder.occurs(925, in: "für 925"))
    #expect(!YearFinder.occurs(20255, in: "20255"))
}

@Test(arguments: [
    "", "2026", "20255", "12025", "2 025", "2O25", "31.12.25",
    // Customer numbers and other references.
    "Kundennummer 2025", "Kundennummer:\n2025", "Kunden-Nr.: 2025", "Rechnung Nr. 2025/00392", "2025-4711", "4711-2025", "RE-2025",
    "RE2025", "2025A", "123/456/2025", "Az. 123/2025", "Nr. 7/2025", "Kundennummer 47 2025 11", "4711 2025", "2025 4711",
    "DE00 2025 0000", "HR 4711.2025", "Postfach 2025", "Tel. 2025",
    "2025 4711 Bonn", "2025 100 200 EUR", "4711 2025 12 Monate", "Kundennummer 2025 12 Monate", "Q5/2025", "Q12025", "Q1/20255",
    // Amounts.
    "2025 EUR", "2025,00 EUR", "2.025,00", "2025 €", "€ 2025", "2025€", "2025 kWh", "2025 km",
])
func doesNotTakeSomethingElseForAYear(text: String) { #expect(!YearFinder.occurs(2025, in: text)) }
