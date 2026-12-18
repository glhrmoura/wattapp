import Foundation
import AppKit

struct StatusCursor: Equatable {
    var groupID: String
    var index: Int
}

extension ChatStore {
    nonisolated static let statusJID = "status@broadcast"
    nonisolated static let ownStatusGroup = "me"

    func leaveUpdates() {
        showChannels = false
        showStatus = false
        statusViewer = nil
    }

    func openChatsSection() {
        leaveUpdates()
        leaveLocked()
        isComposing = false
        showArchived = false
    }

    func openChannelsSection() {
        leaveLocked()
        isComposing = false
        showArchived = false
        showStatus = false
        statusViewer = nil
        if let id = selectedChatID, chat(id)?.isChannel != true { selectedChatID = nil }
        showChannels = true
    }

    func openStatusSection() {
        leaveLocked()
        isComposing = false
        showArchived = false
        showChannels = false
        showStatus = true
        selectedChatID = nil
    }

    func applyUpdate(_ event: BridgeEvent) -> Bool {
        switch event.type {
        case "status":
            receiveStatus(event)
        case "status_revoked":
            guard let id = event.id else { return true }
            statuses.removeAll { $0.id == id }
            clampStatusCursor()
        case "status_viewer":
            guard let ids = event.ids, let viewer = event.sender else { return true }
            let set = Set(ids)
            let date = event.timestamp.map { Date(timeIntervalSince1970: $0) } ?? .now
            for i in statuses.indices where statuses[i].isOwn && set.contains(statuses[i].id) {
                var viewers = statuses[i].viewers ?? [:]
                if viewers[viewer] == nil {
                    viewers[viewer] = StatusViewer(name: event.senderName ?? viewer, date: date)
                }
                statuses[i].viewers = viewers
            }
        case "sent" where event.chat == Self.statusJID:
            guard let tempID = event.tempId, let i = statuses.firstIndex(where: { $0.id == tempID }) else { return true }
            statuses[i].id = event.id ?? tempID
            statuses[i].failed = nil
            if let timestamp = event.timestamp { statuses[i].date = Date(timeIntervalSince1970: timestamp) }
            if let path = event.path, !path.isEmpty { statuses[i].mediaPath = path }
            if statusViewer?.groupID == Self.ownStatusGroup { clampStatusCursor() }
        case "send_failed":
            guard let tempID = event.tempId, let i = statuses.firstIndex(where: { $0.id == tempID }) else { return false }
            statuses[i].failed = true
            lastError = event.message.map { "Não foi possível publicar o status: \($0)" } ?? "Não foi possível publicar o status."
        case "media" where event.chat == Self.statusJID:
            guard let id = event.id, let i = statuses.firstIndex(where: { $0.id == id }) else { return true }
            statuses[i].mediaPath = event.path
        case "media_failed" where event.chat == Self.statusJID:
            lastError = event.message ?? "Não foi possível baixar o status."
        case "channel":
            receiveChannel(event)
        case "channel_counts":
            guard let jid = event.chat, let i = indexByID[jid], let items = event.items else { return true }
            let byServer = Dictionary(items.map { ($0.serverId, $0) }) { $1 }
            for m in chats[i].messages.indices {
                guard let serverID = chats[i].messages[m].serverID, let item = byServer[serverID] else { continue }
                if let counts = item.reactionCounts { chats[i].messages[m].reactionCounts = counts.isEmpty ? nil : counts }
                if let views = item.views { chats[i].messages[m].views = views }
            }
        case "channel_loaded":
            if let jid = event.chat { loadingOlder.remove(jid) }
        case "channel_failed":
            followingChannel = false
            lastError = event.message ?? "Não foi possível seguir o canal."
        default:
            return false
        }
        scheduleSave()
        return true
    }

    private func receiveChannel(_ event: BridgeEvent) {
        guard let jid = event.jid, jid.hasSuffix("@newsletter") else { return }
        let i = ensureChat(jid, name: event.name ?? jid, isGroup: false)
        if let name = event.name, !name.isEmpty { chats[i].title = name }
        var info = chats[i].channel ?? ChannelInfo()
        if let description = event.description { info.description = description }
        if let count = event.count { info.followers = count }
        if let role = event.role, !role.isEmpty { info.role = role }
        if let verified = event.verified { info.verified = verified }
        if let invite = event.invite, !invite.isEmpty { info.invite = invite }
        chats[i].channel = info
        if let muted = event.muted { chats[i].isMuted = muted }
        if event.value == true {
            followingChannel = false
            showFollowChannel = false
            openChannelsSection()
            select(jid)
        }
    }

