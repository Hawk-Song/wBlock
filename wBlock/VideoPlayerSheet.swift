//
//  VideoPlayerSheet.swift
//  wBlock
//
//  Built-in native AVKit video player sheet with playback speed controls.
//

import AVFoundation
import AVKit
import SwiftUI
import wBlockCoreService

struct VideoPlayerSheet: View {
    let item: VideoDownloadItem
    let fileURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var playbackRate: Float = 1.0

    private static let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ZStack {
                        Color.black
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 820, minHeight: 440, idealHeight: 540)
        #endif
        .onAppear {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            let avPlayer = AVPlayer(url: fileURL)
            player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                if let host = item.sourceHost, !host.isEmpty {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Menu {
                ForEach(Self.availableRates, id: \.self) { rate in
                    Button {
                        playbackRate = rate
                        player?.rate = rate
                    } label: {
                        HStack {
                            Text(formattedRate(rate))
                            if abs(playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(formattedRate(playbackRate))
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.groupFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback Speed")

            SheetDoneButton {
                dismiss()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func formattedRate(_ rate: Float) -> String {
        if rate == floor(rate) {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
    }
}
