//
//  VideoDownloadRowViews.swift
//  wBlock
//
//  Row cards and compact metadata components for the Video Downloads tab.
//

import SwiftUI
import wBlockCoreService

// MARK: - Folder Chip

internal struct FolderChip: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08),
                            in: Capsule()
                        )
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isSelected ? Color.accentColor : Color.groupFill,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Queue Row

internal struct VideoQueueRowCard: View {
    let item: VideoDownloadItem
    let folderName: String
    let folders: [VideoFolder]
    let onPause: () -> Void
    let onResume: () -> Void
    let onRetry: () -> Void
    let onMoveToFolder: (UUID) -> Void
    let onRename: () -> Void
    let onCopySourceURL: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VideoThumbnailView(
                    posterURL: item.posterURL,
                    localVideoURL: nil,
                    badgeText: item.resolvedStreamKind == .dash ? "DASH" : (item.resolvedStreamKind == .hls ? "HLS" : item.fileExtension.uppercased()),
                    width: 72,
                    height: 48
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.headline)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if let host = item.sourceHost, !host.isEmpty {
                            Text(host)
                                .lineLimit(1)
                        }
                        if let quality = item.qualityLabel, !quality.isEmpty {
                            Text("·")
                            Text(quality)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    primaryStateButton
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete")
                }
            }

            ProgressView(value: min(max(item.progress, 0), 1))
                .tint(item.status == .failed ? .red : .accentColor)

            HStack(spacing: 8) {
                if item.status == .processing {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(item.status == .failed ? .red : .secondary)
                    .lineLimit(2)

                Spacer()

                if item.status == .downloading || item.status == .paused {
                    Text("\(Int((min(max(item.progress, 0), 1) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
        .contextMenu {
            queueContextMenuItems
        }
    }

    @ViewBuilder
    private var primaryStateButton: some View {
        switch item.status {
        case .downloading, .pending:
            Button(action: onPause) {
                Image(systemName: "pause.fill")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Pause")
        case .paused:
            Button(action: onResume) {
                Image(systemName: "play.fill")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Resume")
        case .failed:
            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.orange.opacity(0.18), in: Circle())
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry")
        case .processing, .completed:
            EmptyView()
        @unknown default:
            EmptyView()
        }
    }

    private var statusSummary: String {
        switch item.status {
        case .pending:
            return String(localized: "Waiting…")
        case .downloading:
            var parts: [String] = []
            if !item.speedText.isEmpty {
                parts.append(item.speedText)
            }
            if item.downloadedBytes > 0 {
                let down = ByteCountFormatter.string(fromByteCount: item.downloadedBytes, countStyle: .file)
                if let total = item.totalBytes, total > 0 {
                    let tot = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    parts.append("\(down) / \(tot)")
                } else {
                    parts.append(down)
                }
            }
            return parts.isEmpty ? String(localized: "Downloading…") : parts.joined(separator: " · ")
        case .paused:
            return String(localized: "Paused")
        case .processing:
            return String(localized: "Packaging MP4…")
        case .failed:
            return item.errorMessage ?? String(localized: "Download failed")
        case .completed:
            return String(localized: "Completed")
        @unknown default:
            return ""
        }
    }

    @ViewBuilder
    private var queueContextMenuItems: some View {
        switch item.status {
        case .downloading, .pending:
            Button(action: onPause) { Label("Pause", systemImage: "pause.fill") }
        case .paused:
            Button(action: onResume) { Label("Resume", systemImage: "play.fill") }
        case .failed:
            Button(action: onRetry) { Label("Retry", systemImage: "arrow.clockwise") }
        case .processing, .completed:
            EmptyView()
        @unknown default:
            EmptyView()
        }

        Menu("Move to Folder") {
            ForEach(folders) { folder in
                Button {
                    onMoveToFolder(folder.id)
                } label: {
                    HStack {
                        Text(folder.isDefault ? String(localized: "Downloads") : folder.name)
                        if folder.id == item.folderID { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Button(action: onRename) { Label("Rename", systemImage: "pencil") }
        Button(action: onCopySourceURL) { Label("Copy Source URL", systemImage: "doc.on.doc") }
        Divider()
        Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
    }
}

// MARK: - Library Row

internal struct VideoLibraryRowCard: View {
    let item: VideoDownloadItem
    let fileURL: URL
    let folderName: String
    let showFolderBadge: Bool
    let folders: [VideoFolder]
    let onPlay: () -> Void
    let onExportToFiles: () -> Void
    let onRevealOrSavePhotos: () -> Void
    let onShare: () -> Void
    let onMoveToFolder: (UUID) -> Void
    let onRename: () -> Void
    let onCopySourceURL: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    VideoThumbnailView(
                        posterURL: item.posterURL,
                        localVideoURL: fileURL,
                        badgeText: formattedDuration(item.durationSeconds),
                        showPlayOverlay: true,
                        width: 108,
                        height: 62
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            if let host = item.sourceHost, !host.isEmpty {
                                Text(host).lineLimit(1)
                            }
                            if item.fileSizeBytes > 0 {
                                if let host = item.sourceHost, !host.isEmpty { Text("·") }
                                Text(ByteCountFormatter.string(fromByteCount: item.fileSizeBytes, countStyle: .file))
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            if let quality = item.qualityLabel, !quality.isEmpty {
                                MetadataPill(text: quality)
                            }
                            MetadataPill(text: formatPillText)
                            if item.subtitleFileName != nil {
                                MetadataPill(text: "CC")
                            }
                            if showFolderBadge {
                                MetadataPill(text: folderName == "Downloads" ? String(localized: "Downloads") : folderName)
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                libraryMenuItems
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More Actions")
        }
        .padding(12)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
        .contextMenu {
            libraryMenuItems
        }
    }

    @ViewBuilder
    private var libraryMenuItems: some View {
        Button(action: onPlay) { Label("Play", systemImage: "play.fill") }
        Divider()
        Button(action: onExportToFiles) { Label("Save to Files", systemImage: "folder") }

        #if os(macOS)
        Button(action: onRevealOrSavePhotos) {
            Label("Reveal in Finder", systemImage: "arrow.up.forward.square")
        }
        if #available(macOS 13.0, *) {
            ShareLink(item: fileURL) { Label("Share", systemImage: "square.and.arrow.up") }
        } else {
            Button(action: onShare) { Label("Share", systemImage: "square.and.arrow.up") }
        }
        #elseif os(iOS)
        Button(action: onRevealOrSavePhotos) {
            Label("Save to Photos", systemImage: "photo.on.rectangle.angled")
        }
        Button(action: onShare) { Label("Share", systemImage: "square.and.arrow.up") }
        #endif

        Divider()

        Menu("Move to Folder") {
            ForEach(folders) { folder in
                Button {
                    onMoveToFolder(folder.id)
                } label: {
                    HStack {
                        Text(folder.isDefault ? String(localized: "Downloads") : folder.name)
                        if folder.id == item.folderID { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Button(action: onRename) { Label("Rename", systemImage: "pencil") }
        Button(action: onCopySourceURL) { Label("Copy Source URL", systemImage: "doc.on.doc") }
        Divider()
        Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
    }

    private var formatPillText: String {
        switch item.resolvedStreamKind {
        case .hls: return "HLS → MP4"
        case .dash: return "DASH → MP4"
        case .progressive: return item.fileExtension.uppercased()
        @unknown default: return item.fileExtension.uppercased()
        }
    }

    private func formattedDuration(_ seconds: Double) -> String? {
        guard seconds.isFinite && seconds >= 1 else { return nil }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

internal struct MetadataPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}
