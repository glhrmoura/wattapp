import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SystemNote: View {
    @Environment(\.colorScheme) private var scheme
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(scheme == .dark ? Color(red: 0.09, green: 0.1, blue: 0.1) : Color.white)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.08), radius: 0.5, y: 1)
            )
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }
}

struct ComposerNotice: View {
    let text: String
    var action: (String, () -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if let action {
                Button(action.0, action: action.1)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .pointerStyle(.link)
            }
        }
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(Palette.bar)
    }
}

struct ContactPicker: View {
    @Environment(ChatStore.self) private var store
    @Binding var selection: Set<String>
    var excluded: Set<String> = []
    @State private var query = ""
    @FocusState private var focused: Bool

    private var contacts: [Contact] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return store.contacts.filter { contact in
            !excluded.contains(contact.id) && (q.isEmpty || contact.name.lowercased().contains(q) || contact.id.contains(q))
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            SearchField(prompt: "Pesquisar contatos", text: $query, focused: $focused)
            if !selection.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(selection).sorted(), id: \.self) { jid in
                            Button { selection.remove(jid) } label: {
                                HStack(spacing: 4) {
                                    Text(name(jid)).lineLimit(1)
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                                }
                                .font(.system(size: 12))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Palette.accent.opacity(0.16)))
                            }
                            .buttonStyle(.plain)
                            .pointerStyle(.link)
                        }
                    }
                }
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if store.contacts.isEmpty && !store.contactsLoaded {
                        ProgressView().controlSize(.small).padding(.top, 20)
                    }
                    ForEach(contacts) { contact in
                        Button { toggle(contact.id) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selection.contains(contact.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(selection.contains(contact.id) ? Palette.accent : Color.secondary.opacity(0.6))
                                AvatarView(
                                    name: contact.name,
                                    colorIndex: contact.id.unicodeScalars.reduce(0) { $0 + Int($1.value) },
                                    size: 34,
                                    imagePath: store.avatarPath(for: contact.id)
                                )
                                Text(contact.name).font(.system(size: 13)).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                    }
                }
            }
        }
        .onAppear {
            store.requestContacts()
            focused = true
        }
    }

    private func name(_ jid: String) -> String {
        store.contacts.first { $0.id == jid }?.name ?? jid
    }

    private func toggle(_ jid: String) {
        if selection.contains(jid) { selection.remove(jid) } else { selection.insert(jid) }
    }
}

struct GroupCreateSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members = Set<String>()

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Novo grupo", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                TextField("Nome do grupo", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { _, value in if value.count > 100 { name = String(value.prefix(100)) } }
                Text("Participantes")
                    .font(.system(size: 13, weight: .semibold))
                ContactPicker(selection: $members)
            }
            .padding(20)
            SheetFooter(confirmTitle: "Criar grupo", onCancel: { dismiss() }) {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !members.isEmpty else {
                    store.lastError = trimmed.isEmpty ? "Dê um nome ao grupo." : "Escolha pelo menos um participante."
                    return
                }
                store.createGroup(name: trimmed, members: Array(members))
                dismiss()
            }
        }
        .frame(width: 460, height: 600)
    }
}

struct AddMembersSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    @State private var members = Set<String>()

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Adicionar membros", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            ContactPicker(selection: $members, excluded: Set(store.profiles[chatID]?.participants.map(\.id) ?? []))
                .padding(20)
            SheetFooter(confirmTitle: "Adicionar", onCancel: { dismiss() }) {
                if !members.isEmpty { store.updateMembers(chatID, ids: Array(members), action: "add") }
                dismiss()
            }
        }
        .frame(width: 440, height: 560)
    }
}

struct TextEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let initial: String
    var multiline = false
    var limit = 512
    let onSave: (String) -> Void
    @State private var text = ""

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: title, onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            Group {
                if multiline {
                    TextEditor(text: $text)
                        .font(.system(size: 13))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                        .frame(height: 140)
                } else {
                    TextField(title, text: $text)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(20)
            .onChange(of: text) { _, value in if value.count > limit { text = String(value.prefix(limit)) } }
            SheetFooter(confirmTitle: "Salvar", onCancel: { dismiss() }) {
                onSave(text.trimmingCharacters(in: .whitespacesAndNewlines))
                dismiss()
            }
        }
        .frame(width: 420)
        .onAppear { text = initial }
    }
}

struct GroupAdminSection: View {
    @Environment(ChatStore.self) private var store
    let chatID: Chat.ID
    let profile: ChatProfile
    @State private var copied = false

