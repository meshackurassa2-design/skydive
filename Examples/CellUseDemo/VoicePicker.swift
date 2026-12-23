import AVFoundation
import SwiftUI

/// Lets the user pick which iOS voice Skydive speaks with.
struct VoicePicker: View {
    @AppStorage(ReplySpeaker.voiceKey) private var voiceID = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var preview = ReplySpeaker()

    var body: some View {
        List {
            Section {
                ForEach(voices, id: \.identifier) { voice in
                    Button {
                        voiceID = voice.identifier
                        preview.speak("Hi, I'm \(voice.name). Ready when you are.") {}
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(voice.name).foregroundStyle(.primary)
                                Text("\(ReplySpeaker.qualityLabel(voice)) · \(voice.language)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if voice.identifier == currentID {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                }
            } footer: {
                Text("Tap a voice to hear it. For more natural voices, open iPhone Settings → Accessibility → Spoken Content → Voices → English and download an Enhanced or Premium voice, then come back here.")
            }
        }
        .navigationTitle("Voice")
        .onAppear { voices = ReplySpeaker.availableVoices() }
        .onDisappear { preview.stop() }
    }

    private var currentID: String {
        voiceID.isEmpty ? (ReplySpeaker.defaultVoice?.identifier ?? "") : voiceID
    }
}

