//
//  VideoSnifferPreferences.swift
//  wBlockCoreService
//
//  App Group shared preferences dedicated to the video sniffing domain:
//  Safari detection toggles, optional macOS external extractors, and optional
//  custom Cobalt extractor endpoint. Preserves existing UserDefaults keys.
//

import Foundation

public enum VideoSnifferPreferences {
    public static let snifferEnabledKey = "videoSnifferEnabled"
    public static let mobileLongPressEnabledKey = "videoSnifferMobileLongPressEnabled"
    public static let externalExtractorEnabledKey = "videoDownloaderExternalEngineEnabled"
    public static let customExternalToolPathKey = "videoDownloaderCustomExternalEnginePath"
    public static let cobaltEnabledKey = "videoDownloaderCobaltEnabled"
    public static let cobaltEndpointURLKey = "videoDownloaderCobaltEndpointURL"

    private static func defaults(groupIdentifier: String? = nil) -> UserDefaults {
        if let groupIdentifier, let custom = GroupIdentifier.shared.userDefaults(for: groupIdentifier) {
            return custom
        }
        return GroupIdentifier.shared.sharedDefaults ?? .standard
    }

    public static func isSnifferEnabled(groupIdentifier: String? = nil) -> Bool {
        let store = defaults(groupIdentifier: groupIdentifier)
        if store.object(forKey: snifferEnabledKey) == nil { return true }
        return store.bool(forKey: snifferEnabledKey)
    }

    public static func setSnifferEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: snifferEnabledKey)
    }

    public static func isMobileLongPressEnabled(groupIdentifier: String? = nil) -> Bool {
        let store = defaults(groupIdentifier: groupIdentifier)
        if store.object(forKey: mobileLongPressEnabledKey) == nil { return false }
        return store.bool(forKey: mobileLongPressEnabledKey)
    }

    public static func setMobileLongPressEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: mobileLongPressEnabledKey)
    }

    public static func isExternalExtractorEnabled(groupIdentifier: String? = nil) -> Bool {
        defaults(groupIdentifier: groupIdentifier).bool(forKey: externalExtractorEnabledKey)
    }

    public static func setExternalExtractorEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: externalExtractorEnabledKey)
    }

    public static func customExternalToolPath(groupIdentifier: String? = nil) -> String {
        defaults(groupIdentifier: groupIdentifier).string(forKey: customExternalToolPathKey) ?? ""
    }

    public static func setCustomExternalToolPath(_ path: String, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(path.trimmingCharacters(in: .whitespacesAndNewlines), forKey: customExternalToolPathKey)
    }

    public static func isCobaltEnabled(groupIdentifier: String? = nil) -> Bool {
        defaults(groupIdentifier: groupIdentifier).bool(forKey: cobaltEnabledKey)
    }

    public static func setCobaltEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: cobaltEnabledKey)
    }

    public static func cobaltEndpointURL(groupIdentifier: String? = nil) -> String {
        defaults(groupIdentifier: groupIdentifier).string(forKey: cobaltEndpointURLKey) ?? ""
    }

    public static func setCobaltEndpointURL(_ rawURL: String, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(rawURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: cobaltEndpointURLKey)
    }
}
