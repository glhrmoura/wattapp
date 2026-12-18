import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct StickerMakerSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    let chatID: Chat.ID
    @State private var image: NSImage?
    @State private var animated: URL?
    @State private var fill = false
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize = .zero
    @State private var dragging = false
    @State private var link = ""
    @State private var working = false
    @State private var failure: String?
    @State private var favorite = true
    @State private var dropping = false
    @FocusState private var linkFocused: Bool
    @FocusState private var previewFocused: Bool

    private let side: CGFloat = 260
    private var hasContent: Bool { image != nil || animated != nil }
    private var canSend: Bool { hasContent && !working }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Nova figurinha", onClose: { dismiss() })
                .padding(.bottom, 14)
            Divider()
            VStack(spacing: 16) {
                preview
                if image != nil {
                    VStack(spacing: 8) {
                        FramingPicker(fill: $fill)
                        Text(fill ? "Arraste a imagem para escolher o corte" : "A imagem inteira cabe no quadrado")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                sources
                linkField
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .animation(.easeOut(duration: 0.2), value: image != nil)
            Divider()
            HStack {
                HStack(spacing: 8) {
                    Toggle("", isOn: $favorite)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Palette.accent)
                    Text("Salvar nas favoritas")
                        .font(.system(size: 13))
                        .onTapGesture { favorite.toggle() }
                }
                .handCursor()
                Spacer()
                Button("Cancelar") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(PillButtonStyle())
                Button("Enviar figurinha", action: send)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(!canSend)
            }
            .padding(16)
        }
        .frame(width: 460)
        .onAppear { previewFocused = true }
        .onChange(of: fill) {
            offset = .zero
            dragStart = .zero
        }
    }

    private var preview: some View {
        ZStack {
            if hasContent {
                Checkerboard(dark: scheme == .dark)
            } else {
                Palette.accent.opacity(dropping ? 0.14 : 0.06)
            }
            if let animated, let animation = ImageAnimation.load(path: animated.path, maxPixel: 400) {
                AnimatedImage(animation: animation)
                    .padding(18)
                    .id(animated)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if let image {
                staticPreview(image)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if working {
                ProgressView()
            } else {
                emptyState
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Palette.accent.opacity(dropping || previewFocused ? 1 : 0.7), style: StrokeStyle(lineWidth: dropping ? 2.5 : 1.5, dash: [7, 5]))
        )
        .overlay(alignment: .topTrailing) {
            if hasContent && !working {
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.black.opacity(0.65)))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
                .help("Remover imagem")
                .handCursor()
                .padding(10)
                .transition(.opacity)
            }
        }
        .shadow(color: .black.opacity(hasContent ? 0.25 : 0), radius: 12, y: 4)
        .animation(.easeOut(duration: 0.2), value: hasContent)
        .animation(.easeOut(duration: 0.15), value: dropping)
        .focusable()
        .focused($previewFocused)
        .focusEffectDisabled()
        .onPasteCommand(of: [.fileURL, .image, .png, .tiff, .plainText, .url]) { _ in paste() }
        .onTapGesture { previewFocused = true }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping, perform: handleDrop)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "face.smiling.inverse")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Palette.accent)
                .frame(width: 64, height: 64)
                .background(Circle().fill(Palette.accent.opacity(0.15)))
            VStack(spacing: 4) {
                Text("Solte uma imagem ou GIF")
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    Text("ou cole com")
                    Text("⌘V")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.1)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            Text("PNG · JPG · HEIC · WebP · GIF")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func staticPreview(_ image: NSImage) -> some View {
        if fill {
            let drawn = filledSize(image)
            Image(nsImage: image)
                .resizable()
                .frame(width: drawn.width, height: drawn.height)
                .offset(offset)
                .frame(width: side, height: side)
                .clipped()
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            dragging = true
                            offset = clamp(CGSize(width: dragStart.width + value.translation.width, height: dragStart.height + value.translation.height), image)
                        }
                        .onEnded { _ in
                            dragging = false
                            dragStart = offset
                        }
                )
                .moveCursor()
        } else {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .padding(18)
        }
    }

    private func filledSize(_ image: NSImage) -> CGSize {
        let size = image.size
        let scale = max(side / max(size.width, 1), side / max(size.height, 1))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func clamp(_ value: CGSize, _ image: NSImage) -> CGSize {
        let drawn = filledSize(image)
        let maxX = max((drawn.width - side) / 2, 0)
        let maxY = max((drawn.height - side) / 2, 0)
        return CGSize(width: min(max(value.width, -maxX), maxX), height: min(max(value.height, -maxY), maxY))
    }

    private var sources: some View {
        HStack(spacing: 10) {
            SourceButton(title: "Escolher arquivo", icon: "folder.fill", tint: Color(red: 0.31, green: 0.62, blue: 0.91)) {
                AttachmentPicker.choose(types: [.image]) { urls in
                    if let url = urls.first { load(url) }
                }
            }
            SourceButton(title: "Colar", icon: "doc.on.clipboard.fill", tint: Color(red: 0.98, green: 0.55, blue: 0.2)) {
                paste()
            }
            SourceButton(title: "Por link", icon: "link", tint: Color(red: 0.6, green: 0.4, blue: 0.95)) {
                linkFocused = true
            }
        }
    }

    private var linkField: some View {
        HStack(spacing: 8) {
            Image(systemName: "link").foregroundStyle(.secondary)
            TextField("Cole o link de um GIF ou imagem (Giphy, Tenor…)", text: $link)
                .textFieldStyle(.plain)
                .focused($linkFocused)
                .onSubmit(importLink)
            if StickerImport.link(from: link) != nil {
                Button("Usar link", action: importLink)
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(working)
                    .help("Baixa a imagem ou o GIF desse link para virar figurinha")
            } else if !link.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Cole um link que comece com https://")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 8)
            }
        }
        .font(.system(size: 13))
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 38)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(linkFocused ? Palette.accent.opacity(0.7) : Color.primary.opacity(0.08)))
    }

    private func paste() {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let file = urls.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) {
            load(file)
            return
        }
        for type in [NSPasteboard.PasteboardType("com.compuserve.gif"), NSPasteboard.PasteboardType("org.webmproject.webp"), .png, .tiff] {
            if let data = board.data(forType: type) {
                use(data)
                return
            }
        }
        if let text = board.string(forType: .string), StickerImport.link(from: text) != nil {
            link = text.trimmingCharacters(in: .whitespacesAndNewlines)
            importLink()
            return
        }
        failure = "A área de transferência não tem imagem nem link."
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in load(url) }
            }
            return true
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            guard let data else { return }
            Task { @MainActor in use(data) }
        }
        return true
    }

    private func load(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else {
            failure = "Não foi possível abrir esse arquivo."
            return
        }
        use(data)
    }

    private func use(_ data: Data) {
        failure = nil
        offset = .zero
        dragStart = .zero
        if StickerImport.isGIF(data) || StickerImport.isWebP(data) {
            let url = StickerImport.directory.appendingPathComponent("sticker-\(UUID().uuidString).\(StickerImport.isGIF(data) ? "gif" : "webp")")
            guard (try? data.write(to: url)) != nil else {
                failure = "Não foi possível salvar a figurinha."
                return
            }
            withAnimation {
                image = nil
                animated = url
            }
        } else if let picture = NSImage(data: data), picture.isValid, picture.size.width > 0 {
            withAnimation {
                animated = nil
                image = picture
            }
        } else {
            failure = "Não foi possível usar esse arquivo como figurinha."
        }
        previewFocused = true
    }

    private func clear() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            image = nil
            animated = nil
            link = ""
            failure = nil
            fill = false
        }
        previewFocused = true
    }

    private func importLink() {
        guard !working, StickerImport.link(from: link) != nil else { return }
        working = true
        failure = nil
        let text = link
        Task {
            do {
                let data = try await StickerImport.download(text)
                working = false
                use(data)
            } catch {
                working = false
                failure = error.localizedDescription
            }
        }
    }

    private func render(_ image: NSImage) -> URL? {
        let output: CGFloat = 512
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(output), pixelsHigh: Int(output), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        let size = image.size
        let rect: CGRect
        if fill {
            let drawn = filledSize(image)
            let k = output / side
            let width = drawn.width * k
            let height = drawn.height * k
            rect = CGRect(x: (output - width) / 2 + offset.width * k, y: (output - height) / 2 - offset.height * k, width: width, height: height)
        } else {
            let scale = min(output / max(size.width, 1), output / max(size.height, 1))
            let width = size.width * scale
            let height = size.height * scale
            rect = CGRect(x: (output - width) / 2, y: (output - height) / 2, width: width, height: height)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let url = StickerImport.directory.appendingPathComponent("sticker-\(UUID().uuidString).png")
        return (try? data.write(to: url)) == nil ? nil : url
    }

    private func send() {
        let output: URL?
        if let animated {
            output = animated
        } else if let image {
            output = render(image)
        } else {
            output = nil
        }
        guard let output else {
            failure = "Não foi possível gerar a figurinha."
            return
        }
        if favorite { StickerFavorites.toggle(output.path) }
        store.sendAttachments([Attachment(url: output, kind: .sticker)], caption: "", to: chatID)
        dismiss()
    }
}

