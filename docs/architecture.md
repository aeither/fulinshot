# FulinShot architecture

Detail behind [AGENTS.md](../AGENTS.md). Read the section you need. Paths are relative to the repo root.

Menu bar agent app. No main window. Global hotkey (Cmd+Shift+X) or menu bar click triggers screen capture → fullscreen overlay → selection → annotation → output.

### File Structure

```
Sources/FulinShot/
├── main.swift                          # App entry point
├── AppDelegate.swift                   # App lifecycle, status bar, hotkey, capture orchestration
│
├── Model/
│   ├── Annotation.swift                # Data model + drawing for all annotation types
│   ├── MeasureCalibration.swift        # Measure scale (mm/cm/m/in/ft), length parser + formatter
│   └── LenientDecoding.swift           # Backward/forward-compatible Codable helpers
│
├── Capture/
│   ├── ScreenCaptureManager.swift      # Multi-screen capture via ScreenCaptureKit (async/await)
│   ├── RecordingEngine.swift           # Screen recording to durable MP4 originals
│   ├── GIFExporter.swift              # Edited timeline → timestamped GIF frames
│   ├── GIFEncoder.swift               # Bounded-memory streaming GIF writer
│   ├── CursorTelemetry.swift          # Pointer/click/key data file format + media-clock view (CursorRecording)
│   ├── CursorTelemetryRecorder.swift  # Samples the pointer during a take (no permissions needed)
│   ├── CursorMotion.swift             # Spring smoothing, idle/typing hiding, click timing
│   ├── VideoSceneGeometry.swift       # Canvas/frame layout, camera path (zooms), auto-zoom planner
│   ├── VideoSceneRenderer.swift       # Per-frame Core Image scene: frame, camera, cursor, overlays, webcam
│   ├── VideoSceneBuilder.swift        # Main-actor snapshot builder: background art, sprites
│   ├── KeystrokeTimeline.swift        # Keystroke labels + caption segmentation/SRT
│   ├── VideoCameraRecorder.swift      # Separate webcam file aligned to the screen clock
│   ├── CameraPlacementTrack.swift     # Webcam bubble moves/resizes during a take, replayed by the editor
│   └── VideoCaptionTranscriber.swift  # On-device speech → caption words
│
├── Services/
│   ├── ImageEncoder.swift              # PNG/JPEG/HEIC/WebP encoding, clipboard copy, resolution scaling
│   ├── MacshotProjectFile.swift        # .fulinshot editable project: snapshot, atomic write, lenient read
│   ├── BeautifyRenderer.swift          # Gradient backgrounds for the video editor (linear + mesh gradients); screenshots are never beautified
│   ├── AutoRedactor.swift              # PII regex detection + Vision OCR → redaction annotations
│   ├── TranslationOverlay.swift        # OCR → translate → overlay annotations
│   ├── TranslationService.swift        # Apple on-device translation, Google fallback
│   ├── VisionOCR+Routing.swift         # App-only OCR entry points: performTextRecognition → OCRServiceClient
│   ├── OCRServiceClient.swift          # Sends OCR to fulinshotOCR.xpc; timeouts, fast fallback, service replacement
│   ├── QuickOCRClient.swift            # Quick OCR (Vision revision 2) in fulinshotOCRQuick.xpc, answers first
│   ├── HotkeyManager.swift            # Global keyboard shortcut (Carbon RegisterEventHotKey)
│   ├── KeyboardShortcutMatcher.swift   # Layout-aware character matching for shortcuts
│   ├── ToolShortcutManager.swift       # Single-key overlay tool shortcuts
│   ├── EditorCommandShortcutManager.swift  # Configurable undo/redo chords
│   ├── FilenameFormatter.swift         # Filename templates ({date}, {window}, {random}, …)
│   ├── SettingsPortability.swift       # Settings export/import + the secret filter
│   ├── PresetColorPalette.swift        # User-editable preset swatch list for the color picker
│   ├── LanguageManager.swift           # Locale resolution + L("…") lookup
│   ├── RelaunchHandoff.swift           # Lets a "Restart FulinShot" replacement pass the single-instance check
│   ├── ScreenshotHistory.swift         # Local history in ~/Library/Application Support/
│   └── SaveDirectoryAccess.swift       # Security-scoped bookmark for save directory
│
│
├── UI/
│   ├── Overlay/
│   │   ├── OverlayView.swift           # Base canvas: selection, drawing, annotation rendering, input routing
│   │   ├── OverlayView+Popovers.swift  # Popover factories + auto-redact/translate action helpers
│   │   ├── OverlayView+WindowSnapping.swift    # Window detection + snap highlight drawing
│   │   ├── OverlayWindowController.swift       # One per screen: fullscreen borderless overlay window
│   │   └── ColorWheelRenderer.swift    # Radial color wheel for right-click quick color pick
│   │
│   ├── Editor/
│   │   ├── EditorView.swift            # OverlayView subclass: NSScrollView mode, no selection chrome
│   │   ├── DetachedEditorWindowController.swift  # Standalone editor window (resizable, titled)
│   │   ├── EditorTopBarView.swift      # NSView with crop, flip, zoom buttons
│   │   ├── EditorDragHandleView.swift  # Top-bar handle: drag the edited image out as a file, click to copy
│   │   ├── CenteringClipView.swift     # NSClipView subclass that centers document when smaller than clip
│   │   ├── VideoEditorWindowController(+Export).swift  # Studio video editor window, actions, exports
│   │   └── Video/                      # Editor document, playback, planner, exporter, inspector, stage, timeline
│   │
│   ├── Toolbar/
│   │   ├── ToolbarDefinitions.swift    # ToolbarButtonAction enum, ToolbarButton struct, ToolbarLayout constants
│   │   ├── ToolbarButtonView.swift     # NSView for a single toolbar button (hover, press, selection states)
│   │   ├── ToolbarStripView.swift      # NSView container for horizontal/vertical button rows
│   │   └── ToolOptionsRowView.swift    # NSView-based tool options bar (sliders, segments, text formatting)
│   │
│   ├── Tools/
│   │   ├── AnnotationToolHandler.swift # AnnotationToolHandler + AnnotationCanvas protocols, shared helpers
│   │   ├── PencilToolHandler.swift     # Freeform draw with Chaikin smoothing
│   │   ├── MarkerToolHandler.swift     # Highlighter (semi-transparent wide stroke)
│   │   ├── LineToolHandler.swift       # Straight line with 45° snap
│   │   ├── ArrowToolHandler.swift      # Arrow with styles (single, thick, double, open, tail)
│   │   ├── RectangleToolHandler.swift  # Rectangle with corner radius, fill style, line style
│   │   ├── FilledRectangleToolHandler.swift  # Opaque filled rectangle (redact)
│   │   ├── EllipseToolHandler.swift    # Ellipse with fill style
│   │   ├── PixelateToolHandler.swift   # Pixelate region
│   │   ├── LoupeToolHandler.swift      # Click-to-place 2x magnifier
│   │   ├── MeasureToolHandler.swift    # Pixel ruler with 45° snap
│   │   ├── NumberToolHandler.swift     # Auto-incrementing numbered circle
│   │   ├── StampToolHandler.swift      # Emoji/image stamp + StampEmojis data
│   │   ├── ScopedUndoTextView.swift    # NSTextView with view-owned undo history
│   │   └── TextEditingController.swift # Text tool: NSTextView lifecycle, formatting, commit, cancel
│   │
│   ├── Popover/
│   │   ├── PopoverHelper.swift         # Reused borderless panel for popovers
│   │   ├── ColorPickerView.swift       # Custom color picker: swatches, HSB gradient, opacity, custom slots, hex entry
│   │   ├── ListPickerView.swift        # Reusable list picker with checkmark selection
│   │   ├── EmojiPickerView.swift       # Emoji grid with category tabs
│   │   └── MeasureScalePopoverView.swift  # Measure tool "Set Scale" popover
│   │
│   └── Windows/
│       ├── PinWindowController.swift          # Floating always-on-top pinned screenshot
│       ├── FloatingThumbnailController.swift  # Auto-dismiss thumbnail after capture
│       ├── OCRResultController.swift          # Text recognition results window with translation
│       ├── HistoryOverlayController.swift     # Recent captures visual overlay panel
│       ├── CountdownView.swift                # Delay capture countdown display
│       └── PermissionOnboardingController.swift  # First-run permission guide
│
└── Exports.swift                       # @_exported import OCRShared

Sources/OCRShared/                      # VisionOCR.swift + OCRServiceProtocol.swift (shared with the XPC service)
Sources/OCRService/main.swift           # fulinshotOCR.xpc: NSXPCListener; serial Vision reads; exits on stuck request
```

