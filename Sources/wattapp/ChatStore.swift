import Foundation
import AppKit
import Observation
import LocalAuthentication
import SQLite3

@MainActor
@Observable
final class ChatStore {
    var chats: [Chat] = []
    var selectedChatID: Chat.ID?
    var filter: ChatFilter = .all
    var searchText: String = ""
    var showArchived = false
    var connection: ConnectionState = .starting
    var lastError: String? {
        didSet { if let lastError { notice = lastError } }
    }
    var notice: String?
    var presence: [String: PresenceInfo] = [:]
    var inviteLinks: [String: String] = [:]
    var typing: [Chat.ID: [String: String]] = [:]
    @ObservationIgnored private var typingExpiry: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastTypingSent: [Chat.ID: Date] = [:]
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    var profileErrors: [String: String] = [:]
    var contactsLoaded = false
    var isComposing = false
    var showLocked = false
    var showChannels = false
    var showStatus = false
    var statuses: [StatusUpdate] = []
    var statusViewer: StatusCursor?
    var mutedStatus: Set<String> = []
    var showFollowChannel = false
    var followingChannel = false
    var showStatusComposer = false
    @ObservationIgnored var statusOrder: [String] = []
    @ObservationIgnored var viewedChannelMessages = Set<String>()
    var replyTo: [Chat.ID: Message] = [:]
    var replyOrigin: [Chat.ID: Chat.ID] = [:]
    var loadingOlder = Set<Chat.ID>()
    var pairCode: String?
    var pendingClear: Chat.ID?
    var checkingNumber: String?
    @ObservationIgnored private var forwardFallbacks: [String: (message: Message, chat: Chat.ID)] = [:]
    var privacy: [String: String] = [:]
    var editing: [Chat.ID: Message] = [:]
    @ObservationIgnored private var pendingEdits: [Message.ID: (text: String, edited: Bool?)] = [:]
    var isSelecting = false
    var selection = Set<Chat.ID>()
    var selectionAnchor: Chat.ID?
    var pendingDelete = Set<Chat.ID>()
    var viewerChatID: Chat.ID?
    var viewerMessageID: Message.ID? {
        didSet { if viewerMessageID == nil { viewerChatID = nil } }
    }

    var attachmentItems: [Attachment] = []
    var attachmentChatID: Chat.ID?

    func presentAttachments(_ items: [Attachment], for chatID: Chat.ID) {
        guard !items.isEmpty else { return }
        attachmentItems = items
        attachmentChatID = chatID
    }

    func dismissAttachments() {
        attachmentItems = []
        attachmentChatID = nil
    }

    func openMedia(_ messageID: Message.ID, in chatID: Chat.ID) {
        viewerChatID = chatID
        viewerMessageID = messageID
    }
    @ObservationIgnored private var deletedIDs: Set<String> = []
    @ObservationIgnored let accountID: String
    @ObservationIgnored var onIdentity: ((String, String) -> Void)?
    @ObservationIgnored var onLoggedOut: (() -> Bool)?
    @ObservationIgnored var onUnreadChange: (() -> Void)?
    @ObservationIgnored private var deletedKey: String { "deletedChats.\(accountID)" }
    var hasLockedChats: Bool { chats.contains(where: \.isLocked) }
    var contacts: [Contact] = []
    var selfJID: String?
    var selfName = ""
    var contactAvatars: [String: String] = [:]
    var profiles: [String: ChatProfile] = [:]
    @ObservationIgnored private var requestedAvatars = Set<String>()
    @ObservationIgnored private var requestedChatAvatars = Set<String>()

    @ObservationIgnored var bridge: WhatsAppBridge?
    @ObservationIgnored var indexByID: [String: Int] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    private(set) var isSynced = false
    @ObservationIgnored private var holdsEvents = false
    @ObservationIgnored private var heldEvents: [BridgeEvent] = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    private static let immediateEvents: Set<String> = [
        "qr", "qr_timeout", "paired", "connected", "offline_synced", "disconnected", "logged_out", "error", "replaced"
    ]
    @ObservationIgnored let baseURL: URL
    @ObservationIgnored private var cacheURL: URL { baseURL.appendingPathComponent("wa-chats.json") }
    @ObservationIgnored var statusURL: URL { baseURL.appendingPathComponent("wa-status.json") }
    @ObservationIgnored private var databaseURL: URL { baseURL.appendingPathComponent("whatsapp.db") }

