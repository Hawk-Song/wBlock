//
//  SavedPagesListSection.swift
//  wBlock
//
//  Row cards and empty state for SingleFile offline HTML page archives inside
//  the Downloads tab.
//

import SwiftUI
import wBlockCoreService

struct SavedPagesEmptyStateCard: View {
    let hasSearchQuery: Bool
    let onImportHTML: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.top, 8)

            Text(hasSearchQuery ? "No Matching Pages" : "No Saved Pages Yet")
                .font(.headline)

            Text(
                hasSearchQuery
                    ? "Try a different search term."
                    : "Open any webpage in Safari, tap the wBlock extension icon, and choose Save Page (SingleFile) to archive a complete offline .html copy."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)

            Button(action: onImportHTML) {
                Label("Import HTML Archive", systemImage: "square.and.arrow.down")
            }
            .primaryActionButtonStyle()
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 20)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
    }
}

struct SavedPageRowCard: View {
    let page: SavedPageItem
    let onOpen: () -> Void
    let onExportPDF: () -> Void
    let onExportImage: () -> Void
    let onExport: () -> Void
    let onShare: () -> Void
    let onOpenOriginalURL: () -> Void
    let onCopyOriginalURL: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Button(action: onOpen) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                        Image(systemName: page.selectionOnly ? "text.quote" : "doc.richtext.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 46, height: 46)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 4) {
                    Button(action: onOpen) {
                        Text(page.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 6) {
                        Text(page.displayHost)
                            .lineLimit(1)
                        Text("·")
                        Text(ByteCountFormatter.string(fromByteCount: page.fileSizeBytes, countStyle: .file))
                        if page.resourceCount > 0 {
                            Text("·")
                            Text("\(page.resourceCount) assets")
                        }
                        if page.selectionOnly {
                            Text("Selection")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(page.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 4)

                Menu {
                    Button(action: onOpen) {
                        Label("Read Offline", systemImage: "doc.text.magnifyingglass")
                    }
                    Button(action: onExportPDF) {
                        Label("Export as PDF…", systemImage: "doc.richtext")
                    }
                    Button(action: onExportImage) {
                        Label("Export as Image…", systemImage: "photo")
                    }
                    Divider()
                    Button(action: onExport) {
                        #if os(macOS)
                        Label("Save HTML Copy…", systemImage: "square.and.arrow.down")
                        #else
                        Label("Save to Files", systemImage: "folder")
                        #endif
                    }
                    Button(action: onShare) {
                        Label("Share HTML", systemImage: "square.and.arrow.up")
                    }
                    if !page.sourceURL.isEmpty {
                        Divider()
                        Button(action: onOpenOriginalURL) {
                            Label("Open Original URL", systemImage: "safari")
                        }
                        Button(action: onCopyOriginalURL) {
                            Label("Copy Original URL", systemImage: "doc.on.doc")
                        }
                    }
                    Divider()
                    Button(action: onRename) {
                        Label("Rename", systemImage: "pencil")
                    }
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
            }

            HStack(spacing: 8) {
                Button(action: onOpen) {
                    Label("Read Offline", systemImage: "book")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(action: onExportPDF) {
                    Label("PDF", systemImage: "doc.richtext")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: onExportImage) {
                    Label("Image", systemImage: "photo")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
        }
        .padding(14)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
    }
}
