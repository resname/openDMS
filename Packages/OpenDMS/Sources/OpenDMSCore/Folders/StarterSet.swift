/// The folders that openDMS offers to create during setup.
///
/// The only place for their names and descriptions. The model reads the descriptions, so a change
/// needs a new measurement.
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
            ("Arbeit", "Arbeitsverträge, Gehaltsabrechnungen, Schreiben vom Arbeitgeber", false),
            ("Auto", "Alles rund ums eigene Fahrzeug: Werkstatt, TÜV, Bußgeld, Kfz-Steuer", false),
            ("Bank & Finanzen", "Kontoauszüge, Depot, Kredite, Schreiben der Bank", false),
            ("Behörden", "Ausweise, Urkunden, Schreiben von Ämtern außer dem Finanzamt", false),
            ("Gesundheit", "Arztrechnungen, Befunde, Krankenkasse", false),
            ("Rechnungen & Garantien", "Kaufbelege und Garantien für gekaufte Produkte", false),
            ("Steuern", "Einkommensteuer, Finanzamt, Bescheinigungen für die Steuererklärung. Ein Unterordner pro Steuerjahr", true),
            ("Versicherungen", "Haftpflicht, Hausrat, Kfz-Versicherung und andere Policen", false),
            ("Wohnen", "Miete, Nebenkosten, Strom, Internet", false),
        ]
        case .english: [
            ("Work", "Employment contracts, payslips, letters from the employer", false),
            ("Car", "Everything about the user's vehicle: repairs, inspection, fines, vehicle tax", false),
            ("Bank & Finance", "Account statements, investments, loans, letters from the bank", false),
            ("Authorities", "Identity documents, certificates, letters from authorities except the tax office", false),
            ("Health", "Medical bills, results, health insurance", false),
            ("Receipts & Warranties", "Receipts and warranties for purchased products", false),
            ("Taxes", "Income tax, tax office, certificates for the tax return. One subfolder per tax year", true),
            ("Insurance", "Liability, household, vehicle and other policies", false),
            ("Home", "Rent, service charges, electricity, internet", false),
        ]
        }
    }
}
