#if FULINSHOT_BENCH
import Cocoa
import os.signpost

/// Benchmark harness, compiled only with `-D FULINSHOT_BENCH` (see scripts/bench/run.sh).
///
/// Trigger: `open -a build/FulinShot.app "fulinshot://bench?runs=12&quit=1"`.
/// Each run: hotkey-equivalent capture -> overlay interactive -> select -> open the
/// Adjust and aspect-ratio popovers -> Cmd+C path to the pasteboard. Timings go to
/// os_signpost (subsystem com.fulinlabs.fulinshot, category bench) and to a log file:
/// /private/tmp/fulinshot-bench/bench.log when that directory exists (the bench
/// entitlements grant it), else Application Support in the app container.
@MainActor
enum Bench {
    static let signposter = OSSignposter(subsystem: "com.fulinlabs.fulinshot", category: "bench")
    static var isRunning = false

    private static var runTag = "run"
    private static var fd: UnsafeMutablePointer<FILE>?

    static func now() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }

    /// Seconds since this process was created (kernel start time).
    static func sinceProcessStart() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let t = info.kp_proc.p_un.__p_starttime
        let start = Double(t.tv_sec) + Double(t.tv_usec) / 1e6
        return Date().timeIntervalSince1970 - start
    }

    static func emit(_ key: String, _ ms: Double, _ extra: String = "") {
        let line = String(format: "%@ %@ %.2f %@\n", runTag, key, ms, extra)
        if fd == nil {
            let tmp = "/private/tmp/fulinshot-bench"
            var path = tmp + "/bench.log"
            if !FileManager.default.fileExists(atPath: tmp) {
                let dir = NSHomeDirectory() + "/Library/Application Support/fulinshot"
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                path = dir + "/bench.log"
            }
            fd = fopen(path, "a")
        }
        if let fd { fputs(line, fd); fflush(fd) }
        os_log("%{public}@", log: OSLog(subsystem: "com.fulinlabs.fulinshot", category: "bench"), line)
    }

    // MARK: Launch

    /// Call at the end of applicationDidFinishLaunching.
    static func launchFinished() {
        runTag = "launch"
        emit("launch.process_start_to_didFinishLaunching", sinceProcessStart() * 1000)
        // First turn of the run loop where it would sleep = idle, menu bar ready.
        var fired = false
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { observer, _ in
            guard !fired else { return }
            fired = true
            MainActor.assumeIsolated {
                emit("launch.process_start_to_first_idle", sinceProcessStart() * 1000)
                // Truly quiet: no work for a moment after launch settles.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    emit("launch.process_start_to_idle_plus_1s", sinceProcessStart() * 1000)
                }
            }
            CFRunLoopObserverInvalidate(observer)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
    }

    static func mark(_ label: String) {
        guard isRunning else { return }
        emit("mark", (now() - captureStart) * 1000, label)
    }

    // MARK: Capture benchmark

    static var captureStart: CFAbsoluteTime = 0
    private static var interactiveWaiter: ((OverlayWindowController) -> Void)?
    private static var confirmWaiter: (() -> Void)?

    /// AppDelegate calls this when the first overlay is shown (INTERACTIVE).
    static func overlayInteractive(controller: OverlayWindowController) {
        guard isRunning, let w = interactiveWaiter else { return }
        interactiveWaiter = nil
        emit("capture.hotkey_to_overlay_shown", (now() - captureStart) * 1000)
        w(controller)
    }

    /// AppDelegate calls this instead of persisting history/thumbnail while benching.
    static func overlayConfirmed() { confirmWaiter?(); confirmWaiter = nil }

    static func run(runs: Int, quit: Bool, startCapture: @escaping () -> Void) {
        guard !isRunning else { return }
        isRunning = true
        Task { @MainActor in
            for i in 0..<runs {
                runTag = "run\(i + 1)"
                await oneRun(startCapture: startCapture)
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            isRunning = false
            runTag = "done"
            emit("bench.done", 0)
            if quit { NSApp.terminate(nil) }
        }
    }

    private static func sleep(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    private static func oneRun(startCapture: @escaping () -> Void) async {
        // 0. capture backends in isolation (no overlay), for attribution
        do {
            let t0 = now()
            let ctx = ScreenCaptureManager.makeImmediateCaptureContext()
            let shots = ScreenCaptureManager.captureAllScreensImmediately(context: ctx)
            emit("backend.cgwindowlist_all_screens", (now() - t0) * 1000, "n=\(shots.count)")
            let t1 = now()
            let sck = await ScreenCaptureManager.captureAllScreensImmediatelySCK(priorityScreen: NSScreen.main)
            emit("backend.sck_all_screens", (now() - t1) * 1000, "n=\(sck?.count ?? -1)")
            await sleep(200)
        }
        // 1. hotkey -> overlay visible
        let controller: OverlayWindowController = await withCheckedContinuation { cont in
            interactiveWaiter = { c in
                // "first draw": the overlay view was displayed synchronously inside showOverlay;
                // flush the CA transaction and measure to the next run-loop turn.
                CATransaction.flush()
                DispatchQueue.main.async {
                    emit("capture.hotkey_to_first_frame_flushed", (now() - captureStart) * 1000)
                    cont.resume(returning: c)
                }
            }
            captureStart = now()
            (NSApp.delegate as? AppDelegate)?.pendingCaptureEntryTime = captureStart
            startCapture()
        }
        guard let view = controller.benchView else { return }
        await sleep(300)

        // 2. select a region
        let sel = NSRect(x: view.bounds.midX - 400, y: view.bounds.midY - 250, width: 800, height: 500)
        controller.applySelection(sel)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        await sleep(300)

        // 3. popovers (time from "click handler" to popover on screen)
        for (name, open) in [("effects", { (anchor: NSView) in view.showEffectsPopover(anchorView: anchor) }),
                             ("ratio", { (anchor: NSView) in view.benchShowResolutionPresets(from: anchor) })] {
            let anchor = NSView(frame: NSRect(x: sel.midX - 15, y: sel.minY - 60, width: 30, height: 20))
            view.addSubview(anchor)
            let t0 = now()
            open(anchor)
            let t1 = now()
            emit("popover.\(name).open_call", (t1 - t0) * 1000)
            // On screen = popover window ordered in AND its layer tree committed.
            CATransaction.flush()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { c.resume() }
            }
            emit("popover.\(name).to_next_runloop", (now() - t0) * 1000)
            // Fully opaque = animation finished (perceived-ready).
            if let win = PopoverHelper.benchPopoverWindow {
                var waited = 0.0
                while win.alphaValue < 0.99 && waited < 600 {
                    await sleep(2); waited = (now() - t0) * 1000
                }
                emit("popover.\(name).to_opaque", (now() - t0) * 1000)
            }
            await sleep(100)
            PopoverHelper.dismiss()
            anchor.removeFromSuperview()
            await sleep(400)  // PopoverHelper.wasRecentlyDismissed is 0.25 s
        }

        // 4. Cmd+C path: confirm -> pasteboard written
        let pb = NSPasteboard.general
        let cc = pb.changeCount
        let t0 = now()
        controller.overlayViewDidConfirm()
        let tCall = now()
        emit("copy.confirm_call_returned", (tCall - t0) * 1000)
        while pb.changeCount == cc && (now() - t0) < 5 {
            await sleep(1)
        }
        emit("copy.confirm_to_pasteboard", (now() - t0) * 1000,
             "pixels=\(Int(sel.width * (controller.screen.backingScaleFactor)))x\(Int(sel.height * controller.screen.backingScaleFactor))")
        (NSApp.delegate as? AppDelegate)?.benchDismissAll()
    }
}
#endif
