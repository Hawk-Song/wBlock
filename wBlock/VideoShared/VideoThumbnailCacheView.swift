//
//  VideoThumbnailCacheView.swift
//  wBlock
//
//  Bounded in-memory CGImage thumbnail cache (NSCache) and thumbnail view for
//  downloaded videos, avoiding redundant AVAssetImageGenerator decoding on scroll (MEM-03).
//

import AVFoundation
import CoreGraphics
import CoreMedia
import SwiftUI

internal final class VideoThumbnailCache: @unchecked Sendable {
    static let shared = VideoThumbnailCache()

    private let cache: NSCache<NSURL, CGImage> = {
        let c = NSCache<NSURL, CGImage>()
        c.countLimit = 64
        c.totalCostLimit = 12 * 1024 * 1024 // ~12 MB cap
        return c
    }()

    func image(for url: URL) -> CGImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: CGImage, for url: URL) {
        let cost = max(1, image.bytesPerRow * image.height)
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }
}

internal struct VideoThumbnailView: View {
    let posterURL: String?
    let localVideoURL: URL?
    let badgeText: String?
    var showPlayOverlay: Bool = false
    let width: CGFloat
    let height: CGFloat

    @State private var localThumbnail: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.09))

            if let localThumbnail {
                Image(decorative: localThumbnail, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else if let posterURL, let url = URL(string: posterURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        placeholderIcon
                    }
                }
            } else {
                placeholderIcon
            }

            if showPlayOverlay {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            }

            if let badgeText, !badgeText.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(badgeText)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(4)
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: localVideoURL) {
            guard localThumbnail == nil, let localVideoURL else { return }
            if let cached = VideoThumbnailCache.shared.image(for: localVideoURL) {
                localThumbnail = cached
                return
            }
            if let generated = await Self.generateThumbnail(for: localVideoURL) {
                VideoThumbnailCache.shared.store(generated, for: localVideoURL)
                localThumbnail = generated
            }
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: "film")
            .font(.title3)
            .foregroundStyle(.secondary)
    }

    private static func generateThumbnail(for fileURL: URL) async -> CGImage? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: fileURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            let preferredTime = CMTime(seconds: 1, preferredTimescale: 600)

            if #available(iOS 16.0, macOS 13.0, *) {
                if let image = try? await generator.image(at: preferredTime).image {
                    return image
                }
                return try? await generator.image(at: .zero).image
            } else {
                if let image = try? generator.copyCGImage(at: preferredTime, actualTime: nil) {
                    return image
                }
                return try? generator.copyCGImage(at: .zero, actualTime: nil)
            }
        }.value
    }
}
