import SwiftUI

struct ConnectionsView: View {
    @ObservedObject var settings: ConnectionsSettings
    @ObservedObject var store: DriveStore

    var body: some View {
        Form {
            Section {
                Text("Secrets stay in the iOS Keychain. URLs and model names may use UserDefaults. Drive contents are never uploaded automatically.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if !settings.statusText.isEmpty {
                    Text(settings.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Local Index") {
                Text("Phase 1 always indexes JSON filenames and sizes. Phase 2 full-text extraction can skip JSON so giant backup dumps do not stall Chat.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Metadata-only for .json files", isOn: $store.metadataOnlyForJSON)
                    .disabled(store.indexProgress.isRunning)
                if !store.metadataOnlyForJSON {
                    Stepper(
                        "JSON text size cap: \(jsonCapLabel)",
                        value: $store.jsonTextSizeCapBytes,
                        in: 0...8_388_608,
                        step: 262_144
                    )
                    .disabled(store.indexProgress.isRunning)
                    Text("0 means no extra cap beyond the global index text limit.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Slop Talk v2") {
                TextField("Base URL", text: $settings.slopTalkBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField(
                    settings.hasSlopTalkToken ? "Replace bearer token" : "Bearer token",
                    text: $settings.slopTalkTokenDraft
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                LabeledContent("Token stored") {
                    Text(settings.hasSlopTalkToken ? "Yes (Keychain)" : "No")
                        .foregroundStyle(settings.hasSlopTalkToken ? .green : .secondary)
                }
                Button("Save Slop Talk token") {
                    settings.saveSlopTalkToken()
                }
                Button("Clear Slop Talk token", role: .destructive) {
                    settings.slopTalkTokenDraft = ""
                    settings.saveSlopTalkToken()
                }
                .disabled(!settings.hasSlopTalkToken && settings.slopTalkTokenDraft.isEmpty)
            }

            Section("Smart Cloud Brain (optional BYOK)") {
                Text("Cloud Brain only receives bounded tool outputs and excerpts — never raw gigabytes from the drive.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Picker("Preset", selection: $settings.cloudPreset) {
                    ForEach(CloudBrainPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .onChange(of: settings.cloudPreset) { _, preset in
                    settings.applyPreset(preset)
                }

                TextField("Chat Completions endpoint", text: $settings.cloudEndpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Model", text: $settings.cloudModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(
                    settings.hasCloudAPIKey ? "Replace API key" : "API key",
                    text: $settings.cloudAPIKeyDraft
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                LabeledContent("API key stored") {
                    Text(settings.hasCloudAPIKey ? "Yes (Keychain)" : "No")
                        .foregroundStyle(settings.hasCloudAPIKey ? .green : .secondary)
                }
                Button("Save Cloud Brain API key") {
                    settings.saveCloudAPIKey()
                }
                Button("Clear Cloud Brain API key", role: .destructive) {
                    settings.cloudAPIKeyDraft = ""
                    settings.saveCloudAPIKey()
                }
                .disabled(!settings.hasCloudAPIKey && settings.cloudAPIKeyDraft.isEmpty)
            }
        }
        .navigationTitle("Connections")
        .onAppear { settings.refreshSecretFlags() }
    }

    private var jsonCapLabel: String {
        if store.jsonTextSizeCapBytes <= 0 {
            return "none"
        }
        return ByteCountFormatter.string(
            fromByteCount: Int64(store.jsonTextSizeCapBytes),
            countStyle: .memory
        )
    }
}
