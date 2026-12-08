// TranscriptionService.swift
// OpenSuperMLX

import AVFoundation
import Foundation
import os.log

import MLXAudioSTT

private let logger = Logger(subsystem: "OpenSuperMLX", category: "TranscriptionService")

@MainActor
class TranscriptionService: ObservableObject {
    static let shared = TranscriptionService()
    
    @Published private(set) var isTranscribing = false
    @Published private(set) var transcribedText = ""
    @Published private(set) var currentSegment = ""
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: Error?
    @Published private(set) var progress: Float = 0.0
    @Published private(set) var downloadProgress: Double?

    /// Loading may download the Neural Engine encoder's files and then the model, each with its
    /// own Progress. The bar restarts for each one and never moves back within one.
    private var currentDownload: Progress?
    private var maxDownloadProgress: Double = 0

    private var currentEngine: TranscriptionEngine?
    private var loadGeneration = 0

    /// The model the engine runs, or is loading; set when a load starts.
    @Published private(set) var activeModel: LocalMLXModel?

    var streamingModel: Qwen3ASRModel? {
        (currentEngine as? MLXEngine)?.qwen3Model
    }

    /// Live streaming needs a Qwen3-ASR model; other models record first, then transcribe.
    var usesStreamingTranscription: Bool {
        AppPreferences.shared.useStreamingTranscription && (activeModel?.supportsStreaming ?? true)
    }

    var audioEncoderBackend: String {
        streamingModel?.usesCoreMLAudioTower == true ? "neural_engine" : "gpu"
    }
    private var totalDuration: Float = 0.0
    private var transcriptionTask: Task<String, Error>?
    private var isCancelled = false
    
    private let corrector: LLMCorrectionService

    init() {
        corrector = .shared
        if !ProcessInfo.processInfo.arguments.contains("--skip-model-load") {
            loadEngine()
        }
    }
    
    init(engine: TranscriptionEngine?, corrector: LLMCorrectionService = .shared) {
        self.currentEngine = engine
        self.corrector = corrector
        self.isLoading = false
    }
    
    // MARK: - Cancellation

    func cancelTranscription() {
        isCancelled = true
        currentEngine?.cancelTranscription()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        
        isTranscribing = false
        currentSegment = ""
        progress = 0.0
    }
    
    // MARK: - Engine Management

