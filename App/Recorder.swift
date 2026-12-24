import SwiftUI
import ScreenCaptureKit
import AVFoundation
import Carbon.HIToolbox

enum RecState { case idle, recording, paused, saving }

struct MicMatchReference {
    var id: String
    var name: String
    var bands: [Double]
}

enum MicMatchPhase: Equatable {
    case idle
    case listening(Int)   // seconds left
    case done(String)

    var isListening: Bool { if case .listening = self { true } else { false } }
}

struct AutoSetupUndo {
    var preset: VoicePreset, depth: Double, power: Double, enhance: Bool, noiseCancel: Bool
    var strength: NoiseStrength, keyboard: KeyboardCleanup, rumble: RumbleFilter, gain: Double
}

enum AutoSetupPhase {
    case idle
    case quiet(Int)     // seconds left
    case talk(Int)
    case done(AutoSetupResult, AutoSetupUndo)

    var isRunning: Bool {
        switch self {
        case .quiet, .talk: true
        case .idle, .done: false
        }
    }
}

/// The app's single source of truth: screens, mics, audio settings, and the recording lifecycle.
@MainActor
final class Recorder: ObservableObject {
    /// The app's single recorder, for the app delegate's quit handling.
    static weak var current: Recorder?

    // Screens
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var selectedDisplayID: CGDirectDisplayID? = nil

    // Mics (can change while recording)
    @Published private(set) var mics: [MicInfo] = []
    @Published var selectedMicID: String? = nil {
        didSet {
            guard selectedMicID != oldValue else { return }
            if micInUse { mic.select(deviceID: selectedMicID) }  // otherwise used on next start
            // A mic the user picked becomes the default; a temporary fallback doesn't.
            if !autoSelectingMic, let id = selectedMicID {
                UserDefaults.standard.set(id, forKey: Pref.micID)
                UserDefaults.standard.set(mics.first { $0.id == id }?.name, forKey: Pref.micName)
            }
            pushParams()   // Mic match EQ follows the selected mic
        }
    }
    /// 0 ... 2 (0 % ... 200 %).
    @Published var micGain: Double { didSet { pushParams(); save(micGain, Pref.micGain) } }
    @Published var noiseCancel: Bool { didSet { pushParams(); save(noiseCancel, Pref.noiseCancel) } }
    @Published var enhance: Bool { didSet { pushParams(); save(enhance, Pref.enhance) } }
    @Published var preset: VoicePreset { didSet { pushParams(); save(preset.rawValue, Pref.preset) } }
    @Published var noiseStrength: NoiseStrength { didSet { pushParams(); save(noiseStrength.rawValue, Pref.noiseStrength) } }
    @Published var popReducer: Bool { didSet { pushParams(); save(popReducer, Pref.popReducer) } }
    @Published var roomEcho: Bool { didSet { pushParams(); save(roomEcho, Pref.roomEcho) } }
    /// AI cleanup between words (keyboard hits, breaths). Independent of noise strength.
    @Published var keyboardCleanup: KeyboardCleanup { didSet { pushParams(); save(keyboardCleanup.rawValue, Pref.keyboardCleanup) } }
    @Published var warmth: Bool { didSet { pushParams(); save(warmth, Pref.warmth) } }
    /// 0 ... 1: deeper voice / stronger bass.
    @Published var depth: Double { didSet { pushParams(); save(depth, Pref.depth) } }
    /// 0 ... 1: bigger, "amplified" voice (density + saturation).
    @Published var power: Double { didSet { pushParams(); save(power, Pref.power) } }
    @Published var airMode: AirMode { didSet { pushParams(); save(airMode.rawValue, Pref.airMode) } }
    /// Removes short tongue / saliva clicks.
    @Published var mouthClicks: Bool { didSet { pushParams(); save(mouthClicks, Pref.mouthClicks) } }
    /// High-pass for desk / AC / traffic rumble.
    @Published var rumble: RumbleFilter { didSet { pushParams(); save(rumble.rawValue, Pref.rumble) } }
    /// While "Hear yourself" is on: play the untouched mic instead of the processed voice.
    @Published var hearOriginal = false { didSet { pushParams() } }
    @Published private(set) var autoSetup: AutoSetupPhase = .idle
    /// Mic match: the mic everything else is matched to, and each matched mic's EQ.
    @Published private(set) var micMatchReference: MicMatchReference?
    @Published private(set) var micMatches: [String: [Double]] = [:]
    @Published var micMatchOn: Bool { didSet { pushParams(); save(micMatchOn, Pref.micMatchOn) } }
    @Published private(set) var micMatchPhase: MicMatchPhase = .idle
    var selectedMicName: String { mics.first { $0.id == selectedMicID }?.name ?? "this mic" }
    var selectedMicMatch: [Double]? { selectedMicID.flatMap { micMatches[$0] } }
    /// Native sample rate of the selected mic (16 kHz for headsets like the Jabra Evolve2 65).
    @Published private(set) var micSampleRate: Double = 48_000 { didSet { pushParams() } }
    /// Mic records only up to ~8–12 kHz (headset / Bluetooth / call-quality mic).
    var isHeadsetMic: Bool { micSampleRate < 32_000 }
    var airRestoreActive: Bool { airMode == .on || (airMode == .auto && isHeadsetMic) }
    /// Hear the processed voice live (use headphones).
    @Published var monitoring = false { didSet { setMonitoring(monitoring); updateMicActivity(); pushParams() } }
    @Published private(set) var level: Float = 0

