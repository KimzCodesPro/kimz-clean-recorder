import Foundation
import Accelerate

/// Mic match: makes one mic sound like another (e.g. BOYA → MacBook mic).
/// 1. Listen to the reference mic for 15 s and save its voice spectrum (1/3-octave bands).
/// 2. Listen to another mic for 15 s; the difference becomes a gentle EQ (±6 dB max)
///    applied whenever that mic is selected.
enum MicMatch {
    static let centers: [Double] = [125, 160, 200, 250, 315, 400, 500, 630, 800, 1_000, 1_250,
                                    1_600, 2_000, 2_500, 3_150, 4_000, 5_000, 6_300, 8_000, 10_000]
    static let seconds = 15

    /// EQ gains (dB) that move `mic` toward `reference`. Level-neutral (300 Hz–3 kHz average = 0),
    /// lightly smoothed across neighbours and capped at ±6 dB.
    static func correction(reference: [Double], mic: [Double]) -> [Double] {
        guard reference.count == centers.count, mic.count == centers.count else { return [] }
        var d = zip(reference, mic).map { $0 - $1 }
        let mid = centers.indices.filter { centers[$0] >= 300 && centers[$0] <= 3_000 }
        let offset = mid.map { d[$0] }.reduce(0, +) / Double(mid.count)
        d = d.map { $0 - offset }
        return d.indices.map { i in
            let l = d[max(i - 1, 0)], r = d[min(i + 1, d.count - 1)]
            return min(max(0.2 * l + 0.6 * d[i] + 0.2 * r, -6), 6)
        }
    }

    /// "Bass +1 dB · Air +4 dB" — the parts of the EQ that actually change something.
    static func summary(_ gains: [Double]) -> String {
        guard gains.count == centers.count else { return "" }
        let groups: [(String, ClosedRange<Double>)] = [("Bass", 125...250), ("Body", 315...800),
                                                         ("Clarity", 1_000...2_500), ("Presence", 3_150...5_000),
                                                         ("Air", 6_300...10_000)]
        let parts = groups.compactMap { name, range -> String? in
            let g = centers.indices.filter { range.contains(centers[$0]) }.map { gains[$0] }
            let avg = g.reduce(0, +) / Double(g.count)
            guard abs(avg) >= 1 else { return nil }
            return "\(name) \(avg > 0 ? "+" : "−")\(Int(abs(avg).rounded())) dB"
        }
        return parts.isEmpty ? "already very close, tiny changes only" : parts.joined(separator: " · ")
    }
}

/// The correction EQ: one 1/3-octave peaking filter per band.
struct MicMatchEQ {
    private var filters: [Biquad] = []

    init(gains: [Float]) {
        for (c, g) in zip(MicMatch.centers, gains) where abs(g) > 0.05 {
            filters.append(.peaking(c, q: 4.32, gainDB: Double(g)))
        }
    }

    mutating func process(_ x: Float) -> Float {
        var y = x
        for i in filters.indices { y = filters[i].process(y) }
        return y
    }
}

/// Measures the voice spectrum of the raw mic during Mic match (2048-point FFT, 50% overlap).
/// Only frames within 25 dB of the loudest count, so pauses and room noise don't skew it.
final class SpectrumAnalyzer: @unchecked Sendable {
    private static let n = 2_048
    private let log2n = vDSP_Length(11)
    private let setup: FFTSetup
    private var window = [Float](repeating: 0, count: SpectrumAnalyzer.n)
    private var buffer: [Float] = []
    private var levels: [Float] = []
    private var bands: [[Double]] = []
    private let bins: [Range<Int>]
    private let lock = NSLock()
    private var real = [Float](repeating: 0, count: SpectrumAnalyzer.n / 2)
    private var imag = [Float](repeating: 0, count: SpectrumAnalyzer.n / 2)
    private var frame = [Float](repeating: 0, count: SpectrumAnalyzer.n)

    init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&window, vDSP_Length(Self.n), Int32(vDSP_HANN_NORM))
        let binHz = 48_000.0 / Double(Self.n)
        bins = MicMatch.centers.map { c in
            let lo = Int((c / pow(2, 1.0 / 6) / binHz).rounded(.up))
            let hi = Int((c * pow(2, 1.0 / 6) / binHz).rounded(.up))
            return lo..<max(hi, lo + 1)
        }
        buffer.reserveCapacity(Self.n * 2)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func feed(_ input: UnsafeBufferPointer<Float>) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(contentsOf: input)
        while buffer.count >= Self.n {
            analyze()
            buffer.removeFirst(Self.n / 2)
        }
    }

    private func analyze() {
        var meanSquare: Float = 0
        buffer.withUnsafeBufferPointer { b in vDSP_measqv(b.baseAddress!, 1, &meanSquare, vDSP_Length(Self.n)) }
        levels.append(10 * log10(max(meanSquare, 1e-14)))
        vDSP_vmul(buffer, 1, window, 1, &frame, 1, vDSP_Length(Self.n))
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }
        bands.append(bins.map { r in
            r.reduce(0.0) { sum, k in
                guard k > 0, k < Self.n / 2 else { return sum }
                return sum + Double(real[k] * real[k] + imag[k] * imag[k])
            }
        })
    }

    /// Average voice spectrum in dB per band, or nil if there wasn't enough talking.
    func profile() -> [Double]? {
        lock.lock(); defer { lock.unlock() }
        guard levels.count >= 40 else { return nil }
        let sorted = levels.sorted()
        let loud = sorted[Int(Double(sorted.count - 1) * 0.98)]
        let keep = levels.indices.filter { levels[$0] > loud - 25 }
        guard keep.count >= 40 else { return nil }      // ~1 s of actual speech
        return MicMatch.centers.indices.map { b in
            let mean = keep.reduce(0.0) { $0 + bands[$1][b] } / Double(keep.count)
            return 10 * log10(max(mean, 1e-20))
        }
    }
}
