import Foundation
import Carbon

public struct KeyPosition: Hashable {
    public let code: UInt16
    public let modifiers: UInt32
    public init(code: UInt16, modifiers: UInt32 = 0) { self.code = code; self.modifiers = modifiers }
    /// Lower is preferred when one character can be typed in several ways.
    /// The keypad and the extra ISO key duplicate characters of the main block.
    fileprivate var rank: Int {
        let isDuplicateKey = code == 10 || (65...92).contains(code)
        let layer: Int
        switch modifiers {
        case 0: layer = 0
        case UInt32(shiftKey): layer = 1
        case UInt32(alphaLock): layer = 2
        default: layer = 3
        }
        return (isDuplicateKey ? 10 : 0) + layer
    }
}

public struct KeyboardLayout: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let characters: [KeyPosition: Character]
    public init(id: String, title: String, characters: [KeyPosition: Character]) {
        self.id = id; self.title = title; self.characters = characters
    }
    fileprivate var letters: Set<Character> {
        var letters = Set(characters.values.filter(\.isLetter))
        for letter in Array(letters) {
            for variant in [String(letter).lowercased(), String(letter).uppercased()] where variant.count == 1 {
                if let character = variant.first { letters.insert(character) }
            }
        }
        return letters
    }
}

extension Character {
    var lowercase: Character { let value = lowercased(); return value.count == 1 ? value.first! : self }
    var uppercase: Character { let value = uppercased(); return value.count == 1 ? value.first! : self }
    /// A coarse script identifier, enough to tell alphabets apart.
    var script: Int {
        guard let value = unicodeScalars.first?.value else { return 0 }
        switch value {
        case 0..<0x0250, 0x1E00..<0x1F00: return 1 // Latin
        case 0x0370..<0x0400, 0x1F00..<0x2000: return 2 // Greek
        case 0x0400..<0x0530: return 3 // Cyrillic
        default: return 0x100 + Int(value >> 7)
        }
    }
}

/// Which text is converted when nothing is selected.
public enum ConversionScope: String, CaseIterable {
    case lastWord, untilOtherAlphabet, wholeText
}

/// A replacement within a text, with offsets counted in characters.
public struct Conversion: Equatable {
    public let range: Range<Int>
    public let original: String
    public let replacement: String
    public let sourceID: String
    public let targetID: String
    public init(range: Range<Int>, original: String, replacement: String, sourceID: String, targetID: String) {
        self.range = range; self.original = original; self.replacement = replacement
        self.sourceID = sourceID; self.targetID = targetID
    }
    public func applied(to text: String) -> String {
        let characters = Array(text)
        return String(characters[..<range.lowerBound]) + replacement + String(characters[range.upperBound...])
    }
}

/// Remembers the last replacement so that triggering again on the untouched
/// result restores exactly what was there, including ambiguous punctuation.
public struct ConversionHistory {
    private var last: (textHash: Int, inverse: Conversion)?
    public init() {}
    public mutating func record(_ conversion: Conversion, in text: String) {
        let start = conversion.range.lowerBound
        let inverse = Conversion(range: start..<(start + conversion.replacement.count), original: conversion.replacement,
                                 replacement: conversion.original, sourceID: conversion.targetID, targetID: conversion.sourceID)
        last = (conversion.applied(to: text).hashValue, inverse)
    }
    public func undo(for text: String) -> Conversion? {
        guard let last, last.textHash == text.hashValue else { return nil }
        return last.inverse
    }
}

public struct LayoutConverter {
    private struct Side {
        let id: String
        let map: [Character: Character]
        /// Letters this layout has and the other one does not.
        let ownLetters: Set<Character>
        let scripts: Set<Int>
    }
    private enum Kind { case source, other, neutral }

    private let first: Side
    private let second: Side
    private let activeSourceID: String?
    private let hasCyrillicYo: Bool
    public let requiresDirection: Bool

    public init(first: KeyboardLayout, second: KeyboardLayout, activeSourceID: String? = nil) {
        let firstMap = Self.mapping(from: first, to: second)
        let secondMap = Self.mapping(from: second, to: first)
        let firstLetters = first.letters
        let secondLetters = second.letters
        requiresDirection = firstLetters.intersection(secondLetters).contains { firstMap[$0] != secondMap[$0] }
        let own1 = firstLetters.subtracting(secondLetters)
        let own2 = secondLetters.subtracting(firstLetters)
        self.first = Side(id: first.id, map: firstMap, ownLetters: own1, scripts: Set(firstLetters.map(\.script)))
        self.second = Side(id: second.id, map: secondMap, ownLetters: own2, scripts: Set(secondLetters.map(\.script)))
        self.activeSourceID = activeSourceID
        let letters = firstLetters.union(secondLetters)
        hasCyrillicYo = letters.contains("ё") && !(firstLetters.contains("ë") && secondLetters.contains("ë"))
    }

