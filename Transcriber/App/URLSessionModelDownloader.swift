import CryptoKit
import Foundation
import Synchronization
import TranscriberCore

nonisolated struct ModelDownloadProgress: Equatable, Sendable {
    let downloadedBytes: Int64
    let totalBytes: Int64
}

protocol ModelDownloading: Sendable {
    func install(
        _ model: DownloadableModel, manifest: URL, in directory: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws
}

actor URLSessionModelDownloader: ModelDownloading {
    enum InstallError: Error {
        case httpStatus(Int)
        case invalidResponse
        case invalidFile(String)
    }

    typealias Transfer = @Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void
    private let transfer: Transfer

    init(transfer: @escaping Transfer = URLSessionModelDownloader.download) {
        self.transfer = transfer
    }

    func install(
        _ model: DownloadableModel, manifest: URL, in directory: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        let manager = FileManager.default
        let total = model.downloadBytes
        var completed: Int64 = 0
        for file in model.files {
            try Task.checkCancellation()
            let destination = directory.appending(path: file.path)
            let existing = Self.isFile(destination)
            if try !existing || !Self.matchesChecksum(destination, file: file) {
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let previousBytes = completed
                let partial = destination.appendingPathExtension("\(UUID().uuidString).partial")
                defer { try? manager.removeItem(at: partial) }
                try await transfer(file.url, partial) { bytes in
                    progress(ModelDownloadProgress(downloadedBytes: previousBytes + min(bytes, file.bytes), totalBytes: total))
                }
                try Task.checkCancellation()
                try Self.verify(partial, file: file)
                try Task.checkCancellation()
                if existing {
                    _ = try manager.replaceItemAt(destination, withItemAt: partial)
                } else {
                    try manager.moveItem(at: partial, to: destination)
                }
            }
            completed += file.bytes
            progress(ModelDownloadProgress(downloadedBytes: completed, totalBytes: total))
        }
        try Task.checkCancellation()
        // ModelCatalog scans for model.json, so publish it only after the assets are in place.
        let folder = directory.appendingPathComponent(model.id, isDirectory: true)
        do {
            if try ModelCatalog.loadModel(in: folder).id == model.id { return }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, is DecodingError {
        }
        let destination = folder.appendingPathComponent(ModelCatalog.configurationFileName)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(contentsOf: manifest).write(to: destination, options: .atomic)
    }

    nonisolated private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    nonisolated private static func verify(_ url: URL, file: DownloadableModel.File) throws {
        guard try matchesChecksum(url, file: file) else {
            throw InstallError.invalidFile(URL(filePath: file.path).lastPathComponent)
        }
    }

    nonisolated private static func matchesChecksum(_ url: URL, file: DownloadableModel.File) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == file.sha256
    }

    nonisolated private static func download(
        _ url: URL, to partial: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let control = DownloadControl()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                let delegate = DownloadDelegate(partial: partial, result: result, progress: progress)
                let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                control.state.withLock {
                    $0.task = task
                    if $0.cancelled { task.cancel() }
                    else { task.resume() }
                }
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            control.state.withLock {
                $0.cancelled = true
                $0.task?.cancel()
            }
        }
    }

    nonisolated private final class DownloadControl: Sendable {
        let state = Mutex<(task: URLSessionDownloadTask?, cancelled: Bool)>((nil, false))
    }

    nonisolated private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        private let partial: URL
        private let result: CheckedContinuation<Void, any Error>
        private let progress: @Sendable (Int64) -> Void
        private let error = Mutex<(any Error)?>(nil)
        private let lastReportedBytes = Mutex<Int64>(0)

        init(partial: URL, result: CheckedContinuation<Void, any Error>, progress: @escaping @Sendable (Int64) -> Void) {
            self.partial = partial
            self.result = result
            self.progress = progress
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
        ) {
            let shouldReport = lastReportedBytes.withLock { last in
                guard totalBytesWritten - last >= 1_048_576 else { return false }
                last = totalBytesWritten
                return true
            }
            if shouldReport { progress(totalBytesWritten) }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            do {
                guard let http = downloadTask.response as? HTTPURLResponse else { throw InstallError.invalidResponse }
                guard (200..<300).contains(http.statusCode) else { throw InstallError.httpStatus(http.statusCode) }
                try FileManager.default.moveItem(at: location, to: partial)
            } catch {
                self.error.withLock { $0 = error }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error = error ?? self.error.withLock({ $0 }) {
                result.resume(throwing: error)
            } else {
                result.resume()
            }
        }
    }
}
