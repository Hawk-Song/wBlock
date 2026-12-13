//
//  GroupIdentifier.swift
//  safari-blocker
//
//  Created by Andrey Meshkov on 01/02/2025.
//

import Foundation
#if os(macOS)
import Security
#endif


/// Runtime distribution configuration read from `Info.plist` and (on iOS)
/// `embedded.mobileprovision` so free self-signed iOS builds (`wBlock Personal`)
/// coexist cleanly alongside the official App Store `wBlock` app.
public enum WBlockAppConfiguration {
    public static let defaultURLScheme = "wblockapp"
    public static let freeSideloadInfoKey = "WBlockFreeSideloadMode"
    public static let urlSchemeInfoKey = "WBlockURLScheme"
    public static let freeSideloadFallbackGroupIdentifier = "group.skula.wBlock.personal"

    private final class OverrideBox: @unchecked Sendable {
        private let lock = NSLock()
        private var freeMode: Bool?
        private var scheme: String?

        func getFreeMode() -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            return freeMode
        }

        func getScheme() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return scheme
        }

        func set(freeMode: Bool?, scheme: String?) {
            lock.lock()
            self.freeMode = freeMode
            self.scheme = scheme
            lock.unlock()
        }
    }

    private static let overrides = OverrideBox()

    /// Allows automated tests to exercise free-sideload configuration deterministically.
    public static func setTestingOverrides(isFreeSideloadMode: Bool?, appURLScheme: String?) {
        overrides.set(freeMode: isFreeSideloadMode, scheme: appURLScheme)
    }

    /// True when packaged as the free self-signed iOS companion (`wBlock-iOS-free.ipa`)
    /// with only the Safari Web Extension bundled (2 App IDs) and no CloudKit.
    public static var isFreeSideloadMode: Bool {
        if let override = overrides.getFreeMode() {
            return override
        }
        if let flag = Bundle.main.object(forInfoDictionaryKey: freeSideloadInfoKey) as? Bool {
            return flag
        }
        if let number = Bundle.main.object(forInfoDictionaryKey: freeSideloadInfoKey) as? NSNumber {
            return number.boolValue
        }
        return false
    }

    /// Custom URL scheme registered by this build (`wblockfree` for the free sideload
    /// edition so it never collides with App Store `wBlock`'s `wblockapp`).
    public static var appURLScheme: String {
        if let rawOverride = overrides.getScheme(), let normalized = validatedScheme(rawOverride) {
            return normalized
        }
        if let raw = Bundle.main.object(forInfoDictionaryKey: urlSchemeInfoKey) as? String,
           let normalized = validatedScheme(raw) {
            return normalized
        }
        return defaultURLScheme
    }

    /// Schemes this build accepts on incoming deep links.
    public static var acceptedURLSchemes: Set<String> {
        Set([appURLScheme, defaultURLScheme])
    }

    public static func isAcceptedURLScheme(_ scheme: String?) -> Bool {
        guard let normalized = scheme?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return false
        }
        return acceptedURLSchemes.contains(normalized)
    }

    public static var isSharedAppGroupAvailable: Bool {
        GroupIdentifier.shared.sharedContainerURL != nil
    }

    private static func validatedScheme(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 32, let first = trimmed.unicodeScalars.first,
              (first >= "a" && first <= "z") else {
            return nil
        }
        let valid = trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "+" || scalar == "-" || scalar == "."
        }
        return valid ? trimmed : nil
    }

    /// Parses the embedded XML plist from a CMS-signed `.mobileprovision` blob.
    public static func parseProvisioningProfileEntitlements(from data: Data) -> [String: Any]? {
        let xmlMarker = Data("<?xml".utf8)
        let plistOpenMarker = Data("<plist".utf8)
        let plistCloseMarker = Data("</plist>".utf8)

        let startRange = data.range(of: xmlMarker) ?? data.range(of: plistOpenMarker)
        guard let startRange,
              let endRange = data.range(of: plistCloseMarker, options: [], in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }

        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist["Entitlements"] as? [String: Any]
    }

    /// URL of the containing `.app` bundle when executing inside an embedded `.appex`.
    static var containingAppBundleURL: URL? {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "appex" else {
            return nil
        }
        let plugInsDir = bundleURL.deletingLastPathComponent()
        guard plugInsDir.lastPathComponent == "PlugIns" else {
            return nil
        }
        let containerURL = plugInsDir.deletingLastPathComponent()
        return containerURL.pathExtension.lowercased() == "app" ? containerURL : nil
    }

    #if !os(macOS)
    /// Reads entitlements from this bundle's `embedded.mobileprovision` (or the
    /// containing `.app`'s profile when executing inside an `.appex`).
    public static func embeddedProvisioningProfileEntitlements() -> [String: Any]? {
        var candidateURLs: [URL] = []
        if let ownProfile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            candidateURLs.append(ownProfile)
        }
        if let appURL = containingAppBundleURL {
            candidateURLs.append(appURL.appendingPathComponent("embedded.mobileprovision"))
        }
        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let entitlements = parseProvisioningProfileEntitlements(from: data) {
                return entitlements
            }
        }
        return nil
    }

    /// Returns whether the running iOS binary carries CloudKit entitlements.
    /// Free personal Apple IDs cannot provision CloudKit; returning false avoids
    /// launching CKContainer when the capability was stripped.
    public static func hasEmbeddedCloudKitEntitlement() -> Bool {
        if isFreeSideloadMode {
            return false
        }
        guard let entitlements = embeddedProvisioningProfileEntitlements() else {
            // Simulators / local test hosts do not ship an embedded.mobileprovision.
            return true
        }
        if let services = entitlements["com.apple.developer.icloud-services"] as? [String] {
            return !services.isEmpty
        }
        return false
    }
    #endif
}

