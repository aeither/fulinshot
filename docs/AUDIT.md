# FulinShot audit (2026-12-14, fork point)

68k lines of app Swift, 17k lines of tests. Upstream code quality is high: careful comments,
lenient decoding, atomic saves. The debt is mostly **size and scope**, not sloppiness.

## Done at fork
- Xcode project replaced by SwiftPM + `scripts/build.sh`, which builds with the Command Line Tools only.
- Rebranded to FulinShot (`com.fulinlabs.fulinshot`, `fulinshot://`, `.fulinshot`).
- Removed Sparkle auto-update, appcasts, the Offline build variant, release CI, website and marketing assets.
- Minimum macOS raised 12.3 → 26: ~50 availability branches and the legacy code behind them deleted.
- Fixed two expressions the type checker rejected, the `main.swift` isolation hack and some dead code.

## Open debt, by priority

### 1. Tests don't run (high)
95 XCTest files, but the Command Line Tools only ship Swift Testing. Options:
- (a) Mechanically convert to Swift Testing (`XCTAssertEqual` → `#expect(a == b)`, classes → `@Suite`).
  Doable with a script plus fixes; the suites that matter most are persistence, history and scroll stitching.
- (b) Delete the suites for features we drop (see 3) and convert the rest.

### 2. God files (medium, fix when touched)
| File | Lines |
|---|---|
| `UI/Overlay/OverlayView.swift` | 11,142 |
| `AppDelegate.swift` | 3,908 |
| `UI/Windows/SettingsWindowController.swift` | 3,850 |
| `Model/Annotation.swift` | 2,595 |
| `UI/Toolbar/ToolOptionsRowView.swift` | 2,075 |

Split these along the existing `OverlayView+Feature.swift` pattern whenever a change lands there. Don't do a
big-bang refactor.

### 3. Features that may not be worth carrying (the user decides)
| Area | ~Lines | Notes |
|---|---|---|
| Video "Studio" editor (zooms, cursor restyle, webcam, captions, keystrokes) | 10,600 | Biggest single chunk. Plain recording + trim could stay. |
| Scroll capture | 2,300 | |
| Uploads (imgbb, Google Drive, S3) | 1,300 | Drive uses **upstream's Google OAuth client ID**; replace or remove. |
| Translation | 500 | Google path calls the unofficial `translate.googleapis.com/translate_a/single`. |
| 40 UI languages | 2.3 MB | Could keep only `en` (+ `it`). |

### 4. Deprecations surfaced by the macOS 26 target (medium)
~70 warnings, mostly synchronous `AVAsset` property access (`tracks`, `duration`, `naturalSize`…) that should
become `try await load(...)`, plus `AVMutableVideoComposition` → `AVVideoComposition.Configuration` and
`AVAssetExportSession.export()` → `export(to:as:)`. Almost all of these are in the video editor, so this
depends on decision 3.

### 5. Concurrency warnings (low, quick)
- `AppDelegate` delay/recording `Timer` closures touch main-actor state from `@Sendable` closures.
  Wrap the bodies in `MainActor.assumeIsolated`.
- Vision request captures in `OverlayWindowController` / `DetachedEditorWindowController` (remove background).

### 6. Leftover naming (low)
Internal identifiers still say `macshot` (`MacshotProjectFile`, queue labels, comments, `macshotTests` notes in
CLAUDE.md). Upstream compatibility no longer matters, so rename these opportunistically.

### 7. Identity (low)
The app icon and menu bar glyph are still macshot's. Replace them in `Resources/AppIcon.iconset` and
`Resources/Images/StatusBarIcon.svg`.
