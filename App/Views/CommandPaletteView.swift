import SwiftUI
import Core
import Theme

struct CommandPaletteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private struct PaletteCommand: Identifiable {
        let id = UUID()
        let title: String
        let shortcut: String
        let action: @MainActor () -> Void
    }

    private var commands: [PaletteCommand] {
        [
            PaletteCommand(title: model.isRecording ? "Stop Recording" : "Start Recording", shortcut: "⇧⌘R") {
                model.toggleRecording()
            },
            PaletteCommand(title: "New Session", shortcut: "⌘N") {
                model.newSession()
            },
            PaletteCommand(title: "Transcribe & Enhance", shortcut: "") {
                model.transcribeAndEnhance()
            },
            PaletteCommand(title: "Re-transcribe", shortcut: "") {
                model.transcribeAndEnhance(forceRetranscribe: true)
            },
            PaletteCommand(title: "Switch Mode: App + Mic", shortcut: "") {
                model.mode = .appAndMic
            },
            PaletteCommand(title: "Switch Mode: Mic Only", shortcut: "") {
                model.mode = .micOnly
            },
            PaletteCommand(title: "Switch Mode: App Only", shortcut: "") {
                model.mode = .appOnly
            },
            PaletteCommand(title: "Refresh Sources", shortcut: "") {
                model.refreshSources()
            },
            PaletteCommand(title: "Theme: System", shortcut: "") {
                model.settings.themeID = SystemTheme.id
            }
        ] + BuiltInThemes.all.map { theme in
            PaletteCommand(title: "Theme: \(theme.name)", shortcut: "") {
                model.settings.themeID = theme.id
            }
        } + [
            PaletteCommand(title: "Open Notes Folder", shortcut: "") {
                model.openNotesFolder()
            },
            PaletteCommand(title: "Open Audio Folder", shortcut: "") {
                model.openAudioFolder()
            }
        ]
    }

    private var filtered: [PaletteCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return commands }
        return commands.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Type a command…", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(14)
            Divider()
            List(filtered) { cmd in
                Button {
                    dismiss()
                    cmd.action()
                } label: {
                    HStack {
                        Text(cmd.title)
                        Spacer()
                        if !cmd.shortcut.isEmpty {
                            Text(cmd.shortcut)
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 440, height: 320)
    }
}
