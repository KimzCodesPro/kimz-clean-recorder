import Foundation

// Small, allocation-free DSP blocks. All run per-sample at 48 kHz.

/// RBJ cookbook biquad, transposed direct form II.
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var z1: Float = 0, z2: Float = 0

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// Raw, already-normalized coefficients (a0 = 1).
    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = Float(b0); self.b1 = Float(b1); self.b2 = Float(b2)
        self.a1 = Float(a1); self.a2 = Float(a2)
    }

    private init(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) {
        self.init(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    static let identity = Biquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    static func highPass(_ f: Double, q: Double = 0.707, sr: Double = 48_000) -> Biquad {
        let w = 2 * .pi * f / sr, c = cos(w), alpha = sin(w) / (2 * q)
        return Biquad((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha)
    }

    static func lowPass(_ f: Double, q: Double = 0.707, sr: Double = 48_000) -> Biquad {
        let w = 2 * .pi * f / sr, c = cos(w), alpha = sin(w) / (2 * q)
        return Biquad((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + alpha, -2 * c, 1 - alpha)
    }

    static func peaking(_ f: Double, q: Double, gainDB: Double, sr: Double = 48_000) -> Biquad {
        let a = pow(10, gainDB / 40), w = 2 * .pi * f / sr, c = cos(w), alpha = sin(w) / (2 * q)
        return Biquad(1 + alpha * a, -2 * c, 1 - alpha * a, 1 + alpha / a, -2 * c, 1 - alpha / a)
    }

    static func lowShelf(_ f: Double, gainDB: Double, sr: Double = 48_000) -> Biquad {
        let a = pow(10, gainDB / 40), w = 2 * .pi * f / sr, c = cos(w)
        let alpha = sin(w) / 2 * sqrt(2.0), sa = 2 * sqrt(a) * alpha
        return Biquad(a * ((a + 1) - (a - 1) * c + sa),
                      2 * a * ((a - 1) - (a + 1) * c),
                      a * ((a + 1) - (a - 1) * c - sa),
                      (a + 1) + (a - 1) * c + sa,
                      -2 * ((a - 1) + (a + 1) * c),
                      (a + 1) + (a - 1) * c - sa)
    }

    static func highShelf(_ f: Double, gainDB: Double, sr: Double = 48_000) -> Biquad {
        let a = pow(10, gainDB / 40), w = 2 * .pi * f / sr, c = cos(w)
        let alpha = sin(w) / 2 * sqrt(2.0), sa = 2 * sqrt(a) * alpha
        return Biquad(a * ((a + 1) + (a - 1) * c + sa),
                      -2 * a * ((a - 1) + (a + 1) * c),
                      a * ((a + 1) + (a - 1) * c - sa),
                      (a + 1) - (a - 1) * c + sa,
                      2 * ((a - 1) - (a + 1) * c),
                      (a + 1) - (a - 1) * c - sa)
    }
}

@inline(__always) func coef(ms: Double, sr: Double = 48_000) -> Float {
    Float(exp(-1 / (ms / 1000 * sr)))
}

@inline(__always) private func follow(_ env: inout Float, _ x: Float, _ attack: Float, _ release: Float) {
    let c = x > env ? attack : release
    env = c * env + (1 - c) * x
}

// MARK: - Noise reduction strength

/// Max noise attenuation for DeepFilterNet. Lower = more natural, keeps more soft speech.
enum NoiseStrength: String, CaseIterable, Identifiable {
    case light, balanced, strong, max
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var db: Float {
        switch self {
        case .light: 12
        case .balanced: 24
        case .strong: 40
        case .max: 60      // was 100: above ~60 dB it started cutting soft words
        }
    }
}

// MARK: - Rumble filter

/// High-pass at the start of the chain: removes desk / AC / traffic rumble below the voice.
enum RumbleFilter: String, CaseIterable, Identifiable {
    case gentle, medium, strong
    var id: String { rawValue }
    var label: String {
        switch self {
        case .gentle: "Gentle (80 Hz)"
        case .medium: "Medium (100 Hz)"
        case .strong: "Strong (120 Hz)"
        }
    }
    var shortLabel: String { rawValue.capitalized }
    /// Two biquads in series. Gentle = the original soft 80 Hz slope; Medium/Strong = steep 4th order.
    var stages: (Biquad, Biquad) {
        switch self {
        case .gentle: (Biquad.highPass(80), Biquad.identity)
        case .medium: (Biquad.highPass(100, q: 0.5412), Biquad.highPass(100, q: 1.3066))
        case .strong: (Biquad.highPass(120, q: 0.5412), Biquad.highPass(120, q: 1.3066))
        }
    }
}

// MARK: - Mouth click remover

/// Finds mouth clicks (tongue / saliva "tk" sounds): high-frequency bursts under 4 ms that are
/// 12 dB+ louder than the audio 5–15 ms before AND after them. Consonants ("s", "t", "k") stay
/// loud for 10–40 ms, so they don't match. Only the >5 kHz part of a click is turned down
/// (−18 dB) with a smooth fade; the voice underneath is untouched.
/// Always delays audio by `latency` (even when off) so audio/video sync never changes.
struct MouthClickRemover {
    var enabled = true
    static let latency = 1_088                 // ~23 ms: look 15 ms ahead + start the repair 3 ms early

    private let A = 240, B = 720               // side windows: 5…15 ms away from the center
    private let maxRun = 192                   // 4 ms
    private let ratio: Double = 15.85          // 12 dB
    private let floor: Double = 3.16e-8        // −75 dB: ignore near-silence
    private let attenuation: Float = 0.126     // −18 dB on the high band
    private let smooth: Float = 0.067          // ~0.3 ms gain fade

    // Detection: steep 5 kHz high-pass (phase doesn't matter here).
    private var hp1 = Biquad.highPass(5_000, q: 0.5412)
    private var hp2 = Biquad.highPass(5_000, q: 1.3066)
    private var sq = [Double](repeating: 0, count: 48)   // 1 ms energy window
    private var sqSum: Double = 0
    private var energy = [Double](repeating: 0, count: 2_048)
    private var left: Double = 0, right: Double = 0
    private var runStart = -1
    // Repair: linear-phase split (97-tap low-pass at 4.5 kHz), so low + high == input exactly
    // and turning the high band down can never make anything louder.
    private static let taps: [Float] = {
        let n = 97, m = 48, fc = 4_500.0 / 48_000.0
        var t = (0..<n).map { i -> Double in
            let k = Double(i - m)
            let sinc = k == 0 ? 2 * fc : sin(2 * .pi * fc * k) / (.pi * k)
            let w = 0.42 - 0.5 * cos(2 * .pi * Double(i) / Double(n - 1)) + 0.08 * cos(4 * .pi * Double(i) / Double(n - 1))
            return sinc * w
        }
        let sum = t.reduce(0, +)
        t = t.map { $0 / sum }
        return t.map(Float.init)
    }()
    private var xs = [Float](repeating: 0, count: 2_048)
    private var mark = [Bool](repeating: false, count: 2_048)
    private var gain: Float = 1
    private var n = 0

    mutating func process(_ x: Float) -> Float {
        xs[n & 2_047] = x
        let h = hp2.process(hp1.process(x))
        let e2 = Double(h) * Double(h)
        sqSum += e2 - sq[n % 48]
        sq[n % 48] = e2
        energy[n & 2_047] = max(sqSum, 0) / 48

        // Judge the sample B (15 ms) back: we can now see 15 ms on both sides of it.
        let c = n - B
        if c - B - 1 >= 0 {
            right += energy[(c + B - 1) & 2_047] - energy[(c + A - 1) & 2_047]
            left += energy[(c - A - 1) & 2_047] - energy[(c - B - 1) & 2_047]
            let side = max(left, right) / Double(B - A)
            let ec = energy[c & 2_047]
            let isBurst = enabled && ec > ratio * side && ec > floor
            if isBurst, runStart < 0 {
                runStart = c
            } else if !isBurst, runStart >= 0 {
                if c - runStart <= maxRun {              // short = click; long = consonant, keep
                    let from = max(runStart - 144, n - Self.latency + 1)
                    for i in from..<(c + 48) { mark[i & 2_047] = true }
                }
                runStart = -1
            }
        }

        // Output the sample from `latency` ago, with its high band turned down if it was marked.
        let o = n - Self.latency
        n += 1
        guard o >= 0 else { return 0 }
        let slot = o & 2_047
        let target: Float = mark[slot] ? attenuation : 1
        mark[slot] = false
        gain += (target - gain) * smooth
        let xo = xs[slot]
        if gain > 0.999 { return xo }                     // nothing to fix: exact pass-through
        var lowBand: Float = 0
        Self.taps.withUnsafeBufferPointer { t in
            for k in 0..<t.count { lowBand += t[k] * xs[(o - 48 + k) & 2_047] }
        }
        return lowBand + (xo - lowBand) * gain
    }
}

// MARK: - Keyboard cleanup

/// How far the AI voice gate turns sound down between words (keyboard hits, breaths, room).
/// Independent of NoiseStrength: keep the voice natural (Balanced) and still push key hits way down.
enum KeyboardCleanup: String, CaseIterable, Identifiable {
    case off, light, medium, strong
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var floor: Float {
        switch self {
        case .off: 1          //   0 dB
        case .light: 0.32     // −10 dB
        case .medium: 0.1     // −20 dB
        case .strong: 0.032   // −30 dB
        }
    }
}

// MARK: - Voice presets

enum VoicePreset: String, CaseIterable, Identifiable {
    case clean, natural, warm, soft, bright, broadcast
    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    struct Values {
        var bodyDB: Double      // 140 Hz: chest / fullness
        var mudDB: Double       // 250 Hz: boxiness
        var presenceDB: Double  // ~4 kHz: clarity
        var airDB: Double       // 10 kHz+: crispness
        var compThreshold: Float
        var compRatio: Float
        var compMakeup: Float
        var warmth: Float       // saturation mix when Warmth is on
        var softShelfDB: Double = 0   // shelf from 5 kHz: tames sharpness
        var sibilanceDipDB: Double = 0 // dip at 6.5 kHz: softer "s" sounds
        var clarityDB: Double = 0     // peak at 3 kHz: word clarity without "s" harshness
        var deEssThreshold: Float = 0.30 // high band / whole voice; higher = gentler de-esser
    }

    var values: Values {
        switch self {
        // Clearly different on purpose: up to ~11 dB apart in the bands people hear most.
        // Clean: close to the raw mic, for good full-range mics (e.g. BOYA). Flat tone, very light
        // compression, gentle de-esser. Made after comparing with a DU Recorder sample the owner
        // liked: it kept natural low-mid warmth and open highs that the other styles cut.
        case .clean:     Values(bodyDB: 0, mudDB: 0, presenceDB: 1, airDB: 2, compThreshold: -20, compRatio: 1.5, compMakeup: 2, warmth: 0,
                                deEssThreshold: 0.6)
        case .natural:   Values(bodyDB: 0, mudDB: -2, presenceDB: 2, airDB: 1, compThreshold: -24, compRatio: 2, compMakeup: 4, warmth: 0.1)
        case .warm:      Values(bodyDB: 5, mudDB: -1, presenceDB: -1, airDB: -4, compThreshold: -24, compRatio: 2.5, compMakeup: 5, warmth: 0.4)
        // Soft: for bright / close mics (e.g. Jabra Evolve2 65). Tames the highs, then wins back
        // clarity at 3 kHz and trims low-mid mud. On the owner's Jabra recordings vs Warm:
        // "s" sounds 4.3 dB softer, word clarity +2.4 dB, much less muffled (the first Soft
        // version was too dark: clear words got lost).
        case .soft:      Values(bodyDB: 2, mudDB: -3.5, presenceDB: 0, airDB: -2, compThreshold: -24, compRatio: 2.5, compMakeup: 5, warmth: 0.3,
                                softShelfDB: -5, sibilanceDipDB: -3, clarityDB: 2.5)
        case .bright:    Values(bodyDB: -2, mudDB: -3, presenceDB: 5, airDB: 6, compThreshold: -22, compRatio: 3, compMakeup: 6, warmth: 0.05)
        case .broadcast: Values(bodyDB: 4, mudDB: -5, presenceDB: 5, airDB: 3, compThreshold: -30, compRatio: 5, compMakeup: 10, warmth: 0.3)
        }
    }
}

/// Depth: a deeper, fuller voice. Boosts the chest/body range (below ~160 Hz, where a male
/// voice's fundamental sits) and adds a little low-mid weight, up to +9 dB at 100 %.
struct VoiceDepth {
    private var shelf: Biquad
    private var weight: Biquad
    let amount: Float

    init(amount: Float) {
        self.amount = amount
        let a = Double(min(max(amount, 0), 1))
        shelf = .lowShelf(160, gainDB: 9 * a)
        weight = .peaking(220, q: 1.2, gainDB: 2 * a)
    }

    mutating func process(_ x: Float) -> Float {
        weight.process(shelf.process(x))
    }
}

/// Voice EQ: body, less mud, more presence and air (plus optional softening).
struct VoiceEQ {
    private var body, mud, presence, air, soft, sibilance, clarity: Biquad
    private let softening: Bool

    init(_ v: VoicePreset.Values) {
        body = .peaking(140, q: 0.8, gainDB: v.bodyDB)
        mud = .peaking(250, q: 1.0, gainDB: v.mudDB)
        presence = .peaking(4_000, q: 0.9, gainDB: v.presenceDB)
        air = .highShelf(10_000, gainDB: v.airDB)
        soft = .highShelf(5_000, gainDB: v.softShelfDB)
        sibilance = .peaking(6_500, q: 1.5, gainDB: v.sibilanceDipDB)
        clarity = .peaking(3_000, q: 1.0, gainDB: v.clarityDB)
        softening = v.softShelfDB != 0 || v.sibilanceDipDB != 0 || v.clarityDB != 0
    }

    mutating func process(_ x: Float) -> Float {
        let y = air.process(presence.process(mud.process(body.process(x))))
        return softening ? clarity.process(sibilance.process(soft.process(y))) : y
    }
}

// MARK: - Dynamics

/// Feed-forward compressor with makeup gain: evens out loud and quiet speech.
struct Compressor {
    var thresholdDB: Float = -22
    var ratio: Float = 3
    var makeupDB: Float = 6
    private let attack = coef(ms: 5), release = coef(ms: 120)
    private var envDB: Float = -120

    init(_ v: VoicePreset.Values) {
        thresholdDB = v.compThreshold
        ratio = v.compRatio
        makeupDB = v.compMakeup
    }

    mutating func process(_ x: Float) -> Float {
        let lvl = 20 * log10(max(abs(x), 1e-6))
        follow(&envDB, lvl, attack, release)
        let over = envDB - thresholdDB
        let gainDB = (over > 0 ? -over * (1 - 1 / ratio) : 0) + makeupDB
        return x * pow(10, gainDB / 20)
    }
}

/// AI voice gate: uses DeepFilterNet's per-frame speech confidence (local SNR) to turn down
/// everything between words (keyboard clicks, breaths, leftovers) without touching speech.
/// Measured on a real recording: speech ≈ +33 dB, typing ≈ −8 dB (never above −3 dB).
struct VoiceGate {
    var openAboveDB: Float = 3          // speech confidence that opens the gate
    var holdFrames = 25                 // stay open 250 ms after speech (keeps word endings)
    var floor: Float = 0.1              // closed level (−20 dB)
    private var hold = 0
    private var target: Float = 1
    private(set) var gain: Float = 1
    private let open = coef(ms: 3), close = coef(ms: 80)

    /// Call once per 10 ms DeepFilterNet frame with the SNR it returned.
    mutating func update(snrDB: Float) {
        if snrDB > openAboveDB { hold = holdFrames } else if hold > 0 { hold -= 1 }
        target = hold > 0 ? 1 : floor
    }

    mutating func process(_ x: Float) -> Float {
        let c = target > gain ? open : close
        gain = c * gain + (1 - c) * target
        return x * gain
    }
}

/// Split-band de-esser: turns down only the >4.5 kHz band when "s" sounds dominate.
/// Relative: compares the high band with the whole voice, so it works at any mic level
/// (the old fixed threshold missed close mics like headsets). Up to −12 dB.
struct DeEsser {
    var ratioThreshold: Float = 0.30   // high band / full signal
    var minGain: Float = 0.25          // at most −12 dB
    private var hp = Biquad.highPass(4_500)
    private let attack = coef(ms: 0.5), release = coef(ms: 50), smooth = coef(ms: 2)
    private var envHigh: Float = 0, envFull: Float = 0, gain: Float = 1

    mutating func process(_ x: Float) -> Float {
        let high = hp.process(x)
        let low = x - high
        follow(&envHigh, abs(high), attack, release)
        follow(&envFull, abs(x), attack, release)
        let r = envHigh / (envFull + 1e-6)
        let target = r > ratioThreshold ? max(pow(ratioThreshold / r, 1.5), minGain) : 1
        gain = smooth * gain + (1 - smooth) * target
        return low + high * gain
    }
}

/// Pop reducer: turns down only the <150 Hz band when "p"/"b" air bursts hit the mic.
struct PlosiveReducer {
    var threshold: Float = 0.12
    var minGain: Float = 0.25        // at most ~ -12 dB
    private var lp = Biquad.lowPass(150)
    private let attack = coef(ms: 0.5), release = coef(ms: 40)
    private var env: Float = 0

    mutating func process(_ x: Float) -> Float {
        let low = lp.process(x)
        let high = x - low
        follow(&env, abs(low), attack, release)
        let g = env > threshold ? max(threshold / env, minGain) : 1
        return high + low * g
    }
}

/// Light room-echo reduction: in 3 bands, shortens the decaying "tail" after each word.
/// A fast and a slow envelope are compared; in tails the fast one drops first, so gain drops.
struct RoomEchoReducer {
    var amount: Float = 0.6
    var minGain: Float = 0.32        // at most ~ -10 dB

    private var lowLP = Biquad.lowPass(500)
    private var highHP = Biquad.highPass(3_000)
    private var fast = [Float](repeating: 0, count: 3)
    private var slow = [Float](repeating: 0, count: 3)
    private let fastA = coef(ms: 1), fastR = coef(ms: 15)
    private let slowA = coef(ms: 1), slowR = coef(ms: 250)

    mutating func process(_ x: Float) -> Float {
        let low = lowLP.process(x)
        let rest = x - low
        let high = highHP.process(rest)
        let mid = rest - high
        return band(0, low) + band(1, mid) + band(2, high)
    }

    @inline(__always) private mutating func band(_ i: Int, _ s: Float) -> Float {
        let a = abs(s)
        follow(&fast[i], a, fastA, fastR)
        follow(&slow[i], a, slowA, slowR)
        guard slow[i] > 1e-5 else { return s }
        let ratio = min(fast[i] / slow[i], 1)
        return s * max(pow(ratio, amount), minGain)
    }
}

/// Subtle harmonic warmth (soft saturation), unity gain for small signals.
struct Warmth {
    var amount: Float = 0.25
    private let drive: Float = 2

    @inline(__always) func process(_ x: Float) -> Float {
        x + amount * (tanh(drive * x) / drive - x)
    }
}

/// Power: an "amplified" voice. A fast second compressor brings the quiet parts of each word
/// up toward the loud parts, plus gentle saturation for density, so the voice sounds bigger and
/// louder at the same final loudness (YouTube normalizes everything to about -14 LUFS anyway).
struct Power {
    let amount: Float
    private let threshold: Float, ratio: Float, makeup: Float, drive: Float, mix: Float
    private let attack = coef(ms: 2), release = coef(ms: 60)
    private var envDB: Float = -120

    init(amount: Float) {
        let a = min(max(amount, 0), 1)
        self.amount = a
        threshold = -18 - 12 * a     // -18 ... -30 dBFS
        ratio = 1 + 5 * a            // 1:1 ... 6:1
        makeup = 7 * a               // 0 ... +7 dB
        drive = 1 + 3 * a
        mix = 0.5 * a
    }

    mutating func process(_ x: Float) -> Float {
        let lvl = 20 * log10(max(abs(x), 1e-6))
        follow(&envDB, lvl, attack, release)
        let over = envDB - threshold
        let gainDB = (over > 0 ? -over * (1 - 1 / ratio) : 0) + makeup
        let y = x * pow(10, gainDB / 20)
        return y + mix * (tanh(drive * y) / drive - y)
    }
}

/// Air restore: headset mics like the Jabra Evolve2 65 record only up to 8 kHz, so voices
/// lose their crispness. This rebuilds the missing 8–11 kHz "air" from the voice's own
/// 3–7.5 kHz band using level-independent 2nd/3rd harmonics (a harmonic exciter).
/// Tuned on the owner's voice: restores 8–11 kHz from −36 dB to about −26 dB re 1–4 kHz
/// (his real full-range voice: −25.9 dB), following the voice (correlation 0.90), not adding hiss.
struct AirRestore {
    var amount: Float = 0.65
    private var bandHP = Biquad.highPass(3_000), bandLP = Biquad.lowPass(7_500)
    private var outHP1 = Biquad.highPass(8_500), outHP2 = Biquad.highPass(8_500)
    private var outLP = Biquad.lowPass(11_000)
    private let attack = coef(ms: 1), release = coef(ms: 30)
    private var env: Float = 0

    mutating func process(_ x: Float) -> Float {
        let band = bandLP.process(bandHP.process(x))
        follow(&env, abs(band), attack, release)
        let e = env + 1e-6
        let u = min(max(band / e, -3), 3)
        let harmonics = e * (u * abs(u) + 0.5 * u * u * u)
        let air = outLP.process(outHP2.process(outHP1.process(harmonics)))
        return x + amount * air
    }
}

/// When Air restore runs.
enum AirMode: String, CaseIterable, Identifiable {
    case auto, on, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Auto (headset mics)"
        case .on: "On"
        case .off: "Off"
        }
    }
}

/// Lookahead peak limiter: sees peaks 3 ms early and lowers the gain smoothly, so the
/// waveform is never squared off. The old instant limiter acted like a hard clipper on hot
/// peaks (3,477 clamped samples in 16 s of loud speech, −40 dB distortion = "scratchy");
/// this one clamps 0 samples, with −66 dB distortion on the same material.
/// Method: required gain per sample → min over the next `length` samples (monotonic deque)
/// → box average over `length` (smooth attack that always reaches the target in time)
/// → slow release. Output is delayed by `latency` samples.
struct LookaheadLimiter {
    let ceiling: Float = 0.89               // −1 dBFS
    let length: Int
    var latency: Int { length - 1 }

    private var delay: [Float]
    private var holdRing: [Float]
    private var boxSum: Double
    private var dqIndex: [Int]
    private var dqValue: [Float]
    private var dqHead = 0, dqCount = 0
    private var n = 0
    private var gain: Float = 1
    private let release = coef(ms: 80)

    init(lookahead: Int = 144) {            // 3 ms at 48 kHz
        length = lookahead
        delay = [Float](repeating: 0, count: lookahead)
        holdRing = [Float](repeating: 1, count: lookahead)
        boxSum = Double(lookahead)
        dqIndex = [Int](repeating: 0, count: lookahead + 1)
        dqValue = [Float](repeating: 1, count: lookahead + 1)
    }

    mutating func process(_ x: Float) -> Float {
        let cap = length + 1
        let a = abs(x)
        let required: Float = a > ceiling ? ceiling / a : 1

        // Sliding minimum of `required` over the last `length` samples.
        while dqCount > 0, dqValue[(dqHead + dqCount - 1) % cap] >= required { dqCount -= 1 }
        let back = (dqHead + dqCount) % cap
        dqIndex[back] = n
        dqValue[back] = required
        dqCount += 1
        while dqIndex[dqHead] <= n - length { dqHead = (dqHead + 1) % cap; dqCount -= 1 }
        let hold = dqValue[dqHead]

        // Box average of the held minimum = smooth gain that is low enough when the peak arrives.
        let slot = n % length
        boxSum += Double(hold - holdRing[slot])
        holdRing[slot] = hold
        let target = min(Float(boxSum / Double(length)), 1)
        gain = target < gain ? target : release * gain + (1 - release) * target

        // Output the sample from `latency` samples ago.
        let out = delay[(n + 1) % length] * gain
        delay[slot] = x
        n += 1
        return max(-ceiling, min(ceiling, out))   // safety net; not reached in tests
    }
}

// MARK: - Loudness (ITU-R BS.1770 / EBU R128, integrated, gated)

struct LoudnessMeter {
    // K-weighting at 48 kHz.
    private var shelf = Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                               a1: -1.69065929318241, a2: 0.73248077421585)
    private var rlb = Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    private var subSum: Double = 0
    private var subCount = 0
    private var subBlocks: [Double] = []        // 100 ms mean squares
    private(set) var peak: Float = 0

    mutating func add(_ samples: ArraySlice<Float>) {
        for x in samples {
            peak = max(peak, abs(x))
            let k = Double(rlb.process(shelf.process(x)))
            subSum += k * k
            subCount += 1
            if subCount == 4_800 {
                subBlocks.append(subSum / 4_800)
                subSum = 0
                subCount = 0
            }
        }
    }

    /// Integrated loudness in LUFS, or nil if the recording is (almost) silent.
    var integratedLUFS: Double? {
        guard subBlocks.count >= 4 else { return nil }
        // 400 ms blocks, 75 % overlap.
        var blocks: [Double] = []
        blocks.reserveCapacity(subBlocks.count)
        for i in 3..<subBlocks.count {
            let sum: Double = subBlocks[i - 3] + subBlocks[i - 2] + subBlocks[i - 1] + subBlocks[i]
            blocks.append(sum / 4)
        }
        func lufs(_ p: Double) -> Double { -0.691 + 10 * log10(max(p, 1e-12)) }
        let audible = blocks.filter { lufs($0) > -70 }
        guard !audible.isEmpty else { return nil }
        let relGate = lufs(audible.reduce(0, +) / Double(audible.count)) - 10
        let gated = audible.filter { lufs($0) > relGate }
        guard !gated.isEmpty else { return nil }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }
}

/// Simple thread-safe box.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func update(_ f: (inout T) -> Void) { lock.lock(); f(&value); lock.unlock() }
}
