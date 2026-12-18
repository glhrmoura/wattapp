import SwiftUI
import AppKit

struct FollowChannelSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @FocusState private var focused: Bool

    private var canFollow: Bool {
        !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.followingChannel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "megaphone.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Palette.accent.opacity(0.15)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Seguir um canal")
                        .font(.headline)
                    Text("Cole o link de convite do canal, como whatsapp.com/channel/…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            TextField("https://whatsapp.com/channel/…", text: $link)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if canFollow { store.followChannel(link: link) } }
            HStack {
                if store.followingChannel {
                    ProgressView().controlSize(.small)
                    Text("Procurando o canal…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancelar") {
                    store.followingChannel = false
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Seguir") { store.followChannel(link: link) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canFollow)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            if let clip = NSPasteboard.general.string(forType: .string), clip.contains("whatsapp.com/channel/") {
                link = clip.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            focused = true
        }
    }
}

struct ChannelInfoSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    @State private var confirmUnfollow = false
    @State private var copied = false

    var body: some View {
        if let chat = store.chat(chatID) {
            let info = chat.channel ?? ChannelInfo()
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .keyboardShortcut(.cancelAction)
                    .help("Fechar")
                }
                AvatarView(name: chat.displayTitle, colorIndex: chat.colorIndex, size: 96, imagePath: chat.avatarPath, imageID: chat.avatarID)
                    .padding(.top, 4)
                HStack(spacing: 6) {
                    Text(chat.displayTitle)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    if info.verified {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(Palette.accent)
                            .help("Canal verificado")
                    }
                }
                .padding(.top, 12)
                Text("Canal · \(info.followersLabel)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                if !info.description.isEmpty {
                    ScrollView {
                        Text(info.description)
                            .font(.system(size: 13))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                    .padding(.top, 16)
                }
                VStack(spacing: 2) {
                    if let link = info.link {
                        actionRow(copied ? "Link copiado" : "Copiar link do canal", systemImage: copied ? "checkmark" : "link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                            copied = true
                        }
                    }
                    actionRow(chat.isMuted ? "Ativar notificações" : "Silenciar notificações",
                              systemImage: chat.isMuted ? "bell" : "bell.slash") {
                        store.setChannelMuted(chatID, !chat.isMuted)
                    }
                    if !info.isAdmin {
                        actionRow("Deixar de seguir", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            confirmUnfollow = true
                        }
                    }
                }
                .padding(.top, 16)
            }
            .padding(20)
            .frame(width: 380)
            .confirmationDialog("Deixar de seguir \(chat.displayTitle)?", isPresented: $confirmUnfollow) {
                Button("Deixar de seguir", role: .destructive) {
                    store.unfollowChannel(chatID)
                    dismiss()
                }
            } message: {
                Text("Você não vai mais receber as atualizações deste canal.")
            }
        }
    }

    private func actionRow(_ title: String, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .frame(width: 20)
                Text(title)
                Spacer()
            }
            .font(.system(size: 14))
            .foregroundStyle(role == .destructive ? Color.red : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverRowStyle())
        .pointerStyle(.link)
    }
}