### Component Overview

#### AppDelegate — Entry Point & Orchestrator
- Registers global hotkey via HotkeyManager
- On trigger: ScreenCaptureManager captures all screens → creates one OverlayWindowController per screen
- Implements `OverlayWindowControllerDelegate` — handles confirm, cancel, pin, OCR, recording, delay
- Manages: `overlayControllers[]`, `thumbnailControllers[]`, `pinControllers[]`, `ocrController`, `recordingEngine`

#### OverlayView — The Main Interaction Surface
The core canvas view. Handles selection state machine, annotation rendering, input routing, and toolbar positioning. Tool-specific creation/update/finish logic is delegated to `AnnotationToolHandler` implementations in `UI/Tools/`.

**State machine:** `idle` → `selecting` → `selected`

**Zoom system:** 0.1x–8x (min 1.0x in overlay, 0.1x in editor), scroll/pinch to zoom, pan while zoomed, clickable zoom label

**Toolbars:** Real NSView-based toolbar strips (`ToolbarStripView` + `ToolbarButtonView`) positioned by OverlayView. Tool-specific options in `ToolOptionsRowView` with real NSSlider/NSSegmentedControl/NSButton controls. Popovers go through `PopoverHelper`.

**Editor mode (EditorView subclass):** `EditorView` is a subclass of `OverlayView` that overrides behavior via clean override points. Uses NSScrollView for zoom/pan/centering. The old `isDetached` flag is removed — use `isEditorMode` computed property instead.

