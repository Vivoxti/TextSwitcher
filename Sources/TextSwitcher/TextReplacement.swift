import AppKit
import ApplicationServices
import Carbon
import TextSwitcherCore

enum ReplacementFailure: LocalizedError {
    case permission, noField, secureField, focusChanged, copyFailed, selectFailed, pasteFailed, unsupportedClipboard
    var errorDescription: String? {
        switch self {
        case .permission: return L10n.text(.permissionError)
        case .noField: return L10n.text(.noFieldError)
        case .secureField: return L10n.text(.secureFieldError)
        case .focusChanged: return L10n.text(.focusChangedError)
        case .copyFailed: return L10n.text(.copyFailedError)
        case .selectFailed: return L10n.text(.selectFailedError)
        case .pasteFailed: return L10n.text(.pasteFailedError)
        case .unsupportedClipboard: return L10n.text(.unsupportedClipboardError)
        }
    }
}

/// Marks the app's own key presses, so that its event monitor ignores them.
let syntheticEventMarker: Int64 = 0x54535754

private enum AppKind {
    /// Text cannot be selected with the keyboard; typed characters are erased instead.
    case terminal
    /// Code editors that draw text themselves and hide it from Accessibility.
    case editor
    case sublime
    case other
    init(_ bundleID: String) {
        let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
                         "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper", "org.tabby"]
        if terminals.contains(bundleID) || bundleID.hasPrefix("dev.warp.") { self = .terminal }
        else if bundleID.hasPrefix("com.sublimetext.") { self = .sublime }
        else if ["com.jetbrains.", "com.google.android.studio", "com.microsoft.VSCode", "com.vscodium", "com.todesktop.230313mzl4w4u92"]
            .contains(where: bundleID.hasPrefix) { self = .editor }
        else { self = .other }
    }
}

@MainActor final class TextReplacement {
    nonisolated init() {}
    /// Called with the resulting layout as soon as the converted text is sent.
    var onConverted: ((String) -> Void)?
    private enum Outcome { case done, nothing, unavailable }
    private var busy = false
    private var accessibleApps: Set<pid_t> = []
    private var history = ConversionHistory()
    private static let sublimeMetadata = NSPasteboard.PasteboardType("sublime-text-extra")
    private static let chromiumMetadata = NSPasteboard.PasteboardType("org.chromium.web-custom-data")
    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    /// Focus on these never means text entry. Shortcuts sent there could change files or data.
    private static let nonTextRoles: Set<String> = [
        kAXListRole, kAXOutlineRole, kAXTableRole, kAXBrowserRole, kAXRowRole, kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole,
        kAXPopUpButtonRole, kAXMenuButtonRole, kAXMenuRole, kAXMenuBarRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXSliderRole,
        kAXImageRole, kAXTabGroupRole, kAXToolbarRole, "AXLink"
    ]

    // MARK: Focus

