import Foundation

/// The text typed since the cursor was last placed. It allows fixing text in apps
/// that do not expose their fields to Accessibility. It lives in memory only.
public final class TypingBuffer {
    private static let limit = 1000
    private var characters: [Character] = []
    public init() {}
    public var text: String { String(characters) }
    public var isEmpty: Bool { characters.isEmpty }
    public func type(_ string: String) {
        // Control characters and function keys (Return, Tab, Esc, arrows) move the
        // cursor or submit the text, after which its position is unknown.
        guard !string.isEmpty, string.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) else {
            reset(); return
        }
        characters.append(contentsOf: string)
        if characters.count > Self.limit { characters.removeFirst(characters.count - Self.limit) }
    }
    public func deleteBackward() { if !characters.isEmpty { characters.removeLast() } }
    public func reset() { characters.removeAll() }
    public func replace(with text: String) { characters = Array(text) }
}