**Overlay vs Editor coordinate rules:**
- **Never use `bounds` for image-to-pixel mapping.** Always use `captureDrawRect` (returns `bounds` in overlay, `selectionRect` in editor).
- **Never use raw view-space points for annotation positions.** Always convert via `viewToCanvas()` first.
- **Never call `viewToCanvas()` on a point that's already in canvas space.** `startAnnotation(at:)` receives canvas-space points — don't double-convert inside it.
- **When positioning NSViews (e.g. NSTextView for text tool),** convert canvas coords back to view coords via `canvasToView()`.
- **`compositedImage()`** renders at `captureDrawRect.size`, not `bounds.size`.
- **`sourceImageBounds`** for pixelate/blur/loupe must be set to `captureDrawRect`, not `bounds`.
- **For Vision API region crops** (OCR, barcode, auto-redact), draw the screenshot at `captureDrawRect` size, not `bounds` size.
- **Cursor management** is fully imperative (no cursor rects) via `updateCursorForPoint()` + `mouseMoved`. Each window only sets cursors when the mouse is actually over it (prevents cross-window flicker on multi-monitor).

**Drawing pipeline in `draw(_:)`:**
1. Background: screenshot image (full-screen in overlay, centered in editor via NSScrollView)
2. Dark overlay mask (except inside selection) — skipped in editor
3. Selection rectangle with 8 resize handles — skipped in editor
4. Annotations rendered with cached composite when not actively drawing
5. Toolbars positioned (real NSView subviews, not drawn inline)
6. Zoom label (fades out)
7. Recording HUD overlays

#### Tool Handler Architecture
Each annotation tool's creation logic (start/update/finish) is extracted into an `AnnotationToolHandler` implementation. OverlayView dispatches through `toolHandlers[currentTool]` in `startAnnotation`, `updateAnnotation`, `finishAnnotation`.

**`AnnotationCanvas` protocol** — the interface tool handlers use to access OverlayView state (colors, stroke width, annotations, undo stack, snap guides, etc.) without coupling to the full class.

**`TextEditingCanvas` protocol** — additional interface for `TextEditingController` to access coordinate transforms and commit annotations.

Tools not extracted (handled directly in OverlayView): `select` (annotation interaction system), `colorSampler` (touches private color state), `crop` (editor-only image manipulation), `text` start/click detection (but all formatting/commit/cancel logic is in `TextEditingController`).

#### Annotation — Data Model + Drawing
Class (not struct) with `clone()` for safe copying. Lives in `Model/Annotation.swift`.

**Tools (AnnotationTool enum, 19 cases):**
```
pencil, line, arrow, rectangle, filledRectangle, ellipse, marker,
text, number, stamp, pixelate, blur, measure, loupe, select,
translateOverlay, crop, colorSampler, highlight
```

**Each annotation draws itself** via `draw(in:)`. Has `hitTest(point:threshold:)`, `move(dx:dy:)`, `isMovable`, `boundingRect`, `drawSelectionHighlight()`.

