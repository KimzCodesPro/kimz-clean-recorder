import CoreMedia

/// Mic chain:
/// rumble filter → DeepFilterNet → voice gate → mouth click remover → mic gain → mic match → pop reducer → room echo
/// → depth (bass) → EQ → compressor → power → air restore → de-esser → warmth → limiter
/// Runs on the mic's audio queue. Output timestamps are corrected for DeepFilterNet's delay.
final class AudioProcessor {
    struct Params: Equatable {
        var noiseCancel = true
        var noiseStrength = NoiseStrength.strong
        var enhance = true            // EQ + compressor + de-esser (shaped by preset)
        var preset = VoicePreset.natural
        var gain: Float = 1           // linear, 0...2 (0 % ... 200 %)
        var popReducer = true
        var roomEcho = false
        var keyboardCleanup = KeyboardCleanup.medium  // AI gate between words
        var warmth = false
        var depth: Float = 0          // 0...1, deeper / stronger bass
        var power: Float = 0          // 0...1, bigger, "amplified" voice
        var airRestore = false        // rebuild >8 kHz for headset mics
        var mouthClicks = true        // remove short tongue / saliva clicks
        var rumble = RumbleFilter.gentle
        var hearOriginal = false      // monitor plays the untouched mic (before/after check)
        var micMatch: [Float] = []    // Mic match EQ gains for the selected mic (empty = off)
    }

    let params = Locked(Params())
    /// Where processed audio goes while recording (nil when idle).
    let sink = Locked<MovieWriter?>(nil)
    /// Live headphone monitoring (nil when off).
    let monitor = Locked<Monitor?>(nil)
    /// Auto setup measurement (raw mic, before anything). Nil except during the 8 s check.
    let analyzer = Locked<InputAnalyzer?>(nil)
    /// Mic match measurement (raw mic spectrum). Nil except during the 15 s listen.
    let spectrum = Locked<SpectrumAnalyzer?>(nil)
    /// Mic INPUT peak level 0...1 (raw mic × mic volume, before any processing), about 20 times
    /// per second, on the audio queue. It used to show the processed output, which the compressor,
    /// Power and limiter always push near full scale, so it read "too hot" at any mic volume.
    var onLevel: (@Sendable (Float) -> Void)?

    private static let sr = 48_000.0

    private let dfn: OpaquePointer?
    private let frameLength: Int
    private var dfnAtten: Float?
    private var builtPreset: VoicePreset?

    private var builtRumble: RumbleFilter?
    private var rumble1 = Biquad.identity, rumble2 = Biquad.identity
    private var clicks = MouthClickRemover()
    private var builtMatch: [Float]?
    private var matchEQ = MicMatchEQ(gains: [])
    private var plosive = PlosiveReducer()
    private var roomEcho = RoomEchoReducer()
    private var gate = VoiceGate()
    private var eq = VoiceEQ(VoicePreset.natural.values)
    private var compressor = Compressor(VoicePreset.natural.values)
    private var deEsser = DeEsser()
    private var warmth = Warmth()
    private var depth = VoiceDepth(amount: 0)
    private var power = Power(amount: 0)
    private var air = AirRestore()
    private var limiter = LookaheadLimiter()

    private var pending: [Float] = []         // high-passed input waiting for a full DFN frame
    private var frameOut: [Float]
    private var out: [Float] = []
    private var toDrop: Int                   // DFN latency still to discard
    // Limiter (3 ms) + click remover (~23 ms) delays, discarded at the output so audio stays in sync.
    private var warmup = LookaheadLimiter().latency + MouthClickRemover.latency

    // Timing: input sample index <-> host time, refreshed every buffer (no clock drift).
    private var inputCount: Int64 = 0
    private var outputCount: Int64 = 0
    private var anchorIndex: Int64 = 0
    private var anchorTime = CMTime.zero

    private var peak: Float = 0
    private var peakCount = 0

    init() {
        dfn = dfn_create(NoiseStrength.strong.db)
        frameLength = dfn.map { Int(dfn_frame_length($0)) } ?? 480
        toDrop = dfn.map { Int(dfn_latency_samples($0)) } ?? 0
        frameOut = [Float](repeating: 0, count: frameLength)
        pending.reserveCapacity(frameLength * 8)
        out.reserveCapacity(frameLength * 8)
    }

