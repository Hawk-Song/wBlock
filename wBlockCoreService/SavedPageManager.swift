//
//  SavedPageManager.swift
//  wBlockCoreService
//
//  Main-actor ObservableObject managing SingleFile offline HTML page archives.
//

import Combine
import Foundation

@MainActor
public final class SavedPageManager: ObservableObject {
    public static let shared = SavedPageManager()

    @Published public private(set) var pages: [SavedPageItem] = []

    private let containerURL: URL?

    public init(containerURL: URL? = nil) {
        self.containerURL = containerURL
        self.pages = SavedPageStorage.loadIndex(containerURL: containerURL)
    }

    public var totalStorageBytes: Int64 {
        pages.reduce(0) { $0 + $1.fileSizeBytes }
    }

    public func reloadFromDisk() {
        let latest = SavedPageStorage.loadIndex(containerURL: containerURL)
        if latest != pages {
            pages = latest
        }
    }

    public func page(withID id: UUID) -> SavedPageItem? {
        if let existing = pages.first(where: { $0.id == id }) {
            return existing
        }
        reloadFromDisk()
        return pages.first(where: { $0.id == id })
    }

    public func fileURL(for page: SavedPageItem) -> URL? {
        SavedPageStorage.fileURL(for: page, containerURL: containerURL)
    }

    @discardableResult
    public func importHTMLFile(from url: URL, title: String? = nil, sourceURL: String? = nil) throws -> SavedPageItem {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let size = (attrs?[.size] as? NSNumber)?.int64Value, size > SavedPageStorage.maxArchiveBytes {
            throw SavedPageStorageError.payloadTooLarge
        }
        let data = try Data(contentsOf: url)
        let item = try SavedPageStorage.saveArchiveData(
            data,
            title: title,
            sourceURL: sourceURL,
            fileName: url.lastPathComponent,
            containerURL: containerURL
        )
        pages = SavedPageStorage.loadIndex(containerURL: containerURL)
        return item
    }

    @discardableResult
    public func saveHandoff(_ handoff: SavedPagePasteboardHandoff) throws -> SavedPageItem {
        if let existing = page(withID: handoff.pageID) {
            return existing
        }
        let htmlData = try handoff.decodedHTMLData()
        let item = try SavedPageStorage.saveArchiveData(
            htmlData,
            id: handoff.pageID,
            title: handoff.title,
            sourceURL: handoff.sourceURL,
            sourceHost: handoff.sourceHost,
            fileName: handoff.fileName,
            resourceCount: handoff.resourceCount,
            selectionOnly: handoff.selectionOnly,
            viewportWidth: handoff.viewportWidth,
            savedAt: handoff.savedAt,
            containerURL: containerURL
        )
        pages = SavedPageStorage.loadIndex(containerURL: containerURL)
        return item
    }

    public func rename(id: UUID, newTitle: String) {
        pages = SavedPageStorage.rename(id: id, newTitle: newTitle, containerURL: containerURL)
    }

    public func delete(id: UUID) {
        pages = SavedPageStorage.delete(id: id, containerURL: containerURL)
    }

    public func deleteAll() {
        SavedPageStorage.deleteAll(containerURL: containerURL)
        pages = []
    }
}
