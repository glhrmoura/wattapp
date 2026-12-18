import Foundation

enum DeliveryStatus: String, Codable, Comparable {
    case failed, sending, sent, delivered, read

    private var rank: Int {
        switch self {
        case .failed: 0
        case .sending: 1
        case .sent: 2
        case .delivered: 3
        case .read: 4
        }
    }

    static func < (lhs: DeliveryStatus, rhs: DeliveryStatus) -> Bool { lhs.rank < rhs.rank }
}

struct Message: Identifiable, Codable, Hashable {
    var id: String
    var text: String
    var date: Date
    var isOutgoing: Bool
    var status: DeliveryStatus = .read
    var senderJID: String?
    var senderName: String?
    var mediaKind: String?
    var mediaPath: String?
    var caption: String?
    var reactions: [String: String]?
    var fileName: String?
    var fileSize: Int?
    var revoked: Bool?
    var duration: Int?
    var waveform: [UInt8]?
    var linkPreview: LinkPreview?
    var quoted: QuotedMessage?
    var edited: Bool?
    var waiting: Bool?
    var isVoice: Bool?
    var downloadToken: String?
    var downloading: Bool?
    var played: Bool?
    var mentions: [String: String]?
    var system: Bool?
    var poll: PollData?
    var location: LocationData?
    var vcards: [ContactCard]?
    var expiration: Int?
    var starred: Bool?
    var receipts: [String: ReceiptMark]?
    var forwarded: Bool?

    var isStarred: Bool { starred ?? false }

    var isExpired: Bool {
        guard let expiration, expiration > 0 else { return false }
        return date.addingTimeInterval(TimeInterval(expiration)) < .now
    }

    var isSystem: Bool { system ?? false }

    var isVoiceNote: Bool { isVoice ?? true }

    var hasLocalMedia: Bool {
        guard let mediaPath, !mediaPath.hasSuffix("-thumb.jpg") else { return false }
        return FileManager.default.fileExists(atPath: mediaPath)
    }

    var canDownload: Bool { downloadToken != nil && !hasLocalMedia && !(revoked ?? false) }

    var displayText: String { Self.resolveMentions(text, mentions) }

    static func resolveMentions(_ text: String, _ mentions: [String: String]?) -> String {
        guard let mentions, !mentions.isEmpty else { return text }
        var result = text
        for (user, name) in mentions.sorted(by: { $0.key.count > $1.key.count }) {
            result = result.replacingOccurrences(of: "@" + user, with: "@" + name)
        }
        return result
    }

    var canReply: Bool { !id.hasPrefix("tmp-") && !(revoked ?? false) && !isSystem }

    static let editWindow: TimeInterval = 15 * 60

    static let revokeWindow: TimeInterval = 60 * 3600

    var hasEditableCaption: Bool { ["image", "video", "document"].contains(mediaKind ?? "") }

    var canEdit: Bool {
        isOutgoing && (mediaKind == nil || hasEditableCaption) && poll == nil && location == nil && vcards == nil
            && !id.hasPrefix("tmp-") && !(revoked ?? false) && !isSystem
            && status != .failed && Date.now.timeIntervalSince(date) < Self.editWindow
    }

    var editableText: String { mediaKind == nil ? text : (caption ?? "") }

    var withinRevokeWindow: Bool { Date.now.timeIntervalSince(date) < Self.revokeWindow }

    var quoteText: String {
        if mediaKind == "sticker" { return "Figurinha" }
        return displayText
    }

    var canForward: Bool {
        !(revoked ?? false) && !isViewOnce && !isSystem && !(waiting ?? false)
    }

    var isViewOnce: Bool { mediaKind == "view_once" }

    var viewOnceTitle: String {
        guard mediaKind != "view_once" else { return text }
        let trimmed = text.replacingOccurrences(of: " · abra no celular", with: "")
        guard let space = trimmed.firstIndex(of: " ") else { return trimmed }
        return String(trimmed[trimmed.index(after: space)...])
    }
}

struct ReceiptMark: Codable, Hashable {
    var delivered: Date?
    var read: Date?
    var played: Date?
}

struct QuotedMessage: Codable, Hashable {
    var chat: String?
    var id: String
    var senderJID: String?
    var senderName: String?
    var fromMe: Bool
    var text: String
    var mediaKind: String?
    var thumbnail: Data?
}

struct LinkPreview: Codable, Hashable {
    var url: String
    var title: String
    var description: String
    var thumbnail: Data?
}

struct Chat: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var isGroup: Bool
    var messages: [Message] = []
    var unreadCount: Int = 0
    var isPinned: Bool = false
    var isMuted: Bool = false
    var isArchived: Bool = false
    var draft: String = ""
    var avatarID: String?
    var avatarPath: String?
    var favorite: Bool?
    var blocked: Bool?
    var isBlocked: Bool { blocked ?? false }
    var locked: Bool?
    var members: [String]?
    var ephemeral: Int?
    var pinnedMessage: String?
    var isLocked: Bool {
        get { locked ?? false }
        set { locked = newValue }
    }

    var isFavorite: Bool {
        get { favorite ?? false }
        set { favorite = newValue }
    }
    var displayTitle: String {
        guard title.isEmpty || title.contains("@") else { return Formatters.phone(title) }
        if isGroup { return "Grupo" }
        return phoneLabel ?? String(id.split(separator: "@").first ?? "")
    }

    var phoneLabel: String? {
        guard let user = id.split(separator: "@").first, id.hasSuffix("s.whatsapp.net") else { return nil }
        return Formatters.phone("+" + user)
    }

    var lastMessage: Message? { messages.last }
    var lastActivity: Date { messages.last?.date ?? .distantPast }
    var colorIndex: Int { id.unicodeScalars.reduce(0) { $0 + Int($1.value) } }

    var subtitle: String {
        if isGroup { return members.map { $0.joined(separator: ", ") } ?? "Grupo" }
        guard let phone = phoneLabel, phone != displayTitle else { return "" }
        return phone
    }
}

struct PresenceInfo: Hashable {
    var online: Bool
    var lastSeen: Date?
}

struct ChatProfile: Hashable {
    struct Participant: Identifiable, Hashable {
        let id: String
        let name: String
        let isAdmin: Bool
        let isSelf: Bool
    }

    var about: String?
    var business: String?
    var description: String?
    var created: Date?
    var owner: String?
    var participants: [Participant] = []
    var announce = false
    var locked = false
    var selfAdmin = false
    var isMember = true

    var canEditInfo: Bool { isMember && (selfAdmin || !locked) }
}

struct Contact: Identifiable, Hashable {
    let id: String
    let name: String
}

enum ChatFilter: String, CaseIterable, Identifiable {
    case all = "Tudo"
    case favorites = "Favoritas"
    case unread = "Não lidas"
    case groups = "Grupos"

    var id: String { rawValue }
    static let optional: [ChatFilter] = [.unread, .groups]
}

enum ConnectionState: Equatable {
    case starting
    case waitingQR(String)
    case pairing
    case connected(name: String)
    case disconnected
    case failed(String)
}
