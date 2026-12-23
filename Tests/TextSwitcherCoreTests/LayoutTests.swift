import Carbon
import XCTest
@testable import TextSwitcherCore

final class LayoutTests: XCTestCase {
    private func layout(_ id: String, _ plain: String, _ shifted: String = "") -> KeyboardLayout {
        var characters: [KeyPosition: Character] = [:]
        for (index, character) in plain.enumerated() { characters[KeyPosition(code: UInt16(index))] = character }
        for (index, character) in shifted.enumerated() { characters[KeyPosition(code: UInt16(index), modifiers: UInt32(shiftKey))] = character }
        return KeyboardLayout(id: id, title: id, characters: characters)
    }
    // Code 10 is a duplicate key, so the test rows keep a digit both layouts share there.
    private var english: KeyboardLayout { layout("en", "`qwertyuio1p[]asdfghjkl;'zxcvbnm,./234567-", "~QWERTYUIO!P{}ASDFGHJKL:\"ZXCVBNM<>?@#$%^&_") }
    private var russian: KeyboardLayout { layout("ru", "ёйцукенгшщ1зхъфывапролджэячсмитьбю.234567-", "ЁЙЦУКЕНГШЩ!ЗХЪФЫВАПРОЛДЖЭЯЧСМИТЬБЮ,\"№;%:?_") }
    private func converter(active: String? = nil) -> LayoutConverter { LayoutConverter(first: english, second: russian, activeSourceID: active) }
    /// `|` marks the cursor; without it the cursor is at the end.
    private func convert(_ marked: String, _ scope: ConversionScope = .untilOtherAlphabet, active: String? = nil) -> String {
        let cursor = marked.firstIndex(of: "|").map { marked.distance(from: marked.startIndex, to: $0) } ?? marked.count
        let text = marked.replacingOccurrences(of: "|", with: "")
        return converter(active: active).conversion(in: text, cursor: cursor, scope: scope)?.applied(to: text) ?? text
    }

