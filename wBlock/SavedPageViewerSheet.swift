//
//  SavedPageViewerSheet.swift
//  wBlock
//
//  Offline WKWebView reader for SingleFile HTML archives. Uses a non-persistent
//  data store, disables script execution, and blocks remote subresource or
//  navigation requests so archived pages stay strictly offline.
//

import SwiftUI
import WebKit
import wBlockCoreService

struct SavedPageViewerSheet: View {
    let page: SavedPageItem
    let fileURL: URL
    let onExport: () -> Void
    let onShare: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var isLoading = true
    @State private var pendingExternalURL: URL?
    @State private var showingExportSheet = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ZStack {
                OfflineSavedPageWebView(
                    fileURL: fileURL,
                    isLoading: $isLoading,
                    onOpenExternalURL: { url in
                        pendingExternalURL = url
                    }
                )
                if isLoading {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 680, idealWidth: 920, minHeight: 500, idealHeight: 680)
        #endif
        .sheet(isPresented: $showingExportSheet) {
            SavedPageExportSheet(page: page, fileURL: fileURL, initialFormat: .pdf)
        }
        .alert("Open External Link?", isPresented: Binding(
            get: { pendingExternalURL != nil },
            set: { if !$0 { pendingExternalURL = nil } }
        ), presenting: pendingExternalURL) { url in
            Button("Cancel", role: .cancel) { pendingExternalURL = nil }
            Button("Open in Safari") {
                openURL(url)
                pendingExternalURL = nil
            }
        } message: { url in
            Text(url.absoluteString)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(page.title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(page.displayHost)
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: page.fileSizeBytes, countStyle: .file))
                    Text("·")
                    Text("Offline")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()

            if let sourceURL = VideoDownloadURLValidator.validatedHTTPURL(from: page.sourceURL) {
                Button {
                    openURL(sourceURL)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.plain)
                .help("Open Original URL")
                .accessibilityLabel("Open Original URL")
            }

            Button {
                showingExportSheet = true
            } label: {
                Image(systemName: "doc.viewfinder")
            }
            .buttonStyle(.plain)
            .help("Export PDF / Image")
            .accessibilityLabel("Export PDF / Image")

            Button(action: onExport) {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.plain)
            .help("Export HTML")
            .accessibilityLabel("Export HTML")

            Button(action: onShare) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .help("Share")
            .accessibilityLabel("Share")

            SheetDoneButton {
                dismiss()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

#if os(iOS)
private struct OfflineSavedPageWebView: UIViewRepresentable {
    let fileURL: URL
    @Binding var isLoading: Bool
    let onOpenExternalURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL, isLoading: $isLoading, onOpenExternalURL: onOpenExternalURL)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = Self.makeConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.loadFileURL(fileURL, allowingReadAccessTo: fileURL)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    private static func makeConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        return config
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let allowedFileURL: URL
        @Binding var isLoading: Bool
        let onOpenExternalURL: (URL) -> Void

        init(fileURL: URL, isLoading: Binding<Bool>, onOpenExternalURL: @escaping (URL) -> Void) {
            self.allowedFileURL = fileURL.standardizedFileURL
            self._isLoading = isLoading
            self.onOpenExternalURL = onOpenExternalURL
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let targetURL = navigationAction.request.url else { return .cancel }
            if targetURL.isFileURL && targetURL.standardizedFileURL == allowedFileURL {
                return .allow
            }
            let scheme = targetURL.scheme?.lowercased() ?? ""
            if scheme == "about" || scheme == "data" || scheme == "blob" {
                return .allow
            }
            if navigationAction.navigationType == .linkActivated,
               scheme == "http" || scheme == "https" {
                onOpenExternalURL(targetURL)
            }
            return .cancel
        }
    }
}
#elseif os(macOS)
private struct OfflineSavedPageWebView: NSViewRepresentable {
    let fileURL: URL
    @Binding var isLoading: Bool
    let onOpenExternalURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL, isLoading: $isLoading, onOpenExternalURL: onOpenExternalURL)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.loadFileURL(fileURL, allowingReadAccessTo: fileURL)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let allowedFileURL: URL
        @Binding var isLoading: Bool
        let onOpenExternalURL: (URL) -> Void

        init(fileURL: URL, isLoading: Binding<Bool>, onOpenExternalURL: @escaping (URL) -> Void) {
            self.allowedFileURL = fileURL.standardizedFileURL
            self._isLoading = isLoading
            self.onOpenExternalURL = onOpenExternalURL
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let targetURL = navigationAction.request.url else { return .cancel }
            if targetURL.isFileURL && targetURL.standardizedFileURL == allowedFileURL {
                return .allow
            }
            let scheme = targetURL.scheme?.lowercased() ?? ""
            if scheme == "about" || scheme == "data" || scheme == "blob" {
                return .allow
            }
            if navigationAction.navigationType == .linkActivated,
               scheme == "http" || scheme == "https" {
                onOpenExternalURL(targetURL)
            }
            return .cancel
        }
    }
}
#endif
