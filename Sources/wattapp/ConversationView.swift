import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ConversationView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    let chatID: Chat.ID
    @State private var text = ""
    @FocusState private var composerFocused: Bool
    @FocusState private var editFocused: Bool
    @State private var showAttachMenu = false
    @State private var selecting = false
    @State private var growDown = false
    @State private var selected = Set<Message.ID>()
    @State private var confirmDelete = false
    @State private var forwarding: [Message] = []
    @State private var showForward = false
    @State private var undoable: [Message] = []
    @State private var showExpressions = false
    @State private var recorder = VoiceRecorder()
    @State private var undoTask: Task<Void, Never>?
    @State private var flashID: Message.ID?
    @State private var pasteMonitor = PasteMonitor()
    @State private var savedDraft = ""
    @State private var showProfile = false
    @State private var mentionPicks: [String: String] = [:]
    @State private var richSheet: RichSheet?
    @State private var infoMessage: Message?
    @State private var searching = false
    @State private var searchQuery = ""
    @State private var matchIndex = 0
    @State private var scrollTarget: Message.ID?
    @FocusState private var searchFocused: Bool

    private var chat: Chat? { store.chat(chatID) }

    var body: some View {
        if let chat {
            VStack(spacing: 0) {
                if searching { searchBar(chat) }
                messages(chat)
                    .overlay(alignment: .bottom) {
                        if !undoable.isEmpty {
                            UndoToast(count: undoable.count) {
                                store.restoreMessages(undoable, in: chatID)
                                hideUndo()
                            }
                            .padding(.bottom, 16)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: undoable.isEmpty)
                if selecting {
                    selectionBar(chat)
                } else {
                    composer
                }
            }
            .overlay {
                if let editingMessage = store.editing[chatID] {
                    editOverlay(editingMessage, in: chat)
                }
            }
            .animation(.easeOut(duration: 0.2), value: store.editing[chatID]?.id)
            .navigationTitle(chat.displayTitle)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { showProfile = true } label: {
                        ConversationHeader(chat: chat)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .help(chat.isChannel ? "Dados do canal" : chat.isGroup ? "Dados do grupo" : "Dados do contato")
                }
                .hiddenSharedBackground()
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.flexible)
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 0) {
                    Button { toggleSearch() } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15))
                            .frame(width: 40, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("f", modifiers: .command)
                    .help("Pesquisar na conversa (⌘F)")
                    if chat.isChannel {
                        channelMenu(chat)
                    } else {
                    Menu {
                        Button("Chamada de voz", systemImage: "phone") {}
                            .disabled(true)
                        Button("Chamada de vídeo", systemImage: "video") {}
                            .disabled(true)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "video")
                                .font(.system(size: 15))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .frame(width: 48, height: 28)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Ligações ainda não são suportadas")
                    Menu {
                        Button("Selecionar mensagens") { startSelecting(nil) }
                        Divider()
                        if chat.isMuted {
                            Button("Reativar notificações") { store.unmute(chatID) }
                        } else {
                            Menu("Silenciar notificações") {
                                Button("8 horas") { store.mute(chatID, for: 8 * 3600) }
                                Button("1 semana") { store.mute(chatID, for: 7 * 86400) }
                                Button("Sempre") { store.mute(chatID, for: nil) }
                            }
                        }
                        Button(chat.isPinned ? "Desafixar" : "Fixar") { store.togglePin(chatID) }
                        if !chat.isLocked {
                            Button(chat.isArchived ? "Desarquivar" : "Arquivar") { store.toggleArchive(chatID) }
                        }
                        Divider()
                        Button("Fechar conversa") { if selecting { stopSelecting() } else { store.select(nil) } }
                            .keyboardShortcut(.escape, modifiers: [])
                        Button("Limpar conversa", role: .destructive) { store.requestClear(chatID) }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 40, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Mais opções")
                    }
                    Button {
                        store.select(nil)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 40, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Fechar conversa")
                    }
                    .padding(.horizontal, 4)
                }
            }
            .onAppear {
                text = chat.draft
                startPasteMonitor()
                if chat.isGroup && store.profiles[chatID] == nil { store.requestProfile(chatID) }
            }
            .task {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(60))
                composerFocused = true
            }
            .onChange(of: composerFocused) { _, focused in pasteMonitor.enabled = focused }
            .onChange(of: text) { _, newValue in
                guard store.editing[chatID] == nil else { return }
                store.updateDraft(newValue, for: chatID)
                store.setTyping(!newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, in: chatID)
            }
            .onDisappear { store.setTyping(false, in: chatID) }
            .sheet(item: $infoMessage) { message in
                MessageInfoSheet(chatID: chatID, messageID: message.id)
            }
            .sheet(item: $richSheet) { sheet in
                switch sheet {
                case .poll: PollComposerSheet(chatID: chatID)
                case .contact: ContactShareSheet(chatID: chatID)
                case .location: LocationShareSheet(chatID: chatID)
                case .sticker: StickerMakerSheet(chatID: chatID)
                }
            }
            .onChange(of: recorder.isRecording) { _, recording in
                store.setTyping(recording, in: chatID, recording: true)
            }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                present(files.map(Attachment.dropped))
                return true
            }
            .onExitCommand { if selecting { stopSelecting() } }
            .sheet(isPresented: $showForward) {
                ForwardSheet(messages: forwarding)
            }
            .sheet(isPresented: $showProfile) {
                if chat.isChannel {
                    ChannelInfoSheet(chatID: chatID)
                        .environment(store)
                } else {
                    ProfileSheet(chatID: chatID)
                        .environment(store)
                }
            }
            .onDisappear {
                store.cancelEditing(in: chatID)
                pasteMonitor.stop()
                store.persistNow()
            }
        }
    }

    private func messages(_ chat: Chat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if !chat.messages.isEmpty {
                        Button {
                            store.loadOlder(chat.id)
                        } label: {
                            HStack(spacing: 6) {
                                if store.loadingOlder.contains(chat.id) {
                                    ProgressView().controlSize(.mini)
                                    Text(chat.isChannel ? "Carregando atualizações…" : "Pedindo mensagens ao celular…")
                                } else {
                                    Image(systemName: "clock.arrow.circlepath")
                                    Text("Carregar mensagens anteriores")
                                }
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(.bar))
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .disabled(store.loadingOlder.contains(chat.id) || !store.isConnected)
                        .padding(.top, chat.pinnedMessage == nil ? 8 : 48)
                        .padding(.bottom, 4)
                    }
                    if chat.messages.isEmpty {
                        DayChip(date: .now)
                        EncryptionNotice(isSelf: store.isSelfChat(chat.id))
                            .padding(.bottom, 10)
                    }
                    ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                        let previous = index > 0 ? chat.messages[index - 1] : nil
                        if previous.map({ !Calendar.current.isDate($0.date, inSameDayAs: message.date) }) ?? true {
                            DayChip(date: message.date)
                        }
                        if index == 0 {
                            EncryptionNotice(isSelf: store.isSelfChat(chat.id))
                                .padding(.bottom, 10)
                        }
                        let next = index + 1 < chat.messages.count ? chat.messages[index + 1] : nil
                        if message.isSystem {
                            SystemNote(text: message.text).id(message.id)
                        } else {
                            messageRow(message, previous: previous, next: next, chat: chat, proxy: proxy)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .thinScrollers()
            }
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(growDown ? .top : .bottom, for: .sizeChanges)
            .environment(\.bubbleWillExpand) {
                growDown = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { growDown = false }
            }
            .background(Wallpaper())
            .overlay(alignment: .top) {
                if let pinned = chat.pinnedMessage, let message = chat.messages.first(where: { $0.id == pinned }) {
                    PinnedBanner(message: message, senderName: message.isOutgoing ? "Você" : store.memberName(message.senderJID ?? chat.id, in: chat)) {
                        jump(to: pinned, proxy: proxy)
                    } onUnpin: {
                        store.togglePin(message, in: chat.id)
                    }
                }
            }
            .onChange(of: scrollTarget) { _, id in
                if let id { jump(to: id, proxy: proxy) }
            }
            .onChange(of: chat.messages.count) {
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(chat.messages.last?.id, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private var composer: some View {
        if let chat, chat.isBlocked {
            ComposerNotice(text: "Você bloqueou este contato.", action: ("Desbloquear", { store.setBlocked(chatID, false) }))
        } else if let chat, let block = store.composerBlock(for: chat) {
            ComposerNotice(text: block)
        } else if recorder.isRecording {
            RecordingBar(recorder: recorder, onSend: sendVoice)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Palette.bar)
        } else {
            textComposer
        }
    }

    private func sendVoice() {
        let samples = recorder.finish()
        guard samples.count > 48000 / 2 else { return }
        let directory = store.baseURL.appendingPathComponent("outgoing")
        let chatID = chatID
        Task {
            guard let attachment = await VoiceDraft.make(samples, directory: directory) else {
                store.lastError = "Não foi possível gravar o áudio"
                return
            }
            store.sendAttachments([attachment], caption: "", to: chatID)
        }
    }

    private var textComposer: some View {
        VStack(spacing: 8) {
            if let replying = store.replyTo[chatID], let chat {
                HStack(spacing: 10) {
                    QuoteBlock(quote: quoteDisplay(for: replying, in: chat), lineLimit: 2)
                    Button { store.cancelReply(in: chatID) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .help("Cancelar resposta")
                }
                .padding(.leading, 46)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !mentionSuggestions.isEmpty {
                MentionSuggestions(members: mentionSuggestions, avatar: { store.avatarPath(for: $0.id) }, onPick: pickMention)
                    .padding(.leading, 46)
                    .padding(.trailing, 46)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            composerRow
        }
        .animation(.easeOut(duration: 0.15), value: store.replyTo[chatID]?.id)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Palette.bar)
        .onChange(of: store.replyTo[chatID]?.id) { _, id in
            if id != nil { composerFocused = true }
        }
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button { showAttachMenu.toggle() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(showAttachMenu ? Color.white : Color.primary)
                    .rotationEffect(.degrees(showAttachMenu ? 45 : 0))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(showAttachMenu ? AnyShapeStyle(Palette.accent.gradient) : AnyShapeStyle(Color.primary.opacity(0.1))))
                    .contentShape(Circle())
                    .animation(.spring(response: 0.25, dampingFraction: 0.7), value: showAttachMenu)
            }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .help("Anexar")
                .background {
                    Button("Nova figurinha") { openRich(.sticker) }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                        .opacity(0)
                        .allowsHitTesting(false)
                }
                .popover(isPresented: $showAttachMenu, arrowEdge: .top) {
                    AttachmentMenu(
                        onFiles: { pick(types: [.item]) { Attachment(url: $0, kind: .document) } },
                        onMedia: { pick(types: [.image, .movie], Attachment.media) },
                        onSticker: { openRich(.sticker) },
                        onAudio: { pick(types: [.audio]) { Attachment(url: $0, kind: .audio) } },
                        onPoll: { openRich(.poll) },
                        onContact: { openRich(.contact) },
                        onLocation: { openRich(.location) }
                    )
                }
            TextField("Digite uma mensagem", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($composerFocused)
                .padding(.leading, 14)
                .padding(.trailing, 40)
                .padding(.vertical, 9)
                .frame(minHeight: 36)
                .background(RoundedRectangle(cornerRadius: 20).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.secondary.opacity(0.2)))
                .overlay(alignment: .bottomTrailing) {
                    Button { showExpressions.toggle() } label: {
                        SmileyIcon()
                            .foregroundStyle(showExpressions ? Palette.accent : .primary)
                            .frame(width: 22, height: 22)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .help("Emojis, GIFs e figurinhas")
                    .popover(isPresented: $showExpressions, arrowEdge: .top) {
                        ExpressionPanel(
                            onEmoji: { text += $0 },
                            onSticker: { url in
                                showExpressions = false
                                store.sendAttachments([Attachment(url: url, kind: .sticker)], caption: "", to: chatID)
                            }
                        )
                    }
                }
                .onKeyPress(.escape) {
                    guard store.replyTo[chatID] != nil else { return .ignored }
                    store.cancelReply(in: chatID)
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    if let first = mentionSuggestions.first {
                        pickMention(first)
                        return .handled
                    }
                    send()
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard let first = mentionSuggestions.first else { return .ignored }
                    pickMention(first)
                    return .handled
                }
            Button {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Task { await recorder.start() }
                } else {
                    send()
                }
            } label: {
                Image(systemName: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "mic" : "paperplane.fill")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Palette.accent))
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help(text.isEmpty ? "Gravar áudio" : "Enviar")
            .alert("Sem acesso ao microfone", isPresented: $recorder.denied) {
                Button("Abrir Ajustes") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Permita o acesso ao microfone para o WattApp em Ajustes do Sistema › Privacidade e Segurança.")
            }
        }
    }

    private func author(of message: Message, in chat: Chat) -> String {
        if message.isOutgoing { return "Você" }
        if !chat.isGroup { return chat.displayTitle }
        return message.senderName ?? message.senderJID.map(Formatters.phone) ?? ""
    }

    private func quoteDisplay(for message: Message, in chat: Chat) -> QuoteDisplay {
        let image = (message.mediaKind == "image" || message.mediaKind == "sticker")
            ? message.mediaPath.flatMap { ImageCache.shared.image(at: $0) }
            : nil
        return QuoteDisplay(
            id: message.id,
            author: author(of: message, in: chat),
            fromMe: message.isOutgoing,
            text: message.quoteText,
            mediaKind: message.mediaKind,
            image: image
        )
    }

    private func quoteDisplay(for quote: QuotedMessage, in chat: Chat) -> QuoteDisplay {
        if let original = chat.messages.first(where: { $0.id == quote.id }) {
            var display = quoteDisplay(for: original, in: chat)
            if display.image == nil, let data = quote.thumbnail, let image = NSImage(data: data) {
                display = QuoteDisplay(id: display.id, author: display.author, fromMe: display.fromMe, text: display.text, mediaKind: display.mediaKind, image: image)
            }
            return display
        }
        let author: String
        if quote.fromMe {
            author = "Você"
        } else if !chat.isGroup {
            author = chat.displayTitle
        } else if let jid = quote.senderJID, let known = chat.messages.last(where: { $0.senderJID == jid && $0.senderName != nil })?.senderName {
            author = known
        } else {
            author = quote.senderName.map { $0.hasPrefix("~") ? String($0.dropFirst()) : Formatters.phone($0) } ?? ""
        }
        return QuoteDisplay(
            id: quote.id,
            author: author,
            fromMe: quote.fromMe,
            text: quote.text,
            mediaKind: quote.mediaKind,
            image: quote.thumbnail.flatMap { NSImage(data: $0) }
        )
    }

    private func searchMatches(_ chat: Chat) -> [Message.ID] {
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return chat.messages.reversed().filter { message in
            !message.isSystem && !(message.revoked ?? false)
                && (message.displayText.localizedStandardContains(query) || (message.caption ?? "").localizedStandardContains(query))
        }.map(\.id)
    }

    private func toggleSearch() {
        searching.toggle()
        searchQuery = ""
        matchIndex = 0
        if searching { DispatchQueue.main.async { searchFocused = true } }
    }

    private func step(_ delta: Int, in matches: [Message.ID]) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + delta + matches.count) % matches.count
        scrollTarget = nil
        DispatchQueue.main.async { scrollTarget = matches[matchIndex] }
    }

    private func searchBar(_ chat: Chat) -> some View {
        let matches = searchMatches(chat)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Pesquisar mensagens", text: $searchQuery)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { step(1, in: matches) }
                .onChange(of: searchQuery) {
                    matchIndex = -1
                    step(1, in: searchMatches(chat))
                }
                .onExitCommand { toggleSearch() }
            if !searchQuery.isEmpty {
                Text(matches.isEmpty ? "Nenhum resultado" : "\(matchIndex + 1) de \(matches.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Button { step(1, in: matches) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.plain)
                .disabled(matches.isEmpty)
                .help("Anterior")
            Button { step(-1, in: matches) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.plain)
                .disabled(matches.isEmpty)
                .help("Próxima")
            Button("Fechar") { toggleSearch() }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Palette.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func jump(to id: Message.ID, proxy: ScrollViewProxy) {
        guard chat?.messages.contains(where: { $0.id == id }) == true else { return }
        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }
        flashID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if flashID == id { withAnimation(.easeOut(duration: 0.4)) { flashID = nil } }
        }
    }

    private func send() {
        if store.editing[chatID] != nil {
            store.finishEditing(text, in: chatID)
            text = savedDraft
            savedDraft = ""
            composerFocused = true
            return
        }
        store.send(text, to: chatID, mentions: mentionPicks)
        text = ""
        mentionPicks = [:]
    }

    private var mentionQuery: (range: Range<String.Index>, query: String)? {
        guard chat?.isGroup == true, let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex, !text[text.index(before: at)].isWhitespace { return nil }
        let query = String(text[text.index(after: at)...])
        guard !query.contains(where: \.isNewline), query.count <= 30 else { return nil }
        if mentionPicks["@" + query.trimmingCharacters(in: .whitespaces)] != nil { return nil }
        if query.contains(" "), !mentionMembers.contains(where: { $0.label.lowercased().hasPrefix(query.lowercased()) }) { return nil }
        return (at..<text.endIndex, query)
    }

    private var mentionMembers: [MentionMember] {
        (store.profiles[chatID]?.participants ?? [])
            .filter { !$0.isSelf }
            .map { MentionMember(id: $0.id, label: $0.name.hasPrefix("~") ? String($0.name.dropFirst()) : $0.name) }
    }

    private var mentionSuggestions: [MentionMember] {
        guard let query = mentionQuery?.query.lowercased() else { return [] }
        let members = mentionMembers
        guard !query.isEmpty else { return Array(members.prefix(6)) }
        return Array(members.filter { member in
            member.label.lowercased().contains(query) || member.id.hasPrefix(query)
        }.prefix(6))
    }

    private func pickMention(_ member: MentionMember) {
        guard let range = mentionQuery?.range else { return }
        let label = "@" + member.label
        text.replaceSubrange(range, with: label + " ")
        mentionPicks[label] = member.id
    }

    private func messageRow(_ message: Message, previous: Message?, next: Message?, chat: Chat, proxy: ScrollViewProxy) -> some View {
        let isGroup = chat.isGroup
        let isChecked = selected.contains(message.id)
        return HStack(spacing: 14) {
            if selecting {
                SelectionCheck(isOn: isChecked)
            }
            MessageBubble(
                message: message,
                showSender: isGroup && !message.isOutgoing && previous?.senderName != message.senderName,
                isFirstInGroup: previous.map { breaksGroup($0, message, isGroup: isGroup) } ?? true,
                isLastInGroup: next.map { breaksGroup(message, $0, isGroup: isGroup) } ?? true,
                onOpenMedia: { if !selecting { store.openMedia(message.id, in: chatID) } },
                onDownload: { store.download(message.id, in: chatID) },
                quote: message.quoted.map { quoteDisplay(for: $0, in: chat) },
                onQuoteTap: { if let id = message.quoted?.id { jump(to: id, proxy: proxy) } },
                actions: selecting ? nil : actions(for: message)
            )
            .allowsHitTesting(!selecting)
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Palette.accent.opacity(flashID == message.id ? 0.18 : 0))
                .padding(.horizontal, -16)
        )
        .padding(.vertical, selecting ? 2 : 0)
        .contentShape(Rectangle())
        .onTapGesture {
            guard selecting else { return }
            if isChecked { selected.remove(message.id) } else { selected.insert(message.id) }
        }
        .id(message.id)
        .contextMenu {
            if !selecting, chat.isChannel, let actions = actions(for: message) {
                Button("Copiar", systemImage: "doc.on.doc", action: actions.copy)
                if let forward = actions.forward {
                    Button("Encaminhar", systemImage: "arrowshape.turn.up.right", action: forward)
                }
            } else if !selecting, let actions = actions(for: message) {
                if let reply = actions.reply {
                    Button("Responder", systemImage: "arrowshape.turn.up.left", action: reply)
                }
                if chat.isGroup, !message.isOutgoing, message.canReply, message.senderJID != nil {
                    Button("Responder em particular", systemImage: "arrowshape.turn.up.left.circle") {
                        store.replyPrivately(to: message, in: chatID)
                    }
                }
                if message.canReply {
                    Button(message.isStarred ? "Desfavoritar" : "Favoritar", systemImage: message.isStarred ? "star.slash" : "star") {
                        store.toggleStar(message, in: chatID)
                    }
                    Button(chat.pinnedMessage == message.id ? "Desafixar" : "Fixar", systemImage: chat.pinnedMessage == message.id ? "pin.slash" : "pin") {
                        store.togglePin(message, in: chatID)
                    }
                }
                if message.isOutgoing, message.canReply {
                    Button("Dados da mensagem", systemImage: "info.circle") { infoMessage = message }
                }
                Button("Copiar", systemImage: "doc.on.doc", action: actions.copy)
                if let edit = actions.edit {
                    Button("Editar", systemImage: "pencil", action: edit)
                }
                if let forward = actions.forward {
                    Button("Encaminhar", systemImage: "arrowshape.turn.up.right", action: forward)
                }
                Button("Selecionar", systemImage: "checkmark.circle", action: actions.select)
                Divider()
                Button("Apagar", systemImage: "trash", role: .destructive, action: actions.delete)
            }
        }
    }

    private func channelMenu(_ chat: Chat) -> some View {
        Menu {
            Button("Dados do canal", systemImage: "info.circle") { showProfile = true }
            Button(chat.isMuted ? "Ativar notificações" : "Silenciar notificações", systemImage: chat.isMuted ? "bell" : "bell.slash") {
                store.setChannelMuted(chatID, !chat.isMuted)
            }
            if let link = chat.channel?.link {
                Button("Copiar link do canal", systemImage: "link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                }
            }
            Divider()
            Button("Fechar canal") { store.select(nil) }
                .keyboardShortcut(.escape, modifiers: [])
            if chat.channel?.isAdmin != true {
                Button("Deixar de seguir", role: .destructive) { store.unfollowChannel(chatID) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Mais opções")
    }

    private func breaksGroup(_ first: Message, _ second: Message, isGroup: Bool) -> Bool {
        first.isOutgoing != second.isOutgoing
            || (isGroup && first.senderName != second.senderName)
            || !Calendar.current.isDate(first.date, inSameDayAs: second.date)
    }

    private func actions(for message: Message) -> MessageActions? {
        MessageActions(
            copy: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.caption ?? message.text, forType: .string)
            },
            react: { store.react($0, to: message.id, in: chatID) },
            forward: message.canForward ? {
                forwarding = [message]
                showForward = true
            } : nil,
            favorite: message.mediaKind == "sticker" ? message.mediaPath.map { path in { StickerFavorites.toggle(path) } } : nil,
            isFavorite: message.mediaPath.map(StickerFavorites.contains) ?? false,
            select: { startSelecting(message.id) },
            delete: { startSelecting(message.id) },
            reply: message.canReply && chat?.isChannel != true ? { store.reply(to: message, in: chatID) } : nil,
            edit: message.canEdit && chat?.isChannel != true ? { startEditing(message) } : nil,
            reactor: { reactor($0) }
        )
    }

    private func reactor(_ key: String) -> Reactor {
        if key == "me" {
            let path = store.selfJID.flatMap { store.avatarPath(for: $0) }
            return Reactor(name: "Você", colorIndex: (store.selfJID ?? "").unicodeScalars.reduce(0) { $0 + Int($1.value) }, avatarPath: path)
        }
        if let contact = store.chat(key), !contact.isGroup {
            return Reactor(name: contact.displayTitle, colorIndex: contact.colorIndex, avatarPath: contact.avatarPath)
        }
        let colorIndex = key.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        guard let chat = store.chat(chatID) else { return Reactor(name: key, colorIndex: colorIndex) }
        if !chat.isGroup {
            return Reactor(name: chat.displayTitle, colorIndex: chat.colorIndex, avatarPath: chat.avatarPath)
        }
        let known = chat.messages.last { $0.senderJID == key && $0.senderName != nil }?.senderName
        let user = String(key.split(separator: "@").first ?? "")
        let name = known.map { $0.hasPrefix("~") ? String($0.dropFirst()) : $0 }
            ?? (key.hasSuffix("s.whatsapp.net") ? Formatters.phone("+" + user) : user)
        return Reactor(name: name, colorIndex: colorIndex, avatarPath: store.avatarPath(for: key))
    }

    private func startEditing(_ message: Message) {
        if store.editing[chatID] == nil { savedDraft = text }
        store.startEditing(message, in: chatID)
        text = message.editableText
    }

    private func editOverlay(_ message: Message, in chat: Chat) -> some View {
        VStack(spacing: 13) {
            Spacer(minLength: 0)
            MessageBubble(
                message: message,
                showSender: false,
                isFirstInGroup: false,
                isLastInGroup: true,
                quote: message.quoted.map { quoteDisplay(for: $0, in: chat) }
            )
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
            editComposer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                BlurBackdrop()
                Color.black.opacity(scheme == .dark ? 0.2 : 0.06)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: cancelEditing)
        )
        .transition(.opacity)
    }

    private var editComposer: some View {
        let dark = scheme == .dark
        return HStack(alignment: .bottom, spacing: 8) {
            Button(action: cancelEditing) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(dark ? Color.white.opacity(0.1) : Color.white))
                    .overlay(Circle().stroke(Color.primary.opacity(dark ? 0.1 : 0.12), lineWidth: 0.5))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help("Cancelar edição")
            TextField("", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...6)
                .focused($editFocused)
                .padding(.leading, 16)
                .padding(.trailing, 14)
                .padding(.vertical, 7)
                .frame(minHeight: 32)
                .background(Capsule().fill(dark ? Color.white.opacity(0.16) : Color.white))
                .overlay(Capsule().stroke(Color.primary.opacity(dark ? 0.12 : 0.15), lineWidth: 0.5))
                .padding(.vertical, 2)
                .onAppear { editFocused = true }
                .onKeyPress(.escape) {
                    cancelEditing()
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    send()
                    return .handled
                }
            Button(action: send) {
                Image(systemName: "checkmark")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Palette.accent))
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help("Salvar edição")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func cancelEditing() {
        store.cancelEditing(in: chatID)
        text = savedDraft
        savedDraft = ""
        composerFocused = true
    }

    private func startSelecting(_ id: Message.ID?) {
        selected = id.map { [$0] } ?? []
        selecting = true
    }

    private func showUndo(_ messages: [Message]) {
        undoTask?.cancel()
        undoable = messages
        undoTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            undoable = []
        }
    }

    private func hideUndo() {
        undoTask?.cancel()
        undoable = []
    }

    private func stopSelecting() {
        selecting = false
        selected = []
        confirmDelete = false
    }

    private func selectionBar(_ chat: Chat) -> some View {
        let chosen = chat.messages.filter { selected.contains($0.id) }
        let canRevoke = !chosen.isEmpty && chosen.allSatisfy { store.canRevoke($0, in: chatID) }
        let canForward = !chosen.isEmpty && chosen.allSatisfy(\.canForward)
        return HStack(spacing: 14) {
            Button(action: stopSelecting) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help("Cancelar")
            Text(selected.count == 1 ? "1 selecionada" : "\(selected.count) selecionadas")
                .font(.system(size: 15))
            Spacer()
            Button {
                forwarding = chosen
                showForward = true
            } label: {
                Image(systemName: "arrowshape.turn.up.right")
                    .font(.system(size: 17))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .disabled(!canForward)
            .opacity(canForward ? 1 : 0.4)
            .help("Encaminhar")
            Button { confirmDelete = true } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .disabled(selected.isEmpty)
            .opacity(selected.isEmpty ? 0.4 : 1)
            .help("Apagar")
            .popover(isPresented: $confirmDelete, arrowEdge: .top) {
                DeleteConfirmation(count: selected.count, canRevoke: canRevoke) { forEveryone in
                    let removed = store.deleteMessages(selected, in: chatID, forEveryone: forEveryone)
                    stopSelecting()
                    if !removed.isEmpty { showUndo(removed) }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.1 : 0.05)))
        .overlay(Capsule().stroke(Color.primary.opacity(0.1)))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Palette.bar)
    }

    private func openRich(_ sheet: RichSheet) {
        showAttachMenu = false
        DispatchQueue.main.async { richSheet = sheet }
    }

    private func pick(types: [UTType], _ make: @escaping (URL) -> Attachment) {
        showAttachMenu = false
        AttachmentPicker.choose(types: types) { urls in
            present(urls.map(make))
        }
    }

    private func startPasteMonitor() {
        let store = store
        let chatID = chatID
        pasteMonitor.enabled = true
        pasteMonitor.start {
            guard store.attachmentChatID == nil else { return false }
            let items = PastedAttachments.read(from: .general, directory: store.baseURL.appendingPathComponent("outgoing"))
            guard !items.isEmpty else { return false }
            store.presentAttachments(items, for: chatID)
            return true
        }
    }

    private func present(_ items: [Attachment]) {
        store.presentAttachments(items, for: chatID)
    }
}

