import Cocoa
import Carbon
import ServiceManagement

/// Settings window that intercepts Cmd+Q to close itself instead of quitting the app.
private class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if KeyboardShortcutMatcher.matches(event, character: "q", modifiers: .command) {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One small page. FulinShot is configured by changing code, not by toggles:
/// everything not listed here is a hardcoded default (see CLAUDE.md "Opinionated defaults").
class SettingsWindowController: NSWindowController, NSWindowDelegate {

    static let shortcutSlots = HotkeyManager.activeSlots

    var onHotkeyChanged: (() -> Void)?
    var onEditorCommandShortcutChanged: (() -> Void)?

    private var hotkeyFields: [HotkeyManager.HotkeySlot: NSTextField] = [:]
    private var hotkeyButtons: [HotkeyManager.HotkeySlot: NSButton] = [:]
    private var recordingSlot: HotkeyManager.HotkeySlot?
    private var localMonitor: Any?
    private var savePathField: NSTextField!
    private var recSavePathField: NSTextField!
    private var launchAtLoginCheckbox: NSButton!

    convenience init() {
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "\(BuildVariant.displayName) \(L("Settings"))"
        window.isReleasedWhenClosed = false
        self.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
    }

    // MARK: - UI

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let grid = NSGridView()
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        for slot in Self.shortcutSlots {
            let field = NSTextField(labelWithString: HotkeyManager.displayString(for: slot))
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.widthAnchor.constraint(equalToConstant: 110).isActive = true
            let set = NSButton(title: L("Set"), target: self, action: #selector(recordShortcut(_:)))
            set.tag = slot.rawValue
            set.bezelStyle = .rounded
            hotkeyFields[slot] = field
            hotkeyButtons[slot] = set
            grid.addRow(with: [label(slot.label), field, set])
        }

        savePathField = pathLabel(SaveDirectoryAccess.displayPath)
        let chooseSave = NSButton(title: L("Choose…"), target: self, action: #selector(chooseSaveDirectory))
        grid.addRow(with: [label(L("Screenshots")), savePathField, chooseSave])

        recSavePathField = pathLabel(SaveDirectoryAccess.recordingDisplayPath)
        let chooseRec = NSButton(title: L("Choose…"), target: self, action: #selector(chooseRecordingDirectory))
        grid.addRow(with: [label(L("Recordings")), recSavePathField, chooseRec])

        launchAtLoginCheckbox = NSButton(checkboxWithTitle: L("Launch at login"), target: self, action: #selector(launchAtLoginChanged(_:)))
        launchAtLoginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, launchAtLoginCheckbox])
        grid.row(at: grid.numberOfRows - 1).mergeCells(in: NSRange(location: 1, length: 2))

        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline

        let credit = NSTextField(labelWithString: "Based on macshot by sw33tLie (GPL-3.0)")
        credit.font = .systemFont(ofSize: 11)
        credit.textColor = .tertiaryLabelColor
        credit.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(grid)
        content.addSubview(credit)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            credit.topAnchor.constraint(greaterThanOrEqualTo: grid.bottomAnchor, constant: 20),
            credit.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            credit.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }

    private func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func pathLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.lineBreakMode = .byTruncatingMiddle
        l.widthAnchor.constraint(equalToConstant: 220).isActive = true
        return l
    }

    // MARK: - Shortcuts

    @objc private func recordShortcut(_ sender: NSButton) {
        guard let slot = HotkeyManager.HotkeySlot(rawValue: sender.tag) else { return }
        if recordingSlot == slot { stopShortcutRecording(); return }
        stopShortcutRecording()

        HotkeyManager.shared.suspend()
        recordingSlot = slot
        sender.title = L("Press keys...")
        hotkeyFields[slot]?.stringValue = L("Waiting...")

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { self.stopShortcutRecording(); return nil }  // Esc cancels
            let flags = event.modifierFlags
            var mods: UInt32 = 0
            if flags.contains(.command) { mods |= UInt32(cmdKey) }
            if flags.contains(.shift) { mods |= UInt32(shiftKey) }
            if flags.contains(.option) { mods |= UInt32(optionKey) }
            if flags.contains(.control) { mods |= UInt32(controlKey) }
            let keyCode = UInt32(event.keyCode)
            if mods == 0 && !HotkeyManager.isFunctionKey(keyCode) { return nil }
            _ = HotkeyManager.assignHotkey(for: slot, keyCode: keyCode, modifiers: mods)
            self.stopShortcutRecording()
            self.refreshShortcutDisplaysForKeyboardLayout()
            self.onHotkeyChanged?()
            return nil
        }
    }

    private func stopShortcutRecording() {
        let wasRecording = recordingSlot != nil
        if let slot = recordingSlot {
            hotkeyButtons[slot]?.title = L("Set")
            hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
        }
        recordingSlot = nil
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if wasRecording { HotkeyManager.shared.resume() }
    }

    func refreshShortcutDisplaysForKeyboardLayout() {
        for slot in Self.shortcutSlots {
            hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
        }
    }

    // MARK: - Folders

    @objc private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = SaveDirectoryAccess.directoryHint()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            SaveDirectoryAccess.save(url: url)
            self?.savePathField.stringValue = SaveDirectoryAccess.displayPath
        }
    }

    @objc private func chooseRecordingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = SaveDirectoryAccess.recordingDirectoryHint()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            SaveDirectoryAccess.saveRecordingDirectory(url: url)
            self?.recSavePathField.stringValue = SaveDirectoryAccess.recordingDisplayPath
        }
    }

    // MARK: - Login item

    @objc private func launchAtLoginChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: "launchAtLogin")
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            sender.state = enabled ? .off : .on
        }
    }

    // MARK: - Window

    func showWindow() {
        refreshShortcutDisplaysForKeyboardLayout()
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        stopShortcutRecording()
        (NSApp.delegate as? AppDelegate)?.returnFocusIfNeeded()
    }

    func windowDidResignKey(_ notification: Notification) {
        if recordingSlot != nil { stopShortcutRecording() }
    }
}
