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
    ("AOK Bayern", "AOK Bayern"), ("AOK Bayern", "AOK BAYERN"), ("ING Bank", "ING Bank"), ("ING Bankhaus", "ING-\nBankhaus"),
    ("Hausverwaltung am See", "HAUSVERWALTUNG AM SEE"), ("MÜLLER UND SÖHNE", "Müller & Söhne"),
    // The dot divides it into two words.
    ("E.ON", "E.ON Energie"), ("E.ON SE", "Ihre E.ON"), ("e.on", "e.on"), ("e.on", "E.ON"),
    ("Dr. med. Jürgen Beispiel", "Dr. med. Jürgen Beispiel, Facharzt"),
    // The same word, written differently.
    ("Müller und Söhne", "MUELLER & SOEHNE"), ("Muller & Sohne", "Müller und Söhne"), ("Straßenbau Muster", "Strassenbau Muster"),
    // Typical misreadings, also in short words if another word of the name is right.
    ("Finanzamt Köln", "Finanzamt Köin"), ("Finanzamt Köln", "Finanzamt K0ln"), ("Hausverwaltung Klee", "Hausverwaltung K1ee"),
    ("Autohaus Horn", "Autohaus Hom"), ("Unternehmensberatung", "Untemehmensberatung"), ("Musterhaus Versicherung", "Musterhaus Versicherun9"),
    ("Schäfer", "Praxis Schaefer"), ("Schaefer", "Praxis Schäfer"), ("Autohaus Schäfer", "Autohaus Schafer"),
    // Legal forms.
    ("Turnverein Musterstadt", "Turnverein e.V. Musterstadt"), ("Turnverein e.V. Musterstadt", "Turnverein Musterstadt"),
    ("Muster e.K.", "MUSTER E.K."), ("Muster E.K.", "Muster e.K."),
    ("Muster OHG", "Muster"), ("Muster GmbH & Co. KGaA", "Muster"), ("Klinik Muster gGmbH", "Klinik Muster"), ("Muster e.K.", "Muster"),
    ("Musterhaus AG", "Musterhaus Aktiengesellschaft"),
    ("Dr. E. K. Muster", "Praxis Dr. E. K. Muster"),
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
    // The abbreviation tells the name apart, and here it is another word.
    ("ING Bank", "Dipl.-Ing. Bank"), ("ING Bank", "Dipl.-Ing. Bank\nKonto bei der ING"), ("ING Bankhaus", "Dipl.-Ing. Bankhaus"),
    ("BÄR Muster", "Bär Muster"), ("BÄR Muster", "Baer Muster"), ("VW Muster", "vw Muster"), ("Muster ING", "Muster Ing."),
    // Only a part of a word or of the name.
    ("ING", "Lieferung und Inbetriebnahme"), ("Allianz", "Allianzplatz 1"), ("Klee", "Kleeblatt"),
    ("Musterhaus Versicherung", "Musterhaus"), ("Musterhaus Versicherung", "Versicherung Musterhaus"),
    ("Landesverwaltungsamt", "Bundesverwaltungsamt"), ("Landeskriminalamt", "Bundeskriminalamt"),
    ("Landesversicherungsanstalt", "Bundesversicherungsanstalt"), ("Musterhaus Versicherung", "Musterhaus Versicherumq"),
    ("Praxis Bauer", "Praxis Baur"), ("Dr. E. K. Muster", "Dr. Muster"),
    // Initials are not a legal form.
    ("Dr. Muster", "Praxis Dr. E. K. Muster"), ("Dr. Muster", "Praxis Dr. E. G. Muster"), ("Dr. Muster", "Praxis Dr. E. V. Muster"),
    ("Dr. Muster", "Praxis Dr. A. G. Muster"),
    // A transcribed umlaut does not make a short word long.
    ("Schäfer", "Schiefer"), ("Schiefer", "Schäfer"), ("Schaefer", "Schiefer"), ("Schiefer", "Schaefer"),
    ("Autohaus Schäfer", "Autohaus Schiefer"), ("Autohaus Schiefer", "Autohaus Schäfer"), ("Müllers", "Möllers"), ("Möllers", "Müllers"),
    ("Muellers", "Moellers"), ("Preßler", "Kreßler"),
    // A different umlaut is more than one wrong letter, also in a long word.
    ("Schäfers", "Schiefers"), ("Schiefers", "Schäfers"), ("Schroeder", "Schröter"), ("Schröter", "Schroeder"),
    ("Schönfeld", "Schienfeld"), ("Schoenfeld", "Schänfeld"),
    // More than one confusion in a word.
    ("Finanzamt Bielefeld", "Finanzamt Blelefeid"), ("Finanzamt Köln", "Finanzamt K0in"), ("Hornberger", "Homberqer"), ("Kreditbank2", "Kreditbank"),
    // In short words only typical misreadings count, and only next to a longer word that is right.
    ("Finanzamt Köln", "Finanzamt Köhn"), ("Heim", "Helm"), ("Mai", "mal"), ("Dr. Heim", "Dr. Helm"),
    // A bare legal form.
    ("GmbH", "Musterhaus GmbH"), ("Aktiengesellschaft", "Musterhaus Aktiengesellschaft"), ("KG", "Muster KG"), ("E.V.", "TURNVEREIN E.V."),
    // So short that it would occur by chance.
    ("E", "E"), ("1&1", "Seite 1 1"), ("12", "12"), ("AG", "Musterhaus AG"), ("e.V.", "Turnverein e.V."), ("123", "Nr. 123"),
    ("INGA", "in G a"),
    ("", "Text"), (" - ", "a - b"), ("Allianz", ""),
])
func doesNotFindAnotherSender(sender: String, text: String) { #expect(!SenderMatcher.occurs(sender, in: text)) }

/// They have to be in the text exactly as written.
@Test(arguments: [
    ("DB", "DB Fernverkehr"), ("VW", "Post von VW."), ("TK", "Ihre\nTK\n"), ("O2", "(O2)"), ("1&1", "1&1, Montabaur"), ("R+V", "R+V-Haus"),
    ("H&M", "Danke, H&M"), ("VW AG", "VW, Halle 1"), ("1&1 GmbH & Co. KG", "1&1"), ("DB e.V.", "DB"), ("DB,", "DB"),
    ("ING", "ING, Frankfurt"), ("AOK", "AOK Rheinland"), ("DAK", "DAK-Gesundheit"), ("BKK", "Ihre\nBKK"), ("HUK", "(HUK)"),
    ("OBI", "OBI Markt"), ("OBI", "O\u{AD}BI"), ("O\u{AD}BI", "OBI"), ("OBI GmbH & Co. KG", "OBI"), ("H & M", "H &\nM"),
])
func findsVeryShortNames(sender: String, text: String) { #expect(SenderMatcher.occurs(sender, in: text)) }

@Test(arguments: [
    ("DB", "60 db"), ("DB", "Db"), ("DB", "DBS"), ("DB", "ADB"), ("DB", "DB2"), ("O2", "CO2"), ("1&1", "11&1"), ("1&1", "1&12"),
    ("1&1", "1 1"), ("1&1", "1+1"), ("1&1", "1 und 1"), ("1&1 AG", "1 und 1"), ("VW AG", "vw"), ("H&M", "HM"), ("H&M", "H+M"), ("H&M", "C&H&M"), ("R+V", "RV"),
    ("ING", "Dipl.-Ing. Muster"), ("ING", "Ing. Muster"), ("ING", "ing"), ("ING", "INGA"), ("AOK", "AOK2"), ("AOK", "Aok"),
    ("AOK", "A0K"), ("ING AG", "Dipl.-Ing. Muster"), ("ING", "HOLD\u{AD}ING"), ("ING", "HOLD\u{200B}ING"), ("DB", "D\u{AD}BX"),
    // Everyday words. Names that are not in capitals cannot be told from them.
    ("An", "An Frau Mustermann"), ("dm", "5 dm"), ("Mai", "Mai"), ("Der", "Der Betrag"),
])
func doesNotFindVeryShortNamesByChance(sender: String, text: String) { #expect(!SenderMatcher.occurs(sender, in: text)) }

@Test func doesNotFindASenderInAnotherLetter() throws {
    let doctor = try #require(SampleDocuments.all.first { $0.id == "arzt" })
    #expect(!SenderMatcher.occurs("Allianz", in: doctor.text))
}

@Test func theSimilarityIsAdjustable() {
    // One of twelve letters: 0.917.
    #expect(SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherunq", similarity: 0.91))
    #expect(!SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherunq", similarity: 0.92))
    // Never more than one letter.
    #expect(!SenderMatcher.occurs("Musterhaus Versicherung", in: "Musterhaus Versicherumq", similarity: 0))
}

@Test(arguments: [
    ("Stadtwerke Musterstadt GmbH", "STADTWERKE MUSTERSTADT", true), ("Finanzamt Bonn", "Finanzamt Köln", false),
    ("Musterhaus Versicherung AG", "Musterhaus Versicherunq", true), ("Turnverein Musterstadt e.V.", "Turnverein Musterstadt e. V.", true),
    ("Muster-BKK", "Muster BKK", true), ("Elektro-Blitz", "Elektroblitz", true),
    ("Musterhaus", "Musterhaus Versicherung", false), ("DB", "db", true), ("DB", "VW", false),
    ("", "", false), (".", "-", false), ("1&1", "11", false), ("E.ON", "EON", true), ("T-Mobile", "TMobile", true), ("O 2", "O2", true),
    ("Schäfer", "Schaefer", true), ("Schäfer", "Schiefer", false), ("Schaefer", "Schiefer", false),
    ("Autohaus Schäfer", "Autohaus Schiefer", false), ("Müllers", "Möllers", false), ("Schäfers", "Schiefers", false),
    ("Schroeder", "Schröter", false), ("Müller Versicherung", "Mueller Versicherunq", true), ("Dr. E. K. Muster", "Dr. Muster", false),
    ("Finanzamt Bielefeld", "Finanzamt Blelefeid", false), ("Müller & Söhne", "Mueller und Soehne", true),
    ("Hermann Müller", "Hermann Möller", false), ("Finanzamt Köln", "Finanzamt Köin", true),
    ("Landesverwaltungsamt", "Bundesverwaltungsamt", false), ("Landeskriminalamt", "Bundeskriminalamt", false),
    ("Landesversicherungsanstalt", "Bundesversicherungsanstalt", false),
])
func comparesSenders(a: String, b: String, expected: Bool) {
    #expect(SenderMatcher.same(a, b) == expected)
    #expect(SenderMatcher.same(b, a) == expected)
}

@Test(arguments: [
    ("Musterhaus Versicherung AG", "musterhaus versicherung"), ("Groß & Söhne GmbH & Co. KG", "gross und sohne"),
    ("Nordlicht a.G.", "nordlicht"), ("Sparbank Musterstadt eG", "sparbank musterstadt"), ("Turnverein 1898 e.V.", "turnverein 1898"),
    ("Bau mbH", "bau"), ("Bau UG", "bau"), ("Muster SE", "muster"), ("Muster OHG", "muster"), ("Muster KGaA", "muster"), ("Muster gGmbH", "muster"), ("Muster e. K.", "muster"), ("Ev. Kirche", "ev kirche"), ("AG Bonn", "ag bonn"),
    ("  A\n B ", "a b"), ("...", ""),
])
func normalizesSenders(sender: String, expected: String) { #expect(SenderMatcher.normalize(sender) == expected) }

/// Only what is certainly the same sender may be filed without a person.
@Test(arguments: [
    ("Stadtwerke Musterstadt GmbH", "  STADTWERKE\nMusterstadt "), ("Müller & Söhne", "MUELLER UND SOEHNE"),
    ("Müller", "Mu\u{308}ller"), ("Straßenbau Groß", "STRASSENBAU GROSS"), ("STRAẞENBAU", "Strassenbau"),
    ("Muster-BKK", "Muster BKK"), ("Musterhaus, Versicherung.", "Musterhaus Versicherung"), ("Finanzamt", "\u{FB01}nanzamt"),
    ("Muster\u{AD}haus", "Musterhaus"), ("Turnverein Musterstadt e.V.", "Turnverein Musterstadt e. V."),
    ("Musterhaus AG", "Musterhaus Aktiengesellschaft"), ("Muster GmbH & Co. KG", "Muster"), ("André Muster", "ANDRE\u{301} MUSTER"),
    ("1&1", "1 & 1 AG"), ("ING", "ING"), ("Köhler", "Koehler"),
])
func givesTheSameSenderOneFilingKey(a: String, b: String) {
    let key = SenderMatcher.filingKey(a)
    #expect(key != nil && key == SenderMatcher.filingKey(b))
}

@Test(arguments: [
    // Lost umlauts and wrong letters, which `same` accepts.
    ("Köhler", "Kohler"), ("Müller Versicherung", "Muller Versicherung"), ("Hellermann", "Hallermann"),
    ("Hellermann", "Kellermann"), ("Finanzamt Köln", "Finanzamt Köin"), ("Autohaus Heim", "Autohaus Helm"),
    ("Autohaus Horn", "Autohaus Hom"), ("Musterhaus Versicherung", "Musterhaus Versicherunq"), ("O2 Laden", "02 Laden"),
    // Other accents can be another name, too.
    ("André Muster", "Andre Muster"), ("Muñoz", "Munoz"),
    // Another name.
    ("Finanzamt Köln", "Finanzamt Bonn"), ("Musterhaus", "Musterhaus Versicherung"), ("Bauer", "Baur"), ("Kreditbank24", "Kreditbank25"),
    ("Dr. E. K. Muster", "Dr. Muster"), ("AG Musterstadt", "Musterstadt"), ("Elektro-Blitz", "Elektroblitz"),
    ("H&M", "HM"), ("R+V", "R V"), ("A BC", "AB C"),
])
func givesOtherSendersAnotherFilingKey(a: String, b: String) {
    let keys = [SenderMatcher.filingKey(a), SenderMatcher.filingKey(b)]
    #expect(!keys.contains(nil) && keys[0] != keys[1])
}

@Test(arguments: ["", " \n", "...", "-", "&", "+", "E", "12", "123 45", "GmbH", "AG", "e.V.", "& Co. KG", "Aktiengesellschaft"])
func givesNoFilingKeyWithoutAName(sender: String) { #expect(SenderMatcher.filingKey(sender) == nil) }
