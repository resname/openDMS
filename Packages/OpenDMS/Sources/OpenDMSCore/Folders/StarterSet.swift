/// The folders that openDMS offers to create during setup.
///
/// The only place for their names and descriptions. The model reads the descriptions, so a change
/// needs a new measurement. The English ones were measured only with German letters in series.
public enum StarterSet {
    public enum Language: Sendable { case german, english }

    /// The usual name of the inbox. The user can choose another folder.
    public static func inboxName(_ language: Language) -> String {
        switch language {
        case .german: "_Eingang"
        case .english: "_Inbox"
        }
    }

    public static func folders(_ language: Language) -> [(name: String, details: String, subfolderPerYear: Bool)] {
        switch language {
        case .german: [
            ("Arbeit", "Arbeitsvertrag, Gehaltsabrechnung, Urlaub und andere Schreiben des Arbeitgebers", false),
            ("Auto", "Auto und Motorrad: Kauf, Werkstatt, Reifen, TÜV, Tanken, Parken, Bußgeld, Kfz-Steuer", false),
            ("Bank & Finanzen", "Konto, Karten, Depot, Kredite und andere Schreiben der Bank", false),
            ("Behörden", "Ausweise, Urkunden und Bescheide von Stadt, Ämtern, Kita, Schule und gesetzlicher Rente, außer Finanzamt", false),
            ("Gesundheit", "Ärzte, Krankenhaus, Apotheke und Krankenkasse: Rechnungen, Befunde, Rezepte", false),
            ("Rechnungen & Garantien", "Rechnungen, Kassenbons, Mahnungen und Garantien für gekaufte Dinge, vom Möbelstück bis zum Fahrrad", false),
            ("Steuern", "Einkommensteuer, Spenden, alles vom Finanzamt und für das Finanzamt oder die Steuererklärung", true),
            ("Versicherungen", "Haftpflicht, Hausrat, Kfz, Leben, Unfall und andere Policen, auch Schäden", false),
            ("Wohnen", "Die eigene Wohnung: Miete, Nebenkosten, Strom, Wasser, Heizung, Internet, Telefon", false),
        ]
        case .english: [
            ("Work", "Employment contract, payslips, leave and other letters from the employer", false),
            ("Car", "Car and motorcycle: purchase, repairs, tires, inspection, fuel, parking, fines, vehicle tax", false),
            ("Bank & Finance", "Accounts, cards, investments, loans and other letters from the bank", false),
            ("Authorities", "Identity documents, certificates and notices from the city, authorities, daycare, school and the state pension, except the tax office", false),
            ("Health", "Doctors, hospital, pharmacy and health insurance: bills, results, prescriptions", false),
            ("Receipts & Warranties", "Invoices, receipts, payment reminders and warranties for purchased things, from furniture to a bicycle", false),
            ("Taxes", "Income tax, donations, everything from the tax office and for the tax office or the tax return", true),
            ("Insurance", "Liability, household, vehicle, life, accident and other policies, also claims", false),
            ("Home", "The user's own home: rent, service charges, electricity, water, heating, internet, phone", false),
        ]
        }
    }
}