    /// Key-for-key mapping: every character becomes what the same key press
    /// produces in the other layout, whether it is a letter or a symbol.
    private static func mapping(from source: KeyboardLayout, to target: KeyboardLayout) -> [Character: Character] {
        var candidates: [Character: (rank: Int, values: Set<Character>)] = [:]
        for (position, character) in source.characters {
            guard var value = target.characters[position] else { continue }
            if character.isLetter && value.isLetter {
                if character.isUppercase { value = value.uppercase } else if character.isLowercase { value = value.lowercase }
            }
            let rank = position.rank
            if let known = candidates[character], known.rank < rank { continue }
            if let known = candidates[character], known.rank == rank {
                candidates[character] = (rank, known.values.union([value]))
            } else { candidates[character] = (rank, [value]) }
        }
        // Never choose between equally good keys at random.
        var map = candidates.compactMapValues { $0.values.count == 1 ? $0.values.first : nil }
        for (character, value) in map where character.isLetter && value.isLetter {
            for (key, mapped) in [(character.lowercase, value.lowercase), (character.uppercase, value.uppercase)] where candidates[key] == nil {
                map[key] = mapped
            }
        }
        return map
    }

    // MARK: Public conversion

    /// Converts a fragment around the cursor. The word at the cursor decides the direction.
    public func conversion(in text: String, cursor: Int, scope: ConversionScope) -> Conversion? {
        let characters = normalized(text)
        let cursor = min(max(cursor, 0), characters.count)
        var found = anchor(in: characters, cursor: cursor)
        if found == nil, scope == .wholeText { found = anchor(in: characters, cursor: characters.count) }
        guard let (source, index) = found else { return nil }
        let range: Range<Int>
        if scope == .wholeText { range = 0..<characters.count }
        else {
            let end = max(self.end(in: characters, cursor: cursor, source: source), index + 1)
            var start = index
            var stoppedAtOther = false
            while start > 0 {
                let previous = characters[start - 1]
                if kind(previous, source: source) == .other { stoppedAtOther = true; break }
                if scope == .lastWord && previous.isWhitespace { break }
                start -= 1
            }
            if stoppedAtOther {
                // Punctuation touching the other alphabet belongs to that text.
                if let space = characters[start...index].firstIndex(where: \.isWhitespace) { start = space }
                else { start = characters[start...index].firstIndex(where: \.isLetter) ?? index }
            }
            range = start..<end
        }
        return convert(text, characters, range: range, source: source, anchor: index)
    }

    /// Converts all text of the last word's alphabet, leaving the other alphabet alone.
    public func conversion(ofSelection text: String) -> Conversion? {
        conversion(in: text, cursor: text.count, scope: .wholeText)
    }

    // MARK: Direction

    private func side(_ id: String?) -> Side? { id == first.id ? first : id == second.id ? second : nil }
    private func other(_ side: Side) -> Side { side.id == first.id ? second : first }

    private func kind(_ character: Character, source: Side) -> Kind {
        guard character.isLetter else { return .neutral }
        if source.ownLetters.contains(character) { return .source }
        if other(source).ownLetters.contains(character) { return .other }
        return source.scripts.contains(character.script) ? .neutral : .other
    }

    /// The layout the word at the cursor was typed in, and a character of that word.
    private func anchor(in characters: [Character], cursor: Int) -> (Side, Int)? {
        let active = side(activeSourceID)
        var guess: (Side, Int)?
        var end = cursor
        if cursor < characters.count, !characters[cursor].isWhitespace {
            while end < characters.count, !characters[end].isWhitespace { end += 1 }
        }
        var split = cursor
        while end > 0 {
            if characters[end - 1].isWhitespace { end -= 1; split = min(split, end); continue }
            var start = end
            while start > 0, !characters[start - 1].isWhitespace { start -= 1 }
            // The nearest letter before the cursor wins, then the nearest one after it.
            split = min(max(split, start), end)
            for index in Array((start..<split).reversed()) + Array(split..<end) {
                if first.ownLetters.contains(characters[index]) { return (first, index) }
                if second.ownLetters.contains(characters[index]) { return (second, index) }
            }
            // Letters common to both layouts, or keys such as ' [ ; that are letters
            // in the other layout: only the active input source can tell.
            if let active {
                if let index = (start..<end).last(where: { characters[$0].isLetter && active.map[characters[$0]] != nil }) { return (active, index) }
                if (start..<end).contains(where: { mapped(characters[$0], source: active)?.isLetter == true }) { return (active, end - 1) }
            }
            if guess == nil {
                for side in [first, second] where (start..<end).contains(where: { !characters[$0].isLetter && mapped(characters[$0], source: side)?.isLetter == true }) {
                    guess = (side, end - 1)
                }
            }
            end = start
        }
        return guess
    }

    /// Extends the fragment to the end of the word under the cursor.
    private func end(in characters: [Character], cursor: Int, source: Side) -> Int {
        var end = cursor
        var index = cursor
        while index < characters.count, kind(characters[index], source: source) != .other {
            if characters[index].isLetter { end = index + 1 }
            else if mapped(characters[index], source: source)?.isLetter != true { break }
            index += 1
        }
        return end
    }

