import SwiftUI
import Core
import Transcribe
import Enhance
import Theme

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
            CaptureTab().tabItem { Label("Capture", systemImage: "waveform") }
            TranscriptionTab().tabItem { Label("Transcription", systemImage: "text.bubble") }
            NotesAITab().tabItem { Label("Notes AI", systemImage: "sparkles") }
            OutputTab().tabItem { Label("Output", systemImage: "folder") }
            AppearanceTab().tabItem { Label("Appearance", systemImage: "paintpalette") }
            LegalTab().tabItem { Label("Legal", systemImage: "doc.text") }
        }
        .frame(width: 540, height: 440)
    }
}

struct GeneralTab: View {
    @AppStorage("showMenuBarItem") private var showMenuBarItem = true
    @AppStorage("showDockBadge") private var showDockBadge = true
    @AppStorage("playSounds") private var playSounds = false

    var body: some View {
        Form {
            Section("Interface") {
                Toggle("Show menu bar item", isOn: $showMenuBarItem)
                Toggle("Show Dock recording badge", isOn: $showDockBadge)
                Toggle("Play start/stop sounds", isOn: $playSounds)
            }
            Section("Temporary Audio") {
                LabeledContent("Cleanup policy", value: "Delete temp tracks only after M4A verification")
            }
        }
        .formStyle(.grouped)
    }
}

struct CaptureTab: View {
    @Environment(AppModel.self) private var model
    @AppStorage("probeOnArm") private var probeOnArm = true
    @AppStorage("autoDetectDiscord") private var autoDetectDiscord = true

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Defaults") {
                Picker("Default mode", selection: $model.settings.defaultMode) {
                    Text("App + Mic").tag(CaptureMode.appAndMic)
                    Text("Mic only").tag(CaptureMode.micOnly)
                    Text("App only").tag(CaptureMode.appOnly)
                }
                Picker("Microphone", selection: $model.selectedMicID) {
                    Text("System Default").tag(Optional<UInt32>.none)
                    ForEach(model.micDevices) { device in
                        Text(device.name).tag(Optional(device.id))
                    }
                }
                Toggle("Probe source signal on arm", isOn: $probeOnArm)
                Toggle("Auto-detect Discord", isOn: $autoDetectDiscord)
            }
            Section("Room Recording Tip") {
                Text("For Mic-only room recordings, place the Mac centrally and enable Wide Spectrum mic mode in Control Center.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct TranscriptionTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("WhisperKit") {
                Picker("Model", selection: $model.settings.transcriptionModel) {
                    ForEach(ModelCatalog.all, id: \.name) { entry in
                        Text("\(entry.name)  (~\(entry.approxMB) MB)").tag(entry.name)
                    }
                }
            }
            Section("Vocabulary (one term per line)") {
                TextEditor(text: Binding(
                    get: { model.settings.vocabulary.joined(separator: "\n") },
                    set: { model.settings.vocabulary = $0.split(separator: "\n").map(String.init) }
                ))
                .frame(height: 100)
                .font(.body.monospaced())
            }
        }
        .formStyle(.grouped)
    }
}

struct NotesAITab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let availability = FoundationNotesGenerator.availability()
        Form {
            Section("On-Device Intelligence") {
                Picker("Backend", selection: $model.settings.notesModel) {
                    Text("Apple Foundation Models (on device)").tag("apple-foundation-models")
                    Text("None (transcript only)").tag("none")
                }
                LabeledContent("Apple Intelligence", value: availability.ok ? "Available" : (availability.reason ?? "Unavailable"))
            }
            Section {
                Text("Transcript-only notes are written when disabled or unavailable. Nothing is sent to a server.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct OutputTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Folders") {
                LabeledContent("Notes folder") {
                    Text(model.settings.notesFolderPath ?? "Not set")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") { model.chooseNotesFolder() }
                }
                LabeledContent("Audio folder") {
                    Text(model.settings.audioFolderPath ?? "Not set")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") { model.chooseAudioFolder() }
                }
            }
            Section("Markdown") {
                Toggle("Include frontmatter", isOn: $model.settings.frontmatter)
                Picker("Audio link style", selection: $model.settings.audioLinkStyle) {
                    Text("Markdown link").tag(AudioLinkStyle.markdownLink)
                    Text("Obsidian embed").tag(AudioLinkStyle.wikiEmbed)
                }
                Toggle("Also export a centered mix", isOn: $model.settings.exportCenteredMix)
            }
        }
        .formStyle(.grouped)
    }
}

struct AppearanceTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Theme") {
                Picker("Chrome", selection: $model.settings.chrome) {
                    Text("Native (Liquid Glass)").tag(ChromeStyle.native)
                    Text("Terminal (v1.1)").tag(ChromeStyle.terminal)
                }
                .disabled(true)
                Picker("Editor theme", selection: $model.settings.themeID) {
                    Text("System").tag(SystemTheme.id)
                    ForEach(BuiltInThemes.all) { theme in
                        Text(theme.name).tag(theme.id)
                    }
                }
                Toggle("Match window to theme", isOn: $model.settings.matchWindowToTheme)
            }
            Section("Typography") {
                Picker("Editor font", selection: Binding(
                    get: { model.settings.editorFontName ?? "" },
                    set: { model.settings.editorFontName = $0.isEmpty ? nil : $0 }
                )) {
                    Text("System").tag("")
                    Text("SF Mono").tag("SF Mono")
                    Text("Geist Mono").tag("Geist Mono")
                    Text("Departure Mono").tag("Departure Mono")
                }
                Stepper("Font size: \(Int(model.settings.editorFontSize))", value: $model.settings.editorFontSize, in: 12...24)
            }
        }
        .formStyle(.grouped)
    }
}

struct LegalTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Recording Consent") {
                Text("Recording laws vary by jurisdiction. You are responsible for obtaining consent from all parties when required.")
                    .foregroundStyle(.secondary)
                Button("Show consent again") {
                    model.settings.consentAcknowledged = false
                }
            }
            Section("Attribution") {
                LabeledContent("Transcription", value: "WhisperKit (Argmax)")
                LabeledContent("Notes AI", value: "Apple Foundation Models")
            }
        }
        .formStyle(.grouped)
    }
}