    init(accountID: String, directory: URL) {
        self.accountID = accountID
        baseURL = directory
        try? FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        deletedIDs = Set(UserDefaults.standard.stringArray(forKey: "deletedChats.\(accountID)") ?? [])
        readReceipts = UserDefaults.standard.object(forKey: "readReceipts.\(accountID)") as? Bool ?? true
        hasSession = Self.hasPairedDevice(at: baseURL.appendingPathComponent("whatsapp.db").path)
        loadCache()
        loadStatuses()
        holdsEvents = hasSession
        startBridge()
        settle(after: .seconds(hasSession ? 20 : 0))
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.bridge?.send(["cmd": "reconnect"]) }
        }
        Task { [weak self] in
            while !Task.isCancelled {
                self?.pruneExpired()
                try? await Task.sleep(for: .seconds(60))
                if self == nil { return }
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.markSelectedRead()
                self?.bridge?.send(["cmd": "presence", "value": true])
            }
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.bridge?.send(["cmd": "presence", "value": false]) }
        }
    }

    private func settle(after delay: Duration) {
        guard !isSynced else { return }
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.releaseHeldEvents()
            self?.isSynced = true
        }
    }

    private func ingest(_ events: [BridgeEvent]) {
        guard holdsEvents else { return apply(events) }
        let immediate = events.filter { Self.immediateEvents.contains($0.type) }
        heldEvents += events.filter { !Self.immediateEvents.contains($0.type) }
        if !immediate.isEmpty { apply(immediate) }
        if immediate.contains(where: { $0.type == "offline_synced" }) { releaseHeldEvents() }
    }

    private func releaseHeldEvents() {
        holdsEvents = false
        let held = heldEvents
        heldEvents = []
        if !held.isEmpty { apply(held) }
    }

    var unreadTotal: Int {
        chats.filter { !$0.isChannel && !$0.isMuted && !$0.isArchived && !$0.isLocked && $0.unreadCount > 0 }.count
    }

    var hasSession = true
    var readReceipts = true

    private static func hasPairedDevice(at path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return true
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM whatsmeow_device", -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return false
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return sqlite3_column_int(statement, 0) > 0
    }

    var needsLogin: Bool {
        switch connection {
        case .waitingQR, .pairing: true
        case .failed: chats.isEmpty
        case .starting: !hasSession
        case .connected: false
        }
    }

    var isConnected: Bool {
        if case .connected = connection { return true }
        return false
    }

    var archivedCount: Int { chats.filter { $0.isArchived && !$0.isLocked && !$0.isChannel }.count }
    var archivedUnreadCount: Int { chats.filter { $0.isArchived && !$0.isLocked && !$0.isChannel && $0.unreadCount > 0 }.count }
    var lockedUnreadCount: Int { chats.filter { $0.isLocked && !$0.isChannel && $0.unreadCount > 0 }.count }
    var channelsUnread: Bool { chats.contains { $0.isChannel && !$0.isMuted && $0.unreadCount > 0 } }

    var visibleChats: [Chat] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return chats
            .filter { chat in
                if showChannels { return chat.isChannel }
                if chat.isChannel { return false }
                return showLocked ? chat.isLocked : (!chat.isLocked && chat.isArchived == showArchived)
            }
            .filter { chat in
                switch filter {
                case .all: true
                case .unread: chat.unreadCount > 0
                case .groups: chat.isGroup
                case .favorites: chat.isFavorite
                }
            }
            .filter { chat in
                query.isEmpty
                    || chat.title.lowercased().contains(query)
                    || chat.displayTitle.lowercased().contains(query)
                    || chat.messages.contains { $0.text.lowercased().contains(query) }
            }
            .sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned }
                return $0.lastActivity > $1.lastActivity
            }
    }

    var selectedChat: Chat? {
        guard let id = selectedChatID, let i = indexByID[id] else { return nil }
        return chats[i]
    }

    func chat(_ id: Chat.ID) -> Chat? {
        indexByID[id].map { chats[$0] }
    }

    func startBridge() {
        bridge?.stop()
        connection = .starting
        let bridge = WhatsAppBridge(
            onEvents: { [weak self] events in
                Task { @MainActor in self?.ingest(events) }
            },
            onExit: { [weak self] status in
                Task { @MainActor in self?.bridgeExited(status) }
            }
        )
        self.bridge = bridge
        do {
            try bridge.start(databaseURL: databaseURL)
        } catch {
            connection = .failed(error.localizedDescription)
        }
    }

    func logout() {
        bridge?.send(["cmd": "logout"])
    }

    func shutdown() {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        wakeObserver = nil
        persistNow()
        bridge?.stop()
    }

    private func markSelectedRead() {
        guard let id = selectedChatID, let chat = chat(id) else { return }
        Notifier.shared.clear(account: accountID, chat: id)
        sendReadReceipts(for: chat)
    }

    func reveal(_ id: Chat.ID) {
        guard let chat = chat(id) else { return }
        isComposing = false
        showStatus = false
        statusViewer = nil
        showChannels = chat.isChannel
        showLocked = chat.isLocked && showLocked
        showArchived = chat.isArchived
        if chat.isLocked && !showLocked { return openLocked() }
        select(id)
    }

    func select(_ id: Chat.ID?) {
        selectedChatID = id
        guard let id, let i = indexByID[id] else { return }
        Notifier.shared.clear(account: accountID, chat: id)
        if chats[i].isChannel {
            bridge?.send(["cmd": "channel_open", "chat": id])
        } else if chats[i].isGroup {
            bridge?.send(["cmd": "members", "chat": id])
        } else {
            bridge?.send(["cmd": "subscribe", "chat": id])
        }
        if chats[i].unreadCount > 0 {
            chats[i].unreadCount = 0
            sendReadReceipts(for: chats[i])
            scheduleSave()
        }
    }

    private func appendOutgoing(_ id: Chat.ID, text: String, _ configure: (inout Message) -> Void) -> (String, Int?)? {
        guard let i = indexByID[id] else { return nil }
        let tempID = "tmp-" + UUID().uuidString
        var message = Message(id: tempID, text: text, date: .now, isOutgoing: true, status: .sending)
        message.expiration = chats[i].ephemeral
        configure(&message)
        chats[i].messages.append(message)
        scheduleSave()
        return (tempID, chats[i].ephemeral)
    }

    func sendPoll(_ question: String, options: [String], multiple: Bool, to id: Chat.ID) {
        guard let (tempID, ephemeral) = appendOutgoing(id, text: "📊 " + question, {
            $0.poll = PollData(name: question, options: options, selectable: multiple ? 0 : 1)
        }) else { return }
        var command: [String: any Sendable] = ["cmd": "poll_create", "chat": id, "tempId": tempID, "text": question, "ids": options, "value": multiple]
        if let ephemeral { command["expiration"] = ephemeral }
        bridge?.send(command)
    }

    func vote(_ message: Message, options: [String]) {
        guard let chatID = selectedChatID, let poll = message.poll, !message.id.hasPrefix("tmp-") else { return }
        let sender = message.isOutgoing ? (poll.rawSender ?? selfJID ?? "") : (poll.rawSender ?? message.senderJID ?? chatID)
        guard !sender.isEmpty else { return }
        updateMessage(chat: chatID, id: message.id) { $0.poll?.votes["me"] = options }
        bridge?.send([
            "cmd": "poll_vote", "chat": chatID, "text": poll.rawChat ?? chatID, "sender": sender,
            "fromMe": message.isOutgoing, "id": message.id, "ids": options
        ])
    }

    func sendContact(_ card: ContactCard, to id: Chat.ID) {
        guard let (tempID, ephemeral) = appendOutgoing(id, text: "👤 " + card.name, { $0.vcards = [card] }) else { return }
        var command: [String: any Sendable] = ["cmd": "send_contact", "chat": id, "tempId": tempID, "text": card.name, "vcard": card.vcard]
        if let ephemeral { command["expiration"] = ephemeral }
        bridge?.send(command)
    }

    func sendLocation(_ location: LocationData, to id: Chat.ID) {
        guard let (tempID, ephemeral) = appendOutgoing(id, text: "📍 Localização", { $0.location = location }) else { return }
        var command: [String: any Sendable] = [
            "cmd": "send_location", "chat": id, "tempId": tempID,
            "text": location.name ?? "", "lat": location.lat, "lng": location.lng
        ]
        if let ephemeral { command["expiration"] = ephemeral }
        bridge?.send(command)
    }

    func setEphemeral(_ id: Chat.ID, seconds: Int) {
        mutate(id) { $0.ephemeral = seconds > 0 ? seconds : nil }
        bridge?.send(["cmd": "ephemeral", "chat": id, "seconds": seconds])
    }

    func pruneExpired() {
        pruneStatuses()
        var changed = false
        for i in chats.indices where chats[i].messages.contains(where: \.isExpired) {
            chats[i].messages.removeAll(where: \.isExpired)
            changed = true
        }
        if changed { scheduleSave() }
    }

    func requestContacts() {
        bridge?.send(["cmd": "contacts"])
    }

    func createGroup(name: String, members: [String]) {
        bridge?.send(["cmd": "group_create", "text": name, "ids": members])
    }

    func updateMembers(_ id: Chat.ID, ids: [String], action: String) {
        bridge?.send(["cmd": "group_members", "chat": id, "ids": ids, "kind": action])
    }

    func setGroupSetting(_ id: Chat.ID, kind: String, value: Bool) {
        if var profile = profiles[id] {
            if kind == "announce" { profile.announce = value } else { profile.locked = value }
            profiles[id] = profile
        }
        bridge?.send(["cmd": "group_setting", "chat": id, "kind": kind, "value": value])
    }

    func renameGroup(_ id: Chat.ID, to name: String) {
        guard !name.isEmpty else { return }
        mutate(id) { $0.title = name }
        bridge?.send(["cmd": "group_name", "chat": id, "text": name])
    }

    func setGroupTopic(_ id: Chat.ID, _ topic: String) {
        profiles[id]?.description = topic.isEmpty ? nil : topic
        bridge?.send(["cmd": "group_topic", "chat": id, "text": topic])
    }

    func setGroupPhoto(_ id: Chat.ID, url: URL) {
        bridge?.send(["cmd": "group_photo", "chat": id, "path": url.path])
    }

    func leaveGroup(_ id: Chat.ID) {
        bridge?.send(["cmd": "group_leave", "chat": id])
    }

    func requestInvite(_ id: Chat.ID, reset: Bool) {
        bridge?.send(["cmd": "group_invite", "chat": id, "value": reset])
    }

    func joinGroup(link: String) {
        bridge?.send(["cmd": "group_join", "text": link])
    }

    func composerBlock(for chat: Chat) -> String? {
        if chat.isChannel {
            return chat.channel?.isAdmin == true
                ? "Publicar em canais ainda não está disponível no WattApp."
                : "Somente administradores podem publicar neste canal."
        }
        guard chat.isGroup, let profile = profiles[chat.id] else { return nil }
        if !profile.isMember { return "Você não faz mais parte deste grupo." }
        if profile.announce && !profile.selfAdmin { return "Somente admins podem enviar mensagens." }
        return nil
    }

    func setTyping(_ active: Bool, in id: Chat.ID, recording: Bool = false) {
        guard isConnected else { return }
        if active, !recording, let last = lastTypingSent[id], Date.now.timeIntervalSince(last) < 4 { return }
        if !active && lastTypingSent[id] == nil { return }
        lastTypingSent[id] = active ? .now : nil
        bridge?.send(["cmd": "typing", "chat": id, "value": active, "kind": recording ? "audio" : "text"])
    }

    func statusLine(for chat: Chat) -> String? {
        if let entries = typing[chat.id], let (sender, status) = entries.first {
            let action = status == "recording" ? "gravando áudio…" : "digitando…"
            guard chat.isGroup else { return action }
            return "\(memberName(sender, in: chat)) está \(action)"
        }
        guard !chat.isGroup, !isSelfChat(chat.id), let info = presence[chat.id] else { return nil }
        if info.online { return "online" }
        guard let seen = info.lastSeen else { return nil }
        let time = seen.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(seen) { return "visto por último hoje às \(time)" }
        if Calendar.current.isDateInYesterday(seen) { return "visto por último ontem às \(time)" }
        return "visto por último em \(seen.formatted(.dateTime.day().month(.twoDigits))) às \(time)"
    }

    func memberName(_ jid: String, in chat: Chat) -> String {
        if let participant = profiles[chat.id]?.participants.first(where: { $0.id == jid }) {
            return participant.name.hasPrefix("~") ? String(participant.name.dropFirst()) : participant.name
        }
        if let known = chat.messages.last(where: { $0.senderJID == jid && $0.senderName != nil })?.senderName {
            return known.hasPrefix("~") ? String(known.dropFirst()) : known
        }
        if let contact = self.chat(jid), !contact.isGroup { return contact.displayTitle }
        let user = String(jid.split(separator: "@").first ?? "")
        return jid.hasSuffix("s.whatsapp.net") ? Formatters.phone("+" + user) : user
    }

    private func setRemoteTyping(chat: String, sender: String, status: String?) {
        let key = chat + "|" + sender
        typingExpiry[key]?.cancel()
        var entries = typing[chat] ?? [:]
        entries[sender] = status
        typing[chat] = entries.isEmpty ? nil : entries
        guard status != nil else { return }
        typingExpiry[key] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.setRemoteTyping(chat: chat, sender: sender, status: nil)
        }
    }

    func updateDraft(_ text: String, for id: Chat.ID) {
        guard let i = indexByID[id] else { return }
        chats[i].draft = text
    }

    func reply(to message: Message, in chatID: Chat.ID) {
        guard message.canReply else { return }
        replyOrigin[chatID] = nil
        replyTo[chatID] = message
    }

    func replyPrivately(to message: Message, in groupID: Chat.ID) {
        guard message.canReply, let sender = message.senderJID, let group = chat(groupID) else { return }
        openChat(jid: sender, name: memberName(sender, in: group))
        replyTo[sender] = message
        replyOrigin[sender] = groupID
    }

    func requestPairCode(phone: String) {
        pairCode = nil
        bridge?.send(["cmd": "pair_phone", "text": phone])
    }

    func setOwnName(_ name: String) {
        guard !name.isEmpty else { return }
        selfName = name
        bridge?.send(["cmd": "set_name", "text": name])
    }

    func setOwnAbout(_ text: String) {
        if let jid = selfJID { profiles[jid]?.about = text.isEmpty ? nil : text }
        bridge?.send(["cmd": "set_about", "text": text])
    }

    func setOwnPhoto(_ url: URL) {
        bridge?.send(["cmd": "set_photo", "path": url.path])
    }

    func requestPrivacy() {
        bridge?.send(["cmd": "privacy"])
    }

    func setPrivacy(_ kind: String, _ value: String) {
        privacy[kind] = value
        bridge?.send(["cmd": "privacy", "kind": kind, "text": value])
    }

    func loadOlder(_ chatID: Chat.ID) {
        if chat(chatID)?.isChannel == true { return loadOlderChannel(chatID) }
        guard isConnected, !loadingOlder.contains(chatID),
              let oldest = chat(chatID)?.messages.first(where: { !$0.id.hasPrefix("tmp-") && !$0.isSystem }) else { return }
        loadingOlder.insert(chatID)
        bridge?.send([
            "cmd": "history", "chat": chatID, "id": oldest.id, "fromMe": oldest.isOutgoing,
            "seconds": Int(oldest.date.timeIntervalSince1970)
        ])
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            self?.loadingOlder.remove(chatID)
        }
    }

    func togglePin(_ message: Message, in chatID: Chat.ID) {
        guard !message.id.hasPrefix("tmp-") else { return }
        let pin = chat(chatID)?.pinnedMessage != message.id
        mutate(chatID) { $0.pinnedMessage = pin ? message.id : nil }
        bridge?.send([
            "cmd": "pin_msg", "chat": chatID, "id": message.id, "value": pin,
            "fromMe": message.isOutgoing, "sender": message.senderJID ?? ""
        ])
    }

    func toggleStar(_ message: Message, in chatID: Chat.ID) {
        guard !message.id.hasPrefix("tmp-") else { return }
        let star = !message.isStarred
        updateMessage(chat: chatID, id: message.id) { $0.starred = star }
        bridge?.send([
            "cmd": "star", "chat": chatID, "id": message.id, "value": star,
            "fromMe": message.isOutgoing, "sender": message.senderJID ?? ""
        ])
    }

    func cancelReply(in chatID: Chat.ID) {
        replyTo[chatID] = nil
    }

    func startEditing(_ message: Message, in chatID: Chat.ID) {
        guard message.canEdit else { return }
        replyTo[chatID] = nil
        editing[chatID] = message
    }

    func cancelEditing(in chatID: Chat.ID) {
        editing[chatID] = nil
    }

    func finishEditing(_ text: String, in chatID: Chat.ID) {
        guard let original = editing.removeValue(forKey: chatID) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isCaption = original.mediaKind != nil
        guard isCaption || !trimmed.isEmpty, trimmed != original.editableText,
              let i = indexByID[chatID],
              let m = chats[i].messages.firstIndex(where: { $0.id == original.id }) else { return }
        pendingEdits[original.id] = (chats[i].messages[m].text, chats[i].messages[m].edited)
        if isCaption {
            let base = chats[i].messages[m].text.components(separatedBy: " · ").first ?? chats[i].messages[m].text
            chats[i].messages[m].caption = trimmed.isEmpty ? nil : trimmed
            chats[i].messages[m].text = trimmed.isEmpty ? base : base + " · " + trimmed
        } else {
            chats[i].messages[m].text = trimmed
            chats[i].messages[m].linkPreview = nil
        }
        chats[i].messages[m].edited = true
        bridge?.send(["cmd": "edit", "chat": chatID, "id": original.id, "text": trimmed, "kind": original.mediaKind ?? "text"])
        scheduleSave()
    }

    func canRevoke(_ message: Message, in chatID: Chat.ID) -> Bool {
        guard !(message.revoked ?? false), !message.isSystem, message.withinRevokeWindow else { return false }
        if message.isOutgoing { return true }
        return chatID.hasSuffix("@g.us") && profiles[chatID]?.selfAdmin == true
    }

    func requestClear(_ id: Chat.ID) {
        pendingClear = id
    }

    private func takeQuote(for chatID: Chat.ID) -> QuotedMessage? {
        guard let message = replyTo.removeValue(forKey: chatID) else { return nil }
        let origin = replyOrigin.removeValue(forKey: chatID)
        let thumbnail: Data? = message.mediaKind == "image"
            ? message.mediaPath.flatMap { ImageCache.shared.image(at: $0) }.flatMap(Self.thumbnailData)
            : nil
        let quoteThumb: Data? = thumbnail ?? (message.mediaKind == "video" || message.mediaKind == "sticker"
            ? message.mediaPath.flatMap { ImageCache.shared.image(at: $0) }.flatMap(Self.thumbnailData)
            : nil)
        return QuotedMessage(
            chat: origin,
            id: message.id,
            senderJID: message.senderJID,
            senderName: message.senderName,
            fromMe: message.isOutgoing,
            text: message.quoteText,
            mediaKind: message.mediaKind,
            thumbnail: quoteThumb
        )
    }

    private static func thumbnailData(_ image: NSImage) -> Data? {
        let side: CGFloat = 96
        let scale = side / max(min(image.size.width, image.size.height), 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let resized = NSImage(size: size)
        resized.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size))
        resized.unlockFocus()
        guard let tiff = resized.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    private static func quoteFields(_ quote: QuotedMessage?) -> [String: any Sendable] {
        guard let quote else { return [:] }
        return [
            "quotedId": quote.id,
            "quotedSender": quote.senderJID ?? "",
            "quotedText": quote.text,
            "quotedFromMe": quote.fromMe,
            "quotedChat": quote.chat ?? "",
            "quotedMedia": quote.mediaKind ?? "",
            "quotedThumb": quote.thumbnail?.base64EncodedString() ?? ""
        ]
    }

    func send(_ text: String, to id: Chat.ID, mentions picks: [String: String] = [:], forwarded: Bool = false) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = indexByID[id] else { return }
        let tempID = "tmp-" + UUID().uuidString
        let quote = takeQuote(for: id)
        var mentionedJIDs: [String] = []
        var mentionNames: [String: String] = [:]
        for (label, jid) in picks.sorted(by: { $0.key.count > $1.key.count }) where trimmed.contains(label) {
            let user = String(jid.split(separator: "@").first ?? "")
            guard !user.isEmpty else { continue }
            trimmed = trimmed.replacingOccurrences(of: label, with: "@" + user)
            mentionedJIDs.append(jid)
            mentionNames[user] = String(label.dropFirst())
        }
        var message = Message(id: tempID, text: trimmed, date: .now, isOutgoing: true, status: .sending, quoted: quote)
        message.mentions = mentionNames.isEmpty ? nil : mentionNames
        chats[i].messages.append(message)
        chats[i].draft = ""
        chats[i].messages[chats[i].messages.count - 1].expiration = chats[i].ephemeral
        var command: [String: any Sendable] = ["cmd": "send", "chat": id, "text": trimmed, "tempId": tempID]
        if !mentionedJIDs.isEmpty { command["mentions"] = mentionedJIDs }
        if let ephemeral = chats[i].ephemeral { command["expiration"] = ephemeral }
        if forwarded {
            command["forwarded"] = true
            chats[i].messages[chats[i].messages.count - 1].forwarded = true
        }
        bridge?.send(command.merging(Self.quoteFields(quote)) { $1 })
        scheduleSave()
    }

    func sendAttachments(_ items: [Attachment], caption: String, to id: Chat.ID, forwarded: Bool = false) {
        guard let i = indexByID[id], !items.isEmpty else { return }
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = baseURL.appendingPathComponent("outgoing")
        let bridge = bridge
        let firstQuote = takeQuote(for: id)
        let ephemeral = chats[i].ephemeral
        for (n, item) in items.enumerated() {
            let text = n == 0 ? trimmed : ""
            let quote = n == 0 ? firstQuote : nil
            var quoteFields = Self.quoteFields(quote)
            if let ephemeral { quoteFields["expiration"] = ephemeral }
            if forwarded { quoteFields["forwarded"] = true }
            let tempID = "tmp-" + UUID().uuidString
            let isImage = item.kind == .image
            let localKind: String? = switch item.kind {
            case .image: "image"
            case .sticker: "sticker"
            case .document: "document"
            case .voice, .audio: "audio"
            case .video: "video"
            }
            chats[i].messages.append(Message(
                id: tempID,
                text: item.label(caption: text),
                date: .now,
                isOutgoing: true,
                status: .sending,
                mediaKind: localKind,
                mediaPath: localKind == nil ? nil : item.url.path,
                caption: (isImage || item.kind == .document) && !text.isEmpty ? text : nil,
                fileName: item.kind == .document ? item.fileName : nil,
                fileSize: item.kind == .document ? item.byteCount : nil,
                duration: item.seconds,
                waveform: item.waveform,
                quoted: quote,
                isVoice: localKind == "audio" ? item.kind == .voice : nil,
                expiration: ephemeral,
                forwarded: forwarded ? true : nil
            ))
            Task.detached { [weak self] in
                if let command = await item.command(chat: id, tempID: tempID, caption: text, directory: directory) {
                    bridge?.send(command.merging(quoteFields) { $1 })
                } else {
                    await self?.markFailed(tempID, reason: "Não foi possível ler \(item.fileName)")
                }
            }
        }
        scheduleSave()
    }

    private func markFailed(_ tempID: String, reason: String) {
        updateAnyChat(messageID: tempID) { $0.status = .failed }
        lastError = reason
    }

    func openLocked() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            enterLocked()
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "ver as conversas trancadas") { success, _ in
            guard success else { return }
            Task { @MainActor [weak self] in self?.enterLocked() }
        }
    }

    private func enterLocked() {
        leaveUpdates()
        isComposing = false
        showArchived = false
        showLocked = true
        selectedChatID = nil
    }

    func leaveLocked() {
        guard showLocked else { return }
        showLocked = false
        if let id = selectedChatID, chat(id)?.isLocked == true { selectedChatID = nil }
    }

    func toggleLock(_ id: Chat.ID) {
        let unarchive = chat(id)?.isArchived ?? false
        mutate(id) {
            $0.isLocked.toggle()
            if unarchive { $0.isArchived = false }
        }
        if unarchive { syncSetting("archive", id, false) }
        syncSetting("lock", id, chat(id)?.isLocked)
        if chat(id)?.isLocked == true, !showLocked, selectedChatID == id { selectedChatID = nil }
    }

    func startComposing() {
        leaveUpdates()
        isComposing = true
        bridge?.send(["cmd": "contacts"])
        if let selfJID { requestContactAvatar(selfJID) }
    }

    func requestProfile(_ id: Chat.ID) {
        profileErrors[id] = nil
        bridge?.send(["cmd": "profile", "chat": id])
    }

    func download(_ messageID: Message.ID, in chatID: Chat.ID) {
        guard let message = chat(chatID)?.messages.first(where: { $0.id == messageID }),
              let token = message.downloadToken, !(message.downloading ?? false) else { return }
        guard isConnected else {
            lastError = "Sem conexão. Tente baixar de novo quando reconectar."
            return
        }
        updateMessage(chat: chatID, id: messageID) { $0.downloading = true }
        bridge?.send(["cmd": "download", "text": token])
    }

    func markPlayed(_ messageID: Message.ID, in chatID: Chat.ID) {
        guard let chat = chat(chatID), let message = chat.messages.first(where: { $0.id == messageID }),
              !message.isOutgoing, message.isVoiceNote, !(message.played ?? false) else { return }
        updateMessage(chat: chatID, id: messageID) { $0.played = true }
        var command: [String: Any] = ["cmd": "played", "chat": chatID, "ids": [messageID]]
        if chat.isGroup, let sender = message.senderJID { command["sender"] = sender }
        bridge?.send(command)
        scheduleSave()
    }

    func requestContactAvatar(_ jid: String) {
        guard isConnected, requestedAvatars.insert(jid).inserted else { return }
        bridge?.send(["cmd": "avatar", "chat": jid])
    }

    func avatarPath(for jid: String) -> String? {
        if let path = indexByID[jid].flatMap({ chats[$0].avatarPath }) ?? contactAvatars[jid] { return path }
        let file = baseURL.appendingPathComponent("avatars/\(jid).jpg").path
        return FileManager.default.fileExists(atPath: file) ? file : nil
    }

    func openChat(jid: String, name: String) {
        let i = ensureChat(jid, name: name, isGroup: jid.hasSuffix("@g.us"))
        if chats[i].title == jid || chats[i].title.hasPrefix("+") { chats[i].title = name }
        if chats[i].avatarPath == nil, let path = contactAvatars[jid] { chats[i].avatarPath = path }
        chats[i].isArchived = false
        showArchived = false
        isComposing = false
        select(jid)
        scheduleSave()
    }

    static let minimumPhoneDigits = 10

    func newChat(phone: String) {
        let digits = phone.filter(\.isNumber)
        guard digits.count >= Self.minimumPhoneDigits else { return }
        guard isConnected else {
            lastError = "Sem conexão para verificar o número."
            return
        }
        checkingNumber = digits
        bridge?.send(["cmd": "check_number", "text": digits])
    }

    private func openVerified(_ jid: String, digits: String) {
        let i = ensureChat(jid, name: "+" + digits, isGroup: false)
        chats[i].isArchived = false
        showArchived = false
        isComposing = false
        select(jid)
    }

    func togglePin(_ id: Chat.ID) {
        mutate(id) { $0.isPinned.toggle() }
        syncSetting("pin", id, chat(id)?.isPinned)
    }
    func toggleFavorite(_ id: Chat.ID) { mutate(id) { $0.isFavorite.toggle() } }
    func toggleMute(_ id: Chat.ID) {
        if chat(id)?.isMuted == true { unmute(id) } else { mute(id, for: nil) }
    }

    func mute(_ id: Chat.ID, for duration: TimeInterval?) {
        mutate(id) { $0.isMuted = true }
        bridge?.send(["cmd": "mute", "chat": id, "value": true, "duration": Int(duration ?? 0)])
    }

    func unmute(_ id: Chat.ID) {
        mutate(id) { $0.isMuted = false }
        syncSetting("mute", id, false)
    }

    func setBlocked(_ id: Chat.ID, _ blocked: Bool) {
        mutate(id) { $0.blocked = blocked }
        bridge?.send(["cmd": "block", "chat": id, "value": blocked])
    }

    func toggleArchive(_ id: Chat.ID) {
        mutate(id) {
            $0.isArchived.toggle()
            if $0.isArchived { $0.isPinned = false }
        }
        syncSetting("archive", id, chat(id)?.isArchived)
        if selectedChatID == id { selectedChatID = nil }
    }

    private func syncSetting(_ command: String, _ id: Chat.ID, _ value: Bool?) {
        guard let value else { return }
        bridge?.send(["cmd": command, "chat": id, "value": value])
    }
    func selectAdjacent(_ delta: Int) {
        let list = visibleChats.map(\.id)
        guard !list.isEmpty else { return }
        guard let current = selectedChatID, let index = list.firstIndex(of: current) else {
            select(delta > 0 ? list.first : list.last)
            return
        }
        let next = index + delta
        guard list.indices.contains(next) else { return }
        select(list[next])
    }

    func markUnread(_ id: Chat.ID) {
        mutate(id) { $0.unreadCount = max($0.unreadCount, 1) }
        if selectedChatID == id { selectedChatID = nil }
        syncSetting("read", id, false)
    }

    func markRead(_ id: Chat.ID) {
        guard let chat = chat(id) else { return }
        mutate(id) { $0.unreadCount = 0 }
        sendReadReceipts(for: chat)
        syncSetting("read", id, true)
    }
    func clearMessages(_ id: Chat.ID) {
        let last = chat(id)?.messages.last(where: { !$0.id.hasPrefix("tmp-") && !$0.isSystem })
        mutate(id) { $0.messages.removeAll() }
        var command: [String: any Sendable] = ["cmd": "clear", "chat": id]
        if let last {
            command["id"] = last.id
            command["fromMe"] = last.isOutgoing
            command["seconds"] = Int(last.date.timeIntervalSince1970)
        }
        bridge?.send(command)
    }

    func delete(_ id: Chat.ID) {
        delete([id])
    }

    func delete(_ ids: Set<Chat.ID>) {
        guard !ids.isEmpty else { return }
        for id in ids { bridge?.send(["cmd": "delete", "chat": id]) }
        removeChats(ids)
        deletedIDs.formUnion(ids)
        UserDefaults.standard.set(Array(deletedIDs), forKey: deletedKey)
        selection.subtract(ids)
        if selection.isEmpty { isSelecting = false }
    }

    func startSelecting(with id: Chat.ID? = nil) {
        isSelecting = true
        selection = id.map { [$0] } ?? []
        selectionAnchor = id
    }

    func stopSelecting() {
        isSelecting = false
        selection = []
        selectionAnchor = nil
    }

    func toggleSelection(_ id: Chat.ID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        selectionAnchor = id
    }

    func extendSelection(to id: Chat.ID) {
        let ids = visibleChats.map(\.id)
        if !isSelecting {
            startSelecting(with: selectedChatID.flatMap { ids.contains($0) ? $0 : nil } ?? id)
        }
        guard let anchor = selectionAnchor, let start = ids.firstIndex(of: anchor), let end = ids.firstIndex(of: id) else {
            toggleSelection(id)
            return
        }
        selection.formUnion(ids[min(start, end)...max(start, end)])
    }

    private func removeChats(_ ids: Set<Chat.ID>) {
        chats.removeAll { ids.contains($0.id) }
        rebuildIndex()
        if let selected = selectedChatID, ids.contains(selected) { selectedChatID = nil }
        scheduleSave()
    }

    private static func friendlyError(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let colon = raw.firstIndex(of: ":") else { return raw }
        let context = String(raw[..<colon])
        let labels: [String: String] = [
            "react": "Não foi possível enviar a reação",
            "revoke": "Não foi possível apagar a mensagem para todos",
            "delete": "Não foi possível apagar a conversa no WhatsApp",
            "archive": "Não foi possível arquivar a conversa",
            "pin": "Não foi possível fixar a conversa",
            "mute": "Não foi possível alterar o silêncio da conversa",
            "read": "Não foi possível marcar a conversa",
            "block": "Não foi possível alterar o bloqueio",
            "contacts": "Não foi possível carregar os contatos",
            "connect": "Não foi possível conectar ao WhatsApp",
            "logout": "Não foi possível desconectar a conta",
            "pair": "Não foi possível parear o aparelho",
            "pair_phone": "Não foi possível gerar o código. Confira o número com DDI e DDD",
            "profile_edit": "Não foi possível atualizar seu perfil",
            "privacy": "Não foi possível alterar a privacidade",
            "pin_msg": "Não foi possível fixar a mensagem",
            "star": "Não foi possível favoritar a mensagem",
            "poll": "Não foi possível registrar o voto",
            "ephemeral": "Não foi possível alterar as mensagens temporárias",
            "history": "Não foi possível pedir mensagens anteriores ao celular",
            "delete_for_me": "Não foi possível apagar a mensagem nos outros aparelhos",
            "clear": "Não foi possível limpar a conversa nos outros aparelhos",
            "lock": "Não foi possível sincronizar o trancamento da conversa",
            "check_number": "Não foi possível verificar o número",
            "group": "Não foi possível alterar o grupo",
            "group_invite": "Não foi possível obter o link de convite",
            "group_join": "Não foi possível entrar no grupo pelo link",
            "channels": "Não foi possível carregar seus canais",
            "channel_messages": "Não foi possível carregar as atualizações do canal",
            "channel_mute": "Não foi possível alterar as notificações do canal",
            "channel_react": "Não foi possível reagir à atualização do canal",
            "status_delete": "Não foi possível apagar o status"
        ]
        if context == "group_members" { return "Não foi possível alterar estes membros:" + raw[raw.index(after: colon)...] }
        if ["mark_read", "played", "status_seen", "channel_viewed"].contains(context) { return nil }
        return labels[context] ?? raw
    }

    static func isHidden(_ jid: String) -> Bool {
        jid.hasSuffix("@broadcast")
    }

    func deleteMessage(_ messageID: Message.ID, in chatID: Chat.ID) {
        mutate(chatID) { $0.messages.removeAll { $0.id == messageID } }
    }

    func restoreMessages(_ messages: [Message], in chatID: Chat.ID) {
        mutate(chatID) { chat in
            let existing = Set(chat.messages.map(\.id))
            chat.messages += messages.filter { !existing.contains($0.id) }
            chat.messages.sort { $0.date < $1.date }
        }
    }

    @discardableResult
    func deleteMessages(_ ids: Set<Message.ID>, in chatID: Chat.ID, forEveryone: Bool) -> [Message] {
        guard !ids.isEmpty else { return [] }
        let removed = chat(chatID)?.messages.filter { ids.contains($0.id) } ?? []
        if forEveryone {
            for message in removed where !message.id.hasPrefix("tmp-") && canRevoke(message, in: chatID) {
                bridge?.send([
                    "cmd": "revoke", "chat": chatID, "id": message.id,
                    "fromMe": message.isOutgoing, "sender": message.senderJID ?? ""
                ])
            }
            mutate(chatID) { chat in
                for m in chat.messages.indices where ids.contains(chat.messages[m].id) {
                    Self.markRevoked(&chat.messages[m], fromMe: chat.messages[m].isOutgoing)
                }
            }
        } else {
            for message in removed where !message.id.hasPrefix("tmp-") && !message.isSystem {
                bridge?.send([
                    "cmd": "delete_for_me", "chat": chatID, "id": message.id, "fromMe": message.isOutgoing,
                    "sender": message.senderJID ?? "", "seconds": Int(message.date.timeIntervalSince1970)
                ])
            }
            mutate(chatID) { $0.messages.removeAll { ids.contains($0.id) } }
        }
        return forEveryone ? [] : removed
    }

    func react(_ emoji: String, to messageID: Message.ID, in chatID: Chat.ID) {
        if chat(chatID)?.isChannel == true { return reactInChannel(emoji, to: messageID, in: chatID) }
        guard let i = indexByID[chatID], let m = chats[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let message = chats[i].messages[m]
        let value = message.reactions?["me"] == emoji ? "" : emoji
        var reactions = message.reactions ?? [:]
        reactions["me"] = value.isEmpty ? nil : value
        chats[i].messages[m].reactions = reactions.isEmpty ? nil : reactions
        bridge?.send([
            "cmd": "react", "chat": chatID, "id": messageID, "text": value,
            "fromMe": message.isOutgoing, "sender": message.senderJID ?? chatID
        ])
        scheduleSave()
    }

    func forward(_ messages: [Message], to chatIDs: [Chat.ID]) {
        for chatID in chatIDs {
            guard let i = indexByID[chatID] ?? (chatID.contains("@") ? ensureChat(chatID, name: contacts.first { $0.id == chatID }?.name ?? chatID, isGroup: chatID.hasSuffix("@g.us")) : nil) else { continue }
            for message in messages.sorted(by: { $0.date < $1.date }) where message.canForward {
                let tempID = "tmp-" + UUID().uuidString
                var copy = message
                copy.id = tempID
                copy.date = .now
                copy.isOutgoing = true
                copy.status = .sending
                copy.senderJID = nil
                copy.senderName = nil
                copy.reactions = nil
                copy.quoted = nil
                copy.starred = nil
                copy.receipts = nil
                copy.edited = nil
                copy.played = nil
                copy.forwarded = true
                copy.expiration = chats[i].ephemeral
                if copy.poll != nil { copy.poll?.votes = [:] }
                chats[i].messages.append(copy)
                forwardFallbacks[tempID] = (message, chatID)
                var command: [String: any Sendable] = ["cmd": "forward", "chat": chatID, "id": message.id, "tempId": tempID]
                if let ephemeral = chats[i].ephemeral { command["expiration"] = ephemeral }
                bridge?.send(command)
            }
        }
        scheduleSave()
    }

    private func forwardFallback(tempID: String) {
        guard let (message, chatID) = forwardFallbacks.removeValue(forKey: tempID) else { return }
        mutate(chatID) { $0.messages.removeAll { $0.id == tempID } }
        let path = message.hasLocalMedia ? message.mediaPath.map { URL(fileURLWithPath: $0) } : nil
        let caption = message.caption ?? ""
        let kind: Attachment.Kind? = switch message.mediaKind {
        case "image": .image
        case "sticker": .sticker
        case "video": .video
        case "audio": message.isVoiceNote ? .voice : .audio
        case "document": .document
        default: nil
        }
        if let poll = message.poll {
            sendPoll(poll.name, options: poll.options, multiple: poll.allowsMultiple, to: chatID)
        } else if let location = message.location {
            sendLocation(location, to: chatID)
        } else if let cards = message.vcards {
            for card in cards { sendContact(card, to: chatID) }
        } else if let kind, let path {
            var item = Attachment(url: path, kind: kind)
            item.seconds = message.duration
            item.waveform = message.waveform
            sendAttachments([item], caption: caption, to: chatID, forwarded: true)
        } else if message.mediaKind != nil {
            lastError = "Baixe a mídia antes de encaminhar."
        } else {
            send(message.text, to: chatID, forwarded: true)
        }
    }

    private static func markRevoked(_ message: inout Message, fromMe: Bool) {
        message.text = fromMe ? "Mensagem apagada" : "Esta mensagem foi apagada"
        message.revoked = true
        message.mediaKind = nil
        message.mediaPath = nil
        message.caption = nil
        message.reactions = nil
    }

    private func apply(_ events: [BridgeEvent]) {
        var touched = Set<Int>()
        for event in events {
            if applyUpdate(event) { continue }
            switch event.type {
            case "qr":
                if let code = event.code { connection = .waitingQR(code) }
            case "pair_code":
                pairCode = event.code
            case "privacy_all":
                privacy = event.mentions ?? [:]
            case "qr_timeout":
                pairCode = nil
                startBridge()
            case "presence":
                guard let jid = event.jid else { continue }
                presence[jid] = PresenceInfo(
                    online: event.online ?? false,
                    lastSeen: event.timestamp.map { Date(timeIntervalSince1970: $0) } ?? presence[jid]?.lastSeen
                )
            case "typing":
                guard let chat = event.chat, let sender = event.sender else { continue }
                setRemoteTyping(chat: chat, sender: sender, status: event.status == "paused" ? nil : event.status)
            case "star":
                updateMessage(chat: event.chat, id: event.id) { $0.starred = event.value ?? false }
            case "receipt_detail":
                guard let chat = event.chat, let i = indexByID[chat], let ids = event.ids, let reader = event.sender else { continue }
                let set = Set(ids)
                let at = Date(timeIntervalSince1970: event.timestamp ?? Date.now.timeIntervalSince1970)
                for m in chats[i].messages.indices where chats[i].messages[m].isOutgoing && set.contains(chats[i].messages[m].id) {
                    var mark = chats[i].messages[m].receipts?[reader] ?? ReceiptMark()
                    if mark.delivered == nil { mark.delivered = at }
                    if event.status == "read" || event.status == "played", mark.read == nil { mark.read = at }
                    if event.status == "played", mark.played == nil { mark.played = at }
                    chats[i].messages[m].receipts = (chats[i].messages[m].receipts ?? [:]).merging([reader: mark]) { $1 }
                }
            case "poll_vote":
                guard let chat = event.chat, let id = event.id, let voter = event.sender, let hashes = event.ids else { continue }
                updateMessage(chat: chat, id: id) { message in
                    guard let options = message.poll?.options else { return }
                    message.poll?.votes[voter] = PollData.names(forHashes: hashes, options: options)
                }
            case "invite":
                guard let jid = event.jid, let link = event.text else { continue }
                inviteLinks[jid] = link
            case "group_created":
                guard let jid = event.jid else { continue }
                let i = ensureChat(jid, name: event.name ?? jid, isGroup: true)
                chats[i].isArchived = false
                leaveUpdates()
                isComposing = false
                showArchived = false
                select(jid)
            case "ephemeral":
                guard let jid = event.chat, let i = indexByID[jid] else { continue }
                chats[i].ephemeral = (event.seconds ?? 0) > 0 ? event.seconds : nil
            case "privacy":
                guard let enabled = event.readReceipts else { continue }
                readReceipts = enabled
                UserDefaults.standard.set(enabled, forKey: "readReceipts.\(accountID)")
            case "paired":
                connection = .pairing
            case "connected":
                connection = .connected(name: event.name ?? "")
                hasSession = true
                selfJID = event.jid
                selfName = event.name ?? ""
                lastError = nil
                if let jid = event.jid { onIdentity?(jid, event.name ?? "") }
                if isComposing { bridge?.send(["cmd": "contacts"]) }
                bridge?.send(["cmd": "presence", "value": NSApp.isActive])
                if let selected = selectedChatID, !selected.hasSuffix("@g.us") { bridge?.send(["cmd": "subscribe", "chat": selected]) }
                bridge?.send(["cmd": "resolve_all", "ids": chats.map(\.id)])
                requestedChatAvatars.removeAll()
                for chat in chats.sorted(by: { $0.lastActivity > $1.lastActivity }).prefix(30) {
                    requestChatAvatar(chat)
                }
            case "offline_synced":
                settle(after: .seconds(1.5))
            case "disconnected":
                if isConnected { connection = .starting }
            case "logged_out":
                handleLoggedOut()
            case "replaced":
                connection = .failed("Esta conta foi aberta no WattApp em outro lugar. Clique em Tentar novamente para usá-la aqui.")
            case "error":
                if let message = Self.friendlyError(event.message) { lastError = message }
            case "chat":
                guard let jid = event.jid, !Self.isHidden(jid) else { continue }
                if indexByID[jid] == nil && deletedIDs.contains(jid) { continue }
                let i = ensureChat(jid, name: event.name ?? jid, isGroup: event.isGroup ?? false)
                if let name = event.name, !name.isEmpty,
                   !(event.fallback ?? false) || chats[i].title == jid || chats[i].title.isEmpty {
                    chats[i].title = name
                }
            case "reaction":
                let key = (event.fromMe ?? false) ? "me" : (event.sender ?? "")
                updateMessage(chat: event.chat, id: event.id) { message in
                    var reactions = message.reactions ?? [:]
                    reactions[key] = (event.text ?? "").isEmpty ? nil : event.text
                    message.reactions = reactions.isEmpty ? nil : reactions
                }
            case "revoked":
                updateMessage(chat: event.chat, id: event.id) { Self.markRevoked(&$0, fromMe: event.fromMe ?? false) }
            case "edited":
                guard let text = event.text else { continue }
                if let id = event.id { pendingEdits[id] = nil }
                updateMessage(chat: event.chat, id: event.id) { message in
                    guard !(message.revoked ?? false) else { return }
                    if message.mediaKind != nil {
                        if let caption = event.caption { message.caption = caption.isEmpty ? nil : caption }
                    } else if message.text != text {
                        message.linkPreview = nil
                    }
                    message.text = text
                    message.edited = true
                }
            case "edit_failed":
                lastError = event.message
                guard let id = event.id, let previous = pendingEdits.removeValue(forKey: id) else { continue }
                updateMessage(chat: event.chat, id: id) {
                    $0.text = previous.text
                    $0.edited = previous.edited
                }
            case "members":
                guard let jid = event.jid, let i = indexByID[jid], let names = event.names else { continue }
                chats[i].members = names
            case "profile":
                guard let jid = event.jid else { continue }
                let participants = (event.participants ?? []).map {
                    ChatProfile.Participant(id: $0.jid, name: $0.name, isAdmin: $0.admin ?? false, isSelf: $0.`self` ?? false)
                }
                profiles[jid] = ChatProfile(
                    about: event.about.flatMap { $0.isEmpty ? nil : $0 },
                    business: event.business.flatMap { $0.isEmpty ? nil : $0 },
                    description: event.description.flatMap { $0.isEmpty ? nil : $0 },
                    created: event.created.map { Date(timeIntervalSince1970: $0) },
                    owner: event.owner,
                    participants: participants.sorted { a, b in
                        if a.isSelf != b.isSelf { return a.isSelf }
                        if a.isAdmin != b.isAdmin { return a.isAdmin }
                        let x = a.name.hasPrefix("~"), y = b.name.hasPrefix("~")
                        if x != y { return !x }
                        return a.name.localizedStandardCompare(b.name) == .orderedAscending
                    },
                    announce: event.announce ?? false,
                    locked: event.locked ?? false,
                    selfAdmin: event.selfAdmin ?? false,
                    isMember: event.member ?? !jid.hasSuffix("@g.us")
                )
                if jid.hasSuffix("@g.us"), let i = indexByID[jid] {
                    chats[i].ephemeral = (event.seconds ?? 0) > 0 ? event.seconds : nil
                }
            case "deleted":
                guard let jid = event.jid else { continue }
                removeChats([jid])
            case "merge":
                guard let from = event.chat, let to = event.jid else { continue }
                merge(from, into: to)
            case "settings":
                guard let jid = event.jid, !Self.isHidden(jid), !deletedIDs.contains(jid) else { continue }
                let flagged = [event.archived, event.pinned, event.muted, event.locked, event.unread].contains(true)
                if indexByID[jid] == nil && !flagged { continue }
                let i = ensureChat(jid, name: jid, isGroup: jid.hasSuffix("@g.us"))
                if let archived = event.archived {
                    chats[i].isArchived = archived
                    if archived && selectedChatID == jid { selectedChatID = nil }
                }
                if let pinned = event.pinned { chats[i].isPinned = pinned }
                if let muted = event.muted { chats[i].isMuted = muted }
                if let locked = event.locked {
                    chats[i].isLocked = locked
                    if locked && !showLocked && selectedChatID == jid { selectedChatID = nil }
                }
                if let unread = event.unread, jid != selectedChatID {
                    chats[i].unreadCount = unread ? max(chats[i].unreadCount, 1) : 0
                }
            case "blocklist":
                let blocked = Set(event.ids ?? [])
                for i in chats.indices where !chats[i].isGroup {
                    chats[i].blocked = blocked.contains(chats[i].id)
                }
            case "media":
                updateMessage(chat: event.chat, id: event.id) {
                    $0.mediaPath = event.path
                    $0.downloading = nil
                }
            case "media_failed":
                updateMessage(chat: event.chat, id: event.id) { $0.downloading = nil }
                lastError = event.message ?? "Não foi possível baixar a mídia"
            case "profile_failed":
                guard let jid = event.jid else { continue }
                profileErrors[jid] = "Não foi possível carregar os dados do grupo."
            case "contacts":
                contactsLoaded = true
                contacts = (event.contacts ?? [])
                    .map { Contact(id: $0.jid, name: $0.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            case "avatar":
                guard let jid = event.jid else { continue }
                if let path = event.path, !path.isEmpty {
                    ImageCache.shared.invalidate(path)
                    contactAvatars[jid] = path
                } else {
                    contactAvatars[jid] = nil
                }
                guard let i = indexByID[jid] else { continue }
                let id = event.pictureId.flatMap { $0.isEmpty ? nil : $0 }
                let path = event.path.flatMap { $0.isEmpty ? nil : $0 }
                if let path { ImageCache.shared.invalidate(path) }
                chats[i].avatarID = id
                chats[i].avatarPath = path
            case "unread":
                guard let jid = event.chat, let i = indexByID[jid], jid != selectedChatID else { continue }
                chats[i].unreadCount = max(chats[i].unreadCount, event.count ?? 0)
            case "message":
                if let i = receive(event) { touched.insert(i) }
            case "forward_missing":
                if let tempID = event.tempId { forwardFallback(tempID: tempID) }
            case "number_check":
                guard let digits = event.text, checkingNumber == digits else { continue }
                checkingNumber = nil
                if event.value == true {
                    openVerified(event.jid ?? digits + "@s.whatsapp.net", digits: digits)
                } else {
                    lastError = "O número \(Formatters.phone("+" + digits)) não está no WhatsApp."
                }
            case "cleared":
                guard let jid = event.chat else { continue }
                let limit = event.timestamp.map { Date(timeIntervalSince1970: $0) } ?? .now
                mutate(jid) { $0.messages.removeAll { $0.date <= limit && !($0.isStarred) } }
            case "deleted_for_me":
                guard let jid = event.chat, let id = event.id else { continue }
                mutate(jid) { $0.messages.removeAll { $0.id == id } }
            case "sent":
                if let tempID = event.tempId { forwardFallbacks[tempID] = nil }
                updateMessage(chat: event.chat, id: event.tempId) {
                    if let url = event.previewURL, $0.linkPreview == nil {
                        $0.linkPreview = LinkPreview(
                            url: url,
                            title: event.previewTitle ?? "",
                            description: event.previewDescription ?? "",
                            thumbnail: event.previewThumb.flatMap { Data(base64Encoded: $0) }
                        )
                    }
                    $0.id = event.id ?? $0.id
                    $0.status = max($0.status, .sent)
                    if let raw = event.rawSender, !raw.isEmpty {
                        $0.poll?.rawSender = raw
                        $0.poll?.rawChat = event.rawChat
                    }
                    if let path = event.path, !path.isEmpty, ["image", "sticker", "audio", "video"].contains($0.mediaKind ?? "") { $0.mediaPath = path }
                }
            case "send_failed":
                updateAnyChat(messageID: event.tempId) { $0.status = .failed }
                lastError = event.message
            case "receipt":
                guard let chat = event.chat, let i = indexByID[chat], let ids = event.ids else { continue }
                let set = Set(ids)
                if event.own ?? false {
                    applyOwnRead(at: i, ids: set, timestamp: event.timestamp)
                    continue
                }
                let status: DeliveryStatus = event.status == "delivered" ? .delivered : .read
                for m in chats[i].messages.indices where set.contains(chats[i].messages[m].id) && chats[i].messages[m].isOutgoing {
                    chats[i].messages[m].status = max(chats[i].messages[m].status, status)
                    if event.status == "played" { chats[i].messages[m].played = true }
                }
            default:
                break
            }
        }
        for i in touched where chats[i].messages.count > 1 {
            chats[i].messages.sort { $0.date < $1.date }
        }
        markSelfChatRead()
        scheduleSave()
    }

    private func receive(_ event: BridgeEvent) -> Int? {
        guard let jid = event.chat, let id = event.id, let text = event.text else { return nil }
        if deletedIDs.contains(jid) {
            if event.history ?? false { return nil }
            deletedIDs.remove(jid)
            UserDefaults.standard.set(Array(deletedIDs), forKey: deletedKey)
        }
        let i = ensureChat(jid, name: jid, isGroup: event.isGroup ?? false)
        let fromMe = event.fromMe ?? false
        let reported: DeliveryStatus? = switch event.status {
        case "read": .read
        case "delivered": .delivered
        case "sent": .sent
        default: nil
        }
        let existing = chats[i].messages.firstIndex(where: { $0.id == id })
        let replacesPlaceholder = existing.map { (chats[i].messages[$0].waiting ?? false) && !(event.waiting ?? false) } ?? false
        if let m = existing, !replacesPlaceholder {
            if fromMe, let reported { chats[i].messages[m].status = max(chats[i].messages[m].status, reported) }
            if chats[i].messages[m].downloadToken == nil, let token = event.download { chats[i].messages[m].downloadToken = token }
            if chats[i].messages[m].mentions == nil, let mentions = event.mentions { chats[i].messages[m].mentions = mentions }
            if chats[i].messages[m].isVoice == nil, event.media == "audio", let ptt = event.ptt { chats[i].messages[m].isVoice = ptt }
            if chats[i].messages[m].poll == nil, let poll = event.poll { chats[i].messages[m].poll = poll }
            if chats[i].messages[m].location == nil, let location = event.location { chats[i].messages[m].location = location }
            if chats[i].messages[m].vcards == nil, let vcards = event.vcards { chats[i].messages[m].vcards = vcards }
            if let serverID = event.serverId { chats[i].messages[m].serverID = serverID }
            if let counts = event.reactionCounts { chats[i].messages[m].reactionCounts = counts.isEmpty ? nil : counts }
            if let views = event.views { chats[i].messages[m].views = views }
            return nil
        }
        var message = Message(
            id: id,
            text: text,
            date: Date(timeIntervalSince1970: event.timestamp ?? Date.now.timeIntervalSince1970),
            isOutgoing: fromMe,
            status: fromMe ? (reported ?? .sent) : .read,
            senderJID: event.sender,
            senderName: event.senderName,
            mediaKind: event.media,
            mediaPath: event.path.flatMap { $0.isEmpty ? nil : $0 },
            caption: event.caption.flatMap { $0.isEmpty ? nil : $0 },
            fileName: event.fileName,
            fileSize: event.fileSize,
            duration: event.seconds,
            waveform: event.waveform.flatMap { Data(base64Encoded: $0) }.map { [UInt8]($0) },
            linkPreview: event.previewURL.map {
                LinkPreview(
                    url: $0,
                    title: event.previewTitle ?? "",
                    description: event.previewDescription ?? "",
                    thumbnail: event.previewThumb.flatMap { Data(base64Encoded: $0) }
                )
            },
            quoted: event.quotedId.map {
                QuotedMessage(
                    id: $0,
                    senderJID: event.quotedSender,
                    senderName: event.quotedSenderName,
                    fromMe: event.quotedFromMe ?? false,
                    text: event.quotedText ?? "",
                    mediaKind: event.quotedMedia,
                    thumbnail: event.quotedThumb.flatMap { Data(base64Encoded: $0) }
                )
            },
            waiting: event.waiting,
            isVoice: event.media == "audio" ? (event.ptt ?? true) : nil,
            downloadToken: event.download,
            mentions: event.mentions,
            system: event.system,
            poll: event.poll,
            location: event.location,
            vcards: event.vcards,
            expiration: event.expiration,
            forwarded: event.forwarded
        )
        message.serverID = event.serverId
        message.reactionCounts = event.reactionCounts.flatMap { $0.isEmpty ? nil : $0 }
        message.views = event.views
        if message.isExpired { return nil }
        if let target = event.pinTarget {
            if event.pinned ?? true {
                chats[i].pinnedMessage = target
            } else if chats[i].pinnedMessage == target {
                chats[i].pinnedMessage = nil
            }
        }
        if let m = existing {
            chats[i].messages[m] = message
            return nil
        }
        if !fromMe && !message.isSystem { setRemoteTyping(chat: jid, sender: event.sender ?? jid, status: nil) }
        let outOfOrder = (chats[i].messages.last?.date ?? .distantPast) > message.date
        chats[i].messages.append(message)
        let isLive = !(event.history ?? false)
        if isLive && !fromMe {
            if selectedChatID == jid && NSApp.isActive {
                sendReadReceipts(ids: [id], chat: jid, sender: event.sender, isGroup: chats[i].isGroup)
            } else {
                if selectedChatID != jid { chats[i].unreadCount += 1 }
                notify(chats[i], message: message)
            }
        }
        return outOfOrder ? i : nil
    }

    private func notify(_ chat: Chat, message: Message) {
        guard isSynced, !holdsEvents, !chat.isMuted, !(message.revoked ?? false) else { return }
        if chat.isLocked {
            Notifier.shared.post(account: accountID, chat: chat.id, title: "WattApp", subtitle: nil, body: "Nova mensagem")
            return
        }
        let body = message.isViewOnce ? message.viewOnceTitle : message.displayText
        if chat.isGroup {
            let sender = (message.senderName ?? "").hasPrefix("~") ? String(message.senderName!.dropFirst()) : (message.senderName ?? "")
            Notifier.shared.post(account: accountID, chat: chat.id, title: chat.displayTitle, subtitle: sender, body: body)
        } else {
            Notifier.shared.post(account: accountID, chat: chat.id, title: chat.displayTitle, subtitle: nil, body: body)
        }
    }

    private func applyOwnRead(at i: Int, ids: Set<String>, timestamp: Double?) {
        guard chats[i].unreadCount > 0 else { return }
        let messages = chats[i].messages
        if let last = messages.lastIndex(where: { ids.contains($0.id) }) {
            let remaining = messages[(last + 1)...].filter { !$0.isOutgoing }.count
            chats[i].unreadCount = min(chats[i].unreadCount, remaining)
        } else if let timestamp, let newest = messages.last?.date, Date(timeIntervalSince1970: timestamp) >= newest {
            chats[i].unreadCount = 0
        }
    }

    private func sendReadReceipts(for chat: Chat) {
        if chat.isChannel { return markChannelViewed(chat, ids: nil) }
        let incoming = chat.messages.suffix(50).filter { !$0.isOutgoing }
        if chat.isGroup {
            let bySender = Dictionary(grouping: incoming) { $0.senderJID ?? "" }
            for (sender, msgs) in bySender where !sender.isEmpty {
                sendReadReceipts(ids: msgs.map(\.id), chat: chat.id, sender: sender, isGroup: true)
            }
        } else if !incoming.isEmpty {
            sendReadReceipts(ids: incoming.map(\.id), chat: chat.id, sender: nil, isGroup: false)
        }
    }

    private func sendReadReceipts(ids: [String], chat: String, sender: String?, isGroup: Bool) {
        if chat.hasSuffix("@newsletter") {
            if let current = self.chat(chat) { markChannelViewed(current, ids: Set(ids)) }
            return
        }
        var command: [String: Any] = ["cmd": "mark_read", "chat": chat, "ids": ids]
        if isGroup, let sender { command["sender"] = sender }
        bridge?.send(command)
    }

    @discardableResult
    func ensureChat(_ jid: String, name: String, isGroup: Bool) -> Int {
        if let i = indexByID[jid] { return i }
        chats.append(Chat(id: jid, title: name, isGroup: isGroup))
        indexByID[jid] = chats.count - 1
        if isConnected { requestAvatar(chats[chats.count - 1]) }
        return chats.count - 1
    }

    private func merge(_ from: String, into to: String) {
        guard from != to, let source = indexByID[from].map({ chats[$0] }) else { return }
        let i = ensureChat(to, name: source.title, isGroup: source.isGroup)
        let known = Set(chats[i].messages.map(\.id))
        chats[i].messages.append(contentsOf: source.messages.filter { !known.contains($0.id) })
        chats[i].messages.sort { $0.date < $1.date }
        chats[i].unreadCount += source.unreadCount
        chats[i].isPinned = chats[i].isPinned || source.isPinned
        chats[i].isMuted = chats[i].isMuted || source.isMuted
        if chats[i].draft.isEmpty { chats[i].draft = source.draft }
        if chats[i].avatarPath == nil {
            chats[i].avatarID = source.avatarID
            chats[i].avatarPath = source.avatarPath
        }
        chats.removeAll { $0.id == from }
        rebuildIndex()
        if selectedChatID == from { selectedChatID = to }
    }

    func requestChatAvatar(_ chat: Chat) {
        guard isConnected, requestedChatAvatars.insert(chat.id).inserted else { return }
        requestAvatar(chat)
    }

    private func requestAvatar(_ chat: Chat) {
        var command: [String: Any] = ["cmd": "avatar", "chat": chat.id]
        if let id = chat.avatarID, let path = chat.avatarPath, FileManager.default.fileExists(atPath: path) {
            command["pictureId"] = id
        }
        bridge?.send(command)
    }

    func updateMessage(chat: String?, id: String?, _ change: (inout Message) -> Void) {
        guard let chat, let id, let i = indexByID[chat],
              let m = chats[i].messages.firstIndex(where: { $0.id == id }) else { return }
        change(&chats[i].messages[m])
    }

    private func updateAnyChat(messageID: String?, _ change: (inout Message) -> Void) {
        guard let messageID else { return }
        for i in chats.indices {
            if let m = chats[i].messages.firstIndex(where: { $0.id == messageID }) {
                change(&chats[i].messages[m])
                return
            }
        }
    }

    private func handleLoggedOut() {
        bridge?.stop()
        holdsEvents = false
        heldEvents = []
        try? FileManager.default.removeItem(at: databaseURL)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: databaseURL.path + suffix))
        }
        chats = []
        rebuildIndex()
        selectedChatID = nil
        hasSession = false
        persistNow()
        if onLoggedOut?() == true { return }
        startBridge()
    }

    private func bridgeExited(_ status: Int32) {
        guard status != 0, case .connected = connection else {
            if case .starting = connection, status != 0 {
                connection = .failed(lastError ?? "A conexão foi encerrada (código \(status))")
            }
            return
        }
        connection = .failed(lastError ?? "A conexão foi encerrada")
    }

    func mutate(_ id: Chat.ID, _ change: (inout Chat) -> Void) {
        guard let i = indexByID[id] else { return }
        change(&chats[i])
        scheduleSave()
    }

    private func rebuildIndex() {
        indexByID = Dictionary(uniqueKeysWithValues: chats.enumerated().map { ($1.id, $0) })
    }

    func isSelfChat(_ id: Chat.ID) -> Bool {
        guard let user = selfJID?.split(separator: "@").first else { return false }
        return id == user + "@s.whatsapp.net"
    }

    private func markSelfChatRead() {
        guard let user = selfJID?.split(separator: "@").first,
              let i = indexByID[user + "@s.whatsapp.net"] else { return }
        for m in chats[i].messages.indices where chats[i].messages[m].isOutgoing {
            let status = chats[i].messages[m].status
            if status == .sent || status == .delivered { chats[i].messages[m].status = .read }
        }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL) else { return }
        guard let decoded = try? JSONDecoder().decode([Chat].self, from: data) else {
            let stamp = Int(Date.now.timeIntervalSince1970)
            let backup = baseURL.appendingPathComponent("wa-chats.unreadable-\(stamp).json")
            try? FileManager.default.copyItem(at: cacheURL, to: backup)
            return
        }
        chats = decoded.filter { chat in
            !Self.isHidden(chat.id) && !(chat.messages.isEmpty && chat.title == chat.id && !chat.isLocked)
        }
        relocateStalePaths()
        rebuildIndex()
    }

    private func relocateStalePaths() {
        let fm = FileManager.default
        func relocate(_ path: String?, into folder: String) -> String? {
            guard let path, !path.isEmpty, !fm.fileExists(atPath: path) else { return path }
            let candidate = baseURL.appendingPathComponent(folder).appendingPathComponent((path as NSString).lastPathComponent).path
            return fm.fileExists(atPath: candidate) ? candidate : path
        }
        for i in chats.indices {
            chats[i].avatarPath = relocate(chats[i].avatarPath, into: "avatars")
            for m in chats[i].messages.indices {
                chats[i].messages[m].mediaPath = relocate(chats[i].messages[m].mediaPath, into: "media")
                chats[i].messages[m].downloading = nil
            }
        }
    }

    func scheduleSave() {
        onUnreadChange?()
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    func persistNow() {
        let trimmed = chats.map { chat -> Chat in
            var copy = chat
            if copy.messages.count > 500 { copy.messages = Array(copy.messages.suffix(500)) }
            return copy
        }
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        try? data.write(to: cacheURL, options: .atomic)
        saveStatuses()
    }
}
