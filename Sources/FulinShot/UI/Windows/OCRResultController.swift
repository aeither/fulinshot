import Cocoa

class OCRResultController: NSObject {

    private var window: NSPanel?
    private var textView: ScopedUndoTextView?
    private var translationTextView: NSTextView?
    private var translationBlock: NSView?
    private var translationTitle: NSTextField?
    private var statusLabel: NSTextField?
    private var translateButton: NSButton?
    private var installButton: NSButton?
    private var copyButton: NSButton?
    private var spinnerView: NSProgressIndicator?

    private var originalText: String
    private var qrCodes: [QRCodePayload]
    private var translatedText: String?
    private var missingPack: TranslationService.LanguagePair?
    private var autoTranslate: Bool
    private var translationGeneration = 0
    private var isTranslating = false
    /// Pasteboard state right after this window put a translation there.
    private var translationChangeCount: Int?
    private var isRefining = false

    private var hasText: Bool { !originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Invoked once when the window closes (either close button or title-bar
    /// red-X), so the owner can drop its reference to this controller.
    var onClose: (() -> Void)?

    /// `errorMessage` is why recognition failed (as opposed to finding no
    /// text). `autoTranslate` translates as soon as the window opens and puts
    /// the translation on the clipboard. `refinement` delivers the accurate
    /// text when `text` came from the quick model.
    init(text: String, image: NSImage?, qrCodes: [QRCodePayload] = [],
         errorMessage: String? = nil, autoTranslate: Bool = false, refinement: OCRRefinement? = nil) {
        self.originalText = text
        self.qrCodes = qrCodes
        self.autoTranslate = autoTranslate
        super.init()
        buildWindow(text: text, image: image, qrCodes: qrCodes, errorMessage: errorMessage)
        if let refinement {
            isRefining = true
            showIdleStatus("")
            refinement.onFinish { [weak self] text in self?.finishRefining(text) }
        }
    }

    /// Copies recognized text. If it came from the quick model, the accurate
    /// text takes its place, unless something else was copied in between.
    static func copyToPasteboard(_ result: OCRScanResult) {
        let pasteboard = NSPasteboard.general
        if !result.copyText.isEmpty {
            pasteboard.clearContents()
            pasteboard.setString(result.copyText, forType: .string)
        }
        let changeCount = pasteboard.changeCount
        result.refinement?.onFinish { text in
            guard let text, text != result.copyText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  pasteboard.changeCount == changeCount else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    /// Swaps in the accurate text. An edited original is left alone.
    private func finishRefining(_ text: String?) {
        isRefining = false
        guard window != nil, let textView else { return }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if !isTranslating && translatedText == nil {
                showIdleStatus(hasText ? L("Quick read: Vietnamese accents may be missing") : "")
            }
            return
        }
        let shown = hasText ? originalText : L("(No text detected in the selected area)")
        guard text != originalText, textView.string == shown else {
            if !isTranslating && translatedText == nil { showIdleStatus("") }
            return
        }
        let wasAllSelected = textView.selectedRange().length == (textView.string as NSString).length
        originalText = text
        textView.string = text
        textView.textColor = .labelColor
        textView.discardUndoHistory()
        if wasAllSelected { textView.selectAll(nil) }
        translateButton?.isEnabled = true
        if isTranslating || translatedText != nil {
            startTranslation(copyResult: isTranslating
                || translationChangeCount == NSPasteboard.general.changeCount)
        } else if autoTranslate {
            startTranslation()
        } else {
            showIdleStatus("")
        }
    }

    /// Header status while no translation is running.
    private func showIdleStatus(_ message: String) {
        let refining = OCRServiceClient.diskIsNearlyFull
            ? L("Quick read. Disk almost full: the accurate text takes minutes")
            : L("Quick read. Checking accuracy…")
        setBusy(isRefining, message: isRefining ? refining : message)
        translateButton?.isEnabled = hasText
    }

    // MARK: - Build

    private func buildWindow(text: String, image: NSImage?, qrCodes: [QRCodePayload], errorMessage: String?) {
        let W: CGFloat = 720
        let H: CGFloat = 480
        let previewW: CGFloat = image != nil ? 240 : 0

        guard let screen = NSScreen.preferred else { return }
        let origin = NSPoint(
            x: screen.visibleFrame.midX - W / 2,
            y: screen.visibleFrame.midY - H / 2
        )

        let panel = KeyablePanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: W, height: H)),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = qrCodes.isEmpty ? L("Text Recognition") : L("Text & QR Recognition")
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        // Catch the title-bar red-X close so it runs the same teardown as the
        // in-app close buttons (otherwise the controller stays retained with a
        // live-but-hidden panel).
        panel.delegate = self
        panel.minSize = NSSize(width: 480, height: 320)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false

        let cv = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        cv.autoresizingMask = [.width, .height]

        // ── Left: image preview ──────────────────────────────
        if let image = image {
            let previewContainer = NSView(frame: NSRect(x: 0, y: 0, width: previewW, height: H))
            previewContainer.autoresizingMask = [.height]
            previewContainer.wantsLayer = true
            previewContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
            cv.addSubview(previewContainer)

            let imgView = NSImageView(frame: previewContainer.bounds.insetBy(dx: 12, dy: 12))
            imgView.image = image
            imgView.imageScaling = .scaleProportionallyUpOrDown
            imgView.imageAlignment = .alignCenter
            imgView.wantsLayer = true
            imgView.layer?.cornerRadius = 6
            imgView.layer?.masksToBounds = true
            imgView.autoresizingMask = [.width, .height]
            previewContainer.addSubview(imgView)

            let sep = NSBox(frame: NSRect(x: previewW, y: 0, width: 1, height: H))
            sep.boxType = .custom
            sep.borderColor = NSColor.separatorColor
            sep.fillColor = NSColor.separatorColor
            sep.borderWidth = 0
            sep.autoresizingMask = [.height]
            cv.addSubview(sep)
        }

        // ── Right: header (status), text blocks, footer ──────
        let rightX = previewW
        let rightW = W - rightX
        let footerH: CGFloat = 52
        let headerH: CGFloat = 44

        let header = NSView(frame: NSRect(x: rightX, y: H - headerH, width: rightW, height: headerH))
        header.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(header)

        let headerRow = NSStackView(frame: NSRect(x: 12, y: 8, width: rightW - 24, height: 28))
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.autoresizingMask = [.width]
        header.addSubview(headerRow)

        let spinner = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isHidden = true
        spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true
        headerRow.addArrangedSubview(spinner)
        self.spinnerView = spinner

        let status = NSTextField(labelWithString: "")
        status.font = NSFont.systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(status)
        self.statusLabel = status

        let installBtn = NSButton(title: L("Install language pack…"), target: self, action: #selector(installLanguagePack))
        installBtn.bezelStyle = .rounded
        installBtn.controlSize = .small
        installBtn.isHidden = true
        headerRow.addArrangedSubview(installBtn)
        self.installButton = installBtn

        let headerSep = NSBox(frame: NSRect(x: rightX, y: H - headerH - 1, width: rightW, height: 1))
        headerSep.boxType = .separator
        headerSep.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(headerSep)

        let footerSep = NSBox(frame: NSRect(x: rightX, y: footerH, width: rightW, height: 1))
        footerSep.boxType = .separator
        footerSep.autoresizingMask = [.width]
        cv.addSubview(footerSep)

        let footer = NSView(frame: NSRect(x: rightX, y: 0, width: rightW, height: footerH))
        footer.autoresizingMask = [.width]
        cv.addSubview(footer)

        let copyBtn = NSButton(title: L("Copy") + "  ⌘↩", target: self, action: #selector(copyAll))
        copyBtn.bezelStyle = .rounded
        copyBtn.frame = NSRect(x: rightW - 130, y: (footerH - 28) / 2, width: 120, height: 28)
        copyBtn.autoresizingMask = [.minXMargin]
        copyBtn.keyEquivalent = "\r"
        copyBtn.keyEquivalentModifierMask = [.command]
        (copyBtn.cell as? NSButtonCell)?.backgroundColor = NSColor.controlAccentColor
        footer.addSubview(copyBtn)
        self.copyButton = copyBtn

        let translateBtn = NSButton(title: L("Translate"), target: self, action: #selector(translateTapped))
        translateBtn.bezelStyle = .rounded
        translateBtn.frame = NSRect(x: rightW - 240, y: (footerH - 28) / 2, width: 100, height: 28)
        translateBtn.autoresizingMask = [.minXMargin]
        translateBtn.isEnabled = hasText
        footer.addSubview(translateBtn)
        self.translateButton = translateBtn

        let aiSearchBtn = NSButton(title: L("AI Search"), target: self, action: #selector(openAISearch))
        aiSearchBtn.bezelStyle = .rounded
        aiSearchBtn.frame = NSRect(x: rightW - 350, y: (footerH - 28) / 2, width: 100, height: 28)
        aiSearchBtn.autoresizingMask = [.minXMargin]
        footer.addSubview(aiSearchBtn)

        let qrSectionH = qrCodes.isEmpty ? CGFloat(0) : min(CGFloat(46 + qrCodes.count * 36), 168)

        // Text blocks: original on top, translation below (hidden until it exists).
        // Frame layout — not NSStackView.fillEqually — because a hidden sibling
        // there collapses the visible text view to zero height on macOS 26/27.
        let textAreaY = footerH + 1
        let textAreaH = H - headerH - 1 - footerH - 1 - qrSectionH

        let original = makeTextBlock(title: L("Original"), editable: true)
        let tv = original.textView as! ScopedUndoTextView
        if hasText {
            tv.string = text
        } else {
            tv.string = errorMessage ?? L("(No text detected in the selected area)")
            tv.textColor = errorMessage == nil ? .secondaryLabelColor : .systemOrange
        }
        self.textView = tv

        let translation = makeTextBlock(title: "", editable: false)
        translation.block.isHidden = true
        self.translationTextView = translation.textView
        self.translationBlock = translation.block
        self.translationTitle = translation.title

        let blocks = TextBlocksHost(frame: NSRect(x: rightX, y: textAreaY + qrSectionH, width: rightW, height: textAreaH))
        blocks.autoresizingMask = [.width, .height]
        blocks.originalBlock = original.block
        blocks.translationBlock = translation.block
        blocks.addSubview(original.block)
        blocks.addSubview(translation.block)
        blocks.relayout()
        cv.addSubview(blocks)

        if !qrCodes.isEmpty {
            let qrSection = makeQRCodeSection(
                qrCodes: qrCodes,
                frame: NSRect(x: rightX, y: textAreaY, width: rightW, height: qrSectionH)
            )
            qrSection.autoresizingMask = [.width, .maxYMargin]
            cv.addSubview(qrSection)
        }

        panel.contentView = cv
        self.window = panel
        updateCopyButton()
    }

    private func makeTextBlock(title: String, editable: Bool)
        -> (block: NSView, textView: NSTextView, title: NSTextField) {
        let block = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 14, y: 100 - 22, width: 72, height: 16)
        label.autoresizingMask = [.width, .minYMargin]
        block.addSubview(label)

        let scrollView = NSScrollView(frame: NSRect(x: 8, y: 4, width: 88, height: 72))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autoresizingMask = [.width, .height]

        let tv: NSTextView = editable ? ScopedUndoTextView(frame: scrollView.bounds) : NSTextView(frame: scrollView.bounds)
        tv.isEditable = editable
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = editable
        tv.font = NSFont.systemFont(ofSize: 14)
        tv.textContainerInset = NSSize(width: 10, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.drawsBackground = false
        tv.usesFindBar = true
        scrollView.documentView = tv
        block.addSubview(scrollView)

        return (block, tv, label)
    }

    /// Keeps original text full-height until a translation appears, then splits 50/50.
    private final class TextBlocksHost: NSView {
        var originalBlock: NSView?
        var translationBlock: NSView?

        override func layout() {
            super.layout()
            relayout()
        }

        func relayout() {
            guard let originalBlock else { return }
            let showTranslation = translationBlock?.isHidden == false
            if showTranslation, let translationBlock {
                let half = floor(bounds.height / 2)
                translationBlock.frame = NSRect(x: 0, y: 0, width: bounds.width, height: half)
                originalBlock.frame = NSRect(x: 0, y: half, width: bounds.width, height: bounds.height - half)
                // Title labels sit at the top of each block via minYMargin.
                for block in [originalBlock, translationBlock] {
                    for sub in block.subviews {
                        if sub is NSTextField {
                            sub.frame = NSRect(x: 14, y: block.bounds.height - 22, width: block.bounds.width - 28, height: 16)
                        } else if sub is NSScrollView {
                            sub.frame = NSRect(x: 8, y: 4, width: block.bounds.width - 12, height: max(0, block.bounds.height - 28))
                        }
                    }
                }
            } else {
                originalBlock.frame = bounds
                for sub in originalBlock.subviews {
                    if sub is NSTextField {
                        sub.frame = NSRect(x: 14, y: bounds.height - 22, width: bounds.width - 28, height: 16)
                    } else if sub is NSScrollView {
                        sub.frame = NSRect(x: 8, y: 4, width: bounds.width - 12, height: max(0, bounds.height - 28))
                    }
                }
                translationBlock?.frame = .zero
            }
        }
    }

    private func makeQRCodeSection(qrCodes: [QRCodePayload], frame: NSRect) -> NSView {
        let section = NSView(frame: frame)

        let topSep = NSBox(frame: NSRect(x: 0, y: frame.height - 1, width: frame.width, height: 1))
        topSep.boxType = .separator
        topSep.autoresizingMask = [.width, .minYMargin]
        section.addSubview(topSep)

        let title = NSTextField(labelWithString: qrCodes.count == 1 ? L("QR Code") : L("QR Codes"))
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 14, y: frame.height - 28, width: 160, height: 18)
        title.autoresizingMask = [.maxYMargin]
        section.addSubview(title)

        let rowH: CGFloat = 30
        var rowY = frame.height - 32 - rowH
        for (idx, qrCode) in qrCodes.enumerated() where rowY >= 6 {
            let hasURL = qrCode.url != nil
            let copyW: CGFloat = 56
            let openW: CGFloat = hasURL ? 86 : 0
            let gap: CGFloat = hasURL ? 8 : 0
            let rightPad: CGFloat = 12
            let buttonsW = copyW + openW + gap + rightPad

            let valueField = NSTextField(frame: NSRect(x: 14, y: rowY + 4, width: frame.width - 28 - buttonsW, height: 22))
            valueField.stringValue = qrCode.value
            valueField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            valueField.textColor = .labelColor
            valueField.isEditable = false
            valueField.isSelectable = true
            valueField.isBordered = false
            valueField.drawsBackground = false
            valueField.lineBreakMode = .byTruncatingMiddle
            valueField.autoresizingMask = [.width]
            section.addSubview(valueField)

            var buttonX = frame.width - rightPad - copyW
            let copy = NSButton(title: L("Copy"), target: self, action: #selector(copyQRCode(_:)))
            copy.bezelStyle = .rounded
            copy.tag = idx
            copy.frame = NSRect(x: buttonX, y: rowY + 2, width: copyW, height: 26)
            copy.autoresizingMask = [.minXMargin]
            section.addSubview(copy)

            if hasURL {
                buttonX -= openW + gap
                let open = NSButton(title: L("Open Link"), target: self, action: #selector(openQRCode(_:)))
                open.bezelStyle = .rounded
                open.tag = idx
                open.frame = NSRect(x: buttonX, y: rowY + 2, width: openW, height: 26)
                open.autoresizingMask = [.minXMargin]
                section.addSubview(open)
            }

            rowY -= rowH + 6
        }

        return section
    }

    // MARK: - Show / Close

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if autoTranslate && hasText {
            startTranslation()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let tv = self.textView else { return }
                self.window?.makeFirstResponder(tv)
                tv.selectAll(nil)
            }
        }
    }

    func close() {
        // Route through window.close() so both the in-app buttons and the
        // title-bar red-X converge on the same teardown in windowWillClose.
        window?.close()
    }

    private func tearDown() {
        translationGeneration += 1  // drop a translation still in flight
        textView?.discardUndoHistory()
        textView = nil
        translationTextView = nil
        window?.delegate = nil
        window = nil
        onClose?()
        onClose = nil
        MainActor.assumeIsolated {
            (NSApp.delegate as? AppDelegate)?.returnFocusIfNeeded()
        }
    }

    // MARK: - Actions

    /// Translation if there is one, else the (possibly edited) original.
    private var primaryText: String {
        if let translatedText, !translatedText.isEmpty { return translatedText }
        guard hasText else { return qrCodes.map(\.value).joined(separator: "\n") }
        return textView?.string ?? originalText
    }

    private func updateCopyButton() {
        let title = translatedText == nil ? L("Copy") : L("Copy translation")
        copyButton?.title = title + "  ⌘↩"
    }

    @objc private func copyAll() {
        let copyText = primaryText
        guard !copyText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copyText, forType: .string)
        close()
    }

    @objc private func copyQRCode(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < qrCodes.count else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(qrCodes[sender.tag].value, forType: .string)
    }

    @objc private func openQRCode(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < qrCodes.count,
              let url = qrCodes[sender.tag].url else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAISearch() {
        let text = primaryText
        guard !text.isEmpty else { return }
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.google.com/search?q=\(encoded)&csuir=1&udm=50") else { return }
        NSWorkspace.shared.open(url)
        close()
    }

    @objc private func translateTapped() { startTranslation() }

    private func setBusy(_ busy: Bool, message: String) {
        translateButton?.isEnabled = !busy && hasText
        spinnerView?.isHidden = !busy
        if busy { spinnerView?.startAnimation(nil) } else { spinnerView?.stopAnimation(nil) }
        statusLabel?.stringValue = message
        statusLabel?.textColor = .secondaryLabelColor
    }

    /// Source language is detected; Chinese, Vietnamese and anything else that
    /// isn't English goes to English, English goes to Simplified Chinese. The
    /// result is shown under the original and copied to the clipboard.
    private func startTranslation(copyResult: Bool = true) {
        let source = textView?.string ?? originalText
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        translationGeneration += 1
        let generation = translationGeneration
        installButton?.isHidden = true
        isTranslating = true
        setBusy(true, message: L("Translating…"))

        TranslationService.translateAuto(source) { [weak self] result in
            guard let self, self.translationGeneration == generation, self.window != nil else { return }
            self.isTranslating = false
            switch result {
            case .failure(let error):
                self.setBusy(false, message: String(format: L("Translation failed: %@"), error.localizedDescription))
                self.statusLabel?.textColor = .systemOrange
            case .success(let outcome):
                self.translatedText = outcome.text
                self.translationTextView?.string = outcome.text
                self.translationTitle?.stringValue = L("Translation") + " (" + outcome.pair.displayName + ")"
                self.translationBlock?.isHidden = false
                (self.translationBlock?.superview as? TextBlocksHost)?.relayout()
                self.setBusy(false, message: outcome.engine.rawValue)
                self.updateCopyButton()
                if copyResult {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(outcome.text, forType: .string)
                    self.translationChangeCount = NSPasteboard.general.changeCount
                }
                if let missing = outcome.missingPack {
                    self.missingPack = missing
                    self.statusLabel?.stringValue = String(
                        format: L("%@ - used Google Translate. Install the %@ language pack for offline, higher quality translation."),
                        outcome.engine.rawValue, missing.displayName)
                    self.installButton?.isHidden = false
                }
            }
        }
    }

    @objc private func installLanguagePack() {
        guard let pair = missingPack, let window else { return }
        installButton?.isEnabled = false
        LanguagePackInstaller.requestInstall(pair, in: window) { [weak self] success in
            guard let self, self.window != nil else { return }
            self.installButton?.isEnabled = true
            if success {
                self.installButton?.isHidden = true
                self.missingPack = nil
                self.startTranslation()  // now answered on-device
            }
        }
    }
}

extension OCRResultController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Fires for both the title-bar red-X and the in-app close() path. Nil
        // out our retained references and return focus exactly once.
        guard window != nil else { return }
        tearDown()
    }
}

private class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Ensure Cmd+C, Cmd+A, Cmd+Z etc. always reach the first responder (NSTextView).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Let the first responder handle standard text editing shortcuts first.
        if let fr = firstResponder as? NSTextView {
            if KeyboardShortcutMatcher.matches(event, character: "c", modifiers: .command) { fr.copy(nil); return true }
            if KeyboardShortcutMatcher.matches(event, character: "x", modifiers: .command) { fr.cut(nil); return true }
            if KeyboardShortcutMatcher.matches(event, character: "v", modifiers: .command) { fr.paste(nil); return true }
            if KeyboardShortcutMatcher.matches(event, character: "a", modifiers: .command) { fr.selectAll(nil); return true }
            if let action = EditorCommandShortcutManager.action(for: event) {
                if action == .undo { fr.undoManager?.undo() } else { fr.undoManager?.redo() }
                return true
            }
        }
        // Cmd+W to close — handle outside the text view check so it always works
        if KeyboardShortcutMatcher.matches(event, character: "w", modifiers: .command) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
