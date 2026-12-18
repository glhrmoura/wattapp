import SwiftUI
import AppKit
import AVKit
import UniformTypeIdentifiers

extension Color {
    init(argb: UInt32) {
        self.init(
            .sRGB,
            red: Double((argb >> 16) & 0xFF) / 255,
            green: Double((argb >> 8) & 0xFF) / 255,
            blue: Double(argb & 0xFF) / 255,
            opacity: 1
        )
    }
}

enum StatusPalette {
    static let colors: [UInt32] = [
        0xFF1F7A63, 0xFF54656F, 0xFF7E5AB8, 0xFFC05A3E, 0xFF2F6BB3, 0xFFB5476E, 0xFF8A6D1F, 0xFF243B53
    ]
    static let fallback: UInt32 = 0xFF1F7A63
}

struct StatusListView: View {
    @Environment(ChatStore.self) private var store
    @State private var showMuted = false
    @State private var showText = false
    @State private var mediaItems: [Attachment] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                myStatusRow
                    .padding(.bottom, 6)
                if !store.recentStatusGroups.isEmpty {
                    sectionTitle("Recentes")
                    ForEach(store.recentStatusGroups) { row($0, unseen: true) }
                }
                if !store.seenStatusGroups.isEmpty {
                    sectionTitle("Vistos")
                    ForEach(store.seenStatusGroups) { row($0, unseen: false) }
                }
                if !store.mutedStatusGroups.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { showMuted.toggle() }
                    } label: {
                        HStack {
                            Text("Silenciados")
                            Spacer()
                            Image(systemName: showMuted ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 16)
                        .padding(.bottom, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    if showMuted {
                        ForEach(store.mutedStatusGroups) { row($0, unseen: false).opacity(0.6) }
                    }
                }
                if store.statusGroupsEmpty {
                    ContentUnavailableView(
                        "Nenhuma atualização",
                        systemImage: "circle.dashed",
                        description: Text("As atualizações de status dos seus contatos aparecem aqui por 24 horas.")
                    )
                    .padding(.top, 80)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 8)
            .thinScrollers()
        }
        .toolbar {
            ToolbarItem {
                composeMenu
            }
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
            ToolbarItem {
                Text("Status")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 8)
            }
        }
        .sheet(isPresented: $showText) {
            StatusTextComposer { text, argb in store.postTextStatus(text, argb: argb) }
        }
        .sheet(isPresented: Binding(get: { !mediaItems.isEmpty }, set: { if !$0 { mediaItems = [] } })) {
            StatusMediaComposer(items: mediaItems) { caption in store.postMediaStatus(mediaItems, caption: caption) }
        }
        .onChange(of: store.showStatusComposer) { _, open in
            if open {
                store.showStatusComposer = false
                showText = true
            }
        }
    }

    private var composeMenu: some View {
        Menu {
            Button("Status de texto", systemImage: "textformat") { showText = true }
            Button("Foto ou vídeo", systemImage: "photo.on.rectangle") { pickMedia() }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .medium))
        }
        .menuIndicator(.hidden)
        .help("Adicionar status")
    }

    private var myStatusRow: some View {
        let mine = store.myStatuses
        return Button {
            if mine.isEmpty { showText = true } else { store.openStatus(ChatStore.ownStatusGroup) }
        } label: {
            HStack(spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    StatusRing(count: mine.count, unseen: false) {
                        AvatarView(
                            name: store.selfName,
                            colorIndex: (store.selfJID ?? "").unicodeScalars.reduce(0) { $0 + Int($1.value) },
                            size: 46,
                            imagePath: store.selfJID.flatMap { store.avatarPath(for: $0) }
                        )
                    }
                    if mine.isEmpty {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Palette.accent)
                            .background(Circle().fill(Palette.background).padding(2))
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Meu status")
                        .font(.system(size: 15, weight: .semibold))
                    Text(mine.last.map { "Publicado \(relative($0.date))" } ?? "Clique para adicionar uma atualização")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverRowStyle())
        .pointerStyle(.link)
        .contextMenu {
            Button("Status de texto", systemImage: "textformat") { showText = true }
            Button("Foto ou vídeo", systemImage: "photo.on.rectangle") { pickMedia() }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    private func row(_ group: StatusGroup, unseen: Bool) -> some View {
        Button {
            store.openStatus(group.id)
        } label: {
            HStack(spacing: 14) {
                StatusRing(count: group.updates.count, unseen: unseen) {
                    AvatarView(
                        name: group.name,
                        colorIndex: group.id.unicodeScalars.reduce(0) { $0 + Int($1.value) },
                        size: 46,
                        imagePath: store.statusAvatar(group.id)
                    )
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Text(relative(group.latest).capitalizedFirst)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(store.statusViewer?.groupID == group.id ? 0.1 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverRowStyle())
        .pointerStyle(.link)
        .contextMenu {
            Button(store.mutedStatus.contains(group.id) ? "Reativar" : "Silenciar",
                   systemImage: store.mutedStatus.contains(group.id) ? "speaker.wave.2" : "speaker.slash") {
                store.toggleStatusMute(group.id)
            }
            if store.chat(group.id) != nil {
                Button("Abrir conversa", systemImage: "bubble.left") { store.reveal(group.id) }
            }
        }
    }

    private func relative(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "hoje às \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "ontem às \(time)" }
        return "em \(date.formatted(.dateTime.day().month(.twoDigits))) às \(time)"
    }

    private func pickMedia() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie]
        panel.prompt = "Escolher"
        guard panel.runModal() == .OK else { return }
        mediaItems = panel.urls.map(Attachment.media).filter { $0.kind == .image || $0.kind == .video }
    }
}

extension ChatStore {
    var statusGroupsEmpty: Bool {
        recentStatusGroups.isEmpty && seenStatusGroups.isEmpty && mutedStatusGroups.isEmpty
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct StatusRing<Content: View>: View {
    let count: Int
    let unseen: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(4)
            .overlay {
                if count > 0 {
                    SegmentedRing(segments: count)
                        .stroke(unseen ? Palette.accent : Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                }
            }
    }
}

struct SegmentedRing: Shape {
    let segments: Int

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.width, rect.height) / 2 - 1.2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let count = max(segments, 1)
        let gap: Double = count > 1 ? 8 : 0
        let sweep = 360.0 / Double(count)
        for i in 0..<count {
            let start = -90 + Double(i) * sweep + gap / 2
            path.addArc(center: center, radius: radius, startAngle: .degrees(start), endAngle: .degrees(start + sweep - gap), clockwise: false)
        }
        return path
    }
}

struct StatusDetailView: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        Group {
            if let cursor = store.statusViewer, let group = store.statusGroup(cursor.groupID),
               group.updates.indices.contains(cursor.index) {
                StatusViewerView(group: group, index: cursor.index)
                    .id(group.updates[cursor.index].id)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "circle.dashed")
                        .font(.system(size: 64, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Compartilhe atualizações de status")
                        .font(.title2.weight(.semibold))
                    Text("Escolha um contato para ver o status dele.\nAs atualizações somem depois de 24 horas.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.background)
            }
        }
        .navigationTitle("Status")
    }
}

struct StatusViewerView: View {
    @Environment(ChatStore.self) private var store
    let group: StatusGroup
    let index: Int
    @State private var progress: Double = 0
    @State private var paused = false
    @State private var reply = ""
    @State private var showViewers = false
    @State private var confirmDelete = false
    @FocusState private var replyFocused: Bool

    private var update: StatusUpdate { group.updates[index] }
    private var isOwn: Bool { group.id == ChatStore.ownStatusGroup }
    private var isHeld: Bool { paused || replyFocused || showViewers || confirmDelete || !isReady }

    private var isReady: Bool {
        let live = store.statuses.first { $0.id == update.id } ?? update
        switch live.mediaKind {
        case "image", "video": return live.hasLocalMedia || live.downloadToken == nil
        default: return true
        }
    }

    private var duration: Double {
        if update.mediaKind == "video" { return Double(max(update.duration ?? 15, 3)) }
        let words = update.bodyText.split(separator: " ").count
        return min(max(5, Double(words) * 0.35), 12)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 0) {
                tapZone(-1)
                Spacer(minLength: 0)
                tapZone(1)
            }
            VStack(spacing: 0) {
                header
                Spacer(minLength: 0)
                if let caption = update.caption, update.mediaKind != nil {
                    Text(caption)
                        .font(.system(size: 15))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, 12)
                }
                footer
            }
            .padding(16)
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            if isOwn { return }
            store.markStatusSeen(update)
        }
        .task { store.downloadStatus(update) }
        .task(id: update.id) { await tick() }
        .onExitCommand { store.closeStatus() }
        .confirmationDialog("Apagar este status?", isPresented: $confirmDelete) {
            Button("Apagar", role: .destructive) { store.deleteStatus(update) }
        } message: {
            Text("Ele será apagado para todas as pessoas que podem vê-lo.")
        }
    }

    private func tick() async {
        progress = 0
        let step = 0.05
        while !Task.isCancelled && progress < 1 {
            try? await Task.sleep(for: .milliseconds(Int(step * 1000)))
            if !isHeld { progress = min(progress + step / duration, 1) }
        }
        if !Task.isCancelled && progress >= 1 { store.stepStatus(1) }
    }

    @ViewBuilder
    private var content: some View {
        switch update.mediaKind {
        case "image":
            if let path = update.mediaPath, let image = ImageCache.shared.image(at: path) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: update.hasLocalMedia ? 0 : 12)
                    .overlay { if !update.hasLocalMedia { ProgressView().controlSize(.large) } }
            } else {
                ProgressView().controlSize(.large)
            }
        case "video":
            if update.hasLocalMedia, let path = update.mediaPath {
                StatusVideo(path: path, paused: isHeld)
            } else {
                ZStack {
                    if let path = update.mediaPath, let thumb = ImageCache.shared.image(at: path) {
                        Image(nsImage: thumb).resizable().scaledToFit().blur(radius: 12)
                    }
                    ProgressView().controlSize(.large)
                }
            }
        case "audio":
            VStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 56))
                Text("Status de áudio. Abra no celular para ouvir.")
            }
            .foregroundStyle(.white)
        default:
            ZStack {
                Color(argb: update.argb ?? StatusPalette.fallback)
                Text(update.text)
                    .font(.system(size: fontSize(for: update.text), weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .padding(48)
            }
        }
    }

    private func fontSize(for text: String) -> CGFloat {
        switch text.count {
        case ..<60: 34
        case ..<160: 26
        case ..<400: 20
        default: 16
        }
    }

    private func tapZone(_ delta: Int) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 90)
            .contentShape(Rectangle())
            .overlay {
                Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(.black.opacity(0.35)))
            }
            .onTapGesture { store.stepStatus(delta) }
            .pointerStyle(.link)
            .help(delta < 0 ? "Anterior" : "Próximo")
            .padding(.vertical, 80)
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 4) {
                ForEach(group.updates.indices, id: \.self) { i in
                    GeometryReader { proxy in
                        Capsule().fill(.white.opacity(0.3))
                        Capsule().fill(.white)
                            .frame(width: proxy.size.width * (i < index ? 1 : i == index ? progress : 0))
                    }
                    .frame(height: 3)
                }
            }
            HStack(spacing: 10) {
                AvatarView(
                    name: group.name,
                    colorIndex: group.id.unicodeScalars.reduce(0) { $0 + Int($1.value) },
                    size: 36,
                    imagePath: isOwn ? store.selfJID.flatMap { store.avatarPath(for: $0) } : store.statusAvatar(group.id)
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(isOwn ? "Meu status" : group.name)
                        .font(.system(size: 14, weight: .semibold))
                    Text(timeLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                headerButton(paused ? "play.fill" : "pause.fill", help: paused ? "Continuar" : "Pausar") { paused.toggle() }
                if isOwn {
                    headerButton("trash", help: "Apagar status") { confirmDelete = true }
                } else {
                    Menu {
                        Button(store.mutedStatus.contains(group.id) ? "Reativar" : "Silenciar") {
                            store.toggleStatusMute(group.id)
                        }
                        if store.chat(group.id) != nil {
                            Button("Abrir conversa") { store.reveal(group.id) }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Mais opções")
                }
                headerButton("xmark", help: "Fechar") { store.closeStatus() }
            }
            .foregroundStyle(.white)
        }
        .padding(12)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 14))
    }

    private var timeLabel: String {
        if update.failed == true { return "Falha ao publicar" }
        if update.isPending { return "Publicando…" }
        let time = update.date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(update.date) ? "hoje às \(time)" : "ontem às \(time)"
    }

    private func headerButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .help(help)
    }

    @ViewBuilder
    private var footer: some View {
        if isOwn {
            let viewers = (update.viewers ?? [:]).sorted { $0.value.date > $1.value.date }
            Button {
                showViewers = true
            } label: {
                Label(viewers.isEmpty ? "Ninguém viu ainda" : "Visto por \(viewers.count)", systemImage: "eye")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(.white.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .disabled(viewers.isEmpty)
            .popover(isPresented: $showViewers, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Visto por \(viewers.count)")
                        .font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(viewers, id: \.key) { jid, viewer in
                                HStack(spacing: 10) {
                                    AvatarView(
                                        name: viewer.name,
                                        colorIndex: jid.unicodeScalars.reduce(0) { $0 + Int($1.value) },
                                        size: 32,
                                        imagePath: store.statusAvatar(jid)
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(viewer.name).font(.system(size: 13, weight: .medium))
                                        Text(viewer.date.formatted(date: .omitted, time: .shortened))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                }
                .padding(14)
                .frame(width: 260)
            }
        } else {
            HStack(spacing: 10) {
                TextField("Responder a \(group.name)", text: $reply)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(.white)
                    .focused($replyFocused)
                    .onSubmit(sendReply)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(.white.opacity(0.15)))
                Button(action: sendReply) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.black)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Palette.accent))
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Enviar resposta")
            }
            .frame(maxWidth: 560)
        }
    }

    private func sendReply() {
        store.replyToStatus(update, text: reply)
        reply = ""
        replyFocused = false
    }
}

