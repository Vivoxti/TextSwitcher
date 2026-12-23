import AppKit
import Carbon
import ApplicationServices
import TextSwitcherCore

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    static let shift = Shortcut(keyCode: 56, modifiers: 0)
    var isShift: Bool { keyCode == 56 && modifiers == 0 }
    var display: String {
        if isShift { return "⇧ Shift" }
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        let label: String
        switch keyCode {
        case 49: label = L10n.text(.keySpace)
        case 65: label = L10n.text(.keyDecimal)
        case 115: label = L10n.text(.keyHome)
        case 119: label = L10n.text(.keyEnd)
        case 116: label = L10n.text(.keyPageUp)
        case 121: label = L10n.text(.keyPageDown)
        default: label = Self.keyNames[keyCode] ?? "\(L10n.text(.keyUnknown)) \(keyCode)"
        }
        return text + label
    }
    static let keyNames: [UInt32: String] = [
        0:"A",1:"S",2:"D",3:"F",4:"H",5:"G",6:"Z",7:"X",8:"C",9:"V",11:"B",
        12:"Q",13:"W",14:"E",15:"R",16:"Y",17:"T",18:"1",19:"2",20:"3",21:"4",22:"6",23:"5",
        24:"=",25:"9",26:"7",27:"−",28:"8",29:"0",30:"]",31:"O",32:"U",33:"[",34:"I",35:"P",
        36:"↩",37:"L",38:"J",39:"′",40:"K",41:";",42:"\\",43:",",44:"/",45:"N",46:"M",47:".",
        48:"⇥",49:"Space",50:"`",51:"⌫",65:"Decimal",67:"×",69:"+",75:"÷",76:"Enter",78:"−",
        82:"0",83:"1",84:"2",85:"3",86:"4",87:"5",88:"6",89:"7",91:"8",92:"9",
        122:"F1",120:"F2",99:"F3",118:"F4",96:"F5",97:"F6",98:"F7",100:"F8",101:"F9",109:"F10",103:"F11",111:"F12",
        105:"F13",107:"F14",113:"F15",106:"F16",64:"F17",79:"F18",80:"F19",90:"F20",
        115:"Home",116:"Page Up",117:"⌦",119:"End",121:"Page Down",123:"←",124:"→",125:"↓",126:"↑"
    ]
    static func from(_ event: NSEvent) -> Shortcut? {
        let flags = event.modifierFlags
        // Require a modifier for ordinary keys, preventing accidental typing interception.
        let functionKeys: Set<UInt16> = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
        guard flags.contains(.command) || flags.contains(.control) || flags.contains(.option) || functionKeys.contains(event.keyCode) else { return nil }
        guard keyNames[UInt32(event.keyCode)] != nil else { return nil }
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        return Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods)
    }
}

final class HotkeyManager {
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var shortcuts: [UInt32: Shortcut] = [:]
    private var handler: EventHandlerRef?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var shiftDetector = ShiftTapDetector()
    private var activationObserver: NSObjectProtocol?
    /// What was typed since the cursor was last placed; see TypingBuffer.
    let typed = TypingBuffer()
    var onPress: ((UInt32) -> Void)?
    init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.typed.reset() }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if result == noErr { Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue().onPress?(id.id) }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    func register(_ shortcut: Shortcut, id: UInt32) -> Bool {
        if shortcuts[id] == shortcut, refs[id] != nil { return true }
        let previous = shortcuts[id]
        if let old = refs.removeValue(forKey: id) { UnregisterEventHotKey(old) }
        shortcuts.removeValue(forKey: id)
        shiftDetector.cancel()
        // Creation fails until Accessibility is granted. The permission poll in
        // the app retries it once access is available.
        let monitoring = startMonitor()
        if shortcut.isShift {
            shortcuts[id] = shortcut
            return !AXIsProcessTrusted() || monitoring
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, EventHotKeyID(signature: 0x54535754, id: id), GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            if let previous { _ = register(previous, id: id) }
            return false
        }
        refs[id] = ref
        shortcuts[id] = shortcut
        return true
    }
    func retryMonitor() {
        if !shortcuts.isEmpty, tap == nil, AXIsProcessTrusted() { _ = startMonitor() }
    }
    private func track(_ event: CGEvent) {
        let flags = event.flags
        let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        var modifiers: UInt32 = 0
        if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        if shortcuts.values.contains(Shortcut(keyCode: code, modifiers: modifiers)) { return }
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { typed.reset(); return }
        if code == 51 {
            if flags.contains(.maskAlternate) { typed.reset() } else { typed.deleteBackward() }
            return
        }
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: characters.count, actualStringLength: &length, unicodeString: &characters)
        typed.type(String(utf16CodeUnits: characters, count: min(length, characters.count)))
    }
    private func startMonitor() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, data in
            guard let data else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(data).takeUnretainedValue()
            if event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker { return Unmanaged.passUnretained(event) }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                manager.shiftDetector.cancel()
                manager.typed.reset()
                if let tap = manager.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            } else if type == .flagsChanged {
                let flags = event.flags
                let trigger = manager.shiftDetector.flagsChanged(
                    keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                    shift: flags.contains(.maskShift),
                    otherModifiers: !flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty,
                    time: ProcessInfo.processInfo.systemUptime)
                if trigger, manager.shortcuts.values.contains(where: \.isShift) { DispatchQueue.main.async { manager.onPress?(1) } }
            } else {
                manager.shiftDetector.cancel()
                if type == .keyDown { manager.track(event) } else if type != .scrollWheel { manager.typed.reset() }
            }
            // Pass every event through: Shift continues to work normally everywhere.
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
    private func stopMonitor() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil; tap = nil; shiftDetector.cancel(); typed.reset()
    }
    func suspend() { refs.values.forEach { UnregisterEventHotKey($0) }; refs.removeAll(); shortcuts.removeAll(); stopMonitor() }
    deinit { suspend(); if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }; if let handler { RemoveEventHandler(handler) } }
}