    func testBothDirectionsAndCase() {
        XCTAssertEqual(convert("Ghbdtn Vbh"), "Привет Мир")
        XCTAssertEqual(convert("Руддщ Цщкдв"), "Hello World")
        XCTAssertFalse(converter().requiresDirection)
        let conversion = converter().conversion(in: "ghbdtn", cursor: 6, scope: .lastWord)
        XCTAssertEqual(conversion?.sourceID, "en")
        XCTAssertEqual(conversion?.targetID, "ru")
    }
    func testLettersOnPunctuationKeys() {
        XCTAssertEqual(convert("'nj j,]tv"), "это объем")
        XCTAssertEqual(convert("\"nj [jhjij? to` ;bpym> <k.pf"), "Это хорошо, ещё жизньЮ Блюза")
        XCTAssertEqual(convert("~krf {jh :erb"), "Ёлка Хор Жуки")
        XCTAssertEqual(convert("руддщб цщкдвю"), "hello, world.")
        XCTAssertEqual(convert("шеэы ащщжифкЪ"), "it's foo;bar}")
        XCTAssertEqual(convert("ghbdtn/ rfr ltkf&"), "привет. как дела?")
    }
    func testLoneSymbolUsesActiveLayout() {
        XCTAssertEqual(convert("'", active: "en"), "э")
        XCTAssertEqual(convert("привет [", active: "en"), "привет х")
        XCTAssertEqual(convert("123 45", active: "en"), "123 45")
    }
    func testCapsLockWords() {
        XCTAssertEqual(convert("GJL]TPL"), "ПОДЪЕЗД")
        XCTAssertEqual(convert("[JHJIJ {JHJIJ"), "ХОРОШО ХОРОШО")
        XCTAssertEqual(convert("РУДДЩБ ЦЩКДВ"), "HELLO, WORLD")
    }
    func testSmartQuotesAndLatinYo() {
        XCTAssertEqual(convert("’nj “nj «nj"), "это Это Это")
        XCTAssertEqual(convert("‚nj „nj ‹nj"), "это Это это")
        XCTAssertEqual(convert("‚ghbdtn‘ „ghbdtn vbh“"), "‚привет‘ „привет мир“")
        XCTAssertTrue(LayoutConverter.isSameTyping("‚nj “a", "'nj \"a"))
        XCTAssertFalse(LayoutConverter.isSameTyping("'nj", "'njt"))
        XCTAssertEqual(convert("Ëмкость"), "~vrjcnm")
        XCTAssertEqual(convert("Ë", active: "ru"), "~")
    }
    func testEnclosingQuotesAndBracketsStay() {
        XCTAssertEqual(convert("\"ghbdtn vbh\""), "\"привет мир\"")
        XCTAssertEqual(convert("f(\"ghbdtn|\")", .lastWord), "а(\"привет\")")
        XCTAssertEqual(convert("[ghbdtn] 'vbh' <ntrcn>"), "[привет] 'мир' <текст>")
        XCTAssertEqual(convert("«Ghbdtn»"), "«Привет»")
    }
    func testStopsAtOtherAlphabet() {
        XCTAssertEqual(convert("Hello всё ghbdtn rfr ltkf"), "Hello всё привет как дела")
        XCTAssertEqual(convert("Привет, 'nj ntcn"), "Привет, это тест")
        XCTAssertEqual(convert("это API руддщ"), "это API hello")
        XCTAssertEqual(convert("приветghbdtn"), "приветпривет")
        XCTAssertEqual(convert("привет,ghbdtn"), "привет,привет")
        XCTAssertEqual(convert("слово\nghbdtn\nvbh "), "слово\nпривет\nмир ")
    }
    func testLastWordOnly() {
        XCTAssertEqual(convert("hello ghbdtn", .lastWord), "hello привет")
        XCTAssertEqual(convert("hello ghbdtn  ", .lastWord), "hello привет  ")
        XCTAssertEqual(convert("hello 'nj", .lastWord), "hello это")
    }
    func testWordUnderCursor() {
        XCTAssertEqual(convert("hello ghb|dtn vbh", .lastWord), "hello привет vbh")
        XCTAssertEqual(convert("hello |ghbdtn vbh", .lastWord), "hello привет vbh")
        XCTAssertEqual(convert("всё ghb|dtn vbh"), "всё привет vbh")
        XCTAssertEqual(convert("ghbdtn| руддщ", .wholeText), "привет руддщ")
        XCTAssertEqual(convert("|ghbdtn vbh", .wholeText), "привет мир")
    }
    func testWholeTextIgnoresOtherAlphabet() {
        XCTAssertEqual(convert("ghbdtn, всё, 'nj vbh", .wholeText), "приветб всё, это мир")
        XCTAssertEqual(convert("всё ghbdtn. Да, vbh", .wholeText), "всё приветю Да, мир")
        XCTAssertEqual(converter().conversion(ofSelection: "Gривет h")?.applied(to: "Gривет h"), "Привет р")
        XCTAssertNil(converter().conversion(ofSelection: "123 🧑‍💻\n"))
        XCTAssertNil(converter().conversion(in: "", cursor: 0, scope: .wholeText))
    }
    func testOnlyChangedPartIsReplaced() {
        let text = "123 🐈 ghbdtn  "
        let conversion = converter().conversion(in: text, cursor: text.count, scope: .wholeText)
        XCTAssertEqual(conversion?.range, 6..<12)
        XCTAssertEqual(conversion?.original, "ghbdtn")
    }
    func testRepeatedTriggerRestoresExactText() throws {
        var history = ConversionHistory()
        let text = "Привет ghbdtn, РУДДЩ"
        let start = "Привет ghbdtn"
        XCTAssertNil(history.undo(for: text))
        let conversion = try XCTUnwrap(converter().conversion(in: start, cursor: start.count, scope: .untilOtherAlphabet))
        history.record(conversion, in: start)
        let result = conversion.applied(to: start)
        XCTAssertEqual(result, "Привет привет")
        let undo = try XCTUnwrap(history.undo(for: result))
        XCTAssertEqual(undo.applied(to: result), start)
        XCTAssertEqual(undo.targetID, "en")
        history.record(undo, in: result)
        XCTAssertEqual(history.undo(for: start)?.applied(to: start), result)
        XCTAssertNil(history.undo(for: result + " "))
    }
    func testSharedAlphabetUsesActiveSourceForNonSymmetricMapping() {
        let a = layout("a", "abc"), b = layout("b", "bca")
        func run(_ text: String, _ active: String?) -> String {
            LayoutConverter(first: a, second: b, activeSourceID: active).conversion(ofSelection: text)?.applied(to: text) ?? text
        }
        XCTAssertTrue(LayoutConverter(first: a, second: b).requiresDirection)
        XCTAssertEqual(run("aBc", "a"), "bCa")
        XCTAssertEqual(run("bCa", "b"), "aBc")
        XCTAssertEqual(run("abc", nil), "abc")
    }
    func testSharedLettersWithSymmetricMappingNeedNoDirection() {
        XCTAssertFalse(LayoutConverter(first: layout("a", "xyz"), second: layout("b", "xzy")).requiresDirection)
    }
    func testDuplicateSourceLettersWithDifferentTargetsStayIntact() {
        XCTAssertNil(LayoutConverter(first: layout("a", "aa"), second: layout("b", "бв"), activeSourceID: "a").conversion(ofSelection: "aA"))
    }
    func testCaseMappingDoesNotCrashOnExpandingUppercase() {
        XCTAssertEqual(LayoutConverter(first: layout("a", "ß"), second: layout("b", "ж")).conversion(ofSelection: "ß")?.replacement, "ж")
    }
    func testEnabledSystemLayoutsHaveUniqueIDsAndReadableKeys() {
        let snapshot = SystemLayouts.enabled()
        XCTAssertEqual(Set(snapshot.layouts.map(\.id)).count, snapshot.layouts.count)
        for layout in snapshot.layouts {
            XCTAssertFalse(layout.title.isEmpty)
            XCTAssertTrue(layout.characters.values.contains(where: \.isLetter))
        }
    }
    func testNativeQwertyAndRussianWhenEnabled() throws {
        let layouts = SystemLayouts.enabled().layouts
        let normalA = KeyPosition(code: 0)
        let normalQ = KeyPosition(code: 12)
        guard let english = layouts.first(where: { $0.characters[normalA] == "a" && $0.characters[normalQ] == "q" }),
              let russian = layouts.first(where: { $0.characters[normalA] == "ф" && $0.characters[normalQ] == "й" }) else {
            throw XCTSkip("QWERTY and Russian are not both enabled on this Mac")
        }
        let converter = LayoutConverter(first: english, second: russian)
        for (typed, meant) in [("Ghbdtn Vbh", "Привет Мир"), ("Руддщ", "Hello"), ("'nj to` j,]tv", "это ещё объем"),
                               ("~krf \"nj {jh :er <k. >kf", "Ёлка Это Хор Жук Блю Юла"), ("Ëлка", "~krf")] {
            XCTAssertEqual(converter.conversion(ofSelection: typed)?.applied(to: typed), meant)
        }
        // The Cyrillic Ё, not the Latin lookalike the system layout contains.
        XCTAssertEqual(converter.conversion(ofSelection: "~krf")?.replacement.unicodeScalars.first?.value, 0x401)
    }
}