#### Editable projects (`.fulinshot`)
- `MacshotProjectFile` writes a binary plist (`MacshotProjectArchive`): raw PNG + point size, annotations JSON (same serializer as history), edit state JSON, flattened PNG. Field names are the file format: add optional fields, never rename them. Every field decodes leniently.
- Save Project (⇧⌘S) / Save Project As (⌥⇧⌘S) are File-menu actions answered by the editor window's delegate; the top-bar button does the same. Snapshot the editor (`captureProjectSave`) before showing a panel; writes go through `MediaExportCoordinator` + `AtomicMediaSave`.
- Opening (Finder, Open..., `fulinshot://open?file=`) decodes off the main thread. If any annotation or the edit state can't be restored, the flattened copy opens unlinked so a save can't overwrite the project with a flat image. One window per project (`focusEditor(forProjectURL:)`).
- A linked editor shows the file name, proxy icon and dirty dot; Save & Close writes the project instead of history.

#### Measure scale
- `OverlayView.measureCalibration` is image-wide (stored in `CaptureEditState.measureCalibration`) and mirrored onto each measure annotation's `measureCalibration` so it draws alone. Change it only through `setMeasureCalibration(_:)`: it relabels every measure line and is one `.measureCalibration` undo entry.

#### DetachedEditorWindowController — Standalone Editor
- Opens from overlay ("Open in Editor Window" button) or from thumbnail/pin "Edit" action
- Creates: NSScrollView → CenteringClipView → EditorView (documentView)
- The document view is the image plus `OverlayView.editorDocumentMargin` on every side (bounds origin `(-m, -m)`), so canvas coordinates still equal view coordinates and the image stays at (0, 0). Resize it only with `layoutEditorDocument(forImageSize:)`. Handles past the image edge are clickable there (`pointHitsAnnotationInteraction`), nothing new is drawn outside the image, and annotation content is clipped to the export area (`clipToEditorCanvasContent`).
- Container view holds scroll view + EditorTopBarView
- `chromeParentView` set BEFORE `applySelection` so toolbars go in container (not document view)
- Static `activeControllers[]` array keeps instances alive; switches activation policy to `.regular` when open, `.accessory` when all closed

### Protocols

```
OverlayWindowControllerDelegate  — OverlayWindowController → AppDelegate
OverlayViewDelegate              — OverlayView → OverlayWindowController / DetachedEditorWindowController
PinWindowControllerDelegate      — PinWindowController → AppDelegate
AnnotationToolHandler            — Tool creation/update/finish lifecycle
AnnotationCanvas                 — OverlayView state interface for tool handlers
TextEditingCanvas                — Coordinate transforms + annotation storage for TextEditingController
```

### Video editor (Studio)

The video editor is built around `VideoEditorDocument` (one `VideoProject`: timeline edits plus the look — frame/background, pointer, zoom, keystrokes, camera, captions). Views observe it; they never keep copies. Undo is a stack of encoded project snapshots; group continuous interactions with `beginGesture()`/`endGesture()`. Projects autosave beside a recording (`<take>.project.json`) or in `VideoProjects/` for other files, and decode leniently.

- **One render path.** `VideoRenderPlanner` builds every composition (preview and all exports) and the compositor renders `VideoSceneSnapshot` through `VideoSceneRenderer`: censors in content space → crop and framed placement → camera over the whole canvas (with motion blur) → text, pointer, clicks, camera bubble, keystrokes and captions in output space. Preview only lowers the render scale. Don't add effects to one path only.
- **Recorded pointer data.** Every take writes `cursor.mstl` (`CursorTelemetry`) beside the MP4. Takes that open in the editor with "Editable pointer" hide the system cursor from ScreenCaptureKit and exclude the click/keystroke/webcam overlay windows; the editor redraws them. Any other destination keeps them in the pixels. Telemetry is host-clock based and anchored to the writer's first frame (`MP4WriterSession` `onSessionStart`); pauses are removed exactly like the writer removes them. Telemetry and camera failures never affect the screen recording.
- **Time-dependent motion is precomputed and pure.** Cursor smoothing (`CursorMotion`) and the camera path (`CameraPathBuilder`) are sampled deterministically so scrubbing, playback and export produce identical frames. Motion-blur averaging must weight alpha only (Core Image color matrices are unpremultiplied).
- **Webcam.** When the camera records separately, `VideoCompositionBuilder` adds its track in lockstep with every cut/speed/freeze piece.
- **Webcam full-frame cut.** Clicking the live bubble (press moves < 4 pt) toggles it to fill the recorded area; the 0.25 s animation steps through `onFrameChanged`, and each `CameraPlacementTrack.Sample` carries `fill` (0 bubble, 1 full frame) that `VideoSceneRenderer.webcamRect` grows toward the content rect. Pixel-captured webcams get it from the window itself.
- **Mic leveling.** `MicrophoneCapture` runs mic buffers (only) through `MicrophoneVoiceEnhancer` (80 Hz high-pass, AGC toward about -19 dBFS speech RMS with up to +30 dB, expander in pauses, -1.5 dBFS limiter) before the writer; falls back to the raw buffer if the format is not mono float PCM.