private struct StatusVideo: View {
    let path: String
    let paused: Bool
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
                    .disabled(true)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            let player = AVPlayer(url: URL(fileURLWithPath: path))
            self.player = player
            if !paused { player.play() }
        }
        .onChange(of: paused) { _, value in
            if value { player?.pause() } else { player?.play() }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

struct StatusTextComposer: View {
    @Environment(\.dismiss) private var dismiss
    let onPost: (String, UInt32) -> Void
    @State private var text = ""
    @State private var argb = StatusPalette.colors[0]
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(argb: argb))
                TextField("Digite um status", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(1...10)
                    .focused($focused)
                    .padding(36)
            }
            .frame(width: 420, height: 420)
            HStack(spacing: 10) {
                ForEach(StatusPalette.colors, id: \.self) { color in
                    Circle()
                        .fill(Color(argb: color))
                        .frame(width: 26, height: 26)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(color == argb ? 0.9 : 0), lineWidth: 2.5))
                        .onTapGesture { argb = color }
                        .pointerStyle(.link)
                }
            }
            HStack {
                Text("\(text.count)/700")
                    .font(.system(size: 12))
                    .foregroundStyle(text.count > 700 ? .red : .secondary)
                Spacer()
                Button("Cancelar") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Publicar") {
                    onPost(text, argb)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 700)
            }
        }
        .padding(20)
        .onAppear { focused = true }
    }
}

struct StatusMediaComposer: View {
    @Environment(\.dismiss) private var dismiss
    let items: [Attachment]
    let onPost: (String) -> Void
    @State private var caption = ""

    var body: some View {
        VStack(spacing: 16) {
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(items) { item in
                        ZStack {
                            RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06))
                            if item.kind == .image, let image = NSImage(contentsOf: item.url) {
                                Image(nsImage: image).resizable().scaledToFill()
                            } else {
                                VideoThumbnail(path: item.url.path)
                            }
                        }
                        .frame(width: items.count == 1 ? 380 : 180, height: items.count == 1 ? 380 : 180)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .frame(maxWidth: 560)
            TextField("Adicionar legenda", text: $caption, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
            HStack {
                Text(items.count == 1 ? "1 item" : "\(items.count) itens")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancelar") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Publicar") {
                    onPost(caption)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 420)
    }
}
