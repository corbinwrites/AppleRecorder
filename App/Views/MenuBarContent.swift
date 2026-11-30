import SwiftUI
import Core

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.isRecording {
                Text("Recording • \(Timecode.string(model.elapsed))")
                    .font(.headline)
            } else {
                Text("Apple Recorder")
                    .font(.headline)
            }
            Divider()
            Button(model.isRecording ? "Stop Recording" : "Start Recording") {
                model.toggleRecording()
            }
            .disabled(model.needsConsent)
            Button("New Session") {
                model.newSession()
            }
            Divider()
            Button("Open Notes Folder") {
                model.openNotesFolder()
            }
            Button("Open Audio Folder") {
                model.openAudioFolder()
            }
        }
    }
}
