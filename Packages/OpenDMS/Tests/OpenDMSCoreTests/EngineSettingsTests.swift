import Foundation
@testable import OpenDMSCore
import Testing

/// What the user has chosen, whether the model passed the measurement, and how many documents the
/// user has confirmed.
@Test(arguments: [
    (EngineSettings.FilingAlone.automatic, true, 30, true), (.automatic, true, 31, true), (.automatic, true, 29, false),
    (.automatic, true, 0, false), (.automatic, false, 30, false), (.automatic, false, 0, false), (.automatic, false, 1000, false),
    (.on, true, 30, true), (.on, true, 0, true), (.on, false, 30, true), (.on, false, 0, true),
    (.off, true, 30, false), (.off, true, 0, false), (.off, false, 30, false), (.off, false, 0, false),
])
func filesAloneOnlyIfSettingModelAndExperienceAllowIt(
    setting: EngineSettings.FilingAlone, passed: Bool, confirmed: Int, expected: Bool
) {
    let settings = EngineSettings(filingAlone: setting, modelsThatPassed: passed ? ["other", "used"] : ["other"])
    #expect(settings.mayFileAlone(confirmedDocuments: confirmed, modelID: "used") == expected)
}

@Test func filesNothingAloneByDefault() {
    #expect(EngineSettings() == EngineSettings(filingAlone: .automatic, modelsThatPassed: []))
    #expect(!EngineSettings().mayFileAlone(confirmedDocuments: .max, modelID: "used"))
}
