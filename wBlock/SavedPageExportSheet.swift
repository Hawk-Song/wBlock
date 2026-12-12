//
//  SavedPageExportSheet.swift
//  wBlock
//
//  Native offline PDF & full-page long screenshot exporter and live preview sheet
//  for SingleFile archives. Renders vector PDFs (Continuous / A4 / US Letter) and
//  Retina PNG / JPEG long images using Apple's WebKit + PDFKit + CoreGraphics
//  frameworks with zero third-party dependencies.
//

import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService

#if os(iOS)
import Photos
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct PageExportSheetRequest: Identifiable, Equatable {
    let id = UUID()
    let page: SavedPageItem
    let initialFormat: PageExportFormat

    static func == (lhs: PageExportSheetRequest, rhs: PageExportSheetRequest) -> Bool {
        lhs.id == rhs.id && lhs.page.id == rhs.page.id && lhs.initialFormat == rhs.initialFormat
    }
}

struct SavedPageExportSheet: View {
    let page: SavedPageItem
    let fileURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var options: PageExportOptions
    @State private var isRendering = false
    @State private var renderError: String?
    @State private var exportResult: PageExportResult?
    @State private var previewRevision = UUID()
    @State private var cachedContinuousPDF: CachedContinuousPDF?
    @State private var renderTask: Task<Void, Never>?
    @State private var tempExportDirectory: URL?

    @State private var feedbackTitle = ""
    @State private var feedbackMessage: String?

    #if os(iOS)
    @State private var previewUIImage: UIImage?
    @State private var filePickerURL: IdentifiablePageExportURL?
    @State private var sharePickerURL: IdentifiablePageExportURL?
    #elseif os(macOS)
    @State private var previewNSImage: NSImage?
    #endif

