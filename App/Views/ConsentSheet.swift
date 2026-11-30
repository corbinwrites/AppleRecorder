import SwiftUI

struct ConsentSheet: View {
    @Environment(AppModel.self) private var model
    @State private var agreed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Before you record")
                .font(.title2)
                .bold()
            Text("Recording laws vary. California and many other states require every party's consent for confidential conversations. You are the person recording. Tell everyone present before you press Record, including people in the room when you use Mic only.")
            Text("Audio and transcripts stay on this Mac. This is not legal advice.")
                .foregroundStyle(.secondary)
            Toggle("I understand and will get consent where it is required.", isOn: $agreed)
            HStack {
                Spacer()
                Button("I Understand") {
                    model.acknowledgeConsent()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!agreed)
            }
        }
        .padding(24)
        .frame(width: 460)
        .interactiveDismissDisabled()
    }
}
