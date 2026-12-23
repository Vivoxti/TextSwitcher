import XCTest
@testable import TextSwitcherCore

final class TypingBufferTests: XCTestCase {
    func testTypingAndDeleting() {
        let buffer = TypingBuffer()
        "ghbdtn".forEach { buffer.type(String($0)) }
        buffer.deleteBackward()
        XCTAssertEqual(buffer.text, "ghbdt")
        buffer.replace(with: "приве")
        buffer.type("т")
        XCTAssertEqual(buffer.text, "привет")
    }
    func testCursorMovementAndDeadKeysReset() {
        for key in ["\r", "\t", "\u{1B}", "\u{F702}", ""] {
            let buffer = TypingBuffer()
            buffer.type("abc"); buffer.type(key)
            XCTAssertTrue(buffer.isEmpty)
        }
    }
    func testLengthIsLimited() {
        let buffer = TypingBuffer()
        for _ in 0..<1200 { buffer.type("a") }
        buffer.type("b")
        XCTAssertEqual(buffer.text.count, 1000)
        XCTAssertEqual(buffer.text.last, "b")
    }
}