private struct BlurBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .fullScreenUI
        view.blendingMode = .withinWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct Wallpaper: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            let symbols = ["bubble.left", "heart", "star", "music.note", "camera", "leaf", "moon", "sun.max"]
            let step: CGFloat = 70
            var i = 0
            for y in stride(from: 0, through: size.height + step, by: step) {
                for x in stride(from: 0, through: size.width + step, by: step) {
                    let name = symbols[i % symbols.count]
                    i += 1
                    let offset: CGFloat = Int(y / step) % 2 == 0 ? 0 : step / 2
                    if let symbol = context.resolveSymbol(id: name) {
                        context.draw(symbol, at: CGPoint(x: x + offset, y: y))
                    }
                }
            }
        } symbols: {
            ForEach(["bubble.left", "heart", "star", "music.note", "camera", "leaf", "moon", "sun.max"], id: \.self) { name in
                Image(systemName: name)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.05 : 0.06))
                    .tag(name)
            }
        }
        .background(scheme == .dark ? Palette.wallpaperDark : Palette.wallpaperLight)
    }
}

struct SmileyIcon: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle()
                    .strokeBorder(lineWidth: side * 0.085)
                HStack(spacing: side * 0.2) {
                    Capsule().frame(width: side * 0.1, height: side * 0.17)
                    Capsule().frame(width: side * 0.1, height: side * 0.17)
                }
                .offset(y: -side * 0.12)
                SmileMouth()
                    .frame(width: side * 0.5, height: side * 0.24)
                    .offset(y: side * 0.15)
            }
            .frame(width: side, height: side)
        }
    }
}

