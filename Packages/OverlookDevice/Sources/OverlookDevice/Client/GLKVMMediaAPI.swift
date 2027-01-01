import Foundation
import OverlookFoundation

public struct GLKVMMSDPartitionDevice: Decodable, Hashable, Sendable {
    public let path: String
    public let size: Int
    public let uuid: String
    public let filesystem: String
    public let label: String
    public let isCurrent: Bool

    public enum CodingKeys: String, CodingKey {
        case path
        case size
        case uuid
        case filesystem
        case label
        case isCurrent = "is_current"
    }
}

public struct GLKVMMSDPartitionShowResult: Decodable, Hashable, Sendable {
    public let devices: [String: GLKVMMSDPartitionDevice]
}

public struct GLKVMMSDWriteImageInfo: Decodable, Hashable, Sendable {
    public let name: String
    public let size: Int
    public let written: Int
}

public struct GLKVMMSDWriteResult: Decodable, Hashable, Sendable {
    public let image: GLKVMMSDWriteImageInfo
}

public struct GLKVMMSDHardwareSummary: Decodable, Hashable, Sendable {
    public let enabled: Bool
    public let online: Bool
    public let busy: Bool
    public let connected: Bool?
    public let cdrom: Bool?
    public let rw: Bool?
    public let image: String?
    public let storageSize: Int64?
    public let storageFree: Int64?

    public init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        let parsedOnline = root["online"]?.flexibleBoolValue ?? false
        online = parsedOnline
        enabled = root["enabled"]?.flexibleBoolValue ?? parsedOnline
        busy = root["busy"]?.flexibleBoolValue ?? false

        let drive = root["drive"]?.objectValue
        let partition = root["drive_partition"]?.objectValue
        if let direct = root["connected"]?.flexibleBoolValue {
            connected = direct
        } else {
            let driveConnected = drive?["connected"]?.flexibleBoolValue
            let partitionConnected = partition?["connected"]?.flexibleBoolValue
            if driveConnected == true || partitionConnected == true {
                connected = true
            } else if driveConnected != nil || partitionConnected != nil {
                connected = false
            } else {
                connected = nil
            }
        }

        cdrom = root["cdrom"]?.flexibleBoolValue ?? drive?["cdrom"]?.flexibleBoolValue
        rw = root["rw"]?.flexibleBoolValue ?? drive?["rw"]?.flexibleBoolValue

        let imageValue = root["image"] ?? drive?["image"]
        image = imageValue?.objectValue?["name"]?.nonEmptyStringValue ?? imageValue?.nonEmptyStringValue

        let storage = root["storage"]?.objectValue
        let firstPart = storage?["parts"]?.objectValue?
            .sorted(by: { $0.key < $1.key })
            .compactMap { $0.value.objectValue }
            .first
        storageSize = root["storage_size"]?.int64Value
            ?? root["storageSize"]?.int64Value
            ?? storage?["size"]?.int64Value
            ?? firstPart?["size"]?.int64Value
        storageFree = root["storage_free"]?.int64Value
            ?? root["storageFree"]?.int64Value
            ?? storage?["free"]?.int64Value
            ?? firstPart?["free"]?.int64Value
    }
}

