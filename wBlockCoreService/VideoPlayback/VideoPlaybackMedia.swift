//
//  VideoPlaybackMedia.swift
//  wBlockCoreService
//
//  Self-contained playback domain model and rate formatting utilities.
//  Zero dependencies on video sniffing or video downloading modules.
//

import Foundation

public struct VideoPlaybackMedia: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let videoURL: URL
    public let subtitleURL: URL?
    public let initialPlaybackRate: Float

    public init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        videoURL: URL,
        subtitleURL: URL? = nil,
        initialPlaybackRate: Float = 1.0
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.videoURL = videoURL
        self.subtitleURL = subtitleURL
        self.initialPlaybackRate = VideoPlaybackRatePolicy.clamped(initialPlaybackRate)
    }

    public var isLocalFile: Bool {
        videoURL.isFileURL
    }
}

public enum VideoPlaybackRatePolicy {
    public static let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    public static let minRate: Float = 0.25
    public static let maxRate: Float = 4.0

    public static func clamped(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1.0 }
        return min(max(rate, minRate), maxRate)
    }

    public static func formatted(_ rate: Float) -> String {
        let safe = clamped(rate)
        if safe == floor(safe) {
            return "\(Int(safe))×"
        }
        return String(format: "%.3g×", safe)
    }
}
