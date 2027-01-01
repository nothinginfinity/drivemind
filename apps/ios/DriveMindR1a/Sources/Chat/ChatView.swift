import SwiftUI

struct ChatView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var store: DriveStore

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let notice = viewModel.availabilityNotice {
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
                    }
                    .onChange(of: viewModel.messages.count) { _, _ in
                        if let last = viewModel.messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }

                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Ask about your local drive", text: $viewModel.input, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...5)
                        .disabled(viewModel.isResponding)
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh model") { viewModel.refreshAvailability() }
                }
            }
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

            if !message.referencedPaths.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Referenced files")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(message.referencedPaths, id: \.self) { path in
                        HStack {
                            Text(path)
                                .font(.caption.monospaced())
                                .lineLimit(2)
                            Spacer()
                            Button("Add to bundle") {
                                viewModel.addPathToBundle(path)
                            }
                            .font(.caption)
                        }
                    }
                }
                .padding(.leading, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private func roleLabel(_ role: ChatMessage.Role) -> String {
        switch role {
        case .user: return "You"
        case .assistant: return "DriveMind (on-device)"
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
}