    // Recording
    @Published private(set) var state: RecState = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var lastRecording: URL?
    @Published var errorMessage: String?

    var isNoiseModelLoaded: Bool { processor.isNoiseModelLoaded }

    private let mic = MicCapture()
    private let processor = AudioProcessor()
    private let screen = ScreenCapture()
    private let monitor = Monitor()
    private var writer: MovieWriter?
    private var bootstrapped = false
    // Energy: the mic and AI processing run only while a window/panel is open, while
    // recording, or while monitoring. Otherwise the app sits idle in the menu bar.
    private var micAllowed = false
    private var visibleSurfaces = 0
    private var micInUse = false
    private var hiddenWindow: NSWindow?
    private var timerTask: Task<Void, Never>?
    private var startDate = Date()
    private var pausedTotal: TimeInterval = 0
    private var pauseStart: Date?

    init() {
        Pref.registerDefaults()
        defer { Recorder.current = self }
        let d = UserDefaults.standard
        micGain = d.double(forKey: Pref.micGain)
        noiseCancel = d.bool(forKey: Pref.noiseCancel)
        enhance = d.bool(forKey: Pref.enhance)
        preset = VoicePreset(rawValue: d.string(forKey: Pref.preset) ?? "") ?? .natural
        noiseStrength = NoiseStrength(rawValue: d.string(forKey: Pref.noiseStrength) ?? "") ?? .strong
        popReducer = d.bool(forKey: Pref.popReducer)
        roomEcho = d.bool(forKey: Pref.roomEcho)
        // Migrate the old on/off switch: off stays off, on becomes Medium (the old Strong-equivalent depth).
        keyboardCleanup = !d.bool(forKey: Pref.expander) ? .off
            : KeyboardCleanup(rawValue: d.string(forKey: Pref.keyboardCleanup) ?? "") ?? .medium
        warmth = d.bool(forKey: Pref.warmth)
        depth = d.double(forKey: Pref.depth)
        power = d.double(forKey: Pref.power)
        airMode = AirMode(rawValue: d.string(forKey: Pref.airMode) ?? "") ?? .auto
        mouthClicks = d.bool(forKey: Pref.mouthClicks)
        rumble = RumbleFilter(rawValue: d.string(forKey: Pref.rumble) ?? "") ?? .gentle
        micMatchOn = d.bool(forKey: Pref.micMatchOn)
        if let r = d.dictionary(forKey: Pref.micMatchReference), let id = r["id"] as? String,
           let name = r["name"] as? String, let bands = r["bands"] as? [Double] {
            micMatchReference = MicMatchReference(id: id, name: name, bands: bands)
        }
        micMatches = (d.dictionary(forKey: Pref.micMatches) as? [String: [Double]]) ?? [:]
        selectedMicID = d.string(forKey: Pref.micID)
        pushParams()
    }

    // MARK: - Setup

    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        AppTheme(rawValue: UserDefaults.standard.string(forKey: Pref.theme) ?? "")?.apply()

        mic.onSamples = { [processor] buf, pts in processor.process(buf, pts: pts) }
        processor.onLevel = { [weak self] v in Task { @MainActor in self?.level = v } }
        mic.onDevicesChanged = { [weak self] in self?.refreshMics() }
        mic.onSourceRate = { [weak self] rate in self?.micSampleRate = rate }
        screen.onError = { [weak self] err in
            Task { @MainActor in
                self?.errorMessage = "Screen capture stopped: \(err.localizedDescription)"
                await self?.stop()
            }
        }

        Task {
            if await AVCaptureDevice.requestAccess(for: .audio) {
                micAllowed = true
                refreshMics()
                updateMicActivity()
            } else {
                errorMessage = "Allow microphone access in System Settings → Privacy & Security → Microphone."
            }
            await refreshDisplays()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { await self?.refreshDisplays() } }