struct SmileMouth: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY), control: CGPoint(x: rect.midX, y: rect.maxY * 1.9))
        path.closeSubpath()
        return path
    }
}

struct UndoToast: View {
    let count: Int
    var onUndo: () -> Void

    var body: some View {
        HStack(spacing: 24) {
            Text(count == 1 ? "Mensagem apagada para mim." : "\(count) mensagens apagadas para mim.")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Button(action: onUndo) {
                Text("Desfazer")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
        }
        .padding(.leading, 24)
        .padding(.trailing, 8)
        .frame(height: 48)
        .background(Capsule().fill(Color(white: 0.13)))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
    }
}

struct SelectionCheck: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            if isOn {
                Circle().fill(Palette.accent)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
            }
        }
        .frame(width: 20, height: 20)
    }
}

struct DeleteConfirmation: View {
    let count: Int
    let canRevoke: Bool
    var onDelete: (Bool) -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(count == 1 ? "Deseja apagar a mensagem?" : "Deseja apagar \(count) mensagens?")
                .font(.system(size: 14, weight: .bold))
                .padding(.top, 4)
            if canRevoke {
                row("Apagar para todos") { onDelete(true) }
            }
            row("Apagar para mim") { onDelete(false) }
        }
        .padding(14)
        .frame(width: 320)
    }

    private func row(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(Color(red: 0.93, green: 0.36, blue: 0.4))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.08)))
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }
}

