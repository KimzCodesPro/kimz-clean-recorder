import SwiftUI

struct ControlPanel: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Screen").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                ThemePicker().frame(width: 190)
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
            }

            DisplayGrid()

            Divider()
            MicControls()
            AutoSetupCard()
            MicMatchCard()
            Divider()

            Toggle(isOn: $rec.noiseCancel) {
                Label("Noise cancel", systemImage: "waveform.badge.minus")
            }
            .disabled(!rec.isNoiseModelLoaded)
            Picker("Strength", selection: $rec.noiseStrength) {
                ForEach(NoiseStrength.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(!rec.noiseCancel)
            .help("Lower strength keeps more of your voice; higher removes more noise")
            Picker(selection: $rec.keyboardCleanup) {
                ForEach(KeyboardCleanup.allCases) { Text($0.label).tag($0) }
            } label: {
                Label("Keyboard", systemImage: "keyboard")
            }
            .pickerStyle(.segmented)
            .disabled(!rec.noiseCancel)
            .help("Keyboard cleanup: turns down key hits between your words. Never touches your voice while you speak.")
            Toggle(isOn: $rec.enhance) {
                Label("Enhance voice", systemImage: "sparkles")
            }
            Picker("Voice style", selection: $rec.preset) {
                ForEach(VoicePreset.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .disabled(!rec.enhance)
            DepthSlider()
            LoudnessPicker()
            Toggle(isOn: $rec.monitoring) {
                Label("Hear yourself (use headphones)", systemImage: "headphones")
            }
            if rec.monitoring { BeforeAfterPicker() }

            LevelMeter(level: rec.level)

            Divider()
            RecordBar()

            if let url = rec.lastRecording, rec.state == .idle {
                SavedBanner(url: url)
            }
            if let err = rec.errorMessage {
                Text(err).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .padding(18)
        .frame(width: 380)
        .fitsScreen()
        .onAppear { rec.bootstrap(); rec.surfaceAppeared() }
        .onDisappear {
            rec.surfaceDisappeared()
            // Closing the window quits the app completely. While recording, the window is
            // only hidden (recording continues from the menu bar), so don't quit then.
            if rec.state == .idle { NSApp.terminate(nil) }
        }
    }
}

// MARK: - Screens

private struct DisplayGrid: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
            ForEach(rec.displays) { d in
                DisplayCard(display: d, selected: d.id == rec.selectedDisplayID)
                    .onTapGesture { rec.selectedDisplayID = d.id }
            }
        }
        .disabled(rec.state != .idle)
        .overlay {
            if rec.displays.isEmpty {
                Text("Looking for screens…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 60)
    }
}

private struct DisplayCard: View {
    let display: DisplayInfo
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let img = display.thumbnail {
                    Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            Text(display.name).font(.caption).lineLimit(1)
            Text("\(display.pixelWidth)×\(display.pixelHeight)")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25),
                              lineWidth: selected ? 2 : 0.5)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Depth (works while recording)

struct DepthSlider: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        VStack(spacing: 8) {
            PercentSlider(title: "Depth", icon: "waveform.path", value: $rec.depth,
                          help: "Bass boost: deeper voice, stronger bass. 0% = off.")
            PercentSlider(title: "Power", icon: "speaker.wave.3", value: $rec.power,
                          help: "Amplified voice: denser and bigger, like radio. Needs Enhance voice on.")
                .disabled(!rec.enhance)
        }
    }
}

private struct PercentSlider: View {
    let title: String
    let icon: String
    @Binding var value: Double
    let help: String

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon).frame(width: 84, alignment: .leading)
            Slider(value: $value, in: 0...1, step: 0.05)
            Text("\(Int((value * 100).rounded()))%")
                .font(.system(.caption, design: .monospaced))
                .frame(width: 42, alignment: .trailing)
        }
        .help(help)
    }
}

// MARK: - Loudness (final file level)

struct LoudnessPicker: View {
    @AppStorage(Pref.normalize) private var normalize = true
    @AppStorage(Pref.loudnessTarget) private var target = -14.0

    /// One menu: off, or one of the targets. Off = the mic volume sets the final level.
    private var selection: Binding<Double> {
        Binding(get: { normalize ? target : 0 },
                set: { v in
                    if v == 0 { normalize = false } else { normalize = true; target = v }
                })
    }

    var body: some View {
        Picker(selection: selection) {
            Text("YouTube (−14 LUFS)").tag(-14.0)
            Text("Podcast (−16 LUFS)").tag(-16.0)
            Text("Soft, relaxed (−18 LUFS)").tag(-18.0)
            Divider()
            Text("Off (mic volume sets the level)").tag(0.0)
        } label: {
            Label("Loudness", systemImage: "speaker.wave.2")
        }
        .pickerStyle(.menu)
        .help("How loud the saved file is. Applied after you press Stop.")
    }
}

