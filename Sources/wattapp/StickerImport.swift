import AppKit
import Foundation

enum StickerImport {
    enum Failure: LocalizedError {
        case invalidLink
        case notImage

        var errorDescription: String? {
            switch self {
            case .invalidLink: "Link inválido"
            case .notImage: "O link não aponta para uma imagem ou GIF"
            }
        }
    }

    static var directory: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("WattApp")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func link(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    static func fromLink(_ text: String) async throws -> URL {
        try save(try await download(text))
    }

    static func download(_ text: String) async throws -> Data {
        guard let link = link(from: text) else { throw Failure.invalidLink }
        var (data, response) = try await fetch(giphyMedia(link) ?? link)
        if !isImage(data) {
            guard isHTML(data, response),
                  let page = String(data: data, encoding: .utf8),
                  let image = imageURL(inPage: page, base: link) else { throw Failure.notImage }
            (data, response) = try await fetch(giphyMedia(image) ?? image)
        }
        guard isImage(data) else { throw Failure.notImage }
        return data
    }

    @MainActor
    static func fromFile(_ url: URL, fill: Bool = false) -> URL? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if isGIF(data) || isWebP(data) {
            return try? write(data, ext: isGIF(data) ? "gif" : "webp")
        }
        return StickerGrid.renderSticker(from: url, fill: fill)
    }

    private static func save(_ data: Data) throws -> URL {
        if isGIF(data) || isWebP(data) {
            return try write(data, ext: isGIF(data) ? "gif" : "webp")
        }
        guard let image = NSImage(data: data) else { throw Failure.notImage }
        let source = try write(data, ext: "img")
        defer { try? FileManager.default.removeItem(at: source) }
        guard image.isValid, let output = StickerGrid.renderSticker(from: source) else { throw Failure.notImage }
        return output
    }

    private static func write(_ data: Data, ext: String) throws -> URL {
        let output = directory.appendingPathComponent("sticker-\(UUID().uuidString).\(ext)")
        try data.write(to: output)
        return output
    }

    private static func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("image/gif,image/webp,image/*,text/html;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        return try await URLSession.shared.data(for: request)
    }

    static func giphyMedia(_ url: URL) -> URL? {
        guard let host = url.host?.lowercased(), host.hasSuffix("giphy.com") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let id: String?
        if let media = parts.firstIndex(of: "media") {
            id = parts[(media + 1)...].first { !$0.hasPrefix("v1.") }
        } else if let kind = parts.first, ["gifs", "stickers", "clips"].contains(kind), let slug = parts.dropFirst().first {
            id = slug.split(separator: "-").last.map(String.init)
        } else if host.hasPrefix("i.giphy.com"), let file = parts.last {
            id = (file as NSString).deletingPathExtension
        } else {
            id = nil
        }
        guard let id, !id.isEmpty else { return nil }
        return URL(string: "https://media.giphy.com/media/\(id)/giphy.gif")
    }

    static func imageURL(inPage html: String, base: URL) -> URL? {
        let pattern = #"<meta[^>]+(?:property|name)=["'](?:og:image(?::url|:secure_url)?|twitter:image)["'][^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        let candidates = regex.matches(in: html, range: range).compactMap { match -> URL? in
            guard let tag = Range(match.range, in: html).map({ String(html[$0]) }),
                  let content = tag.range(of: #"content=["']([^"']+)["']"#, options: .regularExpression)
            else { return nil }
            let value = tag[content].dropFirst(9).dropLast()
            let decoded = String(value).replacingOccurrences(of: "&amp;", with: "&")
            return URL(string: decoded, relativeTo: base)?.absoluteURL
        }
        return candidates.first { $0.pathExtension.lowercased() == "gif" } ?? candidates.first
    }

    private static func isHTML(_ data: Data, _ response: URLResponse) -> Bool {
        if (response.mimeType ?? "").contains("html") { return true }
        let head = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return head.contains("<html") || head.contains("<!doctype html")
    }

    static func isGIF(_ data: Data) -> Bool {
        data.count > 6 && data.prefix(3) == Data("GIF".utf8)
    }

    static func isWebP(_ data: Data) -> Bool {
        data.count > 12 && data.prefix(4) == Data("RIFF".utf8) && data[8..<12] == Data("WEBP".utf8)
    }

    private static func isImage(_ data: Data) -> Bool {
        isGIF(data) || isWebP(data) || NSImage(data: data)?.isValid == true
    }
}
