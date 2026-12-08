// Recording.swift
// OpenSuperMLX

import Darwin
import Foundation
import os

import GRDB

enum RecordingStatus: String, Codable {
    case pending
    case converting
    case transcribing
    case completed
    case failed
}

struct Recording: Identifiable, Codable, FetchableRecord, PersistableRecord, Equatable {
    let id: UUID
    let timestamp: Date
    let fileName: String
    var transcription: String
    let duration: TimeInterval
    var status: RecordingStatus
    var progress: Float
    var sourceFileURL: String?
    
    var isRegeneration: Bool = false
    
    enum CodingKeys: String, CodingKey {
        case id, timestamp, fileName, transcription, duration, status, progress, sourceFileURL
    }

    static func == (lhs: Recording, rhs: Recording) -> Bool {
        return lhs.id == rhs.id &&
               lhs.status == rhs.status &&
               lhs.progress == rhs.progress &&
               lhs.transcription.utf16.elementsEqual(rhs.transcription.utf16) &&
               lhs.isRegeneration == rhs.isRegeneration
    }

    mutating func applyProgressUpdate(_ notification: Notification) {
        guard let info = notification.userInfo,
              let id = info["id"] as? UUID, id == self.id,
              let progress = info["progress"] as? Float,
              let status = info["status"] as? RecordingStatus else { return }
        if let transcription = info["transcription"] as? String {
            self.transcription = transcription
        }
        self.progress = progress
        self.status = status
        if let isRegeneration = info["isRegeneration"] as? Bool {
            self.isRegeneration = isRegeneration
        }
    }

