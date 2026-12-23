# TextSwitcher

A fully local macOS menu bar app that fixes text typed in the wrong keyboard layout: `Руддщ Цщкдв!` → `Hello World!`.

<img src="docs/settings.png" alt="TextSwitcher settings" width="560">

- Tap **Shift** to convert selected text or, with no selection, the text at the cursor. Trigger again to undo.
- Shift used for typing or selecting text does not trigger conversion. You can also assign a different shortcut.
- The word at the cursor decides which alphabet was mistyped. Choose in the settings how much is converted:
  - **Last word**;
  - **Back to the other alphabet** (default): `Привет ghbdtn vbh` → `Привет привет мир`;
  - **Entire field, one alphabet**: all text of that alphabet, leaving the other one alone.
- The input language switches along with the text. This can be turned off.
- Choose any two keyboard layouts enabled in macOS. Mappings come from the actual system layouts, including alternative and custom layouts.
- Every character is converted key for key, including letters on punctuation keys: `'nj j,]tv` → `это объем`. Quotes and brackets enclosing text stay. When both layouts share letters, the active system layout determines the direction.
- Optional launch at login. No accounts, analytics, network requests, or external dependencies.
- Interface follows macOS language preferences: English, Russian, Ukrainian, German, French, Spanish, Italian, Portuguese, Polish, Japanese, Korean, and Simplified or Traditional Chinese. English is the fallback.

## Download

Download **TextSwitcher-1.4.0-universal.zip** from the [latest release](https://github.com/Vivoxti/TextSwitcher/releases/latest). Requires **macOS 13+**, on Apple Silicon or Intel.

1. Unzip and move **TextSwitcher.app** to **Applications**.
2. Open the app. This release is signed ad hoc and is not notarized by Apple. If macOS blocks it, go to **System Settings → Privacy & Security → Open Anyway**, then open it again. See [Apple's instructions](https://support.apple.com/en-us/102445).
3. Enable TextSwitcher in **System Settings → Privacy & Security → Accessibility**.

Use the menu bar icon to choose two system keyboard layouts and enable launch at login if desired.

## Build & run

Requires **macOS 13+** and the Swift 6 toolchain (Xcode Command Line Tools).

```sh
swift test
zsh scripts/build.sh
mkdir -p ~/Applications
ditto dist/TextSwitcher.app ~/Applications/TextSwitcher.app
open ~/Applications/TextSwitcher.app
```

For a universal build supporting both Apple Silicon and Intel, run `zsh scripts/build.sh --universal`.

Allow TextSwitcher in **System Settings → Privacy & Security → Accessibility**. Settings are available from its menu bar icon.

### Supported fields

- Fields exposed to Accessibility: native apps, browsers, Electron apps, and panels such as Spotlight.
- Fields that are not exposed: the app fixes what you typed since the cursor was last moved. It selects that text, copies it to make sure it is the expected one, and only then replaces it.
- Terminals: only text typed since the last Return, click or cursor movement can be fixed.
- Code editors (VS Code, Cursor, JetBrains IDEs, Sublime Text): recently typed text, the current line, or a selection.
- Password fields are never touched.

To support the last three groups, the app keeps up to 1,000 recently typed characters in memory. They are never saved or sent anywhere, and are cleared on Return, Tab, clicks, cursor movement, shortcuts and switching apps. macOS does not deliver typing in password fields that use secure input.

The app temporarily uses and restores the clipboard. Its temporary writes are restricted to the current Mac and marked as transient and concealed for compatible clipboard managers. Clipboard access is shared with other local apps; fallback copying in custom editors is controlled by that editor and may still be captured or synced. Rich text formatting may change, and some custom editors may not be supported. Builds enable Hardened Runtime and are signed ad hoc; rebuilding may require granting Accessibility access again.

Composition-based input methods, such as Chinese and Japanese IMEs, are not supported. Conversion uses ordinary, Shift, and Caps Lock keys; Option-only characters and dead-key compositions are left unchanged.
