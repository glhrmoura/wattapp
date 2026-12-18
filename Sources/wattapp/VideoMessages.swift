import SwiftUI
import AppKit
import AVFoundation
import AVKit

@MainActor
enum VideoThumbnails {
    private static let cache = NSCache<NSString, NSImage>()

    static func cached(_ path: String) -> NSImage? {
        if path.hasSuffix(".jpg") { return ImageCache.shared.image(at: path) }
        if let image = cache.object(forKey: path as NSString) { return image }
        let sibling = (path as NSString).deletingPathExtension + "-thumb.jpg"
        if FileManager.default.fileExists(atPath: sibling) { return ImageCache.shared.image(at: sibling) }
        return nil
    }

    static func load(_ path: String) async -> NSImage? {
        if let image = cached(path) { return image }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

struct VideoThumbnail: View {
    let path: String?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.black.opacity(0.35)
            }
        }
        .task(id: path) {
            guard let path else { return }
            image = VideoThumbnails.cached(path)
            if image == nil { image = await VideoThumbnails.load(path) }
        }
    }
}

struct VideoPlayback: View {
    let path: String
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            let player = AVPlayer(url: URL(fileURLWithPath: path))
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

struct MediaDownloadBadge: View {
    let downloading: Bool
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.5))
            if downloading {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            } else {
                Image(systemName: "arrow.down")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}