    init(page: SavedPageItem, fileURL: URL, initialFormat: PageExportFormat = .pdf) {
        self.page = page
        self.fileURL = fileURL
        _options = State(initialValue: PageExportOptions(format: initialFormat))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            controlsBar
            Divider()
            previewStage
            Divider()
            footerActionBar
        }
        #if os(macOS)
        .frame(minWidth: 680, idealWidth: 880, minHeight: 560, idealHeight: 720)
        #endif
        .onAppear {
            startRender()
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            cleanupTempExportDirectory()
        }
        .onChangeCompat(of: options) { _, _ in
            startRender()
        }
        #if os(iOS)
        .sheet(item: $filePickerURL) { item in
            PageExportDocumentPicker(fileURL: item.url)
        }
        .sheet(item: $sharePickerURL) { item in
            PageExportShareSheet(activityItems: [item.url])
        }
        #endif
        .alert(feedbackTitle, isPresented: Binding(
            get: { feedbackMessage != nil },
            set: { if !$0 { feedbackMessage = nil } }
        )) {
            Button("OK", role: .cancel) { feedbackMessage = nil }
        } message: {
            Text(feedbackMessage ?? "")
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(page.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            SheetDoneButton {
                dismiss()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerSubtitle: String {
        guard let result = exportResult else {
            return page.displayHost
        }
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(result.data.count), countStyle: .file)
        if result.format == .pdf {
            if result.pageCount > 1 {
                return "\(page.displayHost) · PDF · \(result.pageCount) \(String(localized: "pages")) · \(sizeText)"
            }
            return "\(page.displayHost) · PDF · \(sizeText)"
        }
        if let px = result.pixelSize {
            let dims = "\(Int(px.width))×\(Int(px.height)) px"
            return "\(page.displayHost) · \(result.format.fileExtension.uppercased()) · \(dims) · \(sizeText)"
        }
        return "\(page.displayHost) · \(result.format.fileExtension.uppercased()) · \(sizeText)"
    }

    // MARK: - Controls

    private var controlsBar: some View {
        VStack(spacing: 10) {
            Picker("Format", selection: $options.format) {
                Text("PDF").tag(PageExportFormat.pdf)
                Text("PNG").tag(PageExportFormat.png)
                Text("JPEG").tag(PageExportFormat.jpeg)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if options.format == .pdf {
                        HStack(spacing: 6) {
                            Text("Layout")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Layout", selection: $options.pdfLayout) {
                                Text("Full Page").tag(PDFPageLayout.continuous)
                                Text("A4").tag(PDFPageLayout.a4)
                                Text("Letter").tag(PDFPageLayout.letter)
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .controlSize(.small)
                        }
                    }

                    HStack(spacing: 6) {
                        Text("Width")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Width", selection: $options.widthPreset) {
                            Text("Auto").tag(PageRenderWidth.original)
                            Text("Mobile (390pt)").tag(PageRenderWidth.mobile)
                            Text("Tablet (768pt)").tag(PageRenderWidth.tablet)
                            Text("Desktop (1024pt)").tag(PageRenderWidth.desktop)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    Toggle("Clean Floating Bars", isOn: $options.hideFixedElements)
                        .font(.caption)
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Preview Stage

    @ViewBuilder
    private var previewStage: some View {
        ZStack {
            Color.groupFill.opacity(0.5)

            if let error = renderError, !isRendering {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                    Button("Retry") {
                        cachedContinuousPDF = nil
                        startRender()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(24)
            } else if let result = exportResult {
                if result.format == .pdf {
                    PDFKitPreviewView(data: result.data, revision: previewRevision)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    imagePreviewScrollView
                }
            }

            if isRendering {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(options.format == .pdf ? "Rendering Vector PDF…" : "Rendering Full-Page Image…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var imagePreviewScrollView: some View {
        ScrollView {
            VStack(spacing: 12) {
                #if os(iOS)
                if let uiImage = previewUIImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
                }
                #elseif os(macOS)
                if let nsImage = previewNSImage {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
                }
                #endif
            }
            .padding(16)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Footer Actions

    private var footerActionBar: some View {
        HStack(spacing: 10) {
            Button {
                saveToFilesAction()
            } label: {
                #if os(macOS)
                Label("Save As…", systemImage: "square.and.arrow.down")
                #else
                Label("Save to Files", systemImage: "folder")
                #endif
            }
            .buttonStyle(.borderedProminent)
            .disabled(exportResult == nil || isRendering)

            #if os(iOS)
            if options.format.isImage {
                Button {
                    saveToPhotosAction()
                } label: {
                    Label("Save to Photos", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.bordered)
                .disabled(exportResult == nil || isRendering)
            }
            #endif

            Spacer()

            Button {
                shareAction()
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
            .disabled(exportResult == nil || isRendering)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Rendering Pipeline

    private func startRender() {
        renderTask?.cancel()
        isRendering = true
        renderError = nil

        let currentOptions = options
        let currentCache = cachedContinuousPDF
        let targetPage = page
        let targetFileURL = fileURL

        renderTask = Task { @MainActor in
            do {
                let output = try await PageSnapshotRenderer.exportPage(
                    page: targetPage,
                    htmlFileURL: targetFileURL,
                    options: currentOptions,
                    cachedContinuousPDF: currentCache
                )
                guard !Task.isCancelled else { return }

                cachedContinuousPDF = output.cached
                exportResult = output.result
                previewRevision = UUID()
                updateDecodedPreviewImage(for: output.result)
                isRendering = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                renderError = error.localizedDescription
                isRendering = false
            }
        }
    }

    private func updateDecodedPreviewImage(for result: PageExportResult) {
        guard result.format.isImage else {
            #if os(iOS)
            previewUIImage = nil
            #elseif os(macOS)
            previewNSImage = nil
            #endif
            return
        }
        #if os(iOS)
        previewUIImage = UIImage(data: result.data)
        #elseif os(macOS)
        previewNSImage = NSImage(data: result.data)
        #endif
    }

    // MARK: - Export Actions

    private func writeTempExportFile(for result: PageExportResult) throws -> URL {
        cleanupTempExportDirectory()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-page-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(result.suggestedFileName)
        try result.data.write(to: target, options: .atomic)
        tempExportDirectory = dir
        return target
    }

    private func cleanupTempExportDirectory() {
        if let dir = tempExportDirectory {
            try? FileManager.default.removeItem(at: dir)
            tempExportDirectory = nil
        }
    }

    private func saveToFilesAction() {
        guard let result = exportResult else { return }
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = result.suggestedFileName
        panel.allowedContentTypes = [result.format.utType]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            let payload = result.data
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try payload.write(to: destination, options: .atomic)
                    }.value
                    feedbackTitle = String(localized: "Exported")
                    feedbackMessage = destination.lastPathComponent
                } catch {
                    feedbackTitle = String(localized: "Export Failed")
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        #elseif os(iOS)
        do {
            let tempURL = try writeTempExportFile(for: result)
            filePickerURL = IdentifiablePageExportURL(url: tempURL)
        } catch {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = error.localizedDescription
        }
        #endif
    }

    private func shareAction() {
        guard let result = exportResult else { return }
        do {
            let tempURL = try writeTempExportFile(for: result)
            #if os(iOS)
            sharePickerURL = IdentifiablePageExportURL(url: tempURL)
            #elseif os(macOS)
            if let contentView = NSApp.keyWindow?.contentView {
                let picker = NSSharingServicePicker(items: [tempURL])
                let rect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
                picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
            }
            #endif
        } catch {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = error.localizedDescription
        }
    }

    #if os(iOS)
    private func saveToPhotosAction() {
        guard let result = exportResult, result.format.isImage else { return }
        let imageData = result.data
        Task { @MainActor in
            let outcome = await Self.performSaveImageToPhotos(imageData: imageData)
            feedbackTitle = outcome.title
            feedbackMessage = outcome.message
        }
    }

    private nonisolated static func performSaveImageToPhotos(imageData: Data) async -> (title: String, message: String) {
        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { authStatus in
                continuation.resume(returning: authStatus)
            }
        }
        guard status == .authorized || status == .limited else {
            return (
                String(localized: "Photos Access Needed"),
                String(localized: "Allow wBlock to add images to Photos in Settings.")
            )
        }

        let outcome: (Bool, String?) = await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: imageData, options: nil)
            }) { success, error in
                continuation.resume(returning: (success, error?.localizedDescription))
            }
        }

        if outcome.0 {
            return (
                String(localized: "Saved to Photos"),
                String(localized: "The page image has been saved to your Photos library.")
            )
        }
        return (
            String(localized: "Save Failed"),
            outcome.1 ?? String(localized: "Could not save this image to Photos.")
        )
    }
    #endif
}

// MARK: - Native PDFKit Preview

#if os(iOS)
private struct PDFKitPreviewView: UIViewRepresentable {
    let data: Data
    let revision: UUID

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        view.document = PDFDocument(data: data)
        context.coordinator.lastRevision = revision
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        guard context.coordinator.lastRevision != revision else { return }
        context.coordinator.lastRevision = revision
        uiView.document = PDFDocument(data: data)
    }

    final class Coordinator {
        var lastRevision: UUID?
    }
}

private struct IdentifiablePageExportURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct PageExportDocumentPicker: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

private struct PageExportShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#elseif os(macOS)
private struct PDFKitPreviewView: NSViewRepresentable {
    let data: Data
    let revision: UUID

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        view.document = PDFDocument(data: data)
        context.coordinator.lastRevision = revision
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        guard context.coordinator.lastRevision != revision else { return }
        context.coordinator.lastRevision = revision
        nsView.document = PDFDocument(data: data)
    }

    final class Coordinator {
        var lastRevision: UUID?
    }
}
#endif
