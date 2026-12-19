import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var rec: Recorder
    @AppStorage(Pref.normalize) private var normalize = true
    @AppStorage(Pref.loudnessTarget) private var loudnessTarget = -14.0
    @AppStorage(Pref.quality) private var quality: VideoQuality = .high
    @AppStorage(Pref.fps) private var fps = 60
    @AppStorage(Pref.showsCursor) private var showsCursor = true
    @AppStorage(Pref.hideWindow) private var hideWindow = true
    @AppStorage(Pref.saveWav) private var saveWav = false
    @AppStorage(Pref.folder) private var folder = ""
    @AppStorage(Pref.diagnostics) private var diagnostics = false

    var body: some View {
        Form {
            Section("Appearance") {
                ThemePicker()
            }
            Section("Video") {
                Picker("Quality", selection: $quality) {
                    ForEach(VideoQuality.allCases) { Text($0.label).tag($0) }
                }
                Picker("Frame rate", selection: $fps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                Toggle("Show mouse cursor", isOn: $showsCursor)
                Text("HEVC (.mp4) at native resolution. Higher quality means larger files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Noise cancel") {
                Picker("Strength", selection: $rec.noiseStrength) {
                    ForEach(NoiseStrength.allCases) { Text($0.label).tag($0) }
                }
                Text("If words sound cut, use Balanced or Light. Max removes the most noise (capped at 60 dB so it no longer cuts soft words).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Voice") {
                Picker("Voice style", selection: $rec.preset) {
                    ForEach(VoicePreset.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Pop reducer (p / b sounds)", isOn: $rec.popReducer)
                Toggle("Mouth click remover", isOn: $rec.mouthClicks)
                Text("Turns down short tongue / saliva clicks (under 4 ms). Consonants like s, t and k are kept.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Rumble filter", selection: $rec.rumble) {
                    ForEach(RumbleFilter.allCases) { Text($0.label).tag($0) }
                }
                Text("Removes low hum from desks, AC and traffic. Use Strong only for heavy rumble: it can thin a deep voice.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Keyboard cleanup (AI)", selection: $rec.keyboardCleanup) {
                    ForEach(KeyboardCleanup.allCases) { Text($0.label).tag($0) }
                }
                Text("Turns down key hits and other sounds between your words (Light −10, Medium −20, Strong −30 dB). Never touches your voice while you speak. Needs noise cancel on.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Room echo reduction", isOn: $rec.roomEcho)
                Toggle("Warmth", isOn: $rec.warmth)
                Picker("Air restore", selection: $rec.airMode) {
                    ForEach(AirMode.allCases) { Text($0.label).tag($0) }
                }
                Text("Headset mics (like Jabra) record only up to 8 kHz. Air restore rebuilds the missing crispness. Auto turns it on only for those mics.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Room echo reduction is light. Best for small echoes. Treating the room works better for big ones.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Loudness") {
                Toggle("Normalize loudness after recording", isOn: $normalize)
                Picker("Target", selection: $loudnessTarget) {
                    Text("−14 LUFS (YouTube)").tag(-14.0)
                    Text("−16 LUFS (Podcast)").tag(-16.0)
                    Text("−18 LUFS (Soft, relaxed)").tag(-18.0)
                }
                .disabled(!normalize)
                Toggle("Also save clean audio as .wav", isOn: $saveWav)
            }
            Section("Saving") {
                HStack {
                    Text(Pref.saveFolder.path).lineLimit(1).truncationMode(.head)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…", action: chooseFolder)
                }
                Toggle("Hide window while recording", isOn: $hideWindow)
            }
            Section("Diagnostics") {
                Toggle("Save raw mic + speech confidence (for troubleshooting)", isOn: $diagnostics)
                Text("Adds .raw-mic.wav and .speech-confidence.csv next to each recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Shortcuts") {
                LabeledContent("Record / stop", value: "⌃⌘R")
                LabeledContent("Pause / resume", value: "⌃⌘P")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding(.vertical, 8)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = Pref.saveFolder
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}