/// GroupIdentifier provides access to the app group identifier used for sharing
/// data between the main app and its extensions.
///
/// This class implements the singleton pattern to ensure consistent access to
/// the app group identifier throughout the application. The group identifier is
/// used to access the shared container where content blocker rules are stored.
public final class GroupIdentifier: @unchecked Sendable {
    /// Shared singleton instance of GroupIdentifier.
    public static let shared = GroupIdentifier()

    /// The app group identifier string used to access the shared container.
    public let value: String

    /// Cached `UserDefaults` suite for the default app group identifier.
    public let sharedDefaults: UserDefaults?

    /// Cached shared container URL for the default app group identifier.
    public let sharedContainerURL: URL?

    /// Private initializer that sets the appropriate group identifier based on
    /// platform and distribution method.
    ///
    /// On macOS Sequoia, non-Mac App Store apps that access a group container
    /// using the `group.` prefix trigger a "would like to access data from
    /// other apps" TCC prompt. Using the `<TeamID>.group.` prefix avoids this.
    ///
    /// The direct-distribution build signs each bundle with both the plain and
    /// team-prefixed app group. Helpers embedded as plain executables do not
    /// have a patchable Info.plist on disk, so the signing entitlements are the
    /// source of truth when choosing the runtime group identifier.
    private init() {
        #if os(macOS)
        let resolvedValue = Self.resolvedMacOSGroupIdentifier()
        let resolvedContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: resolvedValue
        )
        let resolvedDefaults = UserDefaults(suiteName: resolvedValue)
        #else
        let resolved = Self.resolvedIOSGroupIdentifier()
        let resolvedValue = resolved.identifier
        let resolvedContainer = resolved.containerURL
        // When a free-signed build has no granted App Group, avoid creating a
        // detached CFPreferences suite that logs sandbox warnings.
        let resolvedDefaults = (resolvedContainer != nil || !WBlockAppConfiguration.isFreeSideloadMode)
            ? UserDefaults(suiteName: resolvedValue)
            : nil
        #endif
        value = resolvedValue
        sharedDefaults = resolvedDefaults
        sharedContainerURL = resolvedContainer
    }

    /// Returns the cached `UserDefaults` for the default group identifier, or creates
    /// a suite instance when an explicit custom identifier is provided (e.g. in tests).
    public func userDefaults(for groupIdentifier: String) -> UserDefaults? {
        groupIdentifier == value ? sharedDefaults : UserDefaults(suiteName: groupIdentifier)
    }

    /// Returns the cached container URL for the default group identifier, or queries
    /// `fileManager` when a custom identifier or custom `FileManager` is provided.
    public func containerURL(for groupIdentifier: String, fileManager: FileManager = .default) -> URL? {
        if groupIdentifier == value, fileManager === FileManager.default {
            return sharedContainerURL
        }
        return fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
    }

    private static let baseGroupIdentifier = "group.skula.wBlock"

    #if os(macOS)
    private static func resolvedMacOSGroupIdentifier() -> String {
        if let identifier = teamPrefixedApplicationGroupFromSigningEntitlements() {
            return identifier
        }

        if let prefix = Bundle.main.infoDictionary?["AppIdentifierPrefix"] as? String,
           let identifier = applicationGroupIdentifier(withAppIdentifierPrefix: prefix) {
            return identifier
        }

        return baseGroupIdentifier
    }

    private static func applicationGroupIdentifier(withAppIdentifierPrefix prefix: String) -> String? {
        guard !prefix.isEmpty, !prefix.contains("$(") else { return nil }
        if prefix.hasSuffix(".") {
            return "\(prefix)\(baseGroupIdentifier)"
        }
        return "\(prefix).\(baseGroupIdentifier)"
    }

    private static func teamPrefixedApplicationGroupFromSigningEntitlements() -> String? {
        guard let task = SecTaskCreateFromSelf(kCFAllocatorDefault),
              let entitlement = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.security.application-groups" as CFString,
                nil
              ),
              let applicationGroups = entitlement as? [String]
        else {
            return nil
        }

        let teamPrefixedSuffix = ".\(baseGroupIdentifier)"
        return applicationGroups.first { $0.hasSuffix(teamPrefixedSuffix) }
    }
    #else
    /// Signer-agnostic iOS App Group resolver:
    /// 1. Official / paid builds try `group.skula.wBlock` first.
    /// 2. Sideloaded builds (SideStore / AltStore / ForgeSign / custom resigners)
    ///    inspect `ALTAppGroups` in Info.plist (both current bundle and containing
    ///    `.app`) and `com.apple.security.application-groups` in `embedded.mobileprovision`,
    ///    picking the first sorted candidate with an accessible container so main app
    ///    and Safari extension always agree on the same group.
    /// 3. Free sideload builds never probe App Store `group.skula.wBlock`, and fall
    ///    back cleanly to `containerURL = nil` when no App Group was provisioned.
    private static func resolvedIOSGroupIdentifier() -> (identifier: String, containerURL: URL?) {
        let isFreeSideload = WBlockAppConfiguration.isFreeSideloadMode
        if !isFreeSideload,
           let directURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: baseGroupIdentifier) {
            return (baseGroupIdentifier, directURL)
        }

        var candidates = Set<String>()
        if let ownGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            for group in ownGroups {
                let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { candidates.insert(trimmed) }
            }
        }
        if let appURL = WBlockAppConfiguration.containingAppBundleURL,
           let appPlist = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")),
           let appGroups = appPlist["ALTAppGroups"] as? [String] {
            for group in appGroups {
                let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { candidates.insert(trimmed) }
            }
        }
        if let profileGroups = WBlockAppConfiguration.embeddedProvisioningProfileEntitlements()?["com.apple.security.application-groups"] as? [String] {
            for group in profileGroups {
                let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { candidates.insert(trimmed) }
            }
        }

        if isFreeSideload {
            candidates.remove(baseGroupIdentifier)
        }

        for candidate in candidates.sorted() {
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) {
                return (candidate, container)
            }
        }

        let fallback = isFreeSideload
            ? WBlockAppConfiguration.freeSideloadFallbackGroupIdentifier
            : baseGroupIdentifier
        return (fallback, nil)
    }
    #endif
}
