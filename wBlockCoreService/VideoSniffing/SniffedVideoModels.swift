//
//  SniffedVideoModels.swift
//  wBlockCoreService
//
//  Pure domain models and error types produced by the VideoSniffing domain.
//  Zero dependencies on video downloading or video playback.
//

import Foundation

public struct SniffedVideoQuality: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(label)|\(downloadURL)|\(audioURL ?? "")" }
    public let label: String
    public let downloadURL: String
    public let audioURL: String?
    public let format: String

    public init(label: String, downloadURL: String, audioURL: String? = nil, format: String = "MP4") {
        self.label = label
        self.downloadURL = downloadURL
        self.audioURL = audioURL
        self.format = format
    }
}

public struct SniffedWebVideo: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let downloadURL: String
    public let audioURL: String?
    public let posterURL: String?
    public let format: String
    public let host: String?
    public let pageURL: String?
    public let referer: String?
    public let userAgent: String?
    public let cookieHeader: String?
    public let qualityList: [SniffedVideoQuality]

    public init(
        id: String,
        title: String,
        downloadURL: String,
        audioURL: String? = nil,
        posterURL: String? = nil,
        format: String = "MP4",
        host: String? = nil,
        pageURL: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil,
        qualityList: [SniffedVideoQuality] = []
    ) {
        self.id = id
        self.title = title
        self.downloadURL = downloadURL
        self.audioURL = audioURL
        self.posterURL = posterURL
        self.format = format
        self.host = host
        self.pageURL = pageURL
        self.referer = referer
        self.userAgent = userAgent
        self.cookieHeader = cookieHeader
        self.qualityList = qualityList
    }
}

public enum WebPageVideoParserError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case noVideosFound
    case navigationFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "Please enter a valid http or https URL.")
        case .noVideosFound:
            return String(localized: "No downloadable videos were detected on this page.")
        case .navigationFailed(let reason):
            return reason
        case .cancelled:
            return String(localized: "Parsing was cancelled.")
        }
    }
}

internal enum WebPageVideoParserScripts {
    static let bridgeScriptSource = """
    (function() {
      'use strict';
      if (window.__wblockParserBridgeInstalled) return;
      window.__wblockParserBridgeInstalled = true;
      window.addEventListener('message', function(event) {
        try {
          if (!event || !event.data || event.data.__wblockVideoSniffer !== true) return;
          if (event.data.type !== 'videos') return;
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.wblockVideoParser) {
            window.webkit.messageHandlers.wblockVideoParser.postMessage({
              videos: Array.isArray(event.data.videos) ? event.data.videos : [],
              pageUrl: event.data.pageUrl || window.location.href,
              pageTitle: event.data.pageTitle || document.title || ''
            });
          }
        } catch (_) {}
      });
    })();
    """

    static let fallbackSnifferScript = """
    (function() {
      'use strict';
      const CH = '__wblockVideoSniffer';
      const found = new Map();
      const emit = () => {
        const list = Array.from(found.values());
        document.querySelectorAll('video').forEach((v) => {
          const src = v.currentSrc || v.getAttribute('src') || (v.querySelector('source') && v.querySelector('source').getAttribute('src')) || '';
          if (/^https?:\\/\\//i.test(src) && !found.has(src)) {
            list.push({
              id: 'dom:' + src, title: v.getAttribute('title') || document.title || 'Video',
              poster: v.getAttribute('poster') || '', downloadUrl: src, audioUrl: '',
              format: /\\.m3u8(?:$|[?#])/i.test(src) ? 'HLS' : (/\\.mpd(?:$|[?#])/i.test(src) ? 'DASH' : 'MP4'),
              host: location.hostname, pageUrl: location.href, qualityList: []
            });
          }
        });
        window.postMessage({ [CH]: true, type: 'videos', pageUrl: location.href, pageTitle: document.title || '', videos: list }, '*');
      };
      const record = (u) => {
        if (typeof u === 'string' && /^https?:\\/\\//i.test(u) && /\\.(m3u8|mpd|mp4|mov|m4v|webm)(?:$|[?#])/i.test(u)) {
          found.set(u, {
            id: 'net:' + u, title: document.title || 'Video', poster: '', downloadUrl: u, audioUrl: '',
            format: /\\.m3u8(?:$|[?#])/i.test(u) ? 'HLS' : (/\\.mpd(?:$|[?#])/i.test(u) ? 'DASH' : 'MP4'),
            host: location.hostname, pageUrl: location.href, qualityList: []
          });
          emit();
        }
      };
      if (typeof window.fetch === 'function') {
        const orig = window.fetch;
        window.fetch = function(input) {
          record(typeof input === 'string' ? input : (input && input.url));
          return orig.apply(this, arguments);
        };
      }
      window.addEventListener('message', (e) => {
        if (e && e.data && e.data[CH] === true && e.data.type === 'scanNow') emit();
      });
      window.addEventListener('DOMContentLoaded', emit);
      window.addEventListener('load', emit);
    })();
    """
}
