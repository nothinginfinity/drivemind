import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ChatView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var store: DriveStore
    @ObservedObject var connections: ConnectionsSettings
    var isActive: Bool = true

    @FocusState private var inputFocused: Bool
    @State private var showConnectionsSheet = false
    @State private var slopTalkStatus: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                modeBanner

                if let notice = viewModel.availabilityNotice, viewModel.brainMode == .local {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.orange.opacity(0.12))
                } else if !store.isConnected {
                    Text("Connect a local drive on the Drive tab. Chat tools read only that folder.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(viewModel.messages) { message in
                                chatBubble(message)
                                    .id(message.id)
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            inputFocused = false
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: viewModel.messages.count) { _, _ in
                        if let last = viewModel.messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }

                promptChips

                if let slopTalkStatus {
                    Text(slopTalkStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }

                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Ask about your local drive", text: $viewModel.input, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...5)
                        .focused($inputFocused)
                        .disabled(viewModel.isResponding)
                        .toolbar {
                            ToolbarItemGroup(placement: .keyboard) {
                                Spacer()
                                Button("Done") {
                                    inputFocused = false
                                }
                            }
                        }
                    Button {
                        viewModel.send()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title)
                    }
                    .disabled(
                        viewModel.isResponding
                            || viewModel.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
                .padding()
            }
            .navigationTitle("Chat")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Picker("Brain", selection: $viewModel.brainMode) {
                        ForEach(ChatBrainMode.allCases) { mode in
                            Text(mode == .local ? "Local" : "Cloud").tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 160)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Refresh model / drive map") {
                            viewModel.refreshAvailability()
                            Task { await viewModel.refreshLiveDriveMap() }
                        }
                        Button("Connections…") {
                            showConnectionsSheet = true
                        }
                        if viewModel.hasBundleItems {
                            Button("Send bundle to Slop Chat") {
                                Task { await sendToSlopTalk() }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showConnectionsSheet) {
                NavigationStack {
                    ConnectionsView(settings: connections)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showConnectionsSheet = false }
                            }
                        }
                }
            }
            .sheet(item: previewBinding) { path in
                ExcerptPreviewSheet(
                    relativePath: path,
                    excerpt: viewModel.previewExcerpt,
                    inBundle: viewModel.isPathInBundle(path),
                    onAdd: {
                        viewModel.addPathToBundle(path)
                    },
                    onRemove: {
                        viewModel.removePathFromBundle(path)
                    },
                    onClose: {
                        viewModel.previewPath = nil
                        viewModel.previewExcerpt = nil
                    }
                )
            }
            .onChange(of: isActive) { _, active in
                viewModel.handleTabChange(isChatVisible: active)
                if !active {
                    inputFocused = false
                }
            }
            .onChange(of: viewModel.shouldDismissKeyboard) { _, shouldDismiss in
                if shouldDismiss {
                    inputFocused = false
                    viewModel.shouldDismissKeyboard = false
                }
            }
            .onChange(of: viewModel.showConnections) { _, show in
                if show {
                    showConnectionsSheet = true
                    viewModel.showConnections = false
                }
            }
            .onChange(of: store.indexedFileCount) { _, _ in
                Task { await viewModel.refreshLiveDriveMap() }
            }
            .onAppear {
                Task { await viewModel.refreshLiveDriveMap() }
            }
        }
    }

    private var modeBanner: some View {
        Group {
            if viewModel.brainMode == .cloud {
                HStack(spacing: 8) {
                    Image(systemName: "cloud.fill")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cloud Brain active")
                            .font(.footnote.weight(.semibold))
                        Text(
                            viewModel.cloudBrainReady
                                ? "Local tools run on-device; only bounded outputs leave the phone."
                                : "No API key yet — open Connections to configure BYOK."
                        )
                        .font(.caption2)
                    }
                    Spacer()
                    if !viewModel.cloudBrainReady {
                        Button("Settings") {
                            showConnectionsSheet = true
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(10)
                .background(Color.teal.opacity(0.85))
            }
        }
    }

    private var promptChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.promptChips) { chip in
                    Button {
                        viewModel.activatePromptChip(chip)
                    } label: {
                        Text(chip.title)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(viewModel.isResponding)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func chatBubble(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(roleLabel(message.role))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(message.text)
                .font(message.role == .tool ? .footnote.monospaced() : .body)
                .textSelection(.enabled)
                .padding(10)
                .background(background(for: message.role))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if message.role == .assistant || message.role == .tool, !message.referencedPaths.isEmpty {
                fileChips(for: message.referencedPaths)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private func fileChips(for paths: [String]) -> some View {
        FlowChipRow(paths: paths) { path in
            Menu {
                Button("Preview excerpt") {
                    viewModel.openPreview(for: path)
                }
                if viewModel.isPathInBundle(path) {
                    Button("Remove from bundle", role: .destructive) {
                        viewModel.removePathFromBundle(path)
                    }
                } else {
                    Button("Add to bundle") {
                        viewModel.addPathToBundle(path)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text")
                    Text(path)
                        .lineLimit(1)
                }
                .font(.caption.monospaced())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.leading, 4)
    }

    private func roleLabel(_ role: ChatMessage.Role) -> String {
        switch role {
        case .user: return "You"
        case .assistant:
            return viewModel.brainMode == .cloud ? "DriveMind (Cloud Brain)" : "DriveMind (on-device)"
        case .tool: return "Tool usage"
        case .notice: return "Notice"
        }
    }

    private func background(for role: ChatMessage.Role) -> Color {
        switch role {
        case .user: return Color.accentColor.opacity(0.18)
        case .assistant: return Color.secondary.opacity(0.12)
        case .tool: return Color.teal.opacity(0.12)
        case .notice: return Color.orange.opacity(0.12)
        }
    }

    private var previewBinding: Binding<PreviewPath?> {
        Binding(
            get: {
                viewModel.previewPath.map { PreviewPath(id: $0) }
            },
            set: { newValue in
                viewModel.previewPath = newValue?.id
                if newValue == nil {
                    viewModel.previewExcerpt = nil
                }
            }
        )
    }

    private func sendToSlopTalk() async {
        slopTalkStatus = "Sending to Slop Talk…"
        let result = await viewModel.sendBundleToSlopTalk()
        if result.hasPrefix("sent|") {
            let parts = result.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let urlString = parts.count > 1 ? String(parts[1]) : ""
            let message = parts.count > 2 ? String(parts[2]) : "Sent."
            slopTalkStatus = message
            if let url = URL(string: urlString) {
                await openOrCopy(url)
            }
        } else if result.hasPrefix("ok|") {
            slopTalkStatus = String(result.dropFirst(3))
        } else if result.hasPrefix("error|") {
            slopTalkStatus = String(result.dropFirst(6))
        } else {
            slopTalkStatus = result
        }
    }

    @MainActor
    private func openOrCopy(_ url: URL) async {
        #if canImport(UIKit)
        if UIApplication.shared.canOpenURL(url) {
            await UIApplication.shared.open(url)
            slopTalkStatus = "Opened \(url.absoluteString)"
        } else {
            UIPasteboard.general.string = url.absoluteString
            slopTalkStatus = "Copied room URL: \(url.absoluteString)"
        }
        #else
        slopTalkStatus = url.absoluteString
        #endif
    }
}

private struct PreviewPath: Identifiable, Hashable {
    let id: String
}

private struct ExcerptPreviewSheet: View {
    let relativePath: String
    let excerpt: ApprovedExcerpt?
    let inBundle: Bool
    let onAdd: () -> Void
    let onRemove: () -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(relativePath)
                        .font(.headline)
                    if let excerpt {
                        Text("\(excerpt.utf8Bytes) UTF-8 bytes\(excerpt.isTruncated ? " (truncated)" : "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(excerpt.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    } else {
                        ProgressView("Loading excerpt…")
                    }
                }
                .padding()
            }
            .navigationTitle("Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onClose)
                }
                ToolbarItem(placement: .primaryAction) {
                    if inBundle {
                        Button("Remove", role: .destructive, action: onRemove)
                    } else {
                        Button("Add to bundle", action: onAdd)
                            .disabled(excerpt == nil)
                    }
                }
            }
        }
    }
}

/// Simple wrapping chip row without pulling in a layout dependency.
private struct FlowChipRow<Content: View>: View {
    let paths: [String]
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Referenced files")
                .font(.caption2)
                .foregroundStyle(.secondary)
            FlexibleChipStack(paths: paths, content: content)
        }
    }
}

private struct FlexibleChipStack<Content: View>: View {
    let paths: [String]
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        // Keep layout deterministic and SwiftUI-simple: vertical stack of chips.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(paths, id: \.self) { path in
                content(path)
            }
        }
    }
}