    var body: some View {
        SettingsGroup(title: "Administração") {
            VStack(spacing: 0) {
                Toggle(isOn: Binding(get: { profile.announce }, set: { store.setGroupSetting(chatID, kind: "announce", value: $0) })) {
                    Text("Somente admins enviam mensagens").font(.system(size: 13))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)
                Toggle(isOn: Binding(get: { profile.locked }, set: { store.setGroupSetting(chatID, kind: "locked", value: $0) })) {
                    Text("Somente admins editam os dados do grupo").font(.system(size: 13))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)
                HStack(spacing: 10) {
                    Image(systemName: "link")
                        .foregroundStyle(Palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Link de convite").font(.system(size: 13, weight: .medium))
                        Text(store.inviteLinks[chatID] ?? "Gere o link para convidar pessoas")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    if let link = store.inviteLinks[chatID] {
                        Button(copied ? "Copiado" : "Copiar") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                            copied = true
                        }
                        Button("Redefinir") { store.requestInvite(chatID, reset: true) }
                    } else {
                        Button("Gerar") { store.requestInvite(chatID, reset: false) }
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }
}

enum GroupPhoto {
    @MainActor
    static func pick(completion: @escaping (URL) -> Void) {
        AttachmentPicker.choose(types: [.image]) { urls in
            guard let url = urls.first, let output = jpeg(from: url) else { return }
            completion(output)
        }
    }

    static func jpeg(from url: URL) -> URL? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        let side: CGFloat = 640
        let scale = side / max(min(image.size.width, image.size.height), 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let canvas = NSImage(size: NSSize(width: side, height: side))
        canvas.lockFocus()
        image.draw(in: NSRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        canvas.unlockFocus()
        guard let tiff = canvas.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return nil }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        return (try? data.write(to: output)) == nil ? nil : output
    }
}

struct ProfileSettings: View {
    @Environment(ChatStore.self) private var store
    @State private var name = ""
    @State private var about = ""
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Spacer()
                    AvatarView(
                        name: store.selfName,
                        colorIndex: 0,
                        size: 108,
                        imagePath: store.selfJID.flatMap { store.avatarPath(for: $0) }
                    )
                    .overlay(alignment: .bottomTrailing) {
                        Button {
                            GroupPhoto.pick { store.setOwnPhoto($0) }
                        } label: {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.black)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Palette.accent))
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .help("Mudar foto do perfil")
                    }
                    Spacer()
                }
                SettingsGroup(title: "Nome", subtitle: "Aparece para quem não tem seu número salvo.") {
                    HStack {
                        TextField("Seu nome", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: name) { _, value in if value.count > 25 { name = String(value.prefix(25)) } }
                        Button("Salvar") { store.setOwnName(name.trimmingCharacters(in: .whitespaces)) }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == store.selfName)
                    }
                    .padding(12)
                }
                SettingsGroup(title: "Recado") {
                    HStack {
                        TextField("Disponível", text: $about)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: about) { _, value in if value.count > 139 { about = String(value.prefix(139)) } }
                        Button("Salvar") { store.setOwnAbout(about.trimmingCharacters(in: .whitespaces)) }
                    }
                    .padding(12)
                }
                if let jid = store.selfJID {
                    SettingsGroup(title: "Telefone") {
                        Text(Formatters.phone("+" + (jid.split(separator: "@").first.map(String.init) ?? "")))
                            .font(.system(size: 13))
                            .textSelection(.enabled)
                            .padding(12)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .onAppear {
            name = store.selfName
            if let jid = store.selfJID {
                store.requestProfile(jid)
                if let current = store.profiles[jid]?.about { about = current; loaded = true }
            }
        }
        .onChange(of: store.selfJID.flatMap { store.profiles[$0]?.about }) { _, value in
            if !loaded, let value { about = value; loaded = true }
        }
    }
}

struct PrivacySettings: View {
    @Environment(ChatStore.self) private var store

    private let audience: [(String, String)] = [
        ("all", "Todos"), ("contacts", "Meus contatos"), ("contact_blacklist", "Meus contatos, exceto…"), ("none", "Ninguém")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if store.privacy.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Carregando suas configurações…").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
                SettingsGroup(title: "Quem pode ver") {
                    VStack(spacing: 0) {
                        picker("Visto por último", "last", audience)
                        Divider().padding(.leading, 14)
                        picker("Online", "online", [("all", "Todos"), ("match_last_seen", "Igual ao visto por último")])
                        Divider().padding(.leading, 14)
                        picker("Foto do perfil", "profile", audience)
                        Divider().padding(.leading, 14)
                        picker("Recado", "status", audience)
                    }
                }
                SettingsGroup(title: "Grupos") {
                    picker("Quem pode me adicionar", "groupadd", audience.filter { $0.0 != "none" })
                }
                SettingsGroup(title: "Confirmações de leitura", subtitle: "Se desativar, você também não verá as confirmações dos outros. Em grupos elas são sempre enviadas.") {
                    Toggle(isOn: Binding(
                        get: { (store.privacy["readreceipts"] ?? (store.readReceipts ? "all" : "none")) != "none" },
                        set: { store.setPrivacy("readreceipts", $0 ? "all" : "none") }
                    )) {
                        Text("Enviar confirmações de leitura").font(.system(size: 13))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .onAppear { store.requestPrivacy() }
    }

    private func picker(_ title: String, _ key: String, _ options: [(String, String)]) -> some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Picker(title, selection: Binding(
                get: { store.privacy[key] ?? "" },
                set: { store.setPrivacy(key, $0) }
            )) {
                if store.privacy[key] == nil { Text("—").tag("") }
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
