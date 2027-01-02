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
            chatContent
                .navigationTitle("Chat")
                .toolbar { chatToolbar }
                .sheet(isPresented: $showConnectionsSheet) {
                    connectionsSheet
                }
                .sheet(isPresented: previewPresented) {
                    previewSheet
                }
                .onChange(of: isActive, handleActiveChange)
                .onChange(of: viewModel.shouldDismissKeyboard, handleDismissKeyboard)
                .onChange(of: viewModel.showConnections, handleShowConnections)
                .onChange(of: store.indexedFileCount) { _, _ in
                    Task { await viewModel.refreshLiveDriveMap() }
                }
                .onAppear {
                    Task { await viewModel.refreshLiveDriveMap() }
                }
        }
    }

    private var chatContent: some View {
        VStack(spacing: 0) {
            ChatModeBanner(
                brainMode: viewModel.brainMode,
                cloudReady: viewModel.cloudBrainReady,
                onOpenSettings: { showConnectionsSheet = true }
            )
            ChatStatusBanner(
                availabilityNotice: viewModel.availabilityNotice,
                brainMode: viewModel.brainMode,
                isConnected: store.isConnected
            )
            ChatMessageList(
                messages: viewModel.messages,
                brainMode: viewModel.brainMode,
                isPathInBundle: viewModel.isPathInBundle,
                onDismissKeyboard: { inputFocused = false },
                onPreview: { viewModel.openPreview(for: $0) },
                onAdd: { viewModel.addPathToBundle($0) },
                onRemove: { viewModel.removePathFromBundle($0) }
            )
            ChatPromptChips(
                chips: viewModel.promptChips,
                isResponding: viewModel.isResponding,
                onSelect: { viewModel.activatePromptChip($0) }
            )
            if let progress = viewModel.progressText {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(progress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
            }
            if let slopTalkStatus {
                Text(slopTalkStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
            ChatComposerBar(
                input: $viewModel.input,
                isResponding: viewModel.isResponding,
                inputFocused: $inputFocused,
                onSend: { viewModel.send() }
            )
        }
    }

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            // Liquid Glass toolbars crush segmented pickers into an unreadable "L|C" circle.
            // A compact Menu stays legible on iPhone while preserving one-tap mode switching.
            Menu {
                Button {
                    viewModel.brainMode = .local
                } label: {
                    Label(
                        "Local 3B",
                        systemImage: viewModel.brainMode == .local ? "checkmark" : "iphone"
                    )
                }
                Button {
                    viewModel.brainMode = .cloud
                } label: {
                    Label(
                        "Cloud",
                        systemImage: viewModel.brainMode == .cloud ? "checkmark" : "cloud"
                    )
                }
            } label: {
                HStack(spacing: 4) {
                    Text(viewModel.brainMode == .local ? "Local 3B" : "Cloud")
                        .font(.subheadline.weight(.semibold))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .accessibilityLabel("Brain mode")
                .accessibilityValue(viewModel.brainMode == .local ? "Local 3B" : "Cloud")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("New Chat") {
                    viewModel.startNewChat()
                }
                .disabled(viewModel.isResponding)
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

    private var connectionsSheet: some View {
        NavigationStack {
            ConnectionsView(settings: connections, store: store)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showConnectionsSheet = false }
                    }
                }
        }
    }

    private var previewPresented: Binding<Bool> {
        Binding(
            get: { viewModel.previewPath != nil },
            set: { presented in
                if !presented {
                    viewModel.previewPath = nil
                    viewModel.previewExcerpt = nil
                }
            }
        )
    }

    @ViewBuilder
    private var previewSheet: some View {
        if let path = viewModel.previewPath {
            ExcerptPreviewSheet(
                relativePath: path,
                excerpt: viewModel.previewExcerpt,
                inBundle: viewModel.isPathInBundle(path),
                onAdd: { viewModel.addPathToBundle(path) },
                onRemove: { viewModel.removePathFromBundle(path) },
                onClose: {
                    viewModel.previewPath = nil
                    viewModel.previewExcerpt = nil
                }
            )
        } else {
            ProgressView()
        }
    }

    private func handleActiveChange(_ old: Bool, _ active: Bool) {
        _ = old
        viewModel.handleTabChange(isChatVisible: active)
        if !active {
            inputFocused = false
        }
    }

    private func handleDismissKeyboard(_ old: Bool, _ shouldDismiss: Bool) {
        _ = old
        if shouldDismiss {
            inputFocused = false
            viewModel.shouldDismissKeyboard = false
        }
    }

    private func handleShowConnections(_ old: Bool, _ show: Bool) {
        _ = old
        if show {
            showConnectionsSheet = true
            viewModel.showConnections = false
        }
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

private struct ChatModeBanner: View {
    let brainMode: ChatBrainMode
    let cloudReady: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        if brainMode == .cloud {
            HStack(spacing: 8) {
                Image(systemName: "cloud.fill")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cloud Brain active")
                        .font(.footnote.weight(.semibold))
                    Text(
                        cloudReady
                            ? "Local tools run on-device; only bounded outputs leave the phone."
                            : "No API key yet — open Connections to configure BYOK."
                    )
                    .font(.caption2)
                }
                Spacer()
                if !cloudReady {
                    Button("Settings", action: onOpenSettings)
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(.white)
            .padding(10)
            .background(Color.teal.opacity(0.85))
        }
    }
}

private struct ChatStatusBanner: View {
    let availabilityNotice: String?
    let brainMode: ChatBrainMode
    let isConnected: Bool

    var body: some View {
        if let notice = availabilityNotice, brainMode == .local {
            Text(notice)
                .font(.footnote)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.orange.opacity(0.12))
        } else if !isConnected {
            Text("Connect a local drive on the Drive tab. Chat tools read only that folder.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }
}

private struct ChatMessageList: View {
    let messages: [ChatMessage]
    let brainMode: ChatBrainMode
    let isPathInBundle: (String) -> Bool
    let onDismissKeyboard: () -> Void
    let onPreview: (String) -> Void
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { message in
                        ChatBubbleView(
                            message: message,
                            brainMode: brainMode,
                            isPathInBundle: isPathInBundle,
                            onPreview: onPreview,
                            onAdd: onAdd,
                            onRemove: onRemove
                        )
                        .id(message.id)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismissKeyboard)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                if let last = messages.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }
}

private struct ChatPromptChips: View {
    let chips: [ChatPromptChip]
    let isResponding: Bool
    let onSelect: (ChatPromptChip) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { chip in
                    Button {
                        onSelect(chip)
                    } label: {
                        Text(chip.title)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(isResponding)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }
}

private struct ChatComposerBar: View {
    @Binding var input: String
    let isResponding: Bool
    var inputFocused: FocusState<Bool>.Binding
    let onSend: () -> Void

    private var canSend: Bool {
        !isResponding && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask about your local drive", text: $input, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .focused(inputFocused)
                .disabled(isResponding)
            Button(action: onSend) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title)
            }
            .disabled(!canSend)
        }
        .padding()
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    inputFocused.wrappedValue = false
                }
            }
        }
    }
}

