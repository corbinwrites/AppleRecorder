import SwiftUI
import UniformTypeIdentifiers
import Core
import EditorKit

public struct RootView: View {
    @Environment(AppModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
        } detail: {
            HStack(spacing: 0) {
                EditorPane()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .bottom) {
                        RecordCapsule()
                            .padding()
                    }
                if model.showInspector {
                    Divider()
                    InspectorView()
                        .frame(width: 300)
                }
            }
        }
        .searchable(text: $model.searchText, prompt: "Search sessions")
        .preferredColorScheme(
            model.settings.matchWindowToTheme
                ? model.activeTheme.map { $0.isDark ? ColorScheme.dark : ColorScheme.light }
                : nil
        )
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.isRecording {
                    Label("Recording", systemImage: "record.circle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel("Recording active")
                }
                Button {
                    model.newSession()
                } label: {
                    Label("New Session", systemImage: "square.and.pencil")
                }
                .accessibilityLabel("New Session")

                if let mdPath = model.selectedSession?.notesPath {
                    ShareLink(item: URL(fileURLWithPath: mdPath)) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share Notes")
                }

                Button {
                    DispatchQueue.main.async {
                        model.showInspector.toggle()
                    }
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .accessibilityLabel("Toggle Transcript Inspector")
            }
        }
        .sheet(isPresented: .constant(model.needsConsent)) {
            ConsentSheet()
        }
        .sheet(isPresented: $model.showCommandPalette) {
            CommandPaletteView()
        }
        .onDrop(of: [.audio, .fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .confirmationDialog(
            "Delete session?",
            isPresented: Binding(
                get: { model.sessionToDelete != nil },
                set: { if !$0 { model.sessionToDelete = nil } }
            ),
            presenting: model.sessionToDelete
        ) { session in
            Button("Delete", role: .destructive) {
                model.performDelete(session)
            }
            Button("Cancel", role: .cancel) {
                model.sessionToDelete = nil
            }
        } message: { session in
            Text("This removes \"\(session.title)\" from Apple Recorder.")
        }
        .confirmationDialog("Discard recording?", isPresented: $model.showDiscardConfirmation) {
            Button("Discard", role: .destructive) {
                model.performDiscard()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the recorded audio for this session.")
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            Task { @MainActor in
                model.importAudio(url)
            }
        }
        return true
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedID) {
            ForEach(SessionGrouping.group(model.filteredSessions, now: .now, calendar: .current), id: \.title) { group in
                Section(group.title) {
                    ForEach(group.sessions) { session in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.title)
                                .lineLimit(1)
                            Text(session.createdAt, style: .time)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(session.id)
                        .contextMenu {
                            Button("Reveal in Finder") { model.reveal(session) }
                            Button("Re-transcribe") { model.retranscribe(session) }
                                .disabled(session.audioPath == nil)
                            Divider()
                            Button("Delete…", role: .destructive) { model.requestDelete(session) }
                        }
                    }
                }
            }
        }
        .overlay {
            if model.sessions.isEmpty {
                ContentUnavailableView(
                    "No sessions",
                    systemImage: "waveform",
                    description: Text("⌘N to start.")
                )
            }
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 240)
    }
}

struct EditorPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            ForEach(model.banners) { banner in
                HStack {
                    Text(banner.text)
                    Spacer()
                    if let title = banner.actionTitle {
                        Button(title) { banner.action?() }
                    }
                    Button {
                        model.banners.removeAll { $0.id == banner.id }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss banner")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.quaternary)
            }
            MarkdownTextView(
                text: $model.notesText,
                theme: model.activeTheme,
                fontName: model.settings.editorFontName,
                fontSize: model.settings.editorFontSize
            )
        }
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            List(Array(model.transcript.enumerated()), id: \.offset) { _, seg in
                Button {
                    model.player.seek(to: seg.start)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Timecode.string(seg.start))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if let speaker = seg.speaker {
                            Text(speaker.rawValue).bold()
                        }
                        Text(seg.text)
                    }
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if model.transcript.isEmpty {
                    ContentUnavailableView("No transcript yet", systemImage: "text.alignleft")
                }
            }
            Divider()
            PlayerBar()
        }
        .inspectorColumnWidth(min: 260, ideal: 320)
    }
}

struct PlayerBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var player = model.player
        HStack {
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.plain)
            .disabled(!player.isAudioAvailable)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Slider(value: $player.position, in: 0...max(player.duration, 1)) { editing in
                if !editing {
                    player.seek(to: player.position)
                }
            }
            .disabled(!player.isAudioAvailable)

            Toggle("Center", isOn: $player.centered)
                .toggleStyle(.button)
                .disabled(!player.isAudioAvailable)
        }
        .padding(8)
    }
}
