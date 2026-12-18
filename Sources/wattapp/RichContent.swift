import SwiftUI
import AppKit
import MapKit
import CoreLocation
import CryptoKit

struct PollData: Codable, Hashable {
    var name: String
    var options: [String]
    var selectable: Int
    var rawSender: String?
    var rawChat: String?
    var votes: [String: [String]] = [:]

    var allowsMultiple: Bool { selectable != 1 }

    func count(_ option: String) -> Int {
        votes.values.filter { $0.contains(option) }.count
    }

    var totalVoters: Int { votes.values.filter { !$0.isEmpty }.count }

    static func names(forHashes hashes: [String], options: [String]) -> [String] {
        let set = Set(hashes)
        return options.filter { set.contains(SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()) }
    }
}

struct LocationData: Codable, Hashable {
    var lat: Double
    var lng: Double
    var name: String?
    var address: String?
    var live: Bool?

    var mapsURL: URL? {
        var components = URLComponents(string: "https://maps.apple.com/")
        components?.queryItems = [
            URLQueryItem(name: "ll", value: "\(lat),\(lng)"),
            URLQueryItem(name: "q", value: (name?.isEmpty == false ? name : nil) ?? "Localização")
        ]
        return components?.url
    }
}

struct ContactCard: Codable, Hashable {
    var name: String
    var vcard: String

    var phones: [(label: String, waid: String?)] {
        vcard.split(whereSeparator: \.isNewline).compactMap { line in
            let text = String(line)
            guard text.uppercased().hasPrefix("TEL"), let colon = text.lastIndex(of: ":") else { return nil }
            let number = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let waid = text.range(of: "waid=").map { range in
                String(text[range.upperBound...].prefix { $0.isNumber })
            }
            return (number, waid?.isEmpty == false ? waid : nil)
        }
    }

    static func build(name: String, jid: String) -> ContactCard {
        let user = String(jid.split(separator: "@").first ?? "")
        let phone = Formatters.phone("+" + user)
        let escaped = name.replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,")
        let vcard = "BEGIN:VCARD\nVERSION:3.0\nN:;\(escaped);;;\nFN:\(escaped)\nTEL;type=CELL;type=VOICE;waid=\(user):\(phone)\nEND:VCARD"
        return ContactCard(name: name, vcard: vcard)
    }
}

struct PollBody: View {
    @Environment(ChatStore.self) private var store
    let message: Message
    let poll: PollData
    @State private var showVotes = false

    private var mine: Set<String> { Set(poll.votes["me"] ?? []) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(poll.name)
                .font(.system(size: 14, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(poll.allowsMultiple ? "Selecione uma ou mais opções" : "Selecione uma opção")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            ForEach(poll.options, id: \.self) { option in
                optionRow(option)
            }
            Divider().opacity(0.5)
            Button(poll.totalVoters == 0 ? "Nenhum voto" : "Ver votos (\(poll.totalVoters))") { showVotes = true }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.accent)
                .frame(maxWidth: .infinity)
                .disabled(poll.totalVoters == 0)
                .pointerStyle(.link)
        }
        .frame(width: 280)
        .padding(.vertical, 4)
        .popover(isPresented: $showVotes) { PollVotesView(message: message, poll: poll).environment(store) }
    }

    private func optionRow(_ option: String) -> some View {
        let count = poll.count(option)
        let total = max(poll.totalVoters, 1)
        let selected = mine.contains(option)
        return Button { toggle(option) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(selected ? Palette.accent : Color.secondary)
                    Text(option)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(count)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(Palette.accent)
                            .frame(width: proxy.size.width * CGFloat(count) / CGFloat(total))
                    }
                }
                .frame(height: 5)
                .padding(.leading, 24)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }

    private func toggle(_ option: String) {
        var picks = mine
        if poll.allowsMultiple {
            if picks.contains(option) { picks.remove(option) } else { picks.insert(option) }
        } else {
            picks = picks.contains(option) ? [] : [option]
        }
        store.vote(message, options: poll.options.filter { picks.contains($0) })
    }
}

private struct PollVotesView: View {
    @Environment(ChatStore.self) private var store
    let message: Message
    let poll: PollData

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(poll.name).font(.system(size: 14, weight: .semibold))
                ForEach(poll.options, id: \.self) { option in
                    let voters = poll.votes.filter { $0.value.contains(option) }.map(\.key).sorted()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(option).font(.system(size: 13, weight: .medium))
                            Spacer()
                            Text(voters.count == 1 ? "1 voto" : "\(voters.count) votos")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(voters, id: \.self) { voter in
                            Text(name(voter)).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 300, height: 320)
    }

    private func name(_ voter: String) -> String {
        if voter == "me" { return "Você" }
        guard let id = store.selectedChatID, let chat = store.chat(id) else { return voter }
        return store.memberName(voter, in: chat)
    }
}