// MARK: - Mic (works while recording)

struct MicControls: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Mic", systemImage: "mic")
                Spacer()
                Picker("", selection: $rec.selectedMicID) {
                    if rec.mics.isEmpty { Text("No mic found").tag(String?.none) }
                    ForEach(rec.mics) { m in Text(m.name).tag(Optional(m.id)) }
                }
                .labelsHidden()
                .frame(width: 210)
                Button { rec.refreshMics() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh mic list")
            }
            if rec.isHeadsetMic {
                Label(rec.airRestoreActive
                      ? "Headset mic (\(Int(rec.micSampleRate / 1000)) kHz): Air restore on"
                      : "Headset mic (\(Int(rec.micSampleRate / 1000)) kHz): records up to \(Int(rec.micSampleRate / 2000)) kHz",
                      systemImage: "headphones")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: $rec.micGain, in: 0...2, step: 0.05)
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                Text("\(Int((rec.micGain * 100).rounded()))%")
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 42, alignment: .trailing)
                    .onTapGesture(count: 2) { rec.micGain = 1 } // double-click resets to 100 %
            }
            .help("Mic volume (double-click the % to reset)")
        }
    }
}

/// Mic input meter (−60…0 dBFS, before processing).
/// Green: up to −6 dBFS (good speech level). Orange: −6…−1 dBFS (hot, fine for loud words).
/// Red: above −1 dBFS (the mic is close to clipping — lower the mic volume or the mic's own gain).
private struct LevelMeter: View {
    let level: Float
    private let orange: Float = 0.9     // −6 dBFS
    private let red: Float = 0.983      // −1 dBFS

    var body: some View {
        HStack(spacing: 8) {
            Text("Mic input").font(.caption).foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(level > red ? Color.red : level > orange ? .orange : .green)
                        .frame(width: geo.size.width * CGFloat(level))
                        .animation(.linear(duration: 0.05), value: level)
                    // Marker at −6 dBFS: aim for speech peaks just below it.
                    Rectangle().fill(.secondary.opacity(0.6))
                        .frame(width: 1, height: 8)
                        .offset(x: geo.size.width * CGFloat(orange))
                }
            }
            .frame(height: 6)
        }
        .help("Mic input level before processing. Keep loud words around the marker (green/orange); red means the mic is too hot.")
    }
}

// MARK: - Before / after

/// While monitoring: switch between the processed voice and the untouched mic.
struct BeforeAfterPicker: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        Picker(selection: $rec.hearOriginal) {
            Text("After (processed)").tag(false)
            Text("Before (original mic)").tag(true)
        } label: {
            Label("Listen to", systemImage: "arrow.left.arrow.right")
        }
        .pickerStyle(.segmented)
        .help("Flip between the two while you talk to hear exactly what the app changes. Recording always uses the processed voice.")
    }
}

// MARK: - Auto setup

