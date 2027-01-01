import OpenDMSPlatform
import OpenDMSSamples
import Testing

private func letters(_ count: Int) -> String { String(repeating: "a", count: count) }

@Test func acceptsTheTextOfEverySample() {
    for sample in SampleDocuments.all where sample.id != "unleserlich" {
        #expect(TextLayerJudge.isUsable(sample.text), "\(sample.id)")
        #expect(TextLayerJudge.isUsable(sample.text.decomposedStringWithCanonicalMapping), "\(sample.id)")
    }
}

@Test func needsFortyLettersOrDigits() {
    #expect(!TextLayerJudge.isUsable(""))
    #expect(!TextLayerJudge.isUsable(letters(39)))
    #expect(TextLayerJudge.isUsable(letters(40)))
    #expect(TextLayerJudge.isUsable(letters(20) + " \n" + String(repeating: "7", count: 20)))
    #expect(!TextLayerJudge.isUsable(letters(39) + "   \n\t ... "))
}

/// U+E000 and U+F0000 are for private use.
@Test(arguments: ["\u{FFFD}", "\u{E000}", "\u{F0000}"])
func allowsTwoPercentOfUnknownCharacters(unknown: String) {
    #expect(TextLayerJudge.isUsable(letters(98) + unknown + unknown))
    #expect(!TextLayerJudge.isUsable(letters(97) + unknown + unknown + unknown))
    // Spaces do not make it better.
    #expect(!TextLayerJudge.isUsable(letters(97) + unknown + unknown + unknown + String(repeating: " ", count: 100)))
}

@Test func needsSixtyPercentLettersOrDigits() {
    #expect(TextLayerJudge.isUsable(letters(60) + String(repeating: "#", count: 40)))
    #expect(!TextLayerJudge.isUsable(letters(60) + String(repeating: "#", count: 41)))
    #expect(TextLayerJudge.isUsable(letters(60) + String(repeating: "\n ", count: 200)))
}

/// Fonts with a broken mapping often give control characters.
@Test func countsControlCharactersAsVisible() {
    #expect(!TextLayerJudge.isUsable(letters(60) + String(repeating: "\u{1}", count: 41)))
    // Soft hyphens and joiners are part of normal text.
    #expect(TextLayerJudge.isUsable(letters(60) + String(repeating: "\u{AD}", count: 60)))
}
