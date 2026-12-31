import OpenDMSCore
import Testing

private func page(_ number: Int, _ text: String) -> PageText {
    PageText(page: number, text: text, source: .ocr)
}

private func text(_ character: String, _ count: Int) -> String {
    String(repeating: character, count: count)
}

@Test(arguments: [(4096, 6740), (0, 1500), (1400, 1500), (2000, 1500), (6200, 12000), (32768, 12000)])
func budgetsCharactersForTheContext(contextTokens: Int, characters: Int) {
    #expect(Excerpt.characterBudget(contextTokens: contextTokens) == characters)
}

@Test func returnsEverythingThatFitsInPageOrder() {
    let pages = [page(2, "zwei"), page(1, "eins")]
    #expect(Excerpt.make(from: pages, maxCharacters: 9) == "eins\nzwei")
    #expect(Excerpt.make(from: [], maxCharacters: 9) == "")
}

@Test func takesThreeQuartersFromTheStartAndOneQuarterFromTheEnd() {
    let pages = [page(1, text("a", 50)), page(2, text("b", 50)), page(3, text("c", 40) + text("d", 40))]
    // 107 characters, 7 of them for the marker line.
    #expect(Excerpt.make(from: pages, maxCharacters: 107)
        == text("a", 50) + "\n" + text("b", 24) + "\n[...]\n" + text("d", 25))
}

@Test func takesTheEndOfOneLongPage() {
    #expect(Excerpt.make(from: [page(1, text("a", 100) + text("z", 100))], maxCharacters: 47)
        == text("a", 30) + "\n[...]\n" + text("z", 10))
}

@Test func givesWhatAShortLastPageLeavesToTheStart() {
    let pages = [page(1, text("a", 200)), page(2, "Ende")]
    #expect(Excerpt.make(from: pages, maxCharacters: 107) == text("a", 96) + "\n[...]\nEnde")
}

@Test func skipsBlankPages() {
    let pages = [page(1, text("a", 200)), page(2, text("z", 200)), page(3, " \n ")]
    #expect(Excerpt.make(from: pages, maxCharacters: 47) == text("a", 30) + "\n[...]\n" + text("z", 10))
}

@Test(arguments: [0, 1, 6, 7, 8, 11, 100, 1500])
func neverExceedsTheLimit(maxCharacters: Int) {
    let pages = [page(1, text("a", 2000)), page(2, text("b", 2000))]
    #expect(Excerpt.make(from: pages, maxCharacters: maxCharacters).count == maxCharacters)
}
