import OpenDMSCore
import OpenDMSSamples
import Testing

@Test(arguments: [
    ("Musterhaus Versicherung AG", "Musterhaus Versicherung AG, Postfach 10"),
    ("Musterhaus Versicherung AG", "Post von\nMusterhaus\nVersicherung AG\nKöln"),
    ("Musterhaus Versicherung AG", "MUSTERHAUS VERSICHERUNG AG"),
    ("Musterhaus Versicherung AG", "Musterhaus Versicherunq AG"),
    ("Musterhaus Versicherung AG", "Musterhaus Versicherung"),
    ("Musterhaus Versicherung", "Musterhaus AG Versicherung"),
    ("Musterhaus Versicherung", "Muster-\nhaus Versiche-\nrung"),
    ("Musterhaus Versicherung", "Musterhaus Versi\u{AD}cherung"),
    ("Bürgeramt Köln", "Burgeramt Koln"), ("Bürgeramt Köln", "Bu\u{308}rgeramt Ko\u{308}ln"),
    ("Schloßapotheke", "SCHLOSSAPOTHEKE"), ("Muster-BKK", "Muster BKK, Ihre Krankenkasse"),
    ("AOK", "AOK Rheinland"), ("Dr. med. Jürgen Beispiel", "Dr. med. Jürgen Beispiel, Facharzt"),
    ("AG Musterstadt", "AG Musterstadt, Az. 12"), ("AG Musterstadt", "Schreiben vom AG Musterstadt"),
])
func findsTheSender(sender: String, text: String) { #expect(SenderMatcher.occurs(sender, in: text)) }

@Test(arguments: [
    // One meaningful word differs.
    ("Finanzamt Köln", "Finanzamt Bonn"), ("Stadtwerke Musterstadt", "Stadtwerke Beispielhausen"),
    ("Nordlicht Autoversicherung", "Nordlicht Lebensversicherung"), ("Musterhaus Versicherung", "Mustermann Versicherung"),
    ("Finanzamt Musterstadt 1", "Finanzamt Musterstadt 2"), ("Hermann Müller", "Hermann Möller"),
    ("Praxis Dr. Schmidt", "Praxis Dr. Schmitt"), ("Malerbetrieb Hoffmann", "Malerbetrieb Hofmann"),
    ("Ev. Kirchengemeinde Bonn", "Kath. Kirchengemeinde Bonn"), ("Kreditbank24 Online", "Kreditbank25 Online"),
    // What is left without the court would occur in every letter from the town.
    ("AG Musterstadt", "Stadtwerke Musterstadt"),
    // Only a part of a word or of the name.
    ("ING", "Lieferung und Inbetriebnahme"), ("Allianz", "Allianzplatz 1"), ("Klee", "Kleeblatt"),
    ("Musterhaus Versicherung", "Musterhaus"), ("Musterhaus Versicherung", "Versicherung Musterhaus"),
    // So short that it would occur by chance.
    ("E", "E"), ("DB", "DB"), ("1&1", "Seite 1 1"), ("AG", "Musterhaus AG"), ("e.V.", "Turnverein e.V."), ("123", "Nr. 123"),
    ("INGA", "in G a"),
    ("", "Text"), (" - ", "a - b"), ("Allianz", ""),
])
func doesNotFindAnotherSender(sender: String, text: String) { #expect(!SenderMatcher.occurs(sender, in: text)) }

@Test func doesNotFindASenderInAnotherLetter() throws {
    let doctor = try #require(SampleDocuments.all.first { $0.id == "arzt" })
    #expect(!SenderMatcher.occurs("Allianz", in: doctor.text))
}

@Test func theSimilarityIsAdjustable() {
    #expect(!SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherunq", similarity: 1))
    #expect(!SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherumq"))
    #expect(SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherumq", similarity: 0.8))
}

@Test(arguments: [
    ("Stadtwerke Musterstadt GmbH", "STADTWERKE MUSTERSTADT", true), ("Finanzamt Bonn", "Finanzamt Köln", false),
    ("Musterhaus Versicherung AG", "Musterhaus Versicherunq", true), ("Turnverein Musterstadt e.V.", "Turnverein Musterstadt e. V.", true),
    ("Muster-BKK", "Muster BKK", true), ("Elektro-Blitz", "Elektroblitz", true),
    ("Musterhaus", "Musterhaus Versicherung", false), ("DB", "db", true), ("DB", "VW", false),
    ("", "", false), (".", "-", false),
])
func comparesSenders(a: String, b: String, expected: Bool) {
    #expect(SenderMatcher.same(a, b) == expected)
    #expect(SenderMatcher.same(b, a) == expected)
}

@Test(arguments: [
    ("Musterhaus Versicherung AG", "musterhaus versicherung"), ("Groß & Söhne GmbH & Co. KG", "gross sohne"),
    ("Nordlicht a.G.", "nordlicht"), ("Sparbank Musterstadt eG", "sparbank musterstadt"), ("Turnverein 1898 e.V.", "turnverein 1898"),
    ("Bau mbH", "bau"), ("Bau UG", "bau"), ("Muster SE", "muster"), ("Ev. Kirche", "ev kirche"), ("AG Bonn", "ag bonn"),
    ("  A\n B ", "a b"), ("...", ""),
])
func normalizesSenders(sender: String, expected: String) { #expect(SenderMatcher.normalize(sender) == expected) }
