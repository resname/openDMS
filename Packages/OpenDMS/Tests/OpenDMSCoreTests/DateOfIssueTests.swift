import OpenDMSCore
import Testing

private func day(_ iso: String) -> CalendarDate { CalendarDate(iso: iso)! }
private func isDoubtful(_ iso: String, today: String = "2026-12-31", _ text: String) -> Bool {
    DateOfIssue.isDoubtful(day(iso), in: text, today: day(today))
}

/// Every other date of the text has to be doubtful.
private func expectOnly(_ right: String, others: [String], in text: String) {
    #expect(!isDoubtful(right, text), "\(right) in \(text)")
    for other in others { #expect(isDoubtful(other, text), "\(other) in \(text)") }
}

@Test(arguments: [
    "Bonn, 12.03.2026", "Bonn, den 12.03.2026", "Bonn, den 12. März 2026", "Bad Muster, 12.3.26", "00123 Musterstadt, 12.03.2026",
    "Datum: 12.03.2026", "Datum 12.03.2026 Kunde 4711", "Datum\n12.03.2026", "Rechnungsdatum: 12.03.2026", "Rechnungsdatum\n12.03.2026",
    "Rechnungs-Datum: 12.03.2026", "Kunde 4711 - Datum: 12.03.2026",
    "Kunde 4711 Ausstellungsdatum 12.03.2026", "Erstellt am 12.03.2026", "ausgestellt am: 12.03.2026", "Invoice date: 12 March 2026",
    "Date: 2026-03-12", "Date of issue: March 12, 2026", "Issued on 12/03/2026", "Bonn, 12.03.2026|",
    "Erstelldatum: 12.03.2026", "Datum: Donnerstag, 12.03.2026", "Neustadt in Holstein, 12.03.2026",
    "Neustadt in Holstein, den 12.03.2026",
])
func knowsHowADateOfIssueIsMarked(line: String) {
    let text = "Muster GmbH\n\(line)\nIhr Vertrag vom 01.02.2020\nBitte zahlen Sie bis zum 30.03.2026.\n05.05.2025\nHerr Muster, geb. 03.04.1980"
    expectOnly("2026-03-12", others: ["2020-02-01", "2026-03-30", "2025-05-05", "1980-04-03"], in: text)
}

/// Forms that usually, but not always, mean the date of issue.
@Test(arguments: [
    "Musterstadt, Donnerstag, 12. März 2026", "Musterstadt, Donnerstag, den 12.03.2026", "Bad Muster, Do., 12.03.2026",
    "Angebotsdatum 12.03.2026", "Abrechnungsdatum: 12.03.2026", "Berichtsdatum: 12.03.2026", "Befunddatum: 12.03.2026",
    "Mahndatum\n12.03.2026", "Tagesdatum: 12.03.2026", "Dokumentdatum: 12.03.2026", "Dokumentendatum 12.03.2026",
    "Ausgabedatum: 12.03.2026", "Schreibdatum\n12.03.2026", "Erstellt: 12.03.2026", "Ausgestellt: 12.03.2026",
    "Datum der Rechnung: 12.03.2026", "Mahn-Datum: 12.03.2026", "Vorgangs-Datum: 12.03.2026",
])
func takesAWeakMarkOnlyIfNothingContradicts(line: String) {
    let end = "Ihr Vertrag vom 01.02.2020\nBitte zahlen Sie bis zum 30.03.2026.\nHerr Muster, geb. 03.04.1980"
    expectOnly("2026-03-12", others: ["2020-02-01", "2026-03-30", "1980-04-03"], in: "Muster GmbH\n\(line)\n\(end)")
    // A date alone on a line is just as good, at the top or further down, so the user decides.
    let filler = String(repeating: "Muster\n", count: 10)
    for both in ["Muster GmbH\n05.05.2026\nMuster\nMuster\n\(line)\n\(end)", "Muster GmbH\n\(line)\n\(filler)05.05.2026\n\(end)"] {
        #expect(isDoubtful("2026-05-05", both) && isDoubtful("2026-03-12", both))
    }
    // One that is clearly marked is better.
    expectOnly("2026-05-05", others: ["2026-03-12"], in: "Muster GmbH\nBonn, 05.05.2026\n\(line)\n\(end)")
}

@Test(arguments: ["Elternabend, Dienstag, 14.04.2026", "Sommerfest, Dienstag, den 14.04.2026", "Praxis Dr. Muster, Dienstag, 14.04.2026"])
func doubtsAnEventWithAWeekday(line: String) {
    let text = "Muster\n12.03.2026\nWir laden Sie ein.\n\(line)\n19 Uhr"
    #expect(isDoubtful("2026-04-14", text) && isDoubtful("2026-03-12", text))
    // Before the event, the letter is accepted. Later, the event could as well be the date of the letter.
    let invitation = "Muster\nMusterstadt, 12.03.2026\n\(line)\n19 Uhr"
    #expect(!isDoubtful("2026-03-12", today: "2026-03-20", invitation) && isDoubtful("2026-04-14", today: "2026-03-20", invitation))
    #expect(isDoubtful("2026-03-12", invitation) && isDoubtful("2026-04-14", invitation))
}

@Test(arguments: [
    ("Rg-Datum", "Rechnung Nr. 4711 vom 10.02.2026", "2026-02-10"), ("RE-Datum", "27.02.2026", "2026-02-27"),
    ("Rechn-Datum", "Auftrag vom 27.02.2026", "2026-02-27"), ("Rechn-Datum", "Zahlungsziel: 26.03.2026", "2026-03-26"),
])
func knowsAbbreviatedLabelsOfAnInvoice(label: String, line: String, other: String) {
    expectOnly("2026-03-12", others: [other], in: "Muster GmbH\n\(label): 12.03.2026\n\(line)\nVielen Dank")
}

@Test func takesAnOrdinaryInvoiceWithAnAbbreviatedLabel() {
    let text = "Muster GmbH\nRg-Datum: 12.03.2026\nZahlungsziel: 26.03.2026"
    #expect(!isDoubtful("2026-03-12", today: "2026-03-14", text) && isDoubtful("2026-03-26", today: "2026-03-14", text))
}

/// Otherwise a reminder gets the date of the invoice that it names.
@Test(arguments: [
    "Mahndatum: 12.03.2026\nRechnungsdatum: 10.02.2026", "Berichtsdatum: 12.03.2026\nDatum: 10.02.2026",
    "12.03.2026\nRechnungsdatum: 10.02.2026", "Rechnungsdatum: 10.02.2026\nMahnung\n12.03.2026",
])
func doubtsAClearMarkIfAnotherDateIsNewer(lines: String) {
    let text = "Muster GmbH\n\(lines)\nBitte zahlen Sie."
    #expect(isDoubtful("2026-03-12", text) && isDoubtful("2026-02-10", text))
    // What is still to come is not the date of a letter.
    #expect(!isDoubtful("2026-02-10", today: "2026-02-15", text))
}

/// Below the letterhead, too.
@Test func doubtsTheInvoiceDateOfAReminderIfTheDateOfTheLetterStandsAlone() {
    let lines = String(repeating: "Muster\n", count: 10)
    let reminder = "Muster GmbH\nRechnungsdatum: 12.01.2026\n\(lines)12.02.2026\nMahnung\nBitte zahlen Sie."
    #expect(isDoubtful("2026-01-12", reminder) && isDoubtful("2026-02-12", reminder))
    // An ordinary invoice with the last day to pay, which is still to come.
    let invoice = "Muster GmbH\nRechnungsdatum: 12.01.2026\n\(lines)Zahlungsziel\n26.01.2026\nVielen Dank"
    #expect(!isDoubtful("2026-01-12", today: "2026-01-14", invoice) && isDoubtful("2026-01-26", today: "2026-01-14", invoice))
}

@Test(arguments: ["Angebotsdatum: 10.02.2026", "Abrechnungsdatum: 10.02.2026", "10.02.2026"])
func takesAClearMarkIfTheOtherDateIsOlder(line: String) {
    expectOnly("2026-03-12", others: ["2026-02-10"], in: "Muster GmbH\nRechnungsdatum: 12.03.2026\n\(line)\nBitte zahlen Sie.")
}

@Test func doubtsAWeakMarkIfASentenceNamesANewerDate() {
    let text = "Muster GmbH\nAngebotsdatum: 10.02.2026\nWir haben Ihren Auftrag am 12.03.2026 erhalten."
    #expect(isDoubtful("2026-02-10", text) && isDoubtful("2026-03-12", text))
    #expect(!isDoubtful("2026-02-10", today: "2026-03-01", text))
    // A date alone at the top is no weak mark.
    #expect(!isDoubtful("2026-02-10", "Muster GmbH\n10.02.2026\nWir haben Ihren Auftrag am 12.03.2026 erhalten."))
}

/// Labels for another date must not count, although they look similar.
@Test(arguments: [
    "Geburtsdatum: 12.03.2026", "Lieferdatum\n12.03.2026", "Fälligkeitsdatum 12.03.2026", "Leistungsdatum: 12.03.2026",
    "Bestelldatum: 12.03.2026", "Liefer-Datum: 12.03.2026", "Liefer-Datum\n12.03.2026", "Eingangs-Datum: 12.03.2026", "Ablauf-Datum: 12.03.2026", "Your contract dated 12 March 2026", "Due date: 12 March 2026", "Delivery date\n12 March 2026", "Eingegangen am 12.03.2026",
    "Freitag, 12.03.2026", "Donnerstag, den 12.03.2026", "Mittwoch, 12.03.2026", "Do., 12.03.2026", "Mittwoch, den 12. März 2026",
    "Ihr Termin, Donnerstag, 12.03.2026", "Nächster Termin in Musterstadt, 12.03.2026", "Thursday, 12 March 2026", "fällig am\n12.03.2026", "Termin: 12.03.2026", "Zahlbar bis: 12.03.2026",
])
func doubtsADateThatIsMarkedAsAnother(line: String) {
    expectOnly("2026-02-01", others: ["2026-03-12"], in: "Muster GmbH\nBonn, 01.02.2026\n\(line)\nVielen Dank")
    if !line.contains("dated") {
        #expect(isDoubtful("2026-03-12", "Muster GmbH\n\(line)\nVielen Dank"), "It is the only date")
    }
}

/// `Name, date` looks like `Town, date`.
@Test func doubtsADateOfBirthAfterAName() {
    let text = "Praxis Muster\nMax Mustermann, 05.11.1984\nIhre Behandlung am 12.03.2026"
    #expect(isDoubtful("1984-11-05", text))
    #expect(isDoubtful("1984-11-05", "Praxis Muster\nMax Mustermann, 05.11.1984\nLieferdatum: 12.03.2026"))
    #expect(isDoubtful("1984-11-05", "Praxis Muster\nMustermann, 05.11.1984\nIhre Behandlung am 12.03.2026"))
    // A letter does not become doubtful because of it.
    expectOnly("2026-03-12", others: ["1984-11-05"], in: "Praxis Muster\nMax Mustermann, 05.11.1984\nMusterstadt, 12.03.2026")
    // Nothing in an old letter is much younger.
    #expect(!isDoubtful("1984-11-05", "Bad Muster, 05.11.1984\nIhr Schreiben vom 01.11.1984"))
}

@Test(arguments: ["Laufzeitende 31.12.2031", "Laufzeitende\n31.12.2031", "Die Zinsbindung endet am 31.12.2031.", "gültig bis zum 31.12.2031"])
func doesNotTakeTheEndOfAContract(line: String) {
    expectOnly("2026-03-12", others: ["2031-12-31"], in: "Muster Bank\nBad Muster, 12.03.2026\nIhr Darlehen\n\(line)")
    // In an old letter the end is in the past. Then it could be the date of the letter, and the other one a date of birth.
    let old = "Muster Bank\nBad Muster, 12.03.2026\nIhr Darlehen\n\(line)"
    #expect(isDoubtful("2031-12-31", today: "2035-01-01", old))
}

/// In a table further down, `Datum` is often the title of a column.
@Test func doubtsTheDateOfATable() {
    let lines = String(repeating: "Muster\n", count: 10)
    expectOnly("2026-03-12", others: ["2026-02-02"], in: "Praxis\nBonn, 12.03.2026\n\(lines)Datum\n02.02.2026\nBeratung")
    // It can also be the date of a reminder, which names the invoice at the top.
    let reminder = "Praxis\nRechnung Nr. 4711 vom 10.02.2026\n\(lines)Datum\n12.03.2026\nBitte zahlen Sie."
    #expect(isDoubtful("2026-02-10", reminder) && isDoubtful("2026-03-12", reminder))
    #expect(!isDoubtful("2026-03-12", "Praxis\n\(lines)Datum\n12.03.2026\nIhr Vertrag vom 01.02.2020"))
    // Known limit: nothing tells a table at the top from a label. Two dates are doubted, a single one is not.
    #expect(isDoubtful("2026-02-02", "Praxis\nDatum\n02.02.2026\nBeratung\nBonn, 12.03.2026"))
    #expect(!isDoubtful("2026-02-02", "Praxis\nDatum\n02.02.2026\nBeratung"))
}

@Test func takesADateAtTheTopOfALetter() {
    expectOnly("2026-03-12", others: ["2026-01-07", "2026-01-08", "2026-04-01"], in: """
        Muster GmbH
        Musterweg 1, 00123 Musterstadt
        12.03.2026
        Unsere Leistungen vom 07.01.2026
        Beratung
        Beratung
        Beratung
        Beratung
        Beratung
        Beratung
        Beratung
        08.01.2026
        Zahlen Sie bis zum 01.04.2026.
        """)
}

@Test func takesADateInTheTitle() {
    for title in ["Rechnung Nr. 480-22 vom 12.03.2026", "Rechnung vom 12.03.2026", "Kassenbon 12.03.2026 14:32", "Bescheid vom 12.03.2026"] {
        expectOnly("2026-03-12", others: ["2026-03-02", "2026-04-12"], in: """
            Praxis Muster
            \(title)
            02.03.2026 Beratung
            Zahlen Sie bis zum 12.04.2026.
            """)
    }
    // The title of a reminder can name the invoice. A date with place counts more.
    expectOnly("2026-05-20", others: ["2026-03-12"], in: "Muster GmbH\nBonn, 20.05.2026\nRechnung Nr. 12 vom 12.03.2026\nZahlen Sie jetzt.")
}

@Test func takesTheDateOnAReceipt() {
    expectOnly("2026-05-09", others: ["2026-06-09"], in: "Markt\nBrot 2,10\nSumme 2,10\n09.05.26 11:26 Kasse 3 Bon 88\nUmtausch bis 09.06.2026")
}

@Test func doubtsAColumnWithoutLabels() {
    let text = "Muster Versand\nBestellt\nVersandt\nRechnung\n09.10.2026\n10.10.2026\n12.10.2026\nSumme 9,00"
    for date in ["2026-10-09", "2026-10-10", "2026-10-12"] { #expect(isDoubtful(date, text)) }
}

@Test func doubtsTwoDatesOfIssue() {
    let text = "Muster GmbH\nBonn, 12.03.2026\nRechnungsdatum: 10.03.2026"
    #expect(isDoubtful("2026-03-12", text) && isDoubtful("2026-03-10", text))
    // The same date twice is one date.
    #expect(!isDoubtful("2026-03-12", "Muster GmbH\nBonn, 12.03.2026\nDatum: 12.3.2026\nPatient geb. 01.01.1980"))
}

@Test func trustsTheOnlyDate() {
    for text in ["Zählerstände, abgelesen 12.03.2026 abends", "Wir haben am 12.03.2026 beschlossen", "Köln, 12. März 2026, Beitrag"] {
        #expect(!isDoubtful("2026-03-12", text), "\(text)")
    }
}

@Test func doubtsOneOfSeveralUnmarkedDates() {
    let text = "Befund\nIm MRT vom 12.02.2026 zeigt sich ein Riss.\nAm 16.02.2026 führten wir die Operation durch."
    #expect(isDoubtful("2026-02-12", text) && isDoubtful("2026-02-16", text))
}

@Test func doubtsAnotherDateThanTheMarkedOneAlsoIfItWasNotFound() {
    #expect(isDoubtful("2026-03-13", "Bonn, 12.03.2026\nText"))
    #expect(!isDoubtful("2026-03-12", ""))
}

// MARK: Year

private func isYearDoubtful(_ year: Int, date: String = "2026-03-12", _ text: String) -> Bool {
    TaxYear.isDoubtful(year, dateOfIssue: day(date), in: text)
}

@Test(arguments: [
    "Einkommensteuererklärung 2025", "Bescheid für 2025 über Einkommensteuer", "Rentenbetrag für das Kalenderjahr 2025",
    "Lohnsteuerbescheinigung für 2025", "Steuerjahr: 2025", "Veranlagungszeitraum 2025", "Tax year 2025",
    "Zeitraum: 01.01.2025 bis 31.12.2025", "01.01.2025 - 31.12.2025",
])
func takesTheYearThatIsNamed(line: String) {
    let text = "Muster\nBonn, 12.03.2026\n\(line)\nseit 01.04.2014, Rechnung 2026-1184"
    #expect(!isYearDoubtful(2025, text))
    #expect(isYearDoubtful(2026, text) && isYearDoubtful(2014, text) && isYearDoubtful(2024, text))
}

@Test func doubtsAYearIfSeveralAreNamed() {
    let text = "Bonn, 12.03.2026\nVorauszahlungsbescheid 2027\nGrundlage ist der Einkommensteuerbescheid für 2025."
    #expect(isYearDoubtful(2027, text) && isYearDoubtful(2025, text))
}

@Test func takesTheYearOfTheDateIfNoneIsNamed() {
    let text = "Bonn, 12.03.2026\nTag der Zuwendung: 02.03.2026\nSatzung vom 01.01.2019"
    #expect(!isYearDoubtful(2026, text) && isYearDoubtful(2019, text))
    // Written in January, but about December.
    let january = "Bonn, 12.01.2026\nTag der Zuwendung: 20.12.2025"
    #expect(isYearDoubtful(2026, date: "2026-01-12", january) && isYearDoubtful(2025, date: "2026-01-12", january))
}

/// The official form for donations names the year for which the club was last checked.
@Test func ignoresTheYearOfTheClubOnAReceiptForADonation() {
    let text = """
        Tag der Zuwendung: 02.03.2026
        Wir sind nach dem Freistellungsbescheid des Finanzamts vom 19.08.2024 für den letzten
        Veranlagungszeitraum 2023 von der Körperschaftsteuer befreit.
        Musterstadt, 12.03.2026
        """
    #expect(!isYearDoubtful(2026, text) && isYearDoubtful(2023, text))
}
