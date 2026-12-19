import Foundation

/// Collects 20 ms level blocks from the raw mic during Auto setup. Fed on the audio queue.
final class InputAnalyzer: @unchecked Sendable {
    struct Block {
        var rmsDB: Float     // average level
        var peakDB: Float    // loudest sample
        var lowEnergy: Float // energy below ~150 Hz (rumble)
        var energy: Float
    }

    private let lock = NSLock()
    private var blocks: [Block] = []
    private var sum: Float = 0, low: Float = 0, peak: Float = 0, count = 0
    private var lowPass = Biquad.lowPass(150)

    func feed(_ input: UnsafeBufferPointer<Float>) {
        lock.lock(); defer { lock.unlock() }
        for x in input {
            let l = lowPass.process(x)
            sum += x * x
            low += l * l
            peak = max(peak, abs(x))
            count += 1
            if count == 960 {
                blocks.append(Block(rmsDB: 10 * log10(max(sum / 960, 1e-12)),
                                    peakDB: 20 * log10(max(peak, 1e-6)),
                                    lowEnergy: low, energy: sum))
                sum = 0; low = 0; peak = 0; count = 0
            }
        }
    }

    /// Returns the blocks so far and starts a new phase.
    func take() -> [Block] {
        lock.lock(); defer { lock.unlock() }
        let b = blocks
        blocks.removeAll()
        return b
    }
}

/// What Auto setup measured and chose.
struct AutoSetupResult {
    var preset: VoicePreset
    var depth: Double
    var power: Double
    var strength: NoiseStrength
    var keyboard: KeyboardCleanup
    var rumble: RumbleFilter
    var gain: Double?            // nil = couldn't measure the voice, mic volume unchanged
    var measured: String
    var warnings: [String]
}

enum AutoSetup {
    static let quietSeconds = 3
    static let talkSeconds = 5

    /// quiet: 3 s of silence (room noise). talk: 5 s of normal speech.
    static func decide(quiet: [InputAnalyzer.Block], talk: [InputAnalyzer.Block], headset: Bool) -> AutoSetupResult {
        var warnings: [String] = []
        let q = Array(quiet.dropFirst(15))             // skip the button click
        let floor = percentile(q.map(\.rmsDB), 0.5)
        if percentile(q.map(\.rmsDB), 0.9) - floor > 15 {
            warnings.append("It wasn't quiet in the first 3 seconds (talking or typing?), so the room numbers may be off. Run it again if the result looks wrong.")
        }
        let qEnergy = q.reduce(Float(0)) { $0 + $1.energy }
        let lowShare = qEnergy > 0 ? q.reduce(Float(0)) { $0 + $1.lowEnergy } / qEnergy : 0

        // Voice style: headsets are already bright and thin → Soft + a little depth.
        let preset: VoicePreset = headset ? .soft : .natural
        let depth = headset ? 0.1 : 0
        // Noise: quiet rooms keep the most natural voice; anything else gets Strong (never Max).
        let strength: NoiseStrength = floor < -62 ? .balanced : .strong
        let keyboard: KeyboardCleanup = floor > -45 ? .strong : .medium
        // Mostly-low noise (AC, desk, traffic) → steeper rumble filter. 120 Hz is left to the user:
        // it can thin out a deep voice.
        let rumble: RumbleFilter = lowShare > 0.5 && floor > -60 ? .medium : .gentle

        // Voice: blocks at least 15 dB above the room.
        let speech = talk.filter { $0.rmsDB > floor + 15 }
        var gain: Double?
        var measured = "Room \(db(floor))"
        if speech.count < 25 {
            warnings.append("I didn't hear you talk. Check the mic is selected and close to you, then run it again. Mic volume was left as it is.")
        } else {
            let meanPower = speech.reduce(Float(0)) { $0 + pow(10, $1.rmsDB / 10) } / Float(speech.count)
            let voice = 10 * log10(meanPower)
            let peaks = percentile(speech.map(\.peakDB), 0.95)
            let snr = voice - floor
            // Loud words should land just under the −6 dB marker on the meter.
            let needed = pow(10, Double(-6 - peaks) / 20)
            gain = (min(max(needed, 0.25), 2) * 20).rounded() / 20
            measured = "Room \(db(floor)) · Voice \(db(voice)) · Loud words \(db(peaks)) · Voice is \(Int(snr.rounded())) dB above the room"
            if peaks > -1 {
                warnings.append("Your mic is clipping before the app. Turn down the mic's own gain, or the Input volume in System Settings → Sound.")
            }
            if needed > 2 {
                warnings.append("Your voice is quiet even at 200%. Move closer to the mic, or raise the Input volume in System Settings → Sound.")
            }
            if snr < 25 {
                warnings.append("Your voice is only \(Int(snr.rounded())) dB above the room noise. Move the mic closer (10–20 cm from your mouth) for a cleaner sound.")
            }
        }
        if floor > -45 {
            warnings.append("The room is noisy (\(db(floor))). Close windows, turn off fans or AC if you can.")
        }
        return AutoSetupResult(preset: preset, depth: depth, power: 0, strength: strength,
                               keyboard: keyboard, rumble: rumble, gain: gain,
                               measured: measured, warnings: warnings)
    }

    private static func percentile(_ v: [Float], _ p: Double) -> Float {
        guard !v.isEmpty else { return -120 }
        let s = v.sorted()
        return s[min(Int(Double(s.count - 1) * p), s.count - 1)]
    }

    private static func db(_ v: Float) -> String { "\(Int(v.rounded())) dB" }
}
