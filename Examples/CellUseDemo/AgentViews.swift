import SwiftUI

/// Local Keychain-backed profile used by the booking & form-filling agent.
/// Never stores card numbers, bank PINs, or passwords.
struct ProfileVaultView: View {
    @Bindable private var profile = UserProfileVault.shared

    var body: some View {
        Form {
            Section {
                TextField("Full name", text: $profile.fullName)
                    .textContentType(.name)
                TextField("Email address", text: $profile.email)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("Phone number", text: $profile.phone)
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
            } header: {
                Text("Personal Details (Autofill)")
            } footer: {
                Text("Stored encrypted in your iPhone Keychain. Say “Fill my email” or let the booking agent fill forms for you. Never enter card numbers or bank PINs here.")
            }

            Section("Saved Places") {
                TextField("Home address", text: $profile.homeAddress)
                    .textContentType(.fullStreetAddress)
                TextField("Work / office address", text: $profile.workAddress)
                    .textContentType(.fullStreetAddress)
                TextField("City / preferred airport", text: $profile.preferredCity)
            }

            Section("Preferences") {
                Picker("Reply language", selection: $profile.preferredLanguage) {
                    Text("English").tag("English")
                    Text("Swahili").tag("Swahili")
                    Text("English + Swahili").tag("English and Swahili")
                }
                TextField("Default music app", text: $profile.defaultMusicApp)
                    .autocorrectionDisabled()
            }

            Section {
                TextEditor(text: $profile.notes)
                    .frame(minHeight: 110)
            } header: {
                Text("Memory & Nicknames")
            } footer: {
                Text("Example: “Mama = Mary John”, “Office is at Posta”. You can also say “Remember my home is Mikocheni” while Skydive is running.")
            }
            Section {
                NavigationLink { VoiceCorrectionsView() } label: {
                    LabeledContent("Voice Corrections", value: "\(VoiceCorrections.shared.rules.count)")
                }
            } header: {
                Text("Pronunciation Help")
            } footer: {
                Text("Fix words Skydive often mishears — or say “When I say jotion, I mean Joshan”.")
            }
        }
        .navigationTitle("My Profile & Memory")
    }
}

/// Editable "When I say X, mean Y" dictionary for non-native English, Swahili, and names.
struct VoiceCorrectionsView: View {
    @Bindable private var vc = VoiceCorrections.shared
    @State private var heardInput = ""
    @State private var meanInput = ""

    var body: some View {
        Form {
            Section {
                TextField("When Skydive hears (e.g. boom play)", text: $heardInput)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("Change it to (e.g. Boomplay)", text: $meanInput)
                    .autocorrectionDisabled()
                Button {
                    vc.addRule(heard: heardInput, replacement: meanInput)
                    heardInput = ""
                    meanInput = ""
                } label: {
                    Label("Add Correction", systemImage: "plus.circle.fill")
                }
                .disabled(heardInput.trimmingCharacters(in: .whitespaces).isEmpty || meanInput.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Add a Word Fix")
            } footer: {
                Text("You can also teach fixes by voice while running: “When I say jotion, I mean Joshan”.")
            }

            Section("Active Corrections (\(vc.rules.count))") {
                ForEach(vc.rules) { rule in
                    HStack {
                        Text(rule.heard).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                        Text(rule.replacement).fontWeight(.medium)
                    }
                }
                .onDelete { idx in
                    vc.rules.remove(atOffsets: idx)
                }
                Button("Reset to Defaults", role: .destructive) {
                    vc.resetDefaults()
                }
            }
        }
        .navigationTitle("Voice Corrections")
    }
}

/// On-device viewer for the last 40 steps performed by Skydive.
struct AgentStepLogView: View {
    @Bindable private var log = AgentStepLog.shared

    var body: some View {
        List {
            if log.entries.isEmpty {
                ContentUnavailableView(
                    "No steps recorded yet",
                    systemImage: "list.bullet.rectangle",
                    description: Text("Run a voice command to inspect every tap, search, and verification step here.")
                )
            } else {
                ForEach(log.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(entry.step)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if let changed = entry.changed {
                                Label(changed ? "Changed" : "Unchanged", systemImage: changed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(changed ? .green : .orange)
                            }
                        }
                        Text(entry.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(entry.time, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("Agent Step Log")
        .toolbar {
            if !log.entries.isEmpty {
                Button("Clear", role: .destructive) { log.clear() }
            }
        }
    }
}