    func followChannel(link: String) {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        followingChannel = true
        bridge?.send(["cmd": "channel_follow", "text": trimmed])
    }

    func unfollowChannel(_ id: Chat.ID) {
        if selectedChatID == id { selectedChatID = nil }
        bridge?.send(["cmd": "channel_unfollow", "chat": id])
    }

    func setChannelMuted(_ id: Chat.ID, _ muted: Bool) {
        mutate(id) { $0.isMuted = muted }
        bridge?.send(["cmd": "channel_mute", "chat": id, "value": muted])
    }

    func loadOlderChannel(_ chatID: Chat.ID) {
        guard isConnected, !loadingOlder.contains(chatID),
              let oldest = chat(chatID)?.messages.compactMap(\.serverID).min() else { return }
        loadingOlder.insert(chatID)
        bridge?.send(["cmd": "channel_older", "chat": chatID, "serverId": oldest])
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            self?.loadingOlder.remove(chatID)
        }
    }

    func reactInChannel(_ emoji: String, to messageID: Message.ID, in chatID: Chat.ID) {
        guard let i = indexByID[chatID], let m = chats[i].messages.firstIndex(where: { $0.id == messageID }),
              let serverID = chats[i].messages[m].serverID else { return }
        let message = chats[i].messages[m]
        let previous = message.reactions?["me"]
        let value = previous == emoji ? "" : emoji
        var counts = message.reactionCounts ?? [:]
        if let previous {
            counts[previous] = max((counts[previous] ?? 1) - 1, 0)
            if counts[previous] == 0 { counts[previous] = nil }
        }
        if !value.isEmpty { counts[value, default: 0] += 1 }
        chats[i].messages[m].reactionCounts = counts.isEmpty ? nil : counts
        chats[i].messages[m].reactions = value.isEmpty ? nil : ["me": value]
        bridge?.send(["cmd": "channel_react", "chat": chatID, "serverId": serverID, "text": value])
        scheduleSave()
    }

    func markChannelViewed(_ chat: Chat, ids: Set<String>?) {
        let candidates = chat.messages.suffix(30).filter { ids?.contains($0.id) ?? true }
        let fresh = candidates.filter { $0.serverID != nil && !viewedChannelMessages.contains(chat.id + "|" + $0.id) }
        guard !fresh.isEmpty else { return }
        for message in fresh { viewedChannelMessages.insert(chat.id + "|" + message.id) }
        bridge?.send(["cmd": "channel_viewed", "chat": chat.id, "serverIds": fresh.compactMap(\.serverID)])
    }

    var myStatuses: [StatusUpdate] {
        statuses.filter(\.isOwn).sorted { $0.date < $1.date }
    }

    private var otherGroups: [StatusGroup] {
        Dictionary(grouping: statuses.filter { !$0.isOwn }, by: \.sender)
            .map { sender, updates in
                let sorted = updates.sorted { $0.date < $1.date }
                return StatusGroup(id: sender, name: sorted.last?.senderName ?? sender, updates: sorted)
            }
            .sorted { $0.latest > $1.latest }
    }

    var recentStatusGroups: [StatusGroup] {
        otherGroups.filter { !mutedStatus.contains($0.id) && !$0.allSeen }
    }

    var seenStatusGroups: [StatusGroup] {
        otherGroups.filter { !mutedStatus.contains($0.id) && $0.allSeen }
    }

    var mutedStatusGroups: [StatusGroup] {
        otherGroups.filter { mutedStatus.contains($0.id) }
    }

    var hasUnseenStatus: Bool { !recentStatusGroups.isEmpty }

    func statusGroup(_ id: String) -> StatusGroup? {
        if id == Self.ownStatusGroup {
            let mine = myStatuses
            return mine.isEmpty ? nil : StatusGroup(id: id, name: "Meu status", updates: mine)
        }
        return otherGroups.first { $0.id == id }
    }

    var currentStatus: StatusUpdate? {
        guard let cursor = statusViewer, let group = statusGroup(cursor.groupID),
              group.updates.indices.contains(cursor.index) else { return nil }
        return group.updates[cursor.index]
    }

    func openStatus(_ groupID: String) {
        guard let group = statusGroup(groupID) else { return }
        if groupID == Self.ownStatusGroup {
            statusOrder = [groupID]
        } else {
            let muted = mutedStatus.contains(groupID)
            let pool = muted ? mutedStatusGroups : (group.allSeen ? seenStatusGroups : recentStatusGroups)
            statusOrder = pool.map(\.id)
        }
        let start = group.allSeen ? 0 : group.firstUnseenIndex
        statusViewer = StatusCursor(groupID: groupID, index: start)
    }

    func closeStatus() {
        statusViewer = nil
    }

    func stepStatus(_ delta: Int) {
        guard let cursor = statusViewer, let group = statusGroup(cursor.groupID) else { return closeStatus() }
        let next = cursor.index + delta
        if group.updates.indices.contains(next) {
            statusViewer = StatusCursor(groupID: cursor.groupID, index: next)
            return
        }
        guard let position = statusOrder.firstIndex(of: cursor.groupID) else { return closeStatus() }
        let target = position + (delta > 0 ? 1 : -1)
        guard statusOrder.indices.contains(target), let other = statusGroup(statusOrder[target]) else {
            if delta < 0 { return }
            return closeStatus()
        }
        let index = delta > 0 ? (other.allSeen ? 0 : other.firstUnseenIndex) : other.updates.count - 1
        statusViewer = StatusCursor(groupID: other.id, index: index)
    }

    func skipStatusGroup() {
        guard let cursor = statusViewer, let group = statusGroup(cursor.groupID) else { return }
        statusViewer = StatusCursor(groupID: cursor.groupID, index: group.updates.count - 1)
        stepStatus(1)
    }

    private func clampStatusCursor() {
        guard let cursor = statusViewer else { return }
        guard let group = statusGroup(cursor.groupID) else { return closeStatus() }
        if !group.updates.indices.contains(cursor.index) {
            statusViewer = StatusCursor(groupID: cursor.groupID, index: max(group.updates.count - 1, 0))
        }
    }

    func markStatusSeen(_ update: StatusUpdate) {
        guard !update.isOwn, !update.seen, let i = statuses.firstIndex(where: { $0.id == update.id }) else { return }
        statuses[i].seen = true
        bridge?.send(["cmd": "status_seen", "sender": update.rawSender ?? update.sender, "ids": [update.id]])
        scheduleSave()
    }

    func downloadStatus(_ update: StatusUpdate) {
        guard !update.hasLocalMedia, let token = update.downloadToken else { return }
        bridge?.send(["cmd": "download", "text": token])
    }

    func toggleStatusMute(_ sender: String) {
        if mutedStatus.contains(sender) { mutedStatus.remove(sender) } else { mutedStatus.insert(sender) }
        UserDefaults.standard.set(Array(mutedStatus), forKey: "mutedStatus.\(accountID)")
    }

    func statusAvatar(_ sender: String) -> String? {
        chat(sender)?.avatarPath ?? avatarPath(for: sender)
    }

    func postTextStatus(_ text: String, argb: UInt32) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let selfJID else { return }
        let tempID = "tmp-" + UUID().uuidString
        statuses.append(StatusUpdate(
            id: tempID, sender: selfJID, senderName: "Você", date: .now, isOwn: true,
            text: trimmed, argb: argb, seen: true
        ))
        bridge?.send(["cmd": "status_text", "text": trimmed, "tempId": tempID, "argb": Int(argb)])
        scheduleSave()
    }

    func postMediaStatus(_ items: [Attachment], caption: String) {
        guard let selfJID else { return }
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = baseURL.appendingPathComponent("outgoing")
        let bridge = bridge
        for (n, item) in items.enumerated() where item.kind == .image || item.kind == .video {
            let text = n == 0 ? trimmed : ""
            let tempID = "tmp-" + UUID().uuidString
            let kind = item.kind == .image ? "image" : "video"
            statuses.append(StatusUpdate(
                id: tempID, sender: selfJID, senderName: "Você", date: .now, isOwn: true,
                text: item.label(caption: text), caption: text.isEmpty ? nil : text,
                mediaKind: kind, mediaPath: item.url.path, seen: true
            ))
            Task.detached { [weak self] in
                if let command = await item.command(chat: Self.statusJID, tempID: tempID, caption: text, directory: directory) {
                    bridge?.send(command)
                } else {
                    await self?.failStatus(tempID, reason: "Não foi possível ler \(item.fileName)")
                }
            }
        }
        scheduleSave()
    }

    private func failStatus(_ tempID: String, reason: String) {
        if let i = statuses.firstIndex(where: { $0.id == tempID }) { statuses[i].failed = true }
        lastError = reason
    }

    func deleteStatus(_ update: StatusUpdate) {
        statuses.removeAll { $0.id == update.id }
        clampStatusCursor()
        if !update.isPending { bridge?.send(["cmd": "status_delete", "id": update.id]) }
        scheduleSave()
    }

    func replyToStatus(_ update: StatusUpdate, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !update.isOwn else { return }
        let i = ensureChat(update.sender, name: update.senderName, isGroup: false)
        let thumbnail = update.mediaPath.flatMap { ImageCache.shared.image(at: $0) }.flatMap(Self.statusThumbnail)
        let quote = QuotedMessage(
            chat: Self.statusJID,
            id: update.id,
            senderJID: update.rawSender ?? update.sender,
            senderName: update.senderName,
            fromMe: false,
            text: update.mediaKind == nil ? update.text : (update.caption ?? (update.mediaKind == "video" ? "Vídeo" : "Foto")),
            mediaKind: update.mediaKind,
            thumbnail: thumbnail
        )
        let tempID = "tmp-" + UUID().uuidString
        chats[i].messages.append(Message(id: tempID, text: trimmed, date: .now, isOutgoing: true, status: .sending, quoted: quote))
        chats[i].isArchived = false
        let command: [String: any Sendable] = [
            "cmd": "send", "chat": update.sender, "text": trimmed, "tempId": tempID,
            "quotedId": quote.id, "quotedSender": quote.senderJID ?? "", "quotedText": quote.text,
            "quotedFromMe": false, "quotedChat": Self.statusJID, "quotedMedia": quote.mediaKind ?? "",
            "quotedThumb": quote.thumbnail?.base64EncodedString() ?? ""
        ]
        bridge?.send(command)
        notice = "Resposta enviada para \(update.senderName)."
        scheduleSave()
    }

    private static func statusThumbnail(_ image: NSImage) -> Data? {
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

    private func receiveStatus(_ event: BridgeEvent) {
        guard let id = event.id, let sender = event.sender, let text = event.text else { return }
        let date = Date(timeIntervalSince1970: event.timestamp ?? Date.now.timeIntervalSince1970)
        guard date.addingTimeInterval(StatusUpdate.lifetime) > .now else { return }
        let kind: String? = ["image", "video", "audio"].contains(event.media ?? "") ? event.media : nil
        if let i = statuses.firstIndex(where: { $0.id == id }) {
            if statuses[i].downloadToken == nil { statuses[i].downloadToken = event.download }
            if statuses[i].mediaPath == nil, let path = event.path, !path.isEmpty { statuses[i].mediaPath = path }
            return
        }
        let own = event.fromMe ?? false
        statuses.append(StatusUpdate(
            id: id,
            sender: sender,
            rawSender: event.rawSender,
            senderName: own ? "Você" : (event.senderName ?? sender),
            date: date,
            isOwn: own,
            text: text,
            caption: kind == nil ? nil : event.caption.flatMap { $0.isEmpty ? nil : $0 },
            mediaKind: kind,
            mediaPath: kind == nil ? nil : event.path.flatMap { $0.isEmpty ? nil : $0 },
            downloadToken: kind == nil ? nil : event.download,
            duration: event.seconds,
            argb: event.argb,
            seen: own
        ))
        if !own, isConnected { requestContactAvatar(sender) }
    }

    func loadStatuses() {
        mutedStatus = Set(UserDefaults.standard.stringArray(forKey: "mutedStatus.\(accountID)") ?? [])
        guard let data = try? Data(contentsOf: statusURL),
              let decoded = try? JSONDecoder().decode([StatusUpdate].self, from: data) else { return }
        statuses = decoded.filter { !$0.isExpired && !$0.isPending }
    }

    func saveStatuses() {
        let kept = statuses.filter { !$0.isExpired && !$0.isPending }
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? data.write(to: statusURL, options: .atomic)
    }

    func pruneStatuses() {
        guard statuses.contains(where: \.isExpired) else { return }
        statuses.removeAll(where: \.isExpired)
        clampStatusCursor()
        scheduleSave()
    }
}

extension ChatStore {
    func clearChannelUnread(_ id: Chat.ID) {
        mutate(id) { $0.unreadCount = 0 }
        if let chat = chat(id) { markChannelViewed(chat, ids: nil) }
    }
}