extension GLKVMClient {
    public func getMsdState() async throws -> GLKVMJSONObject {
        let response = try await request(
            method: "GET",
            path: "api/msd",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMJSONObject>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
        return response.result
    }

    public func getMsdHardwareSummary() async throws -> GLKVMMSDHardwareSummary {
        let response = try await request(
            method: "GET",
            path: "api/msd",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMMSDHardwareSummary>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
        return response.result
    }

    public func setMsdParams(image: String? = nil, cdrom: Bool? = nil, rw: Bool? = nil) async throws {
        var query: [URLQueryItem] = []
        if let image {
            query.append(URLQueryItem(name: "image", value: image))
        }
        if let cdrom {
            query.append(URLQueryItem(name: "cdrom", value: cdrom ? "true" : "false"))
        }
        if let rw {
            query.append(URLQueryItem(name: "rw", value: rw ? "true" : "false"))
        }
        let response = try await request(
            method: "POST",
            path: "api/msd/set_params",
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    public func setMsdConnected(_ connected: Bool) async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/set_connected",
            query: [URLQueryItem(name: "connected", value: connected ? "true" : "false")],
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    public func msdPartitionShow() async throws -> GLKVMMSDPartitionShowResult {
        let response = try await request(
            method: "GET",
            path: "api/msd/partition_show",
            responseType: GLKVMResponse<GLKVMMSDPartitionShowResult>.self
        )
        return response.result
    }

    public func msdPartitionConnect() async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/partition_connect",
            query: [URLQueryItem(name: "path", value: "/dev/block/by-name/media")],
            body: Data(),
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    public func msdPartitionDisconnect() async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/partition_disconnect",
            body: Data(),
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    public func msdPartitionFormat(path: String) async throws {
        _ = try await request(
            method: "GET",
            path: "api/msd/partition_format",
            query: [URLQueryItem(name: "path", value: path)],
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    // Large media must not share the control session's short resource timeout or
    // accumulate the contents of multi-gigabyte images in memory.
    private func mediaSession() -> URLSession {
        let config = session.configuration
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
    }

    private func mediaRequest(_ path: String, image: String, upload: Bool) throws -> URLRequest {
        var query = [URLQueryItem(name: "image", value: image)]
        if upload {
            query += [URLQueryItem(name: "prefix", value: ""), URLQueryItem(name: "remove_incomplete", value: "1")]
        }
        let url = try makeURL(path: path, queryItems: query)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }
        if upload {
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    public func uploadMedia(
        file: URL,
        name: String,
        size: Int64,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let media = mediaSession()
        defer { media.invalidateAndCancel() }
        let request = try mediaRequest("api/msd/write", image: name, upload: true)
        let (data, response) = try await media.upload(
            for: request,
            fromFile: file,
            delegate: MediaTransferDelegate(progress)
        )
        try MediaTransferDelegate.check(response)
        // Some firmware only acknowledges the upload. The caller also checks the
        // refreshed file listing, including the final size, before reporting success.
        let result = try SharedJSON.decode(GLKVMResponse<GLKVMJSONObject>.self, from: data)
        guard result.ok else { throw MediaTransferError.rejected }
        if case .object(let image) = result.result["image"],
           case .int(let written) = image["written"], written != size { throw MediaTransferError.incomplete }
    }

    public func downloadMedia(
        name: String,
        size: Int64,
        destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let media = mediaSession()
        defer { media.invalidateAndCancel() }
        let request = try mediaRequest("api/msd/read", image: name, upload: false)
        let (temp, response) = try await MediaTransferDelegate(progress, maximum: size).download(request, in: media)
        defer { try? FileManager.default.removeItem(at: temp) }
        try MediaTransferDelegate.check(response)
        let received = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let received, received == size else { throw MediaTransferError.incomplete }
        try Task.checkCancellation()
        // Never replace a local file, even if it appeared during the transfer.
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    public func msdWriteRemote(
        url: URL,
        image: String? = nil,
        prefix: String? = nil,
        insecure: Bool? = nil,
        timeout: Double? = nil,
        removeIncomplete: Bool? = nil
    ) async throws -> [GLKVMMSDWriteResult] {
        var query: [URLQueryItem] = [URLQueryItem(name: "url", value: url.absoluteString)]
        if let image {
            query.append(URLQueryItem(name: "image", value: image))
        }
        if let prefix {
            query.append(URLQueryItem(name: "prefix", value: prefix))
        }
        if let insecure {
            query.append(URLQueryItem(name: "insecure", value: insecure ? "true" : "false"))
        }
        if let timeout {
            query.append(URLQueryItem(name: "timeout", value: String(timeout)))
        }
        if let removeIncomplete {
            query.append(URLQueryItem(name: "remove_incomplete", value: removeIncomplete ? "true" : "false"))
        }

        let data = try await requestData(
            method: "POST",
            path: "api/msd/write_remote",
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded"
        )

        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)

        var results: [GLKVMMSDWriteResult] = []
        results.reserveCapacity(lines.count)

        for line in lines {
            let lineData = Data(line.utf8)
            if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMMSDWriteResult>.self, from: lineData) {
                results.append(wrapped.result)
                continue
            }
            if let unwrapped = try? SharedJSON.decode(GLKVMMSDWriteResult.self, from: lineData) {
                results.append(unwrapped)
                continue
            }
        }

        return results
    }

    public func msdRemove(image: String) async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/remove",
            query: [URLQueryItem(name: "image", value: image)],
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    public func msdReset() async throws {
        _ = try await request(
            method: "POST",
            path: "api/msd/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }
}

public enum MediaTransferError: LocalizedError, Sendable {
    case rejected, incomplete
    public var errorDescription: String? {
        switch self {
        case .rejected: "The KVM declined the request. Refresh to check the drive."
        case .incomplete: "The file size could not be verified. Refresh before trying again."
        }
    }
}

public final class MediaTransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let report: @Sendable (Int64) -> Void
    private let maximum: Int64?

    public init(_ report: @escaping @Sendable (Int64) -> Void, maximum: Int64? = nil) {
        self.report = report
        self.maximum = maximum
    }

    public static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw MediaTransferError.rejected
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        report(totalBytesSent)
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let maximum, max(totalBytesExpectedToWrite, totalBytesWritten) > maximum {
            downloadTask.cancel()
            return
        }
        report(totalBytesWritten)
    }

    // The async URLSession.download convenience method skips download progress callbacks.
    // Use a dedicated task delegate and keep the temporary file before its callback returns.
    private var completion: CheckedContinuation<(URL, URLResponse), Error>?
    private var saved: Result<URL, Error>?

    public func download(_ request: URLRequest, in session: URLSession) async throws -> (URL, URLResponse) {
        let task = session.downloadTask(with: request)
        let startLock = NSLock()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation can arrive before the delegate has been installed.
                startLock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    completion = continuation
                    task.delegate = self
                    task.resume()
                }
            }
        } onCancel: { startLock.withLock { task.cancel() } }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        saved = Result {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: path)
            return path
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation = completion else { return }
        completion = nil
        do {
            if let error { throw error }
            guard let saved, let response = task.response else { throw MediaTransferError.incomplete }
            continuation.resume(returning: (try saved.get(), response))
        } catch {
            if let file = try? saved?.get() { try? FileManager.default.removeItem(at: file) }
            continuation.resume(throwing: error)
        }
    }
}
