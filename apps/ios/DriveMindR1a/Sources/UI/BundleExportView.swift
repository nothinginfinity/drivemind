import SwiftUI

struct BundleExportView: View {
    @ObservedObject var bundleStore: DistilledBundleStore
    @State private var exportURL: URL?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Assemble small distilled excerpts for cloud handoff. The external drive is never uploaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(bundleStore.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Selected excerpts") {
                    if bundleStore.items.isEmpty {
                        Text("Add excerpts from Drive or Chat.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(bundleStore.items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.relativePath)
                                .font(.subheadline.weight(.semibold))
                            Text("\(item.utf8Bytes) bytes\(item.isTruncated ? " • truncated" : "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(item.excerpt)
                                .font(.caption.monospaced())
                                .lineLimit(4)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                bundleStore.remove(id: item.id)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }

                Section("Export / Share Distilled Bundle") {
                    if let url = exportURL {
                        ShareLink(
                            item: url,
                            subject: Text("DriveMind distilled bundle"),
                            message: Text("Local excerpts only — ready for Slop Talk v2 POST /api/import/bundle or cloud LLM Shortcuts.")
                        ) {
                            Label("Export / Share Distilled Bundle", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button("Prepare shareable JSON bundle") {
                            prepareExport()
                        }
                        .disabled(bundleStore.items.isEmpty)
                    }

                    Button("Clear bundle", role: .destructive) {
                        bundleStore.clear()
                        exportURL = nil
                    }
                    .disabled(bundleStore.items.isEmpty)
                }

                Section("Cloud handoff targets") {
                    Text("Shortcuts can POST the JSON bundle to Slop Talk v2 (`POST /api/import/bundle`) or pass Markdown into Perplexity, ChatGPT, or Grok actions. Only distilled content leaves the device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Bundle")
            .onChange(of: bundleStore.items) { _, _ in
                exportURL = nil
            }
        }
    }

    private func prepareExport() {
        do {
            let document = bundleStore.makeDocument()
            let data = try document.jsonData()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("drivemind-distilled-bundle.json")
            try data.write(to: url, options: .atomic)
            // Also write markdown sibling for Shortcuts that prefer text.
            let mdURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("drivemind-distilled-bundle.md")
            try Data(document.markdown().utf8).write(to: mdURL, options: .atomic)
            exportURL = url
        } catch {
            bundleStore.statusText = "Export failed: \(error.localizedDescription)"
        }
    }
}
