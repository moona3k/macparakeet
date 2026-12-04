import Foundation
import os

public enum TranscriptionAssetCleanupError: Error, LocalizedError {
    case removalFailed(path: String, reason: String)
    case meetingAudioFinalizationInProgress

    public var errorDescription: String? {
        switch self {
        case .removalFailed(_, let reason):
            return "Could not remove app-owned audio: \(reason)"
        case .meetingAudioFinalizationInProgress:
            return TranscriptionAssetCleanup.meetingAudioFinalizationInProgressMessage
        }
    }
}

public struct MeetingAudioDetachResult: Sendable {
    public let removedOwnedAudio: Bool
    public let hadAudioPath: Bool

    public var detached: Bool {
        removedOwnedAudio || !hadAudioPath
    }
}

public enum TranscriptionAssetCleanup {
    public static let unmanagedMeetingAudioMessage =
        "Meeting audio is not stored in MacParakeet's managed recordings folder."
    public static let meetingAudioFinalizationInProgressMessage =
        "Meeting audio can be removed after transcription finishes or stops."

    private static let logger = Logger(
        subsystem: "com.macparakeet.core",
        category: "TranscriptionAssetCleanup"
    )
    private static let standardMeetingAudioFileNames = MeetingArtifactAudioFileNames.managedReadCompatible
    private static let managedMeetingAudioExtensions: Set<String> = [
        "aac",
        "caf",
        "flac",
        "m4a",
        "mp3",
        "wav",
    ]

    public static func isStandardMeetingAudioFileName(_ fileName: String) -> Bool {
        standardMeetingAudioFileNames.contains(fileName)
    }

    public static func isManagedMeetingAudioFileName(_ fileName: String) -> Bool {
        managedMeetingAudioExtensions.contains(URL(fileURLWithPath: fileName).pathExtension.lowercased())
    }

    public static func removeOwnedAssets(
        for transcription: Transcription,
        fileManager: FileManager = .default
    ) throws {
        try withMeetingMediaMutationLease(for: transcription) {
            try removeOwnedAssetsUnlocked(for: transcription, fileManager: fileManager)
        }
    }

