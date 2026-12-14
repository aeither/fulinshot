import CoreGraphics
import Darwin

/// `CGWindowListCreateImage` is unavailable at compile time for macOS 15+ targets but still works at
/// runtime. Upstream relies on it for the instant (no-stream) capture and scroll-capture frame grabs,
/// so it is resolved dynamically. Replace with ScreenCaptureKit if Apple removes the symbol.
nonisolated enum LegacyWindowCapture {
    private typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    private static let fn: Fn? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let sym = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: Fn.self)
    }()

    static func createImage(_ rect: CGRect, _ list: CGWindowListOption, _ window: CGWindowID,
                            _ options: CGWindowImageOption) -> CGImage? {
        fn?(rect, list.rawValue, window, options.rawValue)?.takeRetainedValue()
    }
}