struct AutoSetupCard: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        switch rec.autoSetup {
        case .idle:
            HStack {
                Button { Task { await rec.runAutoSetup() } } label: {
                    Label("Auto setup", systemImage: "wand.and.stars")
                }
                .disabled(rec.state != .idle || rec.micMatchPhase.isListening)
                Text("8 s: measures your room and voice, then sets everything")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .quiet(let s):
            step(icon: "speaker.slash", title: "Stay quiet… \(s)",
                 detail: "Don't talk or type. Measuring the room noise.",
                 progress: Double(AutoSetup.quietSeconds - s) / Double(AutoSetup.quietSeconds + AutoSetup.talkSeconds))
        case .talk(let s):
            step(icon: "mic.fill", title: "Now talk normally… \(s)",
                 detail: "Talk like you do in your videos. Measuring your voice.",
                 progress: Double(AutoSetup.quietSeconds + AutoSetup.talkSeconds - s) / Double(AutoSetup.quietSeconds + AutoSetup.talkSeconds))
        case .done(let r, _):
            VStack(alignment: .leading, spacing: 6) {
                Label("Auto setup applied", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.callout.weight(.semibold))
                Text(r.measured).font(.caption).foregroundStyle(.secondary)
                Text(summary(r)).font(.caption)
                ForEach(r.warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Undo") { rec.undoAutoSetup() }
                    Button("Run again") { Task { await rec.runAutoSetup() } }
                        .disabled(rec.state != .idle)
                    Spacer()
                    Button("OK") { rec.dismissAutoSetup() }
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func step(icon: String, title: String, detail: String, progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.callout.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            ProgressView(value: progress)
        }
        .padding(8)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func summary(_ r: AutoSetupResult) -> String {
        var parts = ["Style \(r.preset.label)", "Depth \(Int(r.depth * 100))%", "Power 0%",
                     "Strength \(r.strength.label)", "Keyboard \(r.keyboard.label)", "Rumble \(r.rumble.shortLabel)"]
        if let g = r.gain { parts.insert("Mic volume \(Int((g * 100).rounded()))%", at: 0) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Mic match

/// Make any mic sound like your favourite one (e.g. BOYA → MacBook mic).
struct MicMatchCard: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        switch rec.micMatchPhase {
        case .listening(let s):
            VStack(alignment: .leading, spacing: 4) {
                Label("Talk normally… \(s)", systemImage: "waveform").font(.callout.weight(.semibold))
                Text("Learning how \(rec.selectedMicName) sounds. Talk like in your videos, don't type.")
                    .font(.caption).foregroundStyle(.secondary)
                ProgressView(value: Double(MicMatch.seconds - s), total: Double(MicMatch.seconds))
            }
            .padding(8)
            .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        case .done(let message):
            HStack(alignment: .top) {
                Label(message, systemImage: "slider.vertical.3").font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("OK") { rec.dismissMicMatchMessage() }.controlSize(.small)
            }
            .padding(8)
            .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        case .idle:
            idle
        }
    }

    @ViewBuilder private var idle: some View {
        let busy = rec.state != .idle || rec.autoSetup.isRunning
        if let ref = rec.micMatchReference {
            if ref.id == rec.selectedMicID {
                HStack {
                    Label("Mic match reference: this mic", systemImage: "star.fill")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Update") { Task { await rec.learnMicMatch(asReference: true) } }
                        .controlSize(.small).disabled(busy)
                        .help("Listen again (15 s) and save this mic's sound as the reference")
                }
            } else if let gains = rec.selectedMicMatch {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $rec.micMatchOn) {
                        Label("Sound like \(ref.name)", systemImage: "slider.vertical.3")
                    }
                    HStack {
                        Text(MicMatch.summary(gains)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Re-match") { Task { await rec.learnMicMatch(asReference: false) } }
                            .disabled(busy)
                        Button("Remove") { rec.removeMicMatch() }
                    }
                    .controlSize(.small)
                }
            } else {
                HStack {
                    Button { Task { await rec.learnMicMatch(asReference: false) } } label: {
                        Label("Match to \(ref.name)", systemImage: "slider.vertical.3")
                    }
                    .disabled(busy)
                    Text("15 s: makes this mic sound like your reference")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else {
            HStack {
                Button { Task { await rec.learnMicMatch(asReference: true) } } label: {
                    Label("Save as reference", systemImage: "star")
                }
                .disabled(busy)
                Text("Mic match: pick the mic that sounds best to you, save it, then match other mics to it")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Record bar

struct RecordBar: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
            if rec.state == .saving {
                ProgressView().controlSize(.small)
                Text("Saving…").font(.callout).foregroundStyle(.secondary)
            } else {
                Text(Recorder.format(rec.elapsed))
                    .font(.system(size: 15, design: .monospaced))
            }
            Spacer()
            Button { rec.togglePause() } label: {
                Image(systemName: rec.state == .paused ? "play.fill" : "pause.fill").frame(width: 18)
            }
            .disabled(rec.state == .idle || rec.state == .saving)
            .help("Pause / resume (⌃⌘P)")

            Button { Task { await rec.stop() } } label: {
                Image(systemName: "stop.fill").frame(width: 18)
            }
            .disabled(rec.state == .idle || rec.state == .saving)
            .help("Stop (⌃⌘R)")

            Button { Task { await rec.start() } } label: {
                Label("Record", systemImage: "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(rec.state != .idle || rec.selectedDisplayID == nil)
            .help("Record (⌃⌘R)")
        }
        .controlSize(.large)
    }

    private var dotColor: Color {
        switch rec.state {
        case .recording: .red
        case .paused: .orange
        case .idle, .saving: .secondary
        }
    }
}

private struct SavedBanner: View {
    let url: URL

    var body: some View {
        HStack {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .controlSize(.small)
        .padding(8)
        .background(.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ThemePicker: View {
    @AppStorage(Pref.theme) private var theme: AppTheme = .system

    var body: some View {
        Picker("", selection: $theme) {
            ForEach(AppTheme.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .onChange(of: theme, initial: true) { _, t in t.apply() }
    }
}