    static var recordingsDirectory: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        return appDirectory.appendingPathComponent("recordings")
    }

    static var pendingRecordingsRootDirectory: URL {
        recordingsDirectory.appendingPathComponent(".pending")
    }

    static var pendingRecordingsDirectory: URL {
        pendingRecordingsRootDirectory
            .appendingPathComponent(String(ProcessInfo.processInfo.processIdentifier))
    }

    static func cleanupStalePendingDirectories(
        at rootDirectory: URL = pendingRecordingsRootDirectory,
        currentProcessID: Int32 = ProcessInfo.processInfo.processIdentifier,
        fileManager: FileManager = .default,
        isProcessRunning: (Int32) -> Bool = processIsRunning
    ) {
        let directories = (try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []

        for directory in directories {
            guard let processID = Int32(directory.lastPathComponent) else { continue }
            guard processID == currentProcessID || !isProcessRunning(processID) else { continue }
            try? fileManager.removeItem(at: directory)
        }
    }

    private static func processIsRunning(_ processID: Int32) -> Bool {
        if kill(processID, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    var url: URL {
        Self.recordingsDirectory.appendingPathComponent(fileName)
    }
    
    var isPending: Bool {
        status == .pending || status == .converting || status == .transcribing
    }
    
    var sourceFileName: String? {
        guard let sourceFileURL = sourceFileURL else { return nil }
        return URL(fileURLWithPath: sourceFileURL).lastPathComponent
    }

    var displayFileName: String {
        sourceFileName ?? fileName
    }

    static let databaseTableName = "recordings"

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let timestamp = Column(CodingKeys.timestamp)
        static let fileName = Column(CodingKeys.fileName)
        static let transcription = Column(CodingKeys.transcription)
        static let duration = Column(CodingKeys.duration)
        static let status = Column(CodingKeys.status)
        static let progress = Column(CodingKeys.progress)
        static let sourceFileURL = Column(CodingKeys.sourceFileURL)
    }
}

@MainActor
class RecordingStore: ObservableObject {
    static let shared = RecordingStore()

    @Published private(set) var recordings: [Recording] = []
    private let dbQueue: DatabaseQueue
    private let logger = Logger(subsystem: "OpenSuperMLX", category: "RecordingStore")

    init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
        try? Self.runMigrations(on: dbQueue)
    }

    private init() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        let dbPath = appDirectory.appendingPathComponent("recordings.sqlite")

        do {
            try FileManager.default.createDirectory(
                at: appDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: Recording.pendingRecordingsRootDirectory,
                withIntermediateDirectories: true
            )
            Recording.cleanupStalePendingDirectories()
            try FileManager.default.createDirectory(
                at: Recording.pendingRecordingsDirectory,
                withIntermediateDirectories: true
            )
            dbQueue = try DatabaseQueue(path: dbPath.path)
            logger.info("Database path: \(dbPath.path, privacy: .public)")
            try Self.runMigrations(on: dbQueue)
        } catch {
            fatalError("Failed to setup database: \(error)")
        }
    }

    private nonisolated static func runMigrations(on dbQueue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        
        migrator.registerMigration("v1") { db in
            try db.create(table: Recording.databaseTableName, ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("timestamp", .datetime).notNull().indexed()
                t.column("fileName", .text).notNull()
                t.column("transcription", .text).notNull().indexed().collate(.nocase)
                t.column("duration", .double).notNull()
            }
        }
        
        migrator.registerMigration("v2_add_status") { db in
            let columns = try db.columns(in: Recording.databaseTableName)
            let columnNames = columns.map { $0.name }
            
            if !columnNames.contains("status") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "status", .text).notNull().defaults(to: "completed")
                }
            }
            if !columnNames.contains("progress") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "progress", .double).notNull().defaults(to: 1.0)
                }
            }
            if !columnNames.contains("sourceFileURL") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "sourceFileURL", .text)
                }
            }
        }
        
        try migrator.migrate(dbQueue)
    }
    
    nonisolated func fetchAllRecordings() async throws -> [Recording] {
        try await dbQueue.read { db in
            try Recording
                .order(Recording.Columns.timestamp.desc)
                .fetchAll(db)
        }
    }
    
    nonisolated func fetchRecordings(limit: Int, offset: Int) async throws -> [Recording] {
        try await dbQueue.read { db in
            try Recording
                .order(Recording.Columns.timestamp.desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
        }
    }

    /// Total number of recordings in the store (all statuses). Used by the
    /// Recordings header so the count reflects the database, not the loaded page.
    nonisolated func fetchRecordingsCount() async throws -> Int {
        try await dbQueue.read { db in
            try Recording.fetchCount(db)
        }
    }

    nonisolated func fileNameExists(_ fileName: String) async throws -> Bool {
        try await dbQueue.read { db in
            try Recording
                .filter(Recording.Columns.fileName == fileName)
                .fetchCount(db) > 0
        }
    }

    nonisolated func recordingExists(_ id: UUID) async throws -> Bool {
        try await dbQueue.read { db in
            try Recording
                .filter(Recording.Columns.id == id)
                .fetchCount(db) > 0
        }
    }

    func getPendingRecordings() -> [Recording] {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .order(Recording.Columns.timestamp.asc)
                    .fetchAll(db)
            }
        } catch {
            logger.error("Failed to get pending recordings: \(error, privacy: .public)")
            return []
        }
    }

    func getNextPendingRecording() -> Recording? {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .order(Recording.Columns.timestamp.asc)
                    .limit(1)
                    .fetchOne(db)
            }
        } catch {
            logger.error("Failed to get next pending recording: \(error, privacy: .public)")
            return nil
        }
    }

    static let recordingsDidUpdateNotification = Notification.Name("RecordingStore.recordingsDidUpdate")

    func addRecording(_ recording: Recording) {
        if AppPreferences.shared.debugMode {
            logger.debug("[DEBUG] Adding recording: id=\(recording.id, privacy: .public), status=\(recording.status.rawValue, privacy: .public), fileName=\(recording.fileName, privacy: .public)")
        }
        Task {
            do {
                try await insertRecording(recording)
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                logger.error("Failed to add recording: \(error, privacy: .public)")
            }
        }
    }
    
    func addRecordingSync(_ recording: Recording) async throws {
        try await insertRecording(recording)
        await MainActor.run {
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }
    
    private nonisolated func insertRecording(_ recording: Recording) async throws {
        try await dbQueue.write { db in
            try recording.insert(db)
        }
    }
    
    func updateRecording(_ recording: Recording) {
        Task {
            do {
                try await updateRecordingInDB(recording)
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                logger.error("Failed to update recording: \(error, privacy: .public)")
            }
        }
    }
    
    func updateRecordingSync(_ recording: Recording) async throws {
        try await updateRecordingInDB(recording)
        await MainActor.run {
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }
    
    func updateRecordingProgressOnly(_ id: UUID, transcription: String, progress: Float, status: RecordingStatus) {
        Task {
            await updateRecordingProgressOnlySync(id, transcription: transcription, progress: progress, status: status)
        }
    }
    
    static let recordingProgressDidUpdateNotification = Notification.Name("RecordingStore.recordingProgressDidUpdate")
    
    func updateRecordingProgressOnlySync(_ id: UUID, transcription: String, progress: Float, status: RecordingStatus, isRegeneration: Bool? = nil) async {
        do {
            _ = try await dbQueue.write { db -> Int in
                try Recording
                    .filter(Recording.Columns.id == id)
                    .updateAll(db, [
                        Recording.Columns.transcription.set(to: transcription),
                        Recording.Columns.progress.set(to: progress),
                        Recording.Columns.status.set(to: status.rawValue)
                    ])
            }
            if let index = recordings.firstIndex(where: { $0.id == id }) {
                var updated = recordings[index]
                updated.transcription = transcription
                updated.progress = progress
                updated.status = status
                if let isRegeneration = isRegeneration {
                    updated.isRegeneration = isRegeneration
                }
                recordings[index] = updated
            }
            
            var userInfo: [String: Any] = [
                "id": id,
                "transcription": transcription,
                "progress": progress,
                "status": status
            ]
            if let isRegeneration = isRegeneration {
                userInfo["isRegeneration"] = isRegeneration
            }
            
            await MainActor.run {
                NotificationCenter.default.post(name: Self.recordingProgressDidUpdateNotification, object: nil, userInfo: userInfo)
            }
        } catch {
            logger.error("Failed to update recording progress: \(error, privacy: .public)")
        }
    }

    nonisolated func updateSourceFileURL(_ id: UUID, sourceURL: String) async throws {
        try await dbQueue.write { db in
            try Recording
                .filter(Recording.Columns.id == id)
                .updateAll(db, [
                    Recording.Columns.sourceFileURL.set(to: sourceURL)
                ])
        }
    }

    func updateRecordingStatusOnly(_ id: UUID, progress: Float, status: RecordingStatus, isRegeneration: Bool? = nil) async {
        do {
            _ = try await dbQueue.write { db -> Int in
                try Recording
                    .filter(Recording.Columns.id == id)
                    .updateAll(db, [
                        Recording.Columns.progress.set(to: progress),
                        Recording.Columns.status.set(to: status.rawValue)
                    ])
            }
            if let index = recordings.firstIndex(where: { $0.id == id }) {
                var updated = recordings[index]
                updated.progress = progress
                updated.status = status
                if let isRegeneration = isRegeneration {
                    updated.isRegeneration = isRegeneration
                }
                recordings[index] = updated
            }
            
            var userInfo: [String: Any] = [
                "id": id,
                "progress": progress,
                "status": status
            ]
            if let isRegeneration = isRegeneration {
                userInfo["isRegeneration"] = isRegeneration
            }
            
            await MainActor.run {
                NotificationCenter.default.post(name: Self.recordingProgressDidUpdateNotification, object: nil, userInfo: userInfo)
            }
        } catch {
            logger.error("Failed to update recording status: \(error, privacy: .public)")
        }
    }

    private nonisolated func updateRecordingInDB(_ recording: Recording) async throws {
        try await dbQueue.write { db in
            try recording.update(db)
        }
    }

    func deleteRecording(_ recording: Recording) {
        if AppPreferences.shared.debugMode {
            logger.debug("[DEBUG] Deleting recording: id=\(recording.id, privacy: .public), fileName=\(recording.fileName, privacy: .public), isPending=\(recording.isPending, privacy: .public)")
        }
        if recording.isPending {
            TranscriptionQueue.shared.cancelRecording(recording.id)
        }
        
        Task {
            do {
                try await deleteRecordingFromDB(recording)
                try? FileManager.default.removeItem(at: recording.url)
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                logger.error("Failed to delete recording: \(error, privacy: .public)")
            }
        }
    }

    func deleteRecordingSync(_ recording: Recording) async throws {
        try await deleteRecordingFromDB(recording)
        NotificationCenter.default.post(
            name: Self.recordingsDidUpdateNotification,
            object: nil
        )
    }
    
    private nonisolated func deleteRecordingFromDB(_ recording: Recording) async throws {
        try await dbQueue.write { db in
            _ = try recording.delete(db)
        }
    }

    func deleteAllRecordings() {
        Task {
            do {
                let allRecordings = try await fetchAllRecordings()
                for recording in allRecordings {
                    try? FileManager.default.removeItem(at: recording.url)
                }
                try await deleteAllRecordingsFromDB()
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                logger.error("Failed to delete all recordings: \(error, privacy: .public)")
            }
        }
    }
    
    private nonisolated func deleteAllRecordingsFromDB() async throws {
        try await dbQueue.write { db in
            _ = try Recording.deleteAll(db)
        }
    }

    // Paired with `ESCAPE '\'` so `%`, `_`, `\` in user input match literally. SQLite reads the
    // pattern per code point, so escape scalars: `%` plus a combining mark is one Character.
    private nonisolated static func escapeLikePattern(_ raw: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar == "\\" || scalar == "%" || scalar == "_" {
                escaped.append("\\")
            }
            escaped.append(scalar)
        }
        return String(escaped)
    }

    private nonisolated static func searchRequest(query: String) -> QueryInterfaceRequest<Recording> {
        let pattern = "%\(escapeLikePattern(query))%"
        return Recording
            .filter(sql: "transcription LIKE ? ESCAPE '\\' COLLATE NOCASE", arguments: [pattern])
            .order(Recording.Columns.timestamp.desc)
    }

    func searchRecordings(query: String) -> [Recording] {
        do {
            let results = try dbQueue.read { db in
                try Self.searchRequest(query: query).limit(100).fetchAll(db)
            }
            if AppPreferences.shared.debugMode {
                logger.debug("[DEBUG] Search recordings: query=\(query, privacy: .public), results=\(results.count, privacy: .public)")
            }
            return results
        } catch {
            logger.error("Failed to search recordings: \(error, privacy: .public)")
            return []
        }
    }

    nonisolated func searchRecordingsAsync(query: String, limit: Int = 100, offset: Int = 0) async -> [Recording] {
        do {
            return try await dbQueue.read { db in
                try Self.searchRequest(query: query).limit(limit, offset: offset).fetchAll(db)
            }
        } catch {
            logger.error("Failed to search recordings: \(error, privacy: .public)")
            return []
        }
    }
}