struct LocationBody: View {
    let location: LocationData
    let timestamp: AnyView
    @Environment(\.colorScheme) private var scheme
    @State private var snapshot: NSImage?
    @State private var hovering = false

    private let size = CGSize(width: 300, height: 170)
    private var hasDetails: Bool {
        (location.live ?? false) || !(location.name ?? "").isEmpty || !(location.address ?? "").isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            map
            if hasDetails {
                VStack(alignment: .leading, spacing: 2) {
                    if location.live ?? false {
                        Label("Localização em tempo real", systemImage: "location.fill")
                            .font(.system(size: 13, weight: .medium))
                    }
                    if let name = location.name, !name.isEmpty {
                        Text(name).font(.system(size: 14, weight: .medium)).lineLimit(2)
                    }
                    if let address = location.address, !address.isEmpty {
                        Text(address).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    timestamp.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
                .padding(.bottom, 1)
            }
        }
        .frame(width: size.width, alignment: .leading)
        .task(id: "\(location.lat),\(location.lng),\(scheme == .dark)") { await loadSnapshot() }
    }

    private var map: some View {
        Button {
            if let url = location.mapsURL { NSWorkspace.shared.open(url) }
        } label: {
            ZStack {
                Color.primary.opacity(0.08)
                if let snapshot {
                    Image(nsImage: snapshot)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    ProgressView().controlSize(.small)
                }
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color(red: 0.92, green: 0.26, blue: 0.27))
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
                    .offset(y: -12)
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if !hasDetails {
                    timestamp
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.45)))
                        .environment(\.colorScheme, .dark)
                        .padding(6)
                }
            }
            .brightness(hovering ? -0.04 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .handCursor()
        .help("Abrir no Mapas")
    }

    private func loadSnapshot() async {
        let key = "\(location.lat),\(location.lng),\(scheme == .dark)" as NSString
        if let cached = LocationSnapshots.cache.object(forKey: key) {
            snapshot = cached
            return
        }
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: location.lat, longitude: location.lng),
            latitudinalMeters: 500,
            longitudinalMeters: 500
        )
        options.size = size
        options.showsBuildings = true
        options.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        guard let result = try? await MKMapSnapshotter(options: options).start() else { return }
        LocationSnapshots.cache.setObject(result.image, forKey: key)
        withAnimation(.easeOut(duration: 0.2)) { snapshot = result.image }
    }
}

@MainActor
enum LocationSnapshots {
    static let cache = NSCache<NSString, NSImage>()
}

struct ContactCardBody: View {
    @Environment(ChatStore.self) private var store
    let cards: [ContactCard]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(cards.enumerated()), id: \.offset) { index, card in
                if index > 0 { Divider().opacity(0.5) }
                HStack(spacing: 10) {
                    AvatarView(name: card.name, colorIndex: card.name.unicodeScalars.reduce(0) { $0 + Int($1.value) }, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        if let phone = card.phones.first {
                            Text(phone.label).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                }
                if let waid = card.phones.first(where: { $0.waid != nil })?.waid {
                    Button("Conversar") { store.openChat(jid: waid + "@s.whatsapp.net", name: card.name) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.accent)
                        .frame(maxWidth: .infinity)
                        .pointerStyle(.link)
                }
            }
        }
        .frame(width: 260)
        .padding(.vertical, 4)
    }
}

struct PollComposerSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    @State private var question = ""
    @State private var options = ["", ""]
    @State private var multiple = true

    private var cleanOptions: [String] {
        var seen = Set<String>()
        return options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Criar enquete", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Pergunta").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    TextField("Faça uma pergunta", text: $question).textFieldStyle(.roundedBorder)
                    Text("Opções").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 6)
                    ForEach(options.indices, id: \.self) { index in
                        HStack {
                            TextField("Opção \(index + 1)", text: $options[index]).textFieldStyle(.roundedBorder)
                            if options.count > 2 {
                                Button { options.remove(at: index) } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if options.count < 12 {
                        Button("Adicionar opção", systemImage: "plus") { options.append("") }
                            .buttonStyle(.plain)
                            .foregroundStyle(Palette.accent)
                    }
                    Toggle("Permitir várias respostas", isOn: $multiple).padding(.top, 6)
                }
                .padding(20)
            }
            SheetFooter(confirmTitle: "Enviar", onCancel: { dismiss() }) {
                let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, cleanOptions.count >= 2 else {
                    store.lastError = "A enquete precisa de uma pergunta e pelo menos duas opções diferentes."
                    return
                }
                store.sendPoll(text, options: cleanOptions, multiple: multiple, to: chatID)
                dismiss()
            }
        }
        .frame(width: 420, height: 520)
    }
}