        // ⌃⌘R record/stop, ⌃⌘P pause/resume (⌘⇧R is taken by browsers' hard reload).
        Hotkeys.shared.register(id: 1, keyCode: kVK_ANSI_R, modifiers: cmdKey | controlKey) { [weak self] in
            Task { await self?.toggleRecord() }
        }
        Hotkeys.shared.register(id: 2, keyCode: kVK_ANSI_P, modifiers: cmdKey | controlKey) { [weak self] in
            self?.togglePause()
        }
    }

    /// Call when the main window or menu bar panel appears / disappears.
    func surfaceAppeared() {
        visibleSurfaces += 1
        updateMicActivity()
    }

    func surfaceDisappeared() {
        visibleSurfaces = max(0, visibleSurfaces - 1)
        updateMicActivity()
    }

    /// Starts the mic + processing only when something needs it; stops them otherwise,
    /// so a closed window means ~0% CPU and no orange mic dot.
    private func updateMicActivity() {
        let needed = micAllowed && (visibleSurfaces > 0 || state != .idle || monitoring)
        guard needed != micInUse else { return }
        micInUse = needed
        if needed {
            mic.select(deviceID: selectedMicID)
        } else {
            mic.stop()
            level = 0
        }
    }

    private var autoSelectingMic = false

    func refreshMics() {
        mics = MicCapture.availableMics()
        autoSelectingMic = true
        defer { autoSelectingMic = false }
        let saved = UserDefaults.standard.string(forKey: Pref.micID)
        if state == .idle, let saved, mics.contains(where: { $0.id == saved }) {
            selectedMicID = saved                     // your default mic is connected: use it
        } else if selectedMicID == nil || !mics.contains(where: { $0.id == selectedMicID }) {
            // Default not connected (or the current mic was unplugged): use another for now.
            selectedMicID = mic.currentDeviceID ?? MicCapture.defaultMicID() ?? mics.first?.id
        }
    }

    /// Defaults that aren't connected right now, e.g. ["screen “MSI G271CQR”"].
    private var missingDefaults: [String] {
        let d = UserDefaults.standard
        var missing: [String] = []
        if let key = d.string(forKey: Pref.displayKey), !displays.contains(where: { $0.key == key }) {
            missing.append("screen “\(d.string(forKey: Pref.displayName) ?? "your default screen")”")
        }
        if let id = d.string(forKey: Pref.micID), !mics.contains(where: { $0.id == id }) {
            missing.append("mic “\(d.string(forKey: Pref.micName) ?? "your default mic")”")
        }
        return missing
    }

    /// Before recording: if a default screen or mic isn't connected, ask first.
    private func confirmMissingDefaults() -> Bool {
        let missing = missingDefaults
        guard !missing.isEmpty else { return true }
        let screen = displays.first { $0.id == selectedDisplayID }?.name ?? "no screen"
        let micName = mics.first { $0.id == selectedMicID }?.name ?? "no mic"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Your default \(missing.joined(separator: " and ")) \(missing.count == 1 ? "isn't" : "aren't") connected"
        alert.informativeText = "If you continue, the recording will use:\n• Screen: \(screen)\n• Mic: \(micName)"
        alert.addButton(withTitle: "Continue recording")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The user picked a screen: use it and remember it as the default for next launches.
    func selectDisplay(_ id: CGDirectDisplayID) {
        guard state == .idle, let d = displays.first(where: { $0.id == id }) else { return }
        selectedDisplayID = id
        UserDefaults.standard.set(d.key, forKey: Pref.displayKey)
        UserDefaults.standard.set(d.name, forKey: Pref.displayName)
    }

    func refreshDisplays() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            displays = content.displays.map { DisplayInfo.make(from: $0) }
            // Never switch screens in the middle of a recording.
            if state == .idle {
                let saved = UserDefaults.standard.string(forKey: Pref.displayKey)
                if let match = displays.first(where: { $0.key == saved }) {
                    selectedDisplayID = match.id          // your default screen is connected: use it
                } else if selectedDisplayID == nil || !displays.contains(where: { $0.id == selectedDisplayID }) {
                    selectedDisplayID = displays.first?.id // default not connected: use another for now, keep the default saved
                }
            }
            for d in content.displays {
                let img = await ScreenCapture.thumbnail(of: d)
                if let i = displays.firstIndex(where: { $0.id == d.displayID }) { displays[i].thumbnail = img }
            }
        } catch {
            errorMessage = "Allow screen recording in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen the app."
        }
    }

    // MARK: - Recording

    func toggleRecord() async {
        if state == .idle {
            await record()
        } else {
            await stop()
        }
    }

    /// Record button / hotkey: checks the default screen and mic first.
    func record() async {
        guard state == .idle, confirmMissingDefaults() else { return }
        await start()
    }

    func togglePause() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        switch state {
        case .recording:
            writer?.pause(at: now)
            pauseStart = Date()
            state = .paused
        case .paused:
            writer?.resume(at: now)
            if let p = pauseStart { pausedTotal += Date().timeIntervalSince(p) }
            pauseStart = nil
            state = .recording
        case .idle, .saving:
            break
        }
    }

    func start() async {
        guard state == .idle, let displayID = selectedDisplayID else { return }
        errorMessage = nil
        if micAllowed && !micInUse {   // e.g. started with the hotkey while the window is closed
            micInUse = true
            mic.select(deviceID: selectedMicID)
        }
        let d = UserDefaults.standard
        let fps = d.integer(forKey: Pref.fps)
        let quality = VideoQuality(rawValue: d.string(forKey: Pref.quality) ?? "") ?? .high

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw RecorderError.message("That screen is no longer connected.")
            }
            // Keep this app's own windows (control panel, menu bar panel) out of the video.
            let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let (w, h) = DisplayInfo.pixelSize(display)

            let url = try Pref.newRecordingURL()
            let wavURL = d.bool(forKey: Pref.saveWav)
                ? url.deletingPathExtension().appendingPathExtension("wav") : nil
            let writer = try MovieWriter(url: url, width: w, height: h, fps: fps,
                                         quality: quality, wavURL: wavURL,
                                         diagnostics: d.bool(forKey: Pref.diagnostics))
            try writer.start(at: CMClockGetTime(CMClockGetHostTimeClock()))
            self.writer = writer
            processor.sink.set(writer)

            try await screen.start(filter: filter, width: w, height: h, fps: fps,
                                   showsCursor: d.bool(forKey: Pref.showsCursor)) { [weak writer] sb in
                writer?.appendVideo(sb)
            }

            state = .recording
            startDate = Date()
            pausedTotal = 0
            pauseStart = nil
            startTimer()

            if d.bool(forKey: Pref.hideWindow),
               let win = NSApp.windows.first(where: { $0.title == "Kimz Clean Recorder" && $0.isVisible }) {
                hiddenWindow = win
                win.orderOut(nil)
            }
        } catch {
            processor.sink.set(nil)
            writer = nil
            errorMessage = error.localizedDescription
            updateMicActivity()
        }
    }

    func stop() async {
        guard state == .recording || state == .paused, let writer else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        state = .saving
        timerTask?.cancel()
        await screen.stop()
        processor.sink.set(nil)
        self.writer = nil

        if let win = hiddenWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            visibleSurfaces = max(visibleSurfaces, 1)
        }
        hiddenWindow = nil

        do {
            let rec = try await withCheckedThrowingContinuation { (c: CheckedContinuation<FinishedRecording, Error>) in
                writer.finish(at: now) { c.resume(with: $0) }
            }
            let d = UserDefaults.standard
            if d.bool(forKey: Pref.normalize) {
                do {
                    _ = try await LoudnessNormalizer.normalize(rec, targetLUFS: d.double(forKey: Pref.loudnessTarget))
                } catch {
                    errorMessage = "Saved, but loudness normalization failed: \(error.localizedDescription)"
                }
            }
            lastRecording = rec.url
        } catch {
            errorMessage = error.localizedDescription
        }
        state = .idle
        updateMicActivity()
    }

    // MARK: - Auto setup

    /// 3 s of silence (room noise), then 5 s of talking (voice level). Then picks the settings.
    func runAutoSetup() async {
        guard state == .idle, !autoSetup.isRunning, !micMatchPhase.isListening else { return }
        guard micAllowed, micInUse else {
            errorMessage = "Auto setup needs the mic. Allow microphone access and keep this window open."
            return
        }
        errorMessage = nil
        let analyzer = InputAnalyzer()
        processor.analyzer.set(analyzer)
        defer { processor.analyzer.set(nil) }

        for s in stride(from: AutoSetup.quietSeconds, to: 0, by: -1) {
            autoSetup = .quiet(s)
            try? await Task.sleep(for: .seconds(1))
        }
        let quiet = analyzer.take()
        for s in stride(from: AutoSetup.talkSeconds, to: 0, by: -1) {
            autoSetup = .talk(s)
            try? await Task.sleep(for: .seconds(1))
        }
        let talk = analyzer.take()
        guard state == .idle else { autoSetup = .idle; return }   // recording started meanwhile

        let r = AutoSetup.decide(quiet: quiet, talk: talk, headset: isHeadsetMic)
        let before = AutoSetupUndo(preset: preset, depth: depth, power: power, enhance: enhance,
                                   noiseCancel: noiseCancel, strength: noiseStrength,
                                   keyboard: keyboardCleanup, rumble: rumble, gain: micGain)
        enhance = true
        noiseCancel = true
        preset = r.preset
        depth = r.depth
        power = r.power
        noiseStrength = r.strength
        keyboardCleanup = r.keyboard
        rumble = r.rumble
        if let g = r.gain { micGain = g }
        autoSetup = .done(r, before)
    }

    func undoAutoSetup() {
        guard case .done(_, let u) = autoSetup else { return }
        preset = u.preset; depth = u.depth; power = u.power; enhance = u.enhance
        noiseCancel = u.noiseCancel; noiseStrength = u.strength; keyboardCleanup = u.keyboard
        rumble = u.rumble; micGain = u.gain
        autoSetup = .idle
    }

    func dismissAutoSetup() { if !autoSetup.isRunning { autoSetup = .idle } }

    // MARK: - Mic match

    /// Listens to the selected mic for 15 s. As reference: saves its sound. Otherwise: builds the
    /// EQ that makes it sound like the reference mic.
    func learnMicMatch(asReference: Bool) async {
        guard state == .idle, !micMatchPhase.isListening, !autoSetup.isRunning,
              let micID = selectedMicID else { return }
        guard micAllowed, micInUse else {
            errorMessage = "Mic match needs the mic. Allow microphone access and keep this window open."
            return
        }
        guard asReference || micMatchReference != nil else { return }
        errorMessage = nil
        let analyzer = SpectrumAnalyzer()
        processor.spectrum.set(analyzer)
        defer { processor.spectrum.set(nil) }
        for s in stride(from: MicMatch.seconds, to: 0, by: -1) {
            micMatchPhase = .listening(s)
            try? await Task.sleep(for: .seconds(1))
            guard selectedMicID == micID else {       // mic switched mid-way: the result would be wrong
                micMatchPhase = .done("Cancelled: the mic changed while listening.")
                return
            }
        }
        guard let profile = analyzer.profile() else {
            micMatchPhase = .done("I didn't hear enough talking. Talk normally for the whole 15 seconds and try again.")
            return
        }
        let name = selectedMicName
        if asReference {
            micMatchReference = MicMatchReference(id: micID, name: name, bands: profile)
            UserDefaults.standard.set(["id": micID, "name": name, "bands": profile], forKey: Pref.micMatchReference)
            micMatches[micID] = nil                   // the reference needs no correction
            saveMatches()
            micMatchPhase = .done("Saved \(name) as your reference. Now select another mic and press Match.")
        } else if let ref = micMatchReference {
            let gains = MicMatch.correction(reference: ref.bands, mic: profile)
            micMatches[micID] = gains
            saveMatches()
            micMatchOn = true
            micMatchPhase = .done("\(name) now sounds like \(ref.name): \(MicMatch.summary(gains)).")
        }
        pushParams()
    }

    func removeMicMatch() {
        guard let id = selectedMicID else { return }
        micMatches[id] = nil
        saveMatches()
        pushParams()
    }

    func dismissMicMatchMessage() { if !micMatchPhase.isListening { micMatchPhase = .idle } }

    private func saveMatches() { UserDefaults.standard.set(micMatches, forKey: Pref.micMatches) }

    // MARK: - Helpers

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let pausedNow = self.pauseStart.map { Date().timeIntervalSince($0) } ?? 0
                self.elapsed = Date().timeIntervalSince(self.startDate) - self.pausedTotal - pausedNow
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func pushParams() {
        processor.params.set(AudioProcessor.Params(
            noiseCancel: noiseCancel, noiseStrength: noiseStrength,
            enhance: enhance, preset: preset, gain: Float(micGain),
            popReducer: popReducer, roomEcho: roomEcho, keyboardCleanup: keyboardCleanup, warmth: warmth,
            depth: Float(depth), power: Float(power), airRestore: airRestoreActive,
            mouthClicks: mouthClicks, rumble: rumble, hearOriginal: monitoring && hearOriginal,
            micMatch: micMatchOn ? (selectedMicMatch ?? []).map(Float.init) : []))
    }

    private func setMonitoring(_ on: Bool) {
        if on {
            do {
                try monitor.start()
                processor.monitor.set(monitor)
            } catch {
                errorMessage = "Couldn't start monitoring: \(error.localizedDescription)"
                monitoring = false
            }
        } else {
            processor.monitor.set(nil)
            monitor.stop()
        }
    }

    private func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
