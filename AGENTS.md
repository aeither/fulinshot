# FulinShot

Personal macOS capture tool (GPL-3.0). Detached from its upstream (macshot), no upstream sync;
keep LICENSE intact. Native macOS screenshot / annotation / recording menu-bar app. Swift + AppKit.

## Build & run (no Xcode required)

- `scripts/build.sh` — SwiftPM release build → `build/FulinShot.app`, signed.
- `scripts/build.sh --install` — also replaces `/Applications/FulinShot.app` and launches it.
- `swift build` — fast compile check only (debug).
- Signing: self-signed **"FulinShot Local Signing"** identity in the login keychain. Keep using it, or macOS
  resets Screen Recording / Accessibility permissions after every rebuild.
- Version lives in `VERSION`; build number is a timestamp.

## Layout

- Minimum macOS 26 (no `#available` checks for older systems). `CGWindowListCreateImage` is called through
  `Capture/LegacyWindowCapture.swift` because the SDK hides it from macOS 15+ targets.

- `Package.swift` — targets: `FulinShot` (app, default actor isolation = MainActor, Swift 5 mode),
  `OCRService` (the `fulinshotOCR.xpc` helper), `OCRShared` (code used by both; declarations are `package`-access
  and re-exported into the app by `Sources/FulinShot/Exports.swift`), `FulinShotTests`.
- `Resources/` — `Info.plist` (base keys are added by `scripts/build.sh`), entitlements, `*.lproj` strings,
  `Images/` (loaded with `NSImage(named:)`), `AppIcon.iconset`. No asset catalog (actool needs full Xcode).
- Bundle ID `com.fulinlabs.fulinshot`, URL scheme `fulinshot://`, project file extension `.fulinshot`.
  Internal type names still say `Macshot…` (e.g. `MacshotProjectFile`); fine to rename when touched.

## Opinionated defaults (owner preference: simplicity over customization)

- The owner changes behavior by asking an AI to edit code, not via toggles. Don't add settings.
- Settings is one page (`UI/Windows/SettingsWindowController.swift`): 3 shortcuts (capture ⌘⇧X, record ⌘⇧R,
  OCR ⌘⇧T — `HotkeyManager.activeSlots`; other slots are never registered), screenshot/recording folders,
  launch at login. Everything else is the code default for its UserDefaults key.
- Menu bar dropdown: Capture Area, Capture OCR, Record Area, Recent Captures, Settings, Quit.
- OCR languages: `VisionOCR.recognitionLanguageIdentifiers` (zh-Hans, zh-Hant, vi, en). Translate: Apple on-device
  (`TranslationService`), non-English → English, English → Simplified Chinese; Google fallback if a pack is missing.
- OCR must never make the owner wait: quick answer first, accurate text swapped in after.
- Never accept the Latin-only fast OCR fallback when zh/vi are in the language list (mixed screens).
- Lean annotate toolbar: select, pencil, arrow, rect, ellipse, text, number, censor, stamp, eyedropper.
  Hidden: line, marker, highlight/spotlight, loupe, measure, invert colors, Share.
- Popovers are a reused borderless panel (`PopoverHelper`), not NSPopover — prewarmed ~1.5s after launch.
- Removed features (don't reintroduce): uploads, scroll capture, screenshot Beautify, Sparkle, Offline variant.

## Tests

`Tests/FulinShotTests` are upstream XCTest suites and need full Xcode (CLT has neither XCTest nor the
Swift Testing module). OCR/path smoke that runs on this Mac:

```bash
swift run OCRSharedSmoke
```

`OCRSharedSmoke` covers language list, small-crop 2× pack upscale, QR URL parsing, character-box union.
OCR prep: crops with longest side < 720px are upscaled 2× in `OCRServicePixels.pack`; larger images unchanged.

## Read when it applies

The app is a menu-bar agent with no main window: hotkey or menu click → screen capture → fullscreen overlay →
selection → annotation → output.

| Working on | Read |
| --- | --- |
| Finding a file, or the overlay, editor, toolbar, annotation model, video editor, undo, threading, UserDefaults keys | the matching section of [docs/architecture.md](docs/architecture.md) |
| Coordinates or image-to-pixel mapping in the overlay or editor | "Overlay vs Editor coordinate rules" in [docs/architecture.md](docs/architecture.md) |
| A new `Annotation` property, anything `Codable` on disk, history, clipboard, saving, filenames, recording, export, OCR, keyboard shortcuts, light/dark chrome, window focus | the matching bullet in [docs/conventions.md](docs/conventions.md) |