struct ForwardSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let messages: [Message]
    @State private var query = ""
    @State private var targets = Set<Chat.ID>()

    private var candidates: [Chat] {
        let all = store.chats.filter { !$0.isLocked }.sorted { $0.lastActivity > $1.lastActivity }
        guard !query.isEmpty else { return all }
        return all.filter { $0.displayTitle.localizedCaseInsensitiveContains(query) }
    }

    private var otherContacts: [Contact] {
        let known = Set(store.chats.map(\.id))
        let digits = query.filter(\.isNumber)
        return store.contacts.filter { contact in
            !known.contains(contact.id) && (query.isEmpty || contact.name.localizedCaseInsensitiveContains(query)
                || (!digits.isEmpty && contact.id.contains(digits)))
        }
    }

    private func targetName(_ id: String) -> String {
        store.chat(id)?.displayTitle ?? store.contacts.first { $0.id == id }?.name ?? id
    }

    private func row(id: String, name: String, avatar: some View) -> some View {
        let isOn = targets.contains(id)
        return HStack(spacing: 12) {
            SelectionCheck(isOn: isOn)
            avatar
            Text(name).lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            if isOn { targets.remove(id) } else { targets.insert(id) }
        }
        .pointerStyle(.link)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Encaminhar mensagem") { dismiss() }
                .padding(.bottom, 12)
                .onExitCommand { dismiss() }
            TextField("Pesquisar", text: $query)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 17).fill(Color.primary.opacity(0.07)))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(candidates) { chat in
                        row(id: chat.id, name: chat.displayTitle, avatar: AvatarView(name: chat.displayTitle, colorIndex: chat.colorIndex, isGroup: chat.isGroup, size: 36, imagePath: chat.avatarPath, imageID: chat.avatarID))
                    }
                    if !otherContacts.isEmpty {
                        Text("Outros contatos")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                        ForEach(otherContacts) { contact in
                            row(id: contact.id, name: contact.name, avatar: AvatarView(
                                name: contact.name,
                                colorIndex: contact.id.unicodeScalars.reduce(0) { $0 + Int($1.value) },
                                size: 36,
                                imagePath: store.avatarPath(for: contact.id)
                            ))
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text(targets.isEmpty ? "Escolha as conversas" : targets.map(targetName).sorted().joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    store.forward(messages, to: Array(targets))
                    dismiss()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Palette.accent))
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .disabled(targets.isEmpty)
                .opacity(targets.isEmpty ? 0.5 : 1)
            }
            .padding(12)
        }
        .frame(width: 420, height: 560)
        .onAppear { store.requestContacts() }
    }
}

