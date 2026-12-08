import CryptoKit
import Foundation

/// Installs the OpenRamble Voice v3 GGUF build in its own cache. Network access
/// happens only on installation; cached transcription is fully local.
public enum OpenRambleModelStore {
    /// Hugging Face revision resolved when the artifact was pinned.
    static let revision = "23ce47a5671552e4118d420b5022a1910f1b9d63"
    static let modelFilename = "openramble-voice-v3-Q8_0.gguf"
    static let modelSHA256 = "943aac994d64e06f0af6da8203ca14bd62889ace9f63a8239d769a194b451b2f"
    static let modelBytes = 740_363_200
    private static let stampFilename = ".sha256"

    static var directory: URL {
        AppPaths.fluidAudioModelsDirURL.appendingPathComponent("openramble-voice-v3", isDirectory: true)
    }

    static var modelURL: URL {
        directory.appendingPathComponent(modelFilename)
    }

    public static var isInstalled: Bool {
        installed(at: directory)
    }

    static func installed(at directory: URL) -> Bool {
        let stamp = try? String(
            contentsOf: directory.appendingPathComponent(stampFilename), encoding: .utf8)
        guard stamp == modelSHA256 else { return false }
        let file = directory.appendingPathComponent(modelFilename)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return false
        }
        return values.isRegularFile == true && values.fileSize == modelBytes
    }

    public static func download(onProgress: (@Sendable (String) -> Void)? = nil) async throws {
        if !isInstalled {
            try await OpenRambleInstallation.shared.install { fraction in
                onProgress?("Preparing OpenRamble: \(Int(fraction * 100))%")
            }
        }
        try Task.checkCancellation()
    }

    @discardableResult
    public static func delete() -> Bool {
        STTRuntime.removeParakeetModelFiles(at: directory)
    }

    static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard
            let url = URL(
                string:
                    "https://huggingface.co/mikwiseman/openramble-voice-v3-gguf/resolve/\(revision)/\(modelFilename)"
            )
        else {
            throw URLError(.badURL)
        }
        progress(0)
        let transfer = ModelDownloadTransfer(
            expectedBytes: modelBytes, progressScale: 0.95, progress: progress)
        let (temporary, response) = try await transfer.download(from: url)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try validateHTTP(response)
        try Task.checkCancellation()
        try installModel(at: temporary, to: directory)
        progress(1)
    }

    /// Separate from acquisition so the installer can be exercised offline with
    /// a pinned copy of the GGUF file.
    static func installModel(at source: URL, to destination: URL) throws {
        let values = try source.resourceValues(forKeys: [.fileSizeKey])
        guard values.fileSize == modelBytes, try checksum(of: source) == modelSHA256 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let files = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(
            ".openramble-install-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging.appendingPathComponent(modelFilename))
        try modelSHA256.write(
            to: staging.appendingPathComponent(stampFilename), atomically: true, encoding: .utf8)
        try Task.checkCancellation()
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: destination)
        }
    }

    private static func checksum(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 8 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validateHTTP(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
    }
}

/// Coalesces concurrent install attempts so selecting the model while it is
/// already downloading cannot start a second 740 MB transfer.
actor OpenRambleInstallation {
    static let shared = OpenRambleInstallation()

    private let operation: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void
    private var task: Task<Void, Error>?

    init(
        operation: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = {
            progress in
            guard !OpenRambleModelStore.isInstalled else { return }
            try await OpenRambleModelStore.install(progress: progress)
        }
    ) {
        self.operation = operation
    }

    func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        if let task {
            try await task.value
            return
        }
        try Task.checkCancellation()
        let task = Task {
            try await operation(progress)
        }
        self.task = task
        do {
            try await task.value
            self.task = nil
        } catch {
            self.task = nil
            throw error
        }
    }
}