    // MARK: Characters

    /// The built-in "Russian – PC" layout types the Latin Ë for Shift+Ё.
    private func normalized(_ text: String) -> [Character] {
        var characters = Array(text)
        guard hasCyrillicYo else { return characters }
        for index in characters.indices where characters[index] == "Ë" || characters[index] == "ë" {
            let neighbours = [index - 1, index + 1].filter(characters.indices.contains).map { characters[$0] }.filter(\.isLetter)
            if neighbours.isEmpty || neighbours.contains(where: { $0.script == 3 }) {
                characters[index] = characters[index] == "Ë" ? "Ё" : "ё"
            }
        }
        return characters
    }

    private static let smartQuotes: [Character: Character] = [
        "‘": "'", "’": "'", "‚": "'", "‛": "'", "ʼ": "'", "‹": "'", "›": "'", "“": "\"", "”": "\"", "„": "\"", "«": "\"", "»": "\""
    ]
    /// Compares texts ignoring the typographic quotes macOS substitutes while typing.
    public static func isSameTyping(_ a: String, _ b: String) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { ($0 == $1) || (smartQuotes[$0] ?? $0) == (smartQuotes[$1] ?? $1) }
    }
    private func mapped(_ character: Character, source: Side) -> Character? {
        if let value = source.map[character] { return value }
        // macOS turns a typed ' or " into a typographic quote. Undo that only
        // where the key stands for a letter, such as э.
        guard let plain = Self.smartQuotes[character], let value = source.map[plain], value.isLetter else { return nil }
        return value
    }

    private static let closers: [Character: Character] = [
        "\"": "\"", "'": "'", "“": "”", "‘": "’", "«": "»", "„": "“", "‚": "‘", "‹": "›", "[": "]", "{": "}", "<": ">"
    ]
    /// Quotes and brackets enclosing text are punctuation, not mistyped letters.
    private func delimiters(in characters: [Character], range: Range<Int>) -> Set<Int> {
        var result = Set<Int>()
        for open in range where !result.contains(open) {
            guard let closer = Self.closers[characters[open]] else { continue }
            guard open == 0 || result.contains(open - 1) || characters[open - 1].isWhitespace || "(=:".contains(characters[open - 1]) else { continue }
            let single = Self.smartQuotes[closer] == "'" || closer == "'"
            var index = open + 1
            while index < characters.count, !characters[index].isNewline, !(single && characters[index].isWhitespace) {
                if characters[index] == closer {
                    let isClosing = index > open + 1 && !characters[open + 1].isWhitespace && !characters[index - 1].isWhitespace
                        && (index + 1 == characters.count || !characters[index + 1].isLetter)
                    if isClosing { result.formUnion([open, index]) }
                    break
                }
                index += 1
            }
        }
        return result
    }

    private func convert(_ text: String, _ characters: [Character], range: Range<Int>, source: Side, anchor: Int) -> Conversion? {
        let original = Array(text)
        let kept = delimiters(in: characters, range: range)
        let kinds = characters.map { kind($0, source: source) }
        var output = original.map(String.init)
        var start = range.lowerBound
        while start < range.upperBound {
            guard !characters[start].isWhitespace else { start += 1; continue }
            var end = start
            while end < range.upperBound, !characters[end].isWhitespace { end += 1 }
            let cased = characters[start..<end].filter { $0.isUppercase || $0.isLowercase }
            // Caps Lock leaves the symbol layer alone, so ПОДЪЕЗД is typed as GJL]TPL.
            let capsWord = cased.count > 1 && cased.allSatisfy(\.isUppercase)
            for index in start..<end where kinds[index] != .other && !kept.contains(index) {
                if kinds[index] == .neutral, !(start..<end).contains(anchor) || kinds[start..<end].contains(.other) {
                    // Symbols follow the nearest letters, in the word or around it.
                    let inWord = [kinds[start..<index].last { $0 != .neutral }, kinds[index..<end].first { $0 != .neutral }].compactMap { $0 }
                    let nearest = inWord.isEmpty
                        ? [kinds[..<start].last { $0 != .neutral }, kinds[end...].first { $0 != .neutral }].compactMap { $0 } : inWord
                    if nearest.contains(.other) { continue }
                }
                let character = characters[index]
                guard var value = mapped(character, source: source) else { continue }
                if capsWord {
                    if !character.isLetter && value.isLetter { value = value.uppercase }
                    else if character.isLetter && !value.isLetter { value = mapped(character.lowercase, source: source) ?? value }
                }
                output[index] = String(value)
            }
            start = end
        }
        // Touch as little text as possible.
        guard let from = range.first(where: { output[$0] != String(original[$0]) }),
              let to = range.last(where: { output[$0] != String(original[$0]) }) else { return nil }
        return Conversion(range: from..<(to + 1), original: String(original[from...to]), replacement: output[from...to].joined(),
                          sourceID: source.id, targetID: other(source).id)
    }
}