private struct ChatBubbleView: View {
    let message: ChatMessage
    let brainMode: ChatBrainMode
    let isPathInBundle: (String) -> Bool
    let onPreview: (String) -> Void
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(roleLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Group {
                if message.role == .assistant {
                    Text(Self.markdownText(message.text))
                        .font(.body)
                        .textSelection(.enabled)
                } else {
                    Text(message.text)
                        .font(message.role == .tool ? .footnote.monospaced() : .body)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
            .background(bubbleBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if showsChips {
                ChatFileChips(
                    paths: message.referencedPaths,
                    isPathInBundle: isPathInBundle,
                    onPreview: onPreview,
                    onAdd: onAdd,
                    onRemove: onRemove
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private var showsChips: Bool {
        (message.role == .assistant || message.role == .tool) && !message.referencedPaths.isEmpty
    }

    private var roleLabel: String {
        switch message.role {
        case .user: return "You"
        case .assistant:
            return brainMode == .cloud ? "DriveMind (Cloud Brain)" : "DriveMind (on-device)"
        case .tool: return "Tool usage"
        case .notice: return "Notice"
        }
    }

    private var bubbleBackground: Color {
        switch message.role {
        case .user: return Color.accentColor.opacity(0.18)
        case .assistant: return Color.secondary.opacity(0.12)
        case .tool: return Color.teal.opacity(0.12)
        case .notice: return Color.orange.opacity(0.12)
        }
    }

    /// Inline Markdown for assistant bubbles; falls back to plain text on parse failure.
    private static func markdownText(_ text: String) -> AttributedString {
        do {
            var options = AttributedString.MarkdownParsingOptions()
            options.interpretedSyntax = .inlineOnlyPreservingWhitespace
            return try AttributedString(markdown: text, options: options)
        } catch {
            return AttributedString(text)
        }
    }
}

private struct ChatFileChips: View {
    let paths: [String]
    let isPathInBundle: (String) -> Bool
    let onPreview: (String) -> Void
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Referenced files")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ForEach(paths, id: \.self) { path in
                Menu {
                    Button("Preview excerpt") { onPreview(path) }
                    if isPathInBundle(path) {
                        Button("Remove from bundle", role: .destructive) { onRemove(path) }
                    } else {
                        Button("Add to bundle") { onAdd(path) }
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
        }
        .padding(.leading, 4)
    }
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
