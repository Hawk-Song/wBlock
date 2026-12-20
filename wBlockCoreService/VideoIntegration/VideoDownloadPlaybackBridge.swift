//
//  VideoDownloadPlaybackBridge.swift
//  wBlockCoreService
//
//  Thin one-way DTO bridge mapping a completed VideoDownloadItem (VideoDownloading)
//  into a self-contained VideoPlaybackMedia (VideoPlayback).
//

import Foundation

public extension VideoDownloadItem {
    func makePlaybackMedia(fileURL: URL, subtitleURL: URL? = nil) -> VideoPlaybackMedia {
        VideoPlaybackMedia(
            id: id.uuidString,
            title: title,
            subtitle: sourceHost,
            videoURL: fileURL,
            subtitleURL: subtitleURL
        )
    }
}
