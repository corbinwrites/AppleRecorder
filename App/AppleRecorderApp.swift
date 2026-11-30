import SwiftUI

@main
struct AppleRecorderApp: App {
    @State private var model = AppModel()

    init() {
        SelfTest.runIfRequested()
    }

    var body: some Scene {
        WindowGroup("Apple Recorder") {
            RootView()
                .environment(model)
                .frame(minWidth: 760, minHeight: 520)
        }
        .commands {
            RecorderCommands(model: model)
        }

        Settings {
            SettingsView()
                .environment(model)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: model.isRecording ? "record.circle.fill" : "waveform")
                .symbolRenderingMode(.palette)
                .foregroundStyle(model.isRecording ? .red : .primary, .primary)
        }
    }
}

struct RecorderCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session") {
                model.newSession()
            }
            .keyboardShortcut("n")
        }

        CommandMenu("Recording") {
            Button(model.isRecording ? "Stop Recording" : "Start Recording") {
                model.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.needsConsent)

            Button("Transcribe & Enhance") {
                model.transcribeAndEnhance()
            }
            .disabled(!model.canProcess)

            Button("Import Audio…") {
                model.importAudioPanel()
            }

            Divider()

            Button("Command Palette…") {
                model.showCommandPalette = true
            }
            .keyboardShortcut("k", modifiers: .command)
        }
    }
}