    /// Removes an owned asset and deletes its transcription row under a
    /// single meeting-media mutation lease, so a future split preparing or
    /// publishing media for the same recordings root cannot observe the two
    /// phases torn apart. Callers that already delete rows and files
    /// separately should migrate to this entry point rather than
    /// reintroducing an unlocked two-step sequence.
    @discardableResult
    public static func deleteTranscription(
        _ transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> Bool {
        try TranscriptionDeletionCoordinator.delete(transcription, repository: repository) {
            try removeOwnedAssetsUnlocked(for: $0, fileManager: fileManager)
        }
    }

    @discardableResult
    public static func removeOwnedMeetingAudio(
        for transcription: Transcription,
        fileManager: FileManager = .default
    ) throws -> Bool {
        try withMeetingMediaMutationLease(for: transcription) {
            try removeOwnedMeetingAudioUnlocked(for: transcription, fileManager: fileManager)
        }
    }

    @discardableResult
    public static func detachOwnedMeetingAudio(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> MeetingAudioDetachResult {
        try withMeetingMediaMutationLease(for: transcription) {
            try detachOwnedMeetingAudioUnlocked(for: transcription, repository: repository, fileManager: fileManager)
        }
    }

    /// Runs `body` under an advisory mutation lease held on the meeting's
    /// recordings root (the session folder's parent, so the lease's identity
    /// survives the session folder itself being deleted mid-operation).
    /// Non-meeting sources and meeting rows with no resolvable folder have no
    /// shared root to protect against a future split, so `body` runs
    /// unlocked -- matching their unchanged, non-racing removal paths.
    static func withMeetingMediaMutationLease<T>(
        for transcription: Transcription,
        _ body: () throws -> T
    ) throws -> T {
        guard let rootURL = meetingMutationRootURL(for: transcription) else {
            return try body()
        }
        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }
        return try body()
    }

    private static func meetingMutationRootURL(for transcription: Transcription) -> URL? {
        guard transcription.sourceType == .meeting,
              let folderURL = MeetingArtifactStore.sessionFolderURL(for: transcription) else {
            return nil
        }
        return folderURL.standardizedFileURL.deletingLastPathComponent()
    }

    static func removeOwnedAssetsUnlocked(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws {
        switch transcription.sourceType {
        case .youtube, .podcast:
            // Both downloaded-media sources store their audio under the shared
            // app-managed downloads directory; the same prefix guard applies.
            guard let filePath = transcription.filePath, !filePath.isEmpty else { return }
            try removeDownloadedMediaFile(at: URL(fileURLWithPath: filePath), fileManager: fileManager)
        case .meeting:
            _ = try removeOwnedMeetingAudioUnlocked(for: transcription, fileManager: fileManager)
        case .file:
            guard let filePath = transcription.filePath else { return }
            try removeImportedRecording(at: URL(fileURLWithPath: filePath), fileManager: fileManager)
        }
    }

    @discardableResult
    private static func removeOwnedMeetingAudioUnlocked(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws -> Bool {
        guard transcription.sourceType == .meeting,
              let folderURL = MeetingArtifactStore.sessionFolderURL(for: transcription)?.standardizedFileURL else {
            return false
        }

        return try removeMeetingFolder(at: folderURL, fileManager: fileManager)
    }

    private static func detachOwnedMeetingAudioUnlocked(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager
    ) throws -> MeetingAudioDetachResult {
        let hasAudioPath = !(transcription.filePath?.isEmpty ?? true)
        guard hasAudioPath else {
            let result = MeetingAudioDetachResult(removedOwnedAudio: false, hadAudioPath: false)
            try repository.updateFilePath(id: transcription.id, filePath: nil)
            return result
        }
        guard !MeetingAudioFile.isFinalizationInProgress(for: transcription, fileManager: fileManager) else {
            throw TranscriptionAssetCleanupError.meetingAudioFinalizationInProgress
        }
        guard let removalPlan = try meetingAudioRemovalPlan(for: transcription, fileManager: fileManager) else {
            return MeetingAudioDetachResult(removedOwnedAudio: false, hadAudioPath: true)
        }

        try repository.updateMeetingArtifactFolderPath(
            id: transcription.id,
            folderPath: removalPlan.folderURL.path
        )
        do {
            try removeMeetingAudioFiles(removalPlan, fileManager: fileManager)
        } catch let removalError {
            // The candidate set is unordered, so a mid-loop failure can leave the
            // playback file (the one `filePath` points at) already deleted
            // while a source file removal throws. Keep the
            // DB pointer consistent with disk: if the mixed file is gone, clear
            // `filePath` so the row stops advertising playable audio and the
            // retention sweeper stops re-selecting and re-failing on it forever.
            // Re-throw so callers still learn the removal was incomplete.
            if let mixedAudioURL = removalPlan.mixedAudioURL,
               !fileManager.fileExists(atPath: mixedAudioURL.path) {
                do {
                    try repository.updateFilePath(id: transcription.id, filePath: nil)
                } catch {
                    logger.warning(
                        "Failed to clear stranded meeting audio path after partial removal: \(String(describing: error), privacy: .private)"
                    )
                }
            }
            throw removalError
        }
        try repository.updateFilePath(id: transcription.id, filePath: nil)
        return MeetingAudioDetachResult(removedOwnedAudio: true, hadAudioPath: true)
    }

    private static func meetingAudioRemovalPlan(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws -> MeetingAudioRemovalPlan? {
        guard transcription.sourceType == .meeting,
              let filePath = transcription.filePath,
              !filePath.isEmpty else {
            return nil
        }

        let mixedAudioURL = URL(fileURLWithPath: filePath).standardizedFileURL
        let folderURL = (MeetingArtifactStore.sessionFolderURL(for: transcription)
            ?? mixedAudioURL.deletingLastPathComponent())
            .standardizedFileURL

        guard isKnownMeetingFolder(folderURL, fileManager: fileManager) else {
            logger.warning(
                "Refusing to remove meeting audio outside app support: \(folderURL.path, privacy: .private)"
            )
            return nil
        }
        try assertMeetingFolderUnlocked(
            folderURL,
            fileManager: fileManager,
            message: "Refusing to remove audio from locked meeting folder"
        )

        return MeetingAudioRemovalPlan(
            folderURL: folderURL,
            candidates: meetingAudioFileCandidates(mixedAudioURL: mixedAudioURL, folderURL: folderURL),
            mixedAudioURL: mixedAudioURL
        )
    }

    private static func removeMeetingAudioFiles(
        _ plan: MeetingAudioRemovalPlan,
        fileManager: FileManager
    ) throws {
        for candidate in plan.candidates where fileManager.fileExists(atPath: candidate.path) {
            try removeItem(at: candidate, fileManager: fileManager)
        }
    }

    private static func meetingAudioFileCandidates(mixedAudioURL: URL, folderURL: URL) -> Set<URL> {
        var candidates = Set(
            standardMeetingAudioFileNames.map { folderURL.appendingPathComponent($0).standardizedFileURL }
        )
        if mixedAudioURL.deletingLastPathComponent().standardizedFileURL == folderURL,
           managedMeetingAudioExtensions.contains(mixedAudioURL.pathExtension.lowercased()) {
            candidates.insert(mixedAudioURL)
        }
        return candidates
    }

    /// Clears every managed meeting audio file under `directoryPath` and
    /// detaches the affected rows' stored audio paths under a single meeting
    /// media mutation lease held on that exact root, so a future split
    /// preparing/publishing media anywhere under the root cannot observe the
    /// file-removal and repository-detach phases torn apart. Callers that
    /// already do both steps unlocked should migrate to this entry point.
    @discardableResult
    public static func clearManagedMeetingAudio(
        under directoryPath: String,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> [UUID] {
        let rootURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }

        try removeManagedMeetingAudioFilesUnlocked(under: directoryPath, fileManager: fileManager)
        return try repository.clearStoredAudioPathsForMeetingTranscriptions(under: directoryPath)
    }

    public static func removeManagedMeetingAudioFiles(
        under directoryPath: String,
        fileManager: FileManager = .default
    ) throws {
        let rootURL = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL
        guard fileManager.fileExists(atPath: rootURL.path) else { return }

        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }
        try removeManagedMeetingAudioFilesUnlocked(under: directoryPath, fileManager: fileManager)
    }

    private static func removeManagedMeetingAudioFilesUnlocked(
        under directoryPath: String,
        fileManager: FileManager
    ) throws {
        let rootURL = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL
        guard fileManager.fileExists(atPath: rootURL.path) else { return }

        let sessionURLs = try fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        )

        let sessionFolders = sessionURLs.compactMap { sessionURL -> URL? in
            guard let values = try? sessionURL.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory == true else { return nil }
            return sessionURL.standardizedFileURL
        }

        for folderURL in sessionFolders {
            try assertMeetingFolderUnlocked(
                folderURL,
                fileManager: fileManager,
                message: "Refusing bulk audio cleanup while meeting folder is locked"
            )
        }

        for folderURL in sessionFolders {
            try assertMeetingFolderUnlocked(
                folderURL,
                fileManager: fileManager,
                message: "Refusing bulk audio cleanup after meeting folder became locked"
            )
            let plan = MeetingAudioRemovalPlan(
                folderURL: folderURL,
                candidates: try managedMeetingAudioFiles(in: folderURL, fileManager: fileManager),
                mixedAudioURL: nil
            )
            try removeMeetingAudioFiles(plan, fileManager: fileManager)
        }
    }

    static func removeImportedRecording(
        at fileURL: URL,
        fileManager: FileManager,
        importsDirectory: URL = URL(fileURLWithPath: AppPaths.importedRecordingsDir, isDirectory: true)
    ) throws {
        // Resolve only the folder: if the stored path is a symlink, remove the
        // link itself, never whatever it points to.
        let folder = fileURL.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        guard isImportedRecordingFolder(folder, importsDirectory: importsDirectory) else { return }

        try removeItem(at: folder.appendingPathComponent(fileURL.lastPathComponent), fileManager: fileManager)
        removeImportedRecordingFolderIfEmpty(folder, fileManager: fileManager)
    }

    /// Removes the copies in one `imported-recordings/<UUID>/` folder that no
    /// transcription claims, then prunes the folder when it is empty. Call it
    /// once nothing can still save a row for these copies, such as after a
    /// cancelled or finished import.
    public static func removeUnclaimedImportedRecordings(
        in folder: URL,
        importsDirectory: URL = URL(fileURLWithPath: AppPaths.importedRecordingsDir, isDirectory: true),
        fileManager: FileManager = .default,
        isClaimed: (String) -> Bool
    ) {
        let resolvedFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard isImportedRecordingFolder(resolvedFolder, importsDirectory: importsDirectory) else { return }

        let names = (try? fileManager.contentsOfDirectory(atPath: resolvedFolder.path)) ?? []
        for name in names {
            let paths = Set([
                resolvedFolder.appendingPathComponent(name).path,
                folder.standardizedFileURL.appendingPathComponent(name).path,
            ])
            guard !paths.contains(where: isClaimed) else { continue }
            try? removeItem(at: resolvedFolder.appendingPathComponent(name), fileManager: fileManager)
        }
        removeImportedRecordingFolderIfEmpty(resolvedFolder, fileManager: fileManager)
    }

    private static func isImportedRecordingFolder(_ folder: URL, importsDirectory: URL) -> Bool {
        let root = importsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        return folder.deletingLastPathComponent().path == root.path
            && UUID(uuidString: folder.lastPathComponent) != nil
    }

    private static func removeImportedRecordingFolderIfEmpty(_ folder: URL, fileManager: FileManager) {
        if (try? fileManager.contentsOfDirectory(atPath: folder.path).isEmpty) == true {
            try? fileManager.removeItem(at: folder)
        }
    }

    private static func removeDownloadedMediaFile(at fileURL: URL, fileManager: FileManager) throws {
        let downloadsRootURL = URL(fileURLWithPath: AppPaths.youtubeDownloadsDir, isDirectory: true)
            .standardizedFileURL
        let targetURL = fileURL.standardizedFileURL

        guard targetURL.path.hasPrefix(downloadsRootURL.path + "/") else {
            logger.warning(
                "Refusing to remove downloaded-media asset outside app support: \(targetURL.path, privacy: .private)"
            )
            return
        }

        try removeItem(at: targetURL, fileManager: fileManager)
    }

    @discardableResult
    private static func removeMeetingFolder(at folderURL: URL, fileManager: FileManager) throws -> Bool {
        guard isKnownMeetingFolder(folderURL, fileManager: fileManager) else {
            logger.warning(
                "Refusing to remove meeting folder outside app support: \(folderURL.path, privacy: .private)"
            )
            return false
        }
        try assertMeetingFolderUnlocked(
            folderURL,
            fileManager: fileManager,
            message: "Refusing to remove locked meeting folder"
        )
        try removeItem(at: folderURL, fileManager: fileManager)
        return true
    }

    private static func managedMeetingAudioFiles(in folderURL: URL, fileManager: FileManager) throws -> Set<URL> {
        let files = try fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        return Set(files.compactMap { fileURL -> URL? in
            guard
                isManagedMeetingAudioFileName(fileURL.lastPathComponent),
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                values.isRegularFile == true
            else { return nil }
            return fileURL.standardizedFileURL
        })
    }

    private static func assertMeetingFolderUnlocked(
        _ folderURL: URL,
        fileManager: FileManager,
        message: String
    ) throws {
        let lockURL = MeetingRecordingLockFileStore.lockFileURL(for: folderURL)
        guard !fileManager.fileExists(atPath: lockURL.path) else {
            logger.warning("\(message, privacy: .public): \(folderURL.path, privacy: .private)")
            throw TranscriptionAssetCleanupError.removalFailed(
                path: folderURL.path,
                reason: "meeting audio is still awaiting transcription or recovery"
            )
        }
    }

    private static func isKnownMeetingFolder(_ folderURL: URL, fileManager: FileManager) -> Bool {
        let knownRoots = [
            AppPaths.defaultMeetingRecordingsDir,
            AppPaths.meetingRecordingsDir,
        ].map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        }
        if knownRoots.contains(where: { folderURL.path.hasPrefix($0.path + "/") }) {
            return true
        }
        if fileManager.fileExists(atPath: MeetingRecordingMetadataStore.metadataURL(for: folderURL).path) {
            return true
        }
        return hasMeetingArtifactManifest(in: folderURL)
    }

    private static func hasMeetingArtifactManifest(in folderURL: URL) -> Bool {
        let manifestURL = folderURL.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        guard let data = try? Data(contentsOf: manifestURL) else { return false }
        return ((try? JSONDecoder().decode(MeetingArtifactManifestProbe.self, from: data))?.schema) == MeetingArtifactStore.schema
    }

    private static func removeItem(at url: URL, fileManager: FileManager) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            logger.warning(
                "Failed to remove transcription asset at \(url.path, privacy: .private): \(String(describing: error), privacy: .private)"
            )
            throw TranscriptionAssetCleanupError.removalFailed(
                path: url.path,
                reason: error.localizedDescription
            )
        }
    }
}

private struct MeetingArtifactManifestProbe: Decodable {
    let schema: String
}

private struct MeetingAudioRemovalPlan {
    let folderURL: URL
    let candidates: Set<URL>
    /// The audio file `transcription.filePath` points at (the canonical mixed
    /// recording). `nil` for bulk folder cleanup, which has no single owning row.
    let mixedAudioURL: URL?
}