    private func loadEngine() {
        let localModel = MLXModelManager.selectedModel()
        activeModel = localModel
        loadGeneration += 1
        let generation = loadGeneration
        logger.info("Loading MLX engine: \(localModel.id, privacy: .public)")
        if AppPreferences.shared.debugMode {
            logger.debug("[DEBUG] Engine load requested: model=\(localModel.id, privacy: .public), neuralEngineAudioTower=\(AppPreferences.shared.useNeuralEngineAudioTower, privacy: .public), language=\(AppPreferences.shared.mlxLanguage, privacy: .public), streaming=\(AppPreferences.shared.useStreamingTranscription, privacy: .public)")
        }
        
        isLoading = true
        loadError = nil
        maxDownloadProgress = 0
        downloadProgress = 0

        Task.detached(priority: .userInitiated) {
            let engine = await MLXEngine(localModel: localModel)
            engine.downloadProgressHandler = { [weak self] progress in
                self?.updateDownloadProgress(progress)
            }
            
            do {
                try await engine.initialize()
                let isCurrent = await MainActor.run {
                    guard generation == self.loadGeneration else { return false }
                    self.currentEngine = engine
                    logger.info("MLX engine loaded successfully")
                    return true
                }
                if isCurrent && localModel.supportsStreaming {
                    await StreamingAudioService.shared.warmUp()
                }
            } catch {
                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    self.loadError = error
                    logger.error("Failed to load MLX engine: \(error, privacy: .public)")
                    ErrorToastManager.shared.show("Failed to load \(localModel.name): \(error.localizedDescription)")
                }
            }
            
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.isLoading = false
                self.downloadProgress = nil
            }
        }
    }
    
    func updateDownloadProgress(_ progress: Progress) {
        let fraction = progress.fractionCompleted
        logger.info("Download: \(Int(fraction * 100))% (\(progress.completedUnitCount)/\(progress.totalUnitCount))")
        if progress !== currentDownload {
            currentDownload = progress
            maxDownloadProgress = 0
        }
        if fraction > maxDownloadProgress {
            maxDownloadProgress = fraction
            downloadProgress = fraction
        }
    }

    func reloadEngine() {
        guard !isTranscribing else {
            logger.warning("Cannot reload engine while transcribing")
            return
        }
        loadEngine()
    }
    
    func reloadModel(with path: String) {
        reloadEngine()
    }
    
    // MARK: - Transcription

    func transcribeAudio(
        url: URL,
        settings: Settings,
        applyCorrection: Bool = true,
        cleanupPreset: PromptPreset? = nil
    ) async throws -> String {
        logger.info("Starting transcription for: \(url.lastPathComponent, privacy: .public)")
        if AppPreferences.shared.debugMode {
            logger.debug("[DEBUG] Transcription settings: language=\(settings.selectedLanguage, privacy: .public), temperature=\(settings.temperature, privacy: .public), applyCorrection=\(applyCorrection, privacy: .public)")
        }
        
        self.progress = 0.0
        self.isTranscribing = true
        self.transcribedText = ""
        self.currentSegment = ""
        self.isCancelled = false
        
        defer {
            self.isTranscribing = false
            self.currentSegment = ""
            if !self.isCancelled {
                self.progress = 1.0
            }
            self.transcriptionTask = nil
            logger.info("Transcription state cleaned up")
        }
        
        let durationInSeconds: Float = await (try? Task.detached(priority: .userInitiated) {
            let asset = AVAsset(url: url)
            let duration = try await asset.load(.duration)
            return Float(CMTimeGetSeconds(duration))
        }.value) ?? 0.0
        
        self.totalDuration = durationInSeconds
        logger.info("Audio duration: \(durationInSeconds, privacy: .public)s")
        if AppPreferences.shared.debugMode {
            logger.debug("[DEBUG] Engine state: engineLoaded=\(self.currentEngine != nil, privacy: .public), isTranscribing=\(self.isTranscribing, privacy: .public), totalDuration=\(durationInSeconds, privacy: .public)s")
        }
        
        guard let engine = currentEngine else {
            throw TranscriptionError.contextInitializationFailed
        }
        let corrector = self.corrector
        
        if let mlxEngine = engine as? MLXEngine {
            mlxEngine.onProgressUpdate = { [weak self] (newProgress: Float) in
                Task { @MainActor in
                    guard let self = self, !self.isCancelled else { return }
                    self.progress = newProgress
                }
            }
        }
        
        logger.info("Starting MLX generate...")
        
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try Task.checkCancellation()
            
            let cancelled = await MainActor.run {
                guard let self = self else { return true }
                return self.isCancelled
            }
            
            guard !cancelled else {
                throw CancellationError()
            }
            
            let result = try await engine.transcribeAudio(url: url, settings: settings)
            
            try Task.checkCancellation()
            let correctedResult: String
            if applyCorrection {
                correctedResult = await corrector.correctTranscription(result, preset: cleanupPreset)
            } else {
                correctedResult = result
            }
            try Task.checkCancellation()
            
            await MainActor.run {
                guard let self = self, !self.isCancelled else { return }
                self.transcribedText = correctedResult
                self.progress = 1.0
                logger.info("Transcription completed: \(correctedResult.prefix(50), privacy: .public)...")
            }
            
            return correctedResult
        }
        
        self.transcriptionTask = task
        
        do {
            return try await task.value
        } catch is CancellationError {
            self.isCancelled = true
            throw TranscriptionError.cancelled
        }
    }
}

enum TranscriptionError: LocalizedError {
    case contextInitializationFailed
    case audioConversionFailed
    case processingFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .contextInitializationFailed:
            return "Failed to initialize transcription context."
        case .audioConversionFailed:
            return "Failed to convert audio to the required format."
        case .processingFailed:
            return "An error occurred during transcription processing."
        case .cancelled:
            return "Transcription was cancelled."
        }
    }
}