struct ContactShareSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    @State private var selection = Set<String>()

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Enviar contato", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            ContactPicker(selection: $selection).padding(20)
            SheetFooter(confirmTitle: "Enviar", onCancel: { dismiss() }) {
                let cards = selection.sorted().map { jid in
                    ContactCard.build(name: store.contacts.first { $0.id == jid }?.name ?? jid, jid: jid)
                }
                for card in cards { store.sendContact(card, to: chatID) }
                dismiss()
            }
        }
        .frame(width: 440, height: 560)
    }
}

@MainActor
final class LocationFetcher: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var location: CLLocation?
    @Published var failed = false
    private let manager = CLLocationManager()

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: failed = true
        default: manager.requestLocation()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            switch status {
            case .denied, .restricted: self.failed = true
            case .notDetermined: break
            default: self.manager.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let last = locations.last
        Task { @MainActor in self.location = last }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in if self.location == nil { self.failed = true } }
    }
}

struct LocationShareSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    @StateObject private var fetcher = LocationFetcher()
    @State private var name = ""

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Enviar localização", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let location = fetcher.location {
                    LocationBody(location: LocationData(lat: location.coordinate.latitude, lng: location.coordinate.longitude), timestamp: AnyView(EmptyView()))
                        .frame(maxWidth: .infinity)
                    TextField("Nome do local (opcional)", text: $name).textFieldStyle(.roundedBorder)
                    Text("Precisão de \(Int(location.horizontalAccuracy)) m")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if fetcher.failed {
                    Text("Não foi possível obter sua localização. Permita o acesso do WattApp em Ajustes do Sistema › Privacidade e Segurança › Serviços de Localização.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Obtendo sua localização…").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                }
            }
            .padding(20)
            SheetFooter(confirmTitle: "Enviar", onCancel: { dismiss() }) {
                guard let location = fetcher.location else { return }
                store.sendLocation(LocationData(
                    lat: location.coordinate.latitude,
                    lng: location.coordinate.longitude,
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines)
                ), to: chatID)
                dismiss()
            }
        }
        .frame(width: 360)
        .onAppear { fetcher.start() }
    }
}

enum EphemeralOption: Int, CaseIterable, Identifiable {
    case off = 0
    case day = 86400
    case week = 604800
    case quarter = 7776000

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: "Desativadas"
        case .day: "24 horas"
        case .week: "7 dias"
        case .quarter: "90 dias"
        }
    }
}

struct PinnedBanner: View {
    let message: Message
    let senderName: String
    let onTap: () -> Void
    let onUnpin: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pin.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(45))
            VStack(alignment: .leading, spacing: 1) {
                Text(senderName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                Text(message.poll.map { "📊 " + $0.name } ?? message.displayText)
                    .font(.system(size: 12))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onUnpin) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Desafixar")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .pointerStyle(.link)
    }
}

struct MessageInfoSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatID: Chat.ID
    let messageID: Message.ID

    private var chat: Chat? { store.chat(chatID) }
    private var message: Message? { chat?.messages.first { $0.id == messageID } }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Dados da mensagem", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            if let chat, let message {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(message.displayText)
                            .font(.system(size: 13))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accent.opacity(0.12)))
                        row("Enviada", message.date)
                        if chat.isGroup {
                            group("Lida por", marks(message, chat: chat) { $0.read })
                            group("Entregue a", marks(message, chat: chat) { $0.read == nil ? $0.delivered : nil })
                            if message.receipts == nil {
                                Text("Os detalhes por membro aparecem para recibos recebidos com o WattApp aberto.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            let mark = message.receipts?.values.first
                            row("Entregue", mark?.delivered, fallback: message.status >= .delivered ? "Sim" : "—")
                            row("Lida", mark?.read, fallback: message.status >= .read ? "Sim" : "—")
                            if message.mediaKind == "audio" { row("Reproduzida", mark?.played, fallback: (message.played ?? false) ? "Sim" : "—") }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .frame(width: 380, height: 460)
    }

    private func marks(_ message: Message, chat: Chat, _ pick: (ReceiptMark) -> Date?) -> [(String, Date)] {
        (message.receipts ?? [:]).compactMap { jid, mark in pick(mark).map { (store.memberName(jid, in: chat), $0) } }
            .sorted { $0.1 > $1.1 }
    }

    private func row(_ title: String, _ date: Date?, fallback: String = "—") -> some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            Text(date.map(format) ?? fallback).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private func group(_ title: String, _ entries: [(String, Date)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if entries.isEmpty {
                Text("Ninguém ainda").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            ForEach(entries, id: \.0) { name, date in
                HStack {
                    Text(name).font(.system(size: 12)).lineLimit(1)
                    Spacer()
                    Text(format(date)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func format(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Hoje, \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "Ontem, \(time)" }
        return date.formatted(.dateTime.day().month(.twoDigits).year()) + ", " + time
    }
}