    deinit { if let dfn { dfn_free(dfn) } }

    var isNoiseModelLoaded: Bool { dfn != nil }

    func process(_ input: UnsafeBufferPointer<Float>, pts: CMTime) {
        let p = params.get()
        let atten = p.noiseCancel ? p.noiseStrength.db : 0   // 0 = pass-through, same latency
        if let dfn, dfnAtten != atten {
            dfn_set_attenuation(dfn, atten)
            dfnAtten = atten
        }
        if builtPreset != p.preset {
            let v = p.preset.values
            eq = VoiceEQ(v)
            compressor = Compressor(v)
            warmth.amount = v.warmth
            deEsser.ratioThreshold = v.deEssThreshold
            builtPreset = p.preset
        }
        if builtRumble != p.rumble {
            (rumble1, rumble2) = p.rumble.stages
            builtRumble = p.rumble
        }
        clicks.enabled = p.mouthClicks
        analyzer.get()?.feed(input)
        spectrum.get()?.feed(input)
        if builtMatch != p.micMatch {
            matchEQ = MicMatchEQ(gains: p.micMatch)
            builtMatch = p.micMatch
        }

        let writer = sink.get()
        writer?.appendRaw(Array(input))

        if depth.amount != p.depth { depth = VoiceDepth(amount: p.depth) }
        if power.amount != p.power { power = Power(amount: p.power) }

        anchorIndex = inputCount
        anchorTime = pts
        inputCount += Int64(input.count)

        for x in input {
            pending.append(rumble2.process(rumble1.process(x)))
            peak = max(peak, abs(x * p.gain))
        }
        peakCount += input.count
        if peakCount >= 2_400 { // ~50 ms
            let db = 20 * log10(max(peak, 1e-5))
            onLevel?(min(max((db + 60) / 60, 0), 1))   // −60 dBFS … 0 dBFS
            peak = 0
            peakCount = 0
        }

        out.removeAll(keepingCapacity: true)
        var start = 0
        if let dfn {
            while pending.count - start >= frameLength {
                let snr = pending.withUnsafeBufferPointer { inBuf in
                    frameOut.withUnsafeMutableBufferPointer { outBuf in
                        dfn_process(dfn, inBuf.baseAddress! + start, outBuf.baseAddress!)
                    }
                }
                // The gate needs the model's speech estimate, so it only runs with noise cancel on.
                gate.floor = p.keyboardCleanup.floor
                gate.update(snrDB: p.noiseCancel && p.keyboardCleanup != .off ? snr : 100)
                writer?.logFrame(snrDB: snr, gateGain: gate.gain)
                for y in frameOut { post(y, p) }
                start += frameLength
            }
        } else {
            for y in pending { post(y, p) }
            start = pending.count
        }
        pending.removeFirst(start)

        // Before/after check: hear the untouched mic at the same volume.
        if p.hearOriginal { monitor.get()?.push(input.map { $0 * p.gain }) }
        guard !out.isEmpty else { return }

        // Output sample m (after dropping the latency) lines up with input sample m.
        let offset = Double(outputCount - anchorIndex) / Self.sr
        let outPTS = anchorTime + CMTime(seconds: offset, preferredTimescale: 48_000)
        outputCount += Int64(out.count)

        sink.get()?.appendAudio(out, at: outPTS)
        if !p.hearOriginal { monitor.get()?.push(out) }
    }

    @inline(__always) private func post(_ y: Float, _ p: Params) {
        if toDrop > 0 { toDrop -= 1; return }
        var s = clicks.process(gate.process(y)) * p.gain
        if !p.micMatch.isEmpty { s = matchEQ.process(s) }
        if p.popReducer { s = plosive.process(s) }
        if p.roomEcho { s = roomEcho.process(s) }
        if p.depth > 0 { s = depth.process(s) }
        if p.enhance {
            s = eq.process(s)
            s = compressor.process(s)
            if p.power > 0 { s = power.process(s) }
        }
        if p.airRestore { s = air.process(s) }
        if p.enhance {
            s = deEsser.process(s)
        }
        if p.warmth { s = warmth.process(s) }
        s = limiter.process(s)
        if warmup > 0 { warmup -= 1; return }  // keeps audio in sync with video
        out.append(s)
    }
}
