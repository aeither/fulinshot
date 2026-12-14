import Cocoa

// Disable "AutomaticAppKit" layer content format introduced in Big Sur.
// With automatic format, the window server's compositor applies ordered
// dithering to draw()-based layer content during compositing, which alters
// pixel values in solid-color areas. Setting this to false forces RGBA8
// format, giving pixel-perfect color reproduction — critical for a
// screenshot tool where captured colors must be exact.
UserDefaults.standard.set(false, forKey: "NSViewUsesAutomaticLayerBackingStores")

// main.swift runs on the main thread.
MainActor.assumeIsolated {
    #if FULINSHOT_BENCH
    Bench.lm("main_entry")
    #endif
    let app = NSApplication.shared
    #if FULINSHOT_BENCH
    Bench.lm("NSApplication_shared")
    #endif
    let delegate = AppDelegate()
    #if FULINSHOT_BENCH
    Bench.lm("AppDelegate_init")
    #endif
    app.delegate = delegate
    app.run()
}