private struct FramingPicker: View {
    @Binding var fill: Bool

    var body: some View {
        HStack(spacing: 2) {
            option("Imagem inteira", symbol: "rectangle.center.inset.filled", value: false)
            option("Preencher quadrado", symbol: "square.fill", value: true)
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private func option(_ title: String, symbol: String, value: Bool) -> some View {
        let selected = fill == value
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { fill = value }
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(selected ? Color.black : Color.primary)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(Capsule().fill(selected ? Palette.accent : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .handCursor(!selected)
    }
}

private struct SourceButton: View {
    let title: String
    let icon: String
    let tint: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.gradient))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.09 : 0.05))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .handCursor()
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private struct Checkerboard: View {
    let dark: Bool

    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 12
            let light = dark ? Color.white.opacity(0.05) : Color.black.opacity(0.03)
            let base = dark ? Color.white.opacity(0.02) : Color.white
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(base))
            for row in 0..<Int(size.height / cell) + 1 {
                for column in 0..<Int(size.width / cell) + 1 where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)), with: .color(light))
                }
            }
        }
    }
}

private struct HandCursor: ViewModifier {
    let enabled: Bool
    var cursor: NSCursor = .pointingHand
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in update(inside && enabled) }
            .onChange(of: enabled) { if !enabled { update(false) } }
            .onDisappear { update(false) }
    }

    private func update(_ show: Bool) {
        guard show != pushed else { return }
        pushed = show
        if show { cursor.push() } else { NSCursor.pop() }
    }
}

extension View {
    func handCursor(_ enabled: Bool = true) -> some View {
        modifier(HandCursor(enabled: enabled))
    }

    func moveCursor() -> some View {
        modifier(HandCursor(enabled: true, cursor: .openHand))
    }
}
