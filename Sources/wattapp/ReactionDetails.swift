import SwiftUI

struct Reactor {
    let name: String
    let colorIndex: Int
    var avatarPath: String?
}

struct ReactionDetails: View {
    let reactions: [String: String]
    let reactor: (String) -> Reactor
    let onRemove: () -> Void
    @State private var filter: String?

    private var groups: [(emoji: String, count: Int)] {
        Dictionary(grouping: reactions.values, by: { $0 })
            .map { (emoji: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji < $1.emoji }
    }

    private var rows: [(key: String, emoji: String, info: Reactor)] {
        reactions
            .filter { filter == nil || $0.value == filter }
            .map { (key: $0.key, emoji: $0.value, info: reactor($0.key)) }
            .sorted { a, b in
                if a.key == "me" { return true }
                if b.key == "me" { return false }
                return a.info.name.localizedCaseInsensitiveCompare(b.info.name) == .orderedAscending
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    tab(nil, label: "Todas \(reactions.count)")
                    ForEach(groups, id: \.emoji) { group in
                        tab(group.emoji, label: "\(group.emoji) \(group.count)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.key) { row in
                        reactorRow(row.info, emoji: row.emoji, mine: row.key == "me")
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 320)
        }
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func tab(_ value: String?, label: String) -> some View {
        let selected = filter == value
        return Button { filter = value } label: {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Capsule().fill(selected ? Palette.accent.opacity(0.18) : Color.clear))
                .foregroundStyle(selected ? Palette.accent : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }

    private func reactorRow(_ info: Reactor, emoji: String, mine: Bool) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: info.name, colorIndex: info.colorIndex, size: 40, imagePath: info.avatarPath)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.name)
                    .font(.system(size: 14))
                    .lineLimit(1)
                if mine {
                    Text("Clique para remover")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text(emoji).font(.system(size: 20))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { if mine { onRemove() } }
    }
}
