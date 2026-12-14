import Cocoa

/// Saved non-destructive post-processing state for editable history entries.
struct CaptureEditState: Codable, Equatable {
    var effectsPresetRaw: Int = ImageEffectPreset.none.rawValue
    var effectsBrightness: Float = 0
    var effectsContrast: Float = 1
    var effectsSaturation: Float = 1
    var effectsSharpness: Float = 0

    // Legacy Beautify fields. Screenshots are never beautified any more; these are
    // only kept so edit state saved by older builds still decodes, and nothing reads them.
    var beautifyEnabled: Bool = false
    var beautifyModeRaw: Int = BeautifyMode.window.rawValue
    var beautifyStyleIndex: Int = 0
    var beautifyPadding: Double = 48
    var beautifyCornerRadius: Double = 10
    var beautifyShadowRadius: Double = 20
    var beautifyBackgroundBlur: Double = 0
    var beautifyIsWindowSnap: Bool = false
    var customBeautifyBackgroundPNG: Data?
    /// Off leaves the padding clear and keeps beautify's existing shadow.
    var beautifyBackgroundEnabled: Bool = true
    /// Real-world scale for the measure tool, set from a line of known length.
    var measureCalibration: MeasureCalibration?

    var effectsPreset: ImageEffectPreset {
        ImageEffectPreset(rawValue: effectsPresetRaw) ?? .none
    }

    var effectsConfig: ImageEffectsConfig {
        ImageEffectsConfig(
            preset: effectsPreset,
            brightness: SavedCaptureValidation.bounded(effectsBrightness, -0.5...0.5, fallback: 0),
            contrast: SavedCaptureValidation.bounded(effectsContrast, 0.5...2, fallback: 1),
            saturation: SavedCaptureValidation.bounded(effectsSaturation, 0...2, fallback: 1),
            sharpness: SavedCaptureValidation.bounded(effectsSharpness, 0...2, fallback: 0)
        )
    }

    var hasEffects: Bool { !effectsConfig.isIdentity }
    var hasPostProcessing: Bool { hasEffects }
    /// Anything worth keeping beside the annotations: post-processing, or a
    /// measure scale (which changes no pixels by itself).
    var hasEditableState: Bool { hasPostProcessing || measureCalibration != nil }
}

extension CaptureEditState {

    /// Decoded field by field so edit state saved before a field existed still
    /// loads. The synthesized decoder throws `keyNotFound` for a missing key
    /// even though every field here has a default, which would silently discard
    /// the whole post-processing state of that capture. See `LenientDecoding.swift`.
    /// Declared in an extension so the memberwise initializer survives.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        effectsPresetRaw = c.decode(.effectsPresetRaw, or: ImageEffectPreset.none.rawValue)
        effectsBrightness = c.decode(.effectsBrightness, or: 0)
        effectsContrast = c.decode(.effectsContrast, or: 1)
        effectsSaturation = c.decode(.effectsSaturation, or: 1)
        effectsSharpness = c.decode(.effectsSharpness, or: 0)
        beautifyEnabled = c.decode(.beautifyEnabled, or: false)
        beautifyModeRaw = c.decode(.beautifyModeRaw, or: BeautifyMode.window.rawValue)
        beautifyStyleIndex = c.decode(.beautifyStyleIndex, or: 0)
        beautifyPadding = c.decode(.beautifyPadding, or: 48)
        beautifyCornerRadius = c.decode(.beautifyCornerRadius, or: 10)
        beautifyShadowRadius = c.decode(.beautifyShadowRadius, or: 20)
        beautifyBackgroundBlur = c.decode(.beautifyBackgroundBlur, or: 0)
        beautifyIsWindowSnap = c.decode(.beautifyIsWindowSnap, or: false)
        customBeautifyBackgroundPNG = c.decodeOptional(.customBeautifyBackgroundPNG)
        beautifyBackgroundEnabled = c.decode(.beautifyBackgroundEnabled, or: true)
        measureCalibration = c.decodeOptional(.measureCalibration)
        normalizeValues()
    }

    mutating func normalizeValues() {
        let effects = effectsConfig
        effectsBrightness = effects.brightness
        effectsContrast = effects.contrast
        effectsSaturation = effects.saturation
        effectsSharpness = effects.sharpness
    }
}

extension OverlayView {
    func captureEditState() -> CaptureEditState {
        return CaptureEditState(
            effectsPresetRaw: effectsPreset.rawValue,
            effectsBrightness: effectsBrightness,
            effectsContrast: effectsContrast,
            effectsSaturation: effectsSaturation,
            effectsSharpness: effectsSharpness,
            measureCalibration: measureCalibration
        )
    }

    func applyCaptureEditState(_ state: CaptureEditState) {
        var state = state
        state.normalizeValues()
        effectsPreset = state.effectsPreset
        effectsBrightness = state.effectsBrightness
        effectsContrast = state.effectsContrast
        effectsSaturation = state.effectsSaturation
        effectsSharpness = state.effectsSharpness
        cachedEffectsScreenshot = nil

        // Restores the scale without touching the annotations: each measure
        // line carries the scale it was drawn with.
        measureCalibration = state.measureCalibration
        adoptMeasureCalibrationFromAnnotationsIfNeeded()
        cachedCompositedImage = nil
        rebuildToolbarLayout()
        needsDisplay = true
    }

    func editableStateSignature() -> String {
        let movableAnnotations = self.annotations.filter { $0.isMovable }
        let annotationPart = AnnotationSerializer.encode(movableAnnotations)?.base64EncodedString() ?? ""
        let editData = try? JSONEncoder().encode(captureEditState())
        let editPart = editData?.base64EncodedString() ?? ""
        let imagePart = screenshotImage.map { "\(SafeNumerics.int($0.size.width))x\(SafeNumerics.int($0.size.height))" } ?? "nil"
        return "\(imagePart)|\(editPart)|\(annotationPart)"
    }
}
