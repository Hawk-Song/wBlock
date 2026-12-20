//
//  ExternalDownloadProcessHelper.swift
//  wBlockCoreService
//
//  Download-domain helpers for external CLI downloader progress parsing and
//  ephemeral 0600 Netscape cookie-jar files. Zero dependency on video sniffing.
//

import Darwin
import Foundation

public enum ExternalDownloadProcessHelper {
    /// Parses progress percentages from `yt-dlp` or `N_m3u8DL-RE` stdout lines (e.g. `42.5%`).
    public static func parseProgressFraction(from line: String) -> Double? {
        guard let pctIdx = line.firstIndex(of: "%") else { return nil }
        var start = pctIdx
        while start > line.startIndex {
            let prev = line.index(before: start)
            let ch = line[prev]
            if ch.isNumber || ch == "." {
                start = prev
            } else {
                break
            }
        }
        guard start < pctIdx,
              let val = Double(line[start..<pctIdx]),
              val.isFinite, val >= 0, val <= 100 else {
            return nil
        }
        return min(max(val / 100.0, 0), 1)
    }

    /// Formats a Cookie header string into Netscape cookie-jar format for ephemeral 0600 temp files.
    public static func formatNetscapeCookies(cookieHeader: String, host: String) -> String {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanedHost.isEmpty else { return "" }
        let domain = cleanedHost.hasPrefix(".") ? cleanedHost : ".\(cleanedHost)"
        var lines = ["# Netscape HTTP Cookie File"]
        for pair in cookieHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains("\t"), !value.contains("\n") else { continue }
            lines.append("\(domain)\tTRUE\t/\tTRUE\t0\t\(name)\t\(value)")
        }
        return lines.count > 1 ? lines.joined(separator: "\n") + "\n" : ""
    }

    /// Writes an ephemeral cookie file with `0600` POSIX permissions; caller must delete in `defer`.
    public static func writeEphemeralCookieFile(cookieHeader: String, host: String, in directory: URL) -> URL? {
        let content = formatNetscapeCookies(cookieHeader: cookieHeader, host: host)
        guard !content.isEmpty else { return nil }
        let url = directory.appendingPathComponent("cookies_\(UUID().uuidString).txt")
        do {
            try Data(content.utf8).write(to: url, options: .atomic)
            _ = Darwin.chmod(url.path, S_IRUSR | S_IWUSR)
            return url
        } catch {
            return nil
        }
    }
}