struct ConversationHeader: View {
    @Environment(ChatStore.self) private var store
    let chat: Chat

    private var isSelf: Bool { store.isSelfChat(chat.id) }
    private var subtitle: String { isSelf ? "Mensagens para mim" : (store.statusLine(for: chat) ?? chat.subtitle) }

    var body: some View {
        HStack(spacing: 10) {
            AvatarView(
                name: chat.displayTitle,
                colorIndex: chat.colorIndex,
                isGroup: chat.isGroup,
                size: 36,
                imagePath: chat.avatarPath,
                imageID: chat.avatarID,
                symbol: chat.isChannel ? "megaphone.fill" : nil
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(isSelf ? chat.displayTitle + " (Você)" : chat.displayTitle)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
        .padding(.leading, 6)
    }
}

struct EncryptionNotice: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    var isSelf = false

    private var message: String {
        isSelf
            ? " As mensagens que você envia nesta conversa são protegidas com a criptografia de ponta a ponta. Nem mesmo o WhatsApp pode ler, ouvir ou compartilhar essas mensagens. "
            : " As mensagens e ligações são protegidas com a criptografia de ponta a ponta. Somente as pessoas que fazem parte da conversa podem ler, ouvir e compartilhar esse conteúdo. "
    }

    private var textColor: Color {
        scheme == .dark ? Color(red: 1, green: 0.82, blue: 0.47) : Color(red: 0.33, green: 0.27, blue: 0.1)
    }

    var body: some View {
        Button {
            openURL(URL(string: "https://faq.whatsapp.com/820124435853543")!)
        } label: {
            (Text(Image(systemName: "lock.fill"))
                + Text(message)
                + Text("Clique para saber mais").fontWeight(.bold))
                .font(.system(size: 13))
                .lineSpacing(3)
                .multilineTextAlignment(.center)
                .foregroundStyle(textColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 360)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(scheme == .dark ? Color(red: 0.09, green: 0.1, blue: 0.1) : Color(red: 1, green: 0.96, blue: 0.77))
                )
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }
}

struct DayChip: View {
    @Environment(\.colorScheme) private var scheme
    let date: Date

    var body: some View {
        Text(Formatters.daySeparator(date))
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(scheme == .dark ? Color(red: 0.09, green: 0.1, blue: 0.1) : Color.white)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.08), radius: 0.5, y: 1)
            )
            .padding(.vertical, 8)
    }
}

enum RichSheet: String, Identifiable {
    case poll, contact, location, sticker

    var id: String { rawValue }
}