    private struct Focus {
        let element: AXUIElement?
        let frontmost: pid_t
        let role: String
        @MainActor func isCurrent() -> Bool {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost else { return false }
            guard let element, let current = TextReplacement.focusedElement(frontmost: frontmost) else { return true }
            // Browsers may recreate the element of the same field while it is being edited.
            return CFEqual(current, element) || (TextReplacement.owner(of: current) == TextReplacement.owner(of: element)
                && TextReplacement.attribute(kAXRoleAttribute, from: current) as? String == role)
        }
    }
    private static func owner(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : 0
    }
    /// The system-wide focus comes first: Spotlight and similar panels accept text
    /// without becoming the frontmost application.
    private static func focusedElement(frontmost: pid_t) -> AXUIElement? {
        for root in [AXUIElementCreateSystemWide(), AXUIElementCreateApplication(frontmost)] {
            AXUIElementSetMessagingTimeout(root, 1)
            if let value = attribute(kAXFocusedUIElementAttribute, from: root), CFGetTypeID(value) == AXUIElementGetTypeID() {
                return (value as! AXUIElement)
            }
        }
        return nil
    }
    private static func attribute(_ key: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    // MARK: Accessible fields

    private func range(of element: AXUIElement) -> NSRange? {
        guard let value = Self.attribute(kAXSelectedTextRangeAttribute, from: element), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
    private func text(of element: AXUIElement) -> String? {
        if let value = Self.attribute(kAXValueAttribute, from: element) as? String { return value }
        guard let count = Self.attribute(kAXNumberOfCharactersAttribute, from: element) as? Int, count > 0 else { return nil }
        var range = CFRange(location: 0, length: count)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value) == .success else { return nil }
        return value as? String
    }
    @discardableResult private func select(_ range: NSRange, in element: AXUIElement) -> Bool {
        var range = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }
    /// Selects and waits for the app to confirm it, as some accept the request and ignore it.
    private func selectVerified(_ range: NSRange, expecting text: String, in element: AXUIElement) async throws -> Bool {
        guard select(range, in: element) else { return false }
        for _ in 0..<15 {
            if self.range(of: element) == range {
                guard let selected = Self.attribute(kAXSelectedTextAttribute, from: element) as? String else { return true }
                if selected == text { return true }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    // MARK: Keyboard

    private enum Key {
        static let left: CGKeyCode = 123, right: CGKeyCode = 124, delete: CGKeyCode = 51
    }
    private func press(_ code: CGKeyCode, _ flags: CGEventFlags = [], count: Int = 1, focus: Focus) async throws {
        guard !IsSecureEventInputEnabled() else { throw ReplacementFailure.secureField }
        guard focus.isCurrent() else { throw ReplacementFailure.focusChanged }
        let isArrow = code == Key.left || code == Key.right
        for index in 0..<count {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: down) else { throw ReplacementFailure.pasteFailed }
                event.flags = isArrow ? flags.union([.maskNumericPad, .maskSecondaryFn]) : flags
                event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                // The normal event route is required by custom editors and Electron.
                event.post(tap: .cghidEventTap)
            }
            // Slow apps drop key presses arriving in one burst.
            if count > 1 { try await Task.sleep(nanoseconds: index % 16 == 15 ? 8_000_000 : 1_000_000) }
        }
    }
    private func command(_ character: Character, focus: Focus) async throws {
        let qwerty: [Character: CGKeyCode] = ["a": 0, "c": 8, "v": 9, "u": 32]
        try await press(SystemLayouts.commandKeyCode(for: character) ?? qwerty[character]!, .maskCommand, focus: focus)
    }

    // MARK: Clipboard

    /// Borrows the clipboard and gives the previous contents back.
    @MainActor private final class Clipboard {
        let pasteboard = NSPasteboard.general
        private var saved: [[(NSPasteboard.PasteboardType, Data)]]?
        private var ownedCount: Int?
        var isOurs: Bool { ownedCount == nil || pasteboard.changeCount == ownedCount }
        func borrow() {
            guard saved == nil else { return }
            saved = (pasteboard.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
        }
        func own() { ownedCount = pasteboard.changeCount }
        func restore() {
            guard let saved, ownedCount != nil, isOurs else { return }
            // Do not re-advertise the saved clipboard to other devices.
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            let items = saved.map { representations -> NSPasteboardItem in
                let item = NSPasteboardItem()
                representations.forEach { item.setData($0.1, forType: $0.0) }
                ClipboardPrivacy.markTemporary(item)
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
    }
    private func copy(focus: Focus, clipboard: Clipboard) async throws -> String? {
        clipboard.borrow()
        guard clipboard.isOurs else { throw ReplacementFailure.focusChanged }
        clipboard.pasteboard.clearContents()
        clipboard.own()
        let count = clipboard.pasteboard.changeCount
        try await command("c", focus: focus)
        for _ in 0..<25 {
            try await Task.sleep(nanoseconds: 20_000_000)
            guard focus.isCurrent() else { throw ReplacementFailure.focusChanged }
            guard clipboard.pasteboard.changeCount != count else { continue }
            clipboard.own()
            // Copied files or objects are not text.
            if clipboard.pasteboard.types?.contains(.fileURL) == true { throw ReplacementFailure.noField }
            if let text = clipboard.pasteboard.string(forType: .string) { return text }
        }
        return nil
    }
    private func paste(_ text: String, targetID: String, focus: Focus, clipboard: Clipboard) async throws {
        clipboard.borrow()
        guard clipboard.isOurs else { throw ReplacementFailure.focusChanged }
        let written = ClipboardPrivacy.writeTemporaryText(text, to: clipboard.pasteboard)
        clipboard.own()
        guard written else { throw ReplacementFailure.pasteFailed }
        try await command("v", focus: focus)
        try await Task.sleep(nanoseconds: 40_000_000)
        onConverted?(targetID)
    }

    // MARK: Replacement

    /// Returns false if there was nothing to convert.
    @discardableResult func replace(converter: LayoutConverter, scope: ConversionScope, typed: TypingBuffer) async throws -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        guard AXIsProcessTrusted() else { throw ReplacementFailure.permission }
        guard !IsSecureEventInputEnabled() else { throw ReplacementFailure.secureField }
        guard let app = NSWorkspace.shared.frontmostApplication else { throw ReplacementFailure.noField }
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        for _ in 0..<100 where !CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { throw ReplacementFailure.focusChanged }

        let pid = app.processIdentifier
        var kind = AppKind(app.bundleIdentifier ?? "")
        // Electron exposes its fields only after assistive technology requests it.
        // Code editors are left alone: they would switch to a screen reader mode.
        if kind == .other, !accessibleApps.contains(pid) {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 1)
            let enabled = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            accessibleApps.insert(pid)
            if enabled == .success { try await Task.sleep(nanoseconds: 150_000_000) }
        }
        let element = Self.focusedElement(frontmost: pid)
        let role = element.flatMap { Self.attribute(kAXRoleAttribute, from: $0) as? String } ?? ""
        if let element {
            let owner = Self.owner(of: element)
            if owner == ProcessInfo.processInfo.processIdentifier { throw ReplacementFailure.noField }
            if owner != pid { kind = AppKind(NSRunningApplication(processIdentifier: owner)?.bundleIdentifier ?? "") }
            if Self.attribute(kAXSubroleAttribute, from: element) as? String == kAXSecureTextFieldSubrole { throw ReplacementFailure.secureField }
            if Self.nonTextRoles.contains(role) { throw ReplacementFailure.noField }
        }
        let focus = Focus(element: element, frontmost: pid, role: role)
        let clipboard = Clipboard()
        defer { clipboard.restore() }

        typealias Attempt = () async throws -> Outcome
        let accessible: Attempt = { try await self.replaceAccessible(converter, scope, typed, focus, clipboard) }
        let recent: Attempt = { try await self.replaceTyped(converter, scope, typed, kind, focus, clipboard) }
        let copied: Attempt = { try await self.replaceCopied(converter, scope, kind, focus, clipboard) }
        let attempts: [Attempt]
        if kind == .terminal { attempts = [recent] }
        else if scope == .wholeText { attempts = [accessible, copied, recent] }
        else if let element, !matches(typed, element) { attempts = [recent, accessible, copied] }
        else { attempts = [accessible, recent, copied] }

        var recognized = kind == .terminal
        var failure: Error?
        for attempt in attempts {
            do {
                switch try await attempt() {
                case .done:
                    // Clipboard contents must outlive the paste in slow apps.
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    return true
                case .nothing: recognized = true
                case .unavailable: break
                }
            } catch ReplacementFailure.selectFailed { failure = ReplacementFailure.selectFailed }
        }
        if let failure { throw failure }
        if !recognized { throw ReplacementFailure.noField }
        return false
    }

    /// Whether the field really shows what was just typed. Some apps, such as
    /// Google Docs, give focus to a hidden field instead of the document.
    private func matches(_ typed: TypingBuffer, _ element: AXUIElement) -> Bool {
        let tail = typed.text.suffix(2)
        guard !tail.isEmpty else { return true }
        guard let text = text(of: element), let range = range(of: element) else { return false }
        let content = text as NSString
        guard range.location <= content.length else { return false }
        return LayoutConverter.isSameTyping(String(content.substring(to: range.location).suffix(tail.count)), String(tail))
    }

    /// Reads and selects the text through Accessibility.
    private func replaceAccessible(_ converter: LayoutConverter, _ scope: ConversionScope, _ typed: TypingBuffer,
                                   _ focus: Focus, _ clipboard: Clipboard) async throws -> Outcome {
        guard let element = focus.element, let selection = range(of: element) else { return .unavailable }
        if !Self.textRoles.contains(focus.role) {
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else { return .unavailable }
        }
        let value = self.text(of: element)
        // A selection right after typing is an inline completion, as in address bars.
        let isCompletion = selection.length > 0 && !typed.isEmpty && matches(typed, element)
        if selection.length > 0 && !isCompletion {
            var selected = Self.attribute(kAXSelectedTextAttribute, from: element) as? String ?? ""
            if selected.isEmpty, let value, NSMaxRange(selection) <= (value as NSString).length { selected = (value as NSString).substring(with: selection) }
            if selected.isEmpty { selected = try await copy(focus: focus, clipboard: clipboard) ?? "" }
            guard !selected.isEmpty else { throw ReplacementFailure.copyFailed }
            guard let conversion = converter.conversion(ofSelection: selected) else { return .nothing }
            guard range(of: element) == selection else { throw ReplacementFailure.focusChanged }
            try await paste(conversion.applied(to: selected), targetID: conversion.targetID, focus: focus, clipboard: clipboard)
            if let value, let start = offset(selection.location, in: value), (value as NSString).substring(from: selection.location).hasPrefix(selected) {
                let range = (start + conversion.range.lowerBound)..<(start + conversion.range.upperBound)
                history.record(Conversion(range: range, original: conversion.original, replacement: conversion.replacement,
                                          sourceID: conversion.sourceID, targetID: conversion.targetID), in: value)
            }
            typed.reset()
            return .done
        }

        guard let fullText = value else { return .unavailable }
        let content = fullText as NSString
        guard NSMaxRange(selection) <= content.length else { return .unavailable }
        let text = isCompletion ? content.substring(to: selection.location) : fullText
        guard let cursor = offset(selection.location, in: text) else { return .unavailable }
        guard let conversion = history.undo(for: text) ?? converter.conversion(in: text, cursor: cursor, scope: scope) else {
            return text.isEmpty ? .unavailable : .nothing
        }
        let characters = Array(text)
        let start = String(characters[..<conversion.range.lowerBound]).utf16.count
        var original = conversion.original
        var replacement = conversion.replacement
        if isCompletion {
            let rest = String(characters[conversion.range.upperBound...])
            original += rest + content.substring(with: selection)
            replacement += rest
        }
        let target = NSRange(location: start, length: original.utf16.count)
        if try await selectVerified(target, expecting: original, in: element) {
            try await paste(replacement, targetID: conversion.targetID, focus: focus, clipboard: clipboard)
            if !isCompletion, NSMaxRange(target) != selection.location {
                // Put the cursor back where it was relative to the text around it.
                let shift = replacement.utf16.count - original.utf16.count
                let inside = selection.location > target.location && selection.location < NSMaxRange(target)
                let end = target.location + replacement.utf16.count
                let position = selection.location <= target.location ? selection.location : inside ? min(selection.location, end) : selection.location + shift
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    if range(of: element) == NSRange(location: end, length: 0) { break }
                }
                if focus.isCurrent() { select(NSRange(location: position, length: 0), in: element) }
            }
        } else {
            select(selection, in: element)
            // Without a working selection, only text right before the cursor can be reached.
            guard !isCompletion, conversion.range.upperBound <= cursor else { throw ReplacementFailure.selectFailed }
            let tail = String(characters[conversion.range.lowerBound..<cursor])
            let rest = String(characters[conversion.range.upperBound..<cursor])
            guard try await selectBackward(tail, focus: focus, clipboard: clipboard) else { throw ReplacementFailure.selectFailed }
            try await paste(conversion.replacement + rest, targetID: conversion.targetID, focus: focus, clipboard: clipboard)
        }
        history.record(conversion, in: text)
        typed.reset()
        return .done
    }
    private func offset(_ location: Int, in text: String) -> Int? {
        guard let index = Range(NSRange(location: 0, length: location), in: text)?.upperBound else { return nil }
        return text.distance(from: text.startIndex, to: index)
    }

    /// Replaces what was typed since the cursor was last moved, in any app.
    private func replaceTyped(_ converter: LayoutConverter, _ scope: ConversionScope, _ typed: TypingBuffer,
                              _ kind: AppKind, _ focus: Focus, _ clipboard: Clipboard) async throws -> Outcome {
        guard !typed.isEmpty else { return .unavailable }
        let text = typed.text
        guard let conversion = history.undo(for: text) ?? converter.conversion(in: text, cursor: text.count, scope: scope) else { return .nothing }
        let characters = Array(text)
        let tail = String(characters[conversion.range.lowerBound...])
        let rest = String(characters[conversion.range.upperBound...])
        if kind == .other {
            guard try await selectBackward(tail, focus: focus, clipboard: clipboard) else {
                typed.reset()
                throw ReplacementFailure.selectFailed
            }
        } else {
            // The built-in terminals of code editors have no keyboard selection either.
            try await press(Key.delete, count: tail.count, focus: focus)
        }
        try await paste(conversion.replacement + rest, targetID: conversion.targetID, focus: focus, clipboard: clipboard)
        history.record(conversion, in: text)
        typed.replace(with: conversion.applied(to: text))
        return .done
    }

    /// Selects the text before the cursor with the keyboard and copies it to make
    /// sure it is the expected one: nothing is ever replaced blindly.
    private func selectBackward(_ text: String, focus: Focus, clipboard: Clipboard) async throws -> Bool {
        try await press(Key.left, .maskShift, count: text.count, focus: focus)
        try await Task.sleep(nanoseconds: 30_000_000)
        let copied = try await copy(focus: focus, clipboard: clipboard)
        if let copied, LayoutConverter.isSameTyping(copied, text) { return true }
        if copied != nil { try await press(Key.right, focus: focus) }
        return false
    }

    /// Reads existing text by copying it, in editors known to handle this well.
    private func replaceCopied(_ converter: LayoutConverter, _ scope: ConversionScope, _ kind: AppKind,
                               _ focus: Focus, _ clipboard: Clipboard) async throws -> Outcome {
        let isTextField = Self.textRoles.contains(focus.role)
        guard kind == .editor || kind == .sublime || (isTextField && focus.element.flatMap { range(of: $0) } == nil) else { return .unavailable }
        if let selected = try await copy(focus: focus, clipboard: clipboard), !selected.isEmpty,
           try !isLineCopy(selected, kind: kind, pasteboard: clipboard.pasteboard) {
            guard let conversion = converter.conversion(ofSelection: selected) else { return .nothing }
            try await paste(conversion.applied(to: selected), targetID: conversion.targetID, focus: focus, clipboard: clipboard)
            return .done
        }
        func copyExtended() async throws -> String {
            try await Task.sleep(nanoseconds: 60_000_000)
            guard let text = try await copy(focus: focus, clipboard: clipboard), !text.isEmpty,
                  try !isLineCopy(text, kind: kind, pasteboard: clipboard.pasteboard) else { return "" }
            return text
        }
        // Whole files are too much to rewrite in an IDE; its current line is used.
        if scope == .wholeText && kind != .editor {
            try await command("a", focus: focus)
            let text = try await copyExtended()
            guard !text.isEmpty else { return .nothing }
            guard let conversion = history.undo(for: text) ?? converter.conversion(in: text, cursor: text.count, scope: scope) else {
                // Sublime's soft undo restores the previous cursor position.
                if kind == .sublime { try await command("u", focus: focus) } else { try await press(Key.right, focus: focus) }
                return .nothing
            }
            try await paste(conversion.applied(to: text), targetID: conversion.targetID, focus: focus, clipboard: clipboard)
            history.record(conversion, in: text)
            return .done
        }
        // Read the line on both sides of the cursor, returning to it each time.
        try await press(Key.left, [.maskShift, .maskCommand], focus: focus)
        let before = try await copyExtended()
        if !before.isEmpty { try await press(Key.right, focus: focus) }
        try await press(Key.right, [.maskShift, .maskCommand], focus: focus)
        let after = try await copyExtended()
        if !after.isEmpty { try await press(Key.left, focus: focus) }
        let line = before + after
        let cursor = before.count
        guard let conversion = history.undo(for: line) ?? converter.conversion(in: line, cursor: cursor, scope: scope) else { return .nothing }
        let end = conversion.range.upperBound
        if end > cursor { try await press(Key.right, count: end - cursor, focus: focus) }
        else if end < cursor { try await press(Key.left, count: cursor - end, focus: focus) }
        guard try await selectBackward(conversion.original, focus: focus, clipboard: clipboard) else { throw ReplacementFailure.selectFailed }
        try await paste(conversion.replacement, targetID: conversion.targetID, focus: focus, clipboard: clipboard)
        let shift = end - cursor
        if shift < 0 { try await press(Key.right, count: -shift, focus: focus) }
        else if shift > 0 { try await press(Key.left, count: shift, focus: focus) }
        history.record(conversion, in: line)
        return .done
    }
    /// With no selection, code editors copy the current line instead.
    private func isLineCopy(_ text: String, kind: AppKind, pasteboard: NSPasteboard) throws -> Bool {
        if kind == .sublime {
            switch SublimeCopyKind(metadata: pasteboard.data(forType: Self.sublimeMetadata)) {
            case .currentLine: return true
            case .selection: return false
            case .unsupported: throw ReplacementFailure.unsupportedClipboard
            }
        }
        guard kind == .editor else { return false }
        if let metadata = pasteboard.data(forType: Self.chromiumMetadata),
           let json = "\"isFromEmptySelection\":".data(using: .utf16LittleEndian), let key = metadata.range(of: json) {
            return metadata[key.upperBound...].starts(with: "true".data(using: .utf16LittleEndian)!)
        }
        return text.hasSuffix("\n") && !text.dropLast().contains("\n")
    }
}
