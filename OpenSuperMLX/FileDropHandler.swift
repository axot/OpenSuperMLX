// FileDropHandler.swift
// OpenSuperMLX

import AVFoundation
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

@MainActor
class FileDropHandler: ObservableObject {
    static let shared = FileDropHandler()
    
    @Published var isDragging = false
    
    private let transcriptionQueue: TranscriptionQueue
    private let logger = Logger(subsystem: "OpenSuperMLX", category: "FileDropHandler")
    
    private init() {
        self.transcriptionQueue = TranscriptionQueue.shared
    }
    
    func handleDrop(of providers: [NSItemProvider]) async {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) {
                do {
                    let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL?, Error>) in
                        provider.loadItem(forTypeIdentifier: UTType.audio.identifier) { item, error in
                            if let error = error {
                                continuation.resume(throwing: error)
                                return
                            }
                            continuation.resume(returning: item as? URL)
                        }
                    }
                    
                    guard let url = url else {
                        logger.error("Error loading item: not a URL")
                        continue
                    }
                    
                    logger.info("Adding to queue: \(url.path, privacy: .public)")
                    await transcriptionQueue.addFileToQueue(url: url)
                    
                } catch {
                    logger.error("Error loading dropped audio file: \(error, privacy: .public)")
                }
            }
        }
    }
}

struct FileDropOverlay: ViewModifier {
    @ObservedObject private var handler: FileDropHandler
    
    init() {
        self.handler = FileDropHandler.shared
    }
    
    func body(content: Content) -> some View {
        content
            .overlay {
                if handler.isDragging {
                    ZStack {
                        Color(NSColor.windowBackgroundColor)
                            .opacity(0.95)
                        VStack(spacing: 16) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 48))
                                .foregroundColor(.accentColor)
                                .symbolEffect(.bounce, value: handler.isDragging)
                            Text("Drop audio files to transcribe")
                                .font(.headline)
                            Text("Multiple files will be queued")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            .onDrop(of: [.audio], isTargeted: $handler.isDragging) { providers in
                Task {
                    await handler.handleDrop(of: providers)
                }
                return true
            }
    }
}

extension View {
    func fileDropHandler() -> some View {
        modifier(FileDropOverlay())
    }
}