### Undo/Redo

`UndoEntry` enum: `.added(Annotation)`, `.deleted(Annotation, Int)`, `.propertyChange(...)`, `.imageTransform(...)`, `.measureCalibration(...)`, `.annotationsChange(...)` (several annotations moved together, e.g. a multi-selection drag or nudge: one step). An image transform that moves annotations (crop, flip, canvas growth) must store `annotationSnapshots` taken before it moves them; undo/redo restore them with the image. Stacks: `undoStack` / `redoStack`. Batch undo via `groupID` (e.g. auto-redact creates multiple annotations with same groupID, all undone together).

**Transient `NSTextView` undo ownership:** `UndoManager` keeps undo-operation targets unowned. A disposable editable `NSTextView` that obtains the window's shared undo manager through the responder chain can therefore leave `_undoRedoTextOperation:` entries pointing at a deallocated view; the next Cmd+Z may crash in `_NSUndoStack popAndInvoke`. Every editable app-created text view with `allowsUndo = true` must use `ScopedUndoTextView` (or subclass it), never a plain `NSTextView`. Call `discardUndoHistory()` before removing and releasing an editing session. Read-only text views that cannot register editing actions are exempt. Do not move transient text editing back onto a window-level undo manager.

### Coordinate Systems
- **Overlay:** View coordinates = screen frame, bottom-left origin (AppKit)
- **Editor:** EditorView inside NSScrollView — `isInsideScrollView` makes all transforms identity. NSScrollView handles zoom/pan/centering.
- **ScreenCaptureKit:** Top-left origin, needs conversion from AppKit bottom-left for recording crop rects
- **Annotation coords:** Always relative to the overlay/editor view — shifted when transferring between overlay and editor

### Persistence (UserDefaults)
- Drawing: `currentStrokeWidth`, `numberStrokeWidth`, `markerStrokeWidth`
- Hotkey: `hotkeyKeyCode`, `hotkeyModifiers`
- Output: `saveDirectory`, `quickCaptureMode`, `copyPathAfterSave`, `playCopySound`, `pinPlacement` (0 = screen center, 1 = original capture position; only overlay pins have a capture position)
- Selection: `lastSelectionRect`, `lastSelectionScreenFrame`, `rememberLastSelection`
- Thumbnails: `showFloatingThumbnail`, `thumbnailStacking`, `thumbnailAutoDismissSeconds`
- Image: `imageFormat` (png/jpeg/heic/webp/avif), `imageQuality` (0.0–1.0), `downscaleRetina` (bool), `clipboardIncludesImageFormat` (bool, opt-in: adds the configured format ahead of PNG/TIFF on the clipboard)
- Recording: `recordingFormat` (mp4/gif), `recordingFPS`, `recordingOnStop`
- History: `historySize`
- Tools: `enabledTools`, `knownToolRawValues`
- Features: `pencilSmoothEnabled`, `loupeSize`, `stampSize`, `translateTargetLang`
- Toolbar look: `hudAppearance` (dark/light/system, missing = dark), `toolbarAccentColor`, `toolbarIconColor`, `toolbarBgColor`
- Styles: `currentLineStyle`, `currentArrowStyle`, `currentRectFillStyle`, `currentRectCornerRadius`
- Measure: `measureInPoints`, `measureClampToSelection`, `measureScaleUnit` (last unit used in the scale popover)
- Picker: `presetColors` (hex list for the editable default swatches; unset means the shipped 12; capped at `PresetColorPalette.maxCount` (24) on save and load so the picker popover fits small displays)

### Threading Model
- **Capture:** Displays are captured one at a time, the one under the pointer first (on macOS 26 `replayd` serializes concurrent screenshot requests and charges far more per queued request). Each display's overlay is shown as soon as its capture lands; keyboard focus stays on the display with a selection, else the one under the pointer, and a partial failure falls back only for the displays not yet shown.
- **Recording:** SCStream output on background thread, main actor for state updates
- **OCR:** A quick read runs first in `fulinshotOCRQuick.xpc`; accurate recognition runs in the `fulinshotOCR` XPC service, one request at a time; the fast fallback runs in-process on a serial GCD queue. Results to main
- **GIF:** Frame encoding on background thread
- **UI:** All drawing, state changes, and user interaction on main thread
