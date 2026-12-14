import AVFoundation
import Foundation

/// Real-time voice leveler for the microphone track only (system audio never
/// passes through it). Built for a very quiet speaker: it adds makeup gain
/// and keeps speech at a steady level without clipping, with no wait after
/// recording. Everything is streaming and per-buffer, so there is no
/// look-ahead delay and the audio keeps its original timestamps.
///
/// Chain: 80 Hz high-pass (rumble, desk thumps) -> adaptive noise-floor
/// tracking -> slow AGC toward `targetRMSdB` during speech (gain held, not
/// raised, in pauses so noise is not pumped up) -> downward expander in pauses
/// -> peak limiter at `ceilingDB`.
///
/// `targetRMSdB` of about -19 dBFS active-speech RMS measures near -16 LUFS
/// once played on both speakers (a mono track is duplicated); it is an
/// approximation, not a BS.1770 meter.
nonisolated final class MicrophoneVoiceEnhancer {
    static let targetRMSdB: Float = -19
    static let maxGainDB: Float = 30
    static let ceilingDB: Float = -1.5

    private let sampleRate: Float

    // High-pass biquad (Butterworth, 80 Hz), direct form I.
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    // Level tracking (dB, per block).
    private var noiseFloorDB: Float = -60
    private var speechPower: Float = 0       // smoothed linear power of speech blocks
    private var haveSpeech = false
    private var gainDB: Float = 0            // AGC gain currently applied
    private var gateDB: Float = 0            // expander attenuation (<= 0)
    private var limiterGain: Float = 1
    private let limiterReleaseCoef: Float
    private let limiterAttackCoef: Float

    init(sampleRate: Double) {
        let sr = Float(max(8_000, sampleRate))
        self.sampleRate = sr
        let w0 = 2 * Float.pi * 80 / sr
        let cosW = cos(w0), alpha = sin(w0) / (2 * 0.7071)
        let a0 = 1 + alpha
        b0 = (1 + cosW) / 2 / a0
        b1 = -(1 + cosW) / a0
        b2 = (1 + cosW) / 2 / a0
        a1 = -2 * cosW / a0
        a2 = (1 - alpha) / a0
        limiterReleaseCoef = 1 - exp(-1 / (0.08 * sr))
        limiterAttackCoef = 1 - exp(-1 / (0.0003 * sr))
    }

    private static func db(_ power: Float) -> Float { 10 * log10(max(power, 1e-12)) }
    private static func approach(_ value: Float, _ target: Float, dt: Float, tau: Float) -> Float {
        value + (target - value) * (1 - exp(-dt / tau))
    }

    /// Processes one buffer of mono float samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        // High-pass first so the level detector ignores rumble.
        var power: Float = 0
        for i in 0..<count {
            let x = samples[i]
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            samples[i] = y
            power += y * y
        }
        power /= Float(count)
        let blockDB = Self.db(power)
        let dt = Float(count) / sampleRate

        // Noise floor: drops fast, creeps up slowly (so speech never becomes "noise").
        noiseFloorDB = blockDB < noiseFloorDB
            ? Self.approach(noiseFloorDB, blockDB, dt: dt, tau: 0.3)
            : Self.approach(noiseFloorDB, blockDB, dt: dt, tau: 12)
        noiseFloorDB = min(max(noiseFloorDB, -85), -38)

        let speechThreshold = max(noiseFloorDB + 9, -62)
        let isSpeech = blockDB > speechThreshold

        let startGain = gainDB
        let startGate = gateDB
        if isSpeech {
            if haveSpeech {
                speechPower = speechPower + (power - speechPower) * (1 - exp(-dt / 2.0))
            } else {
                speechPower = power
                haveSpeech = true
            }
            let wanted = min(max(Self.targetRMSdB - Self.db(speechPower), 0), Self.maxGainDB)
            if wanted < gainDB {
                gainDB = Self.approach(gainDB, wanted, dt: dt, tau: 0.12)   // loud passage: back off quickly
            } else {
                gainDB = Self.approach(gainDB, wanted, dt: dt, tau: 0.5)
            }
            gateDB = Self.approach(gateDB, 0, dt: dt, tau: 0.02)
        } else {
            // Pause: keep the gain, attenuate residual noise up to 12 dB.
            gateDB = Self.approach(gateDB, -12, dt: dt, tau: 0.25)
        }

        // Interpolate gain across the block (no zipper noise), then limit.
        let gainStart = startGain + startGate, gainEnd = gainDB + gateDB
        let ceiling = powf(10, Self.ceilingDB / 20)
        let step = (gainEnd - gainStart) / Float(count)
        for i in 0..<count {
            let g = powf(10, (gainStart + step * Float(i + 1)) / 20)
            var v = samples[i] * g
            let peak = abs(v)
            let need = peak > ceiling ? ceiling / peak : 1
            if need < limiterGain {
                // Fast (sub-ms) attack; the final clamp catches the first overshooting samples.
                limiterGain += (need - limiterGain) * min(1, limiterAttackCoef * 4)
            } else {
                limiterGain += (1 - limiterGain) * limiterReleaseCoef
            }
            v *= limiterGain
            samples[i] = min(max(v, -ceiling), ceiling)
        }
    }

    // MARK: Sample buffers

    /// A copy of `sample` with processed audio and the same timing, or nil
    /// when the format is not mono 32-bit float PCM (caller keeps the original).
    func enhanced(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mChannelsPerFrame == 1,
              abs(Double(sampleRate) - asbd.mSampleRate) < 1 else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        let count = length / MemoryLayout<Float>.size
        guard count > 0 else { return nil }
        var samples = [Float](repeating: 0, count: count)
        let copied = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                       destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        samples.withUnsafeMutableBufferPointer { process($0.baseAddress!, count: count) }

        var newBlock: CMBlockBuffer?
        let dataLength = count * MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: dataLength, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &newBlock) == kCMBlockBufferNoErr, let newBlock else { return nil }
        let replaced = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: newBlock,
                                          offsetIntoDestination: 0, dataLength: dataLength)
        }
        guard replaced == kCMBlockBufferNoErr else { return nil }
        var result: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: newBlock, formatDescription: format,
            sampleCount: count, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            packetDescriptions: nil, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }
}
