import Foundation
import Observation
import OverlookFoundation
#if os(iOS) || os(visionOS)
import Synchronization
#endif

private extension JSONValue {
    var map: GLKVMJSONObject? { if case let .object(v) = self { return v }; return nil }
    var flag: Bool? { if case let .bool(v) = self { return v }; return nil }
    var text: String? { if case let .string(v) = self { return v }; return nil }
    var bytes: Int64? { if case let .int(v) = self, v >= 0 { return Int64(v) }; return nil }
    var inProgress: Bool { self != .null && self != .bool(false) && self != .int(0) }
}

public struct MediaFile: Identifiable, Equatable, Sendable {
    public let name: String
    public let size: Int64
    public let complete: Bool
    public let removable: Bool
    public let modified: JSONValue?
    public var id: String { name }
    public var isImage: Bool { ["iso", "img", "bin"].contains((name as NSString).pathExtension.lowercased()) }

    public init(name: String, size: Int64, complete: Bool, removable: Bool, modified: JSONValue?) {
        self.name = name
        self.size = size
        self.complete = complete
        self.removable = removable
        self.modified = modified
    }

    public static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            name != "." && name != ".." && !name.contains("/") && !name.contains("\\") &&
            !name.contains(":") && name.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

public struct MediaSnapshot: Equatable, Sendable {
    public let online, busy: Bool
    public let usb, disc: Bool?
    public let image: String?
    public let cdrom, writable: Bool?
    public let files: [MediaFile]
    public let label: String
    public let capacity, free: Int64?
    public let volume: String?
    public let hasListing: Bool
    public var mounted: Bool { usb == true || disc == true }
    public var canManage: Bool { online && !busy && !mounted && hasListing && (usb != nil || disc != nil) }
    public var canMountUSB: Bool { canManage && usb == false && files.allSatisfy(\.complete) }
    public var canEject: Bool { mounted && !busy }

    public init(_ raw: GLKVMJSONObject) throws {
        guard let online = raw["online"]?.flag, let busy = raw["busy"]?.flag else { throw MediaIssue.unknown }
        self.online = online && raw["enabled"]?.flag != false
        let storage = raw["storage"]?.map
        self.busy = busy || storage?["uploading"]?.inProgress == true || storage?["downloading"]?.inProgress == true
        usb = raw["drive_partition"]?.map?["connected"]?.flag
        let drive = raw["drive"]?.map
        disc = drive?["connected"]?.flag
        cdrom = drive?["cdrom"]?.flag
        writable = drive?["rw"]?.flag
        image = drive?["image"]?.map?["name"]?.text ?? drive?["image"]?.text
        let device = raw["available_devices"]?.map?.values.compactMap(\.map).first { $0["is_current"]?.flag == true }
        let name = device?["label"]?.text ?? ""
        label = name.isEmpty ? "GLKVM" : name
        volume = device?["uuid"]?.text ?? device?["path"]?.text
        let part = storage?["parts"]?.map?.values.compactMap(\.map).first ?? storage
        capacity = part?["size"]?.bytes
        free = part?["free"]?.bytes
        let entries = storage?["images"]?.map
        hasListing = entries != nil
        files = (entries ?? [:]).map { name, entry in
            let details = entry.map
            return MediaFile(name: name, size: details?["size"]?.bytes ?? 0,
                             complete: details?["complete"]?.flag != false && details?["size"]?.bytes != nil,
                             removable: details?["removable"]?.flag ?? true, modified: details?["mod_ts"])
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

public enum MediaIssue: LocalizedError, Sendable {
    case unknown, changed, unsupportedFile, duplicate(String), space, unconfirmed, localExists, badLink
    public var errorDescription: String? {
        switch self {
        case .unknown: "Couldn’t read this KVM’s storage status. Check Virtual Media in the GL.iNet console."
        case .changed: "The drive or session changed. Review the current files and try again."
        case .unsupportedFile: "Choose regular files with simple names. Zip folders before uploading."
        case .duplicate(let name): "“\(name)” is already on the drive. Rename the local file and try again."
        case .space: "There isn’t enough free space on the KVM for this file."
        case .unconfirmed: "The KVM hasn’t confirmed the change. Refresh before trying again."
        case .localExists: "A file with this name already exists. Choose a different folder."
        case .badLink: "Check that the HTTPS link goes directly to a file that fits on the drive. Sign-in pages and redirects aren’t supported."
        }
    }
}

public enum MediaAction: Equatable, Sendable {
    case mountUSB, mountDisc(MediaFile), ejectUSB, ejectDisc, remove(MediaFile)

    public func allowed(on snapshot: MediaSnapshot) -> Bool {
        switch self {
        case .mountUSB: snapshot.canMountUSB
        case .mountDisc(let file):
            snapshot.canManage && snapshot.disc == false && file.isImage && file.complete &&
                MediaFile.validName(file.name) && snapshot.files.contains(file)
        case .ejectUSB: snapshot.canEject && snapshot.usb == true
        case .ejectDisc: snapshot.canEject && snapshot.disc == true
        case .remove(let file):
            snapshot.canManage && file.removable && MediaFile.validName(file.name) && snapshot.files.contains(file)
        }
    }

    public func confirmed(by snapshot: MediaSnapshot) -> Bool {
        guard !snapshot.busy else { return false }
        switch self {
        case .mountUSB: return snapshot.usb == true
        case .mountDisc(let file): return snapshot.disc == true && snapshot.image == file.name && snapshot.cdrom != false && snapshot.writable != true
        case .ejectUSB: return snapshot.usb == false
        case .ejectDisc: return snapshot.disc == false
        case .remove(let file): return snapshot.hasListing && !snapshot.files.contains { $0.name == file.name }
        }
    }
}

#if os(iOS) || os(visionOS)
/// Keeps an on-disk transfer alive without loading a disk image into memory.
public final class MediaStagedFile: Sendable {
    public let url: URL
    private let directory: URL

    public init(name: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
        url = directory.appendingPathComponent(name, isDirectory: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    public static func copyFromFiles(_ source: URL) async throws -> MediaStagedFile {
        try Task.checkCancellation()
        let cancelled = Mutex(false)
        // The worker alone coordinates access; NSFileCoordinator documents cancel() as callable from any thread.
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        let (stream, continuation) = AsyncThrowingStream<MediaStagedFile, Error>.makeStream()
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            cancelled.withLock { $0 = true }
            coordinator.cancel()
        }
        // Cancelling the consumer stops waiting even if the provider is stuck in a read.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let staged = try coordinatedCopy(source, using: coordinator) {
                    if cancelled.withLock({ $0 }) { throw CancellationError() }
                }
                // A cancelled stream drops the result; the staged file then removes its directory.
                continuation.yield(staged)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        var iterator = stream.makeAsyncIterator()
        guard let staged = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return staged
    }

    private static func coordinatedCopy(_ source: URL, using coordinator: NSFileCoordinator,
                                        checkCancellation: () throws -> Void) throws -> MediaStagedFile {
        try checkCancellation()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var copyResult: Result<MediaStagedFile, Error>?
        // Keep all provider reads inside coordinated access; URLSession only sees the app-owned copy.
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            copyResult = Result {
                try checkCancellation()
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw MediaIssue.unsupportedFile }
                try checkCancellation()
                let staged = try MediaStagedFile(name: source.lastPathComponent)
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                try Data().write(to: staged.url)
                let output = try FileHandle(forWritingTo: staged.url)
                defer { try? output.close() }
                func copyChunk() throws -> Bool {
                    try checkCancellation()
                    guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
                    try checkCancellation()
                    try output.write(contentsOf: chunk)
                    return true
                }
                while try autoreleasepool(invoking: copyChunk) {}
                return staged
            }
        }
        try checkCancellation()
        if let coordinationError { throw coordinationError }
        guard let copyResult else { throw MediaIssue.unsupportedFile }
        return try copyResult.get()
    }
}
#endif

@MainActor
@Observable
public final class MediaLibrary: Identifiable {
    public let id = UUID()
    public let target: String
    @ObservationIgnored private let client: GLKVMClient
    @ObservationIgnored private let isCurrent: () -> Bool
    public private(set) var snapshot: MediaSnapshot?
    public private(set) var activity: String?
    public private(set) var fraction: Double?
    public private(set) var transferring = false
    public private(set) var error: String?
    public private(set) var notice: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var transferID: UUID?
    @ObservationIgnored private var closed = false
    public var active: Bool { !closed && isCurrent() }
    public var working: Bool { activity != nil }
    public var canManage: Bool { active && !working && snapshot?.canManage == true }

    public init(target: String, client: GLKVMClient, isCurrent: @escaping () -> Bool) {
        self.target = target
        self.client = client
        self.isCurrent = isCurrent
    }

    public func close() {
        closed = true
        job?.cancel()
    }

    public func cancel() { if transferring { job?.cancel() } }

    private func check() throws {
        try Task.checkCancellation()
        guard active else { throw MediaIssue.changed }
    }

    @discardableResult
    private func read() async throws -> MediaSnapshot {
        try check()
        let latest = try MediaSnapshot(try await client.getMsdState())
        try check()
        snapshot = latest
        return latest
    }

    public func refresh() {
        run("Checking drive…") { try await self.read() }
    }

    private func run(_ title: String, transfer: Bool = false, operation: @escaping () async throws -> Void) {
        guard active, !working else { return }
        error = nil
        notice = nil
        transferring = transfer
        activity = title
        job = Task {
            defer {
                activity = nil
                transferID = nil
                fraction = nil
                transferring = false
                job = nil
            }
            do {
                try check()
                try await operation()
            } catch {
                if active {
                    // A lost response can mean a completed write. Never replay it automatically.
                    self.snapshot = nil
                    if Task.isCancelled {
                        self.notice = "Transfer canceled. Refresh to see the files on the drive."
                    } else if let problem = error as? LocalizedError, let message = problem.errorDescription {
                        self.error = message
                    } else if let issue = error as? GLKVMClient.ClientError, case .httpError(let code, _) = issue {
                        self.error = "KVM request failed (HTTP \(code)). Check the device and refresh."
                    } else {
                        self.error = "Couldn’t verify the drive. Check the connection and refresh."
                    }
                }
            }
        }
    }

    public func perform(_ action: MediaAction) {
        guard let before = snapshot, action.allowed(on: before) else { return }
        run("Updating drive…") {
            let current = try await self.read()
            guard current == before, action.allowed(on: current) else { throw MediaIssue.changed }
            switch action {
            case .mountUSB:
                try await self.client.msdPartitionConnect()
            case .mountDisc(let file):
                try await self.client.setMsdParams(image: file.name, cdrom: true, rw: false)
                let updated = try await self.read()
                guard updated.volume == current.volume, updated.image == file.name,
                      updated.cdrom != false, updated.writable != true, action.allowed(on: updated) else { throw MediaIssue.changed }
                try await self.client.setMsdConnected(true)
            case .ejectUSB:
                try await self.client.msdPartitionDisconnect()
            case .ejectDisc:
                try await self.client.setMsdConnected(false)
            case .remove(let file):
                try await self.client.msdRemove(image: file.name)
            }
            for delay in [0, 300, 650, 1200, 1800] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                if action.confirmed(by: try await self.read()) { return }
            }
            throw MediaIssue.unconfirmed
        }
    }

    private func progress(_ size: Int64) -> @Sendable (Int64) -> Void {
        let id = UUID()
        transferID = id
        fraction = 0
        return { [weak self] bytes in
            Task { @MainActor in
                guard let self, self.transferID == id, size > 0 else { return }
                let done = min(1, Double(bytes) / Double(size))
                if done == 1 || done - (self.fraction ?? 0) >= 0.005 { self.fraction = done }
            }
        }
    }

    public static func directLink(_ input: String) -> URL? {
        guard let link = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme?.lowercased() == "https", link.host?.isEmpty == false,
              link.user == nil, link.password == nil, link.fragment == nil else { return nil }
        return link.url
    }

    // Public file links use a separate, ephemeral download. Never send the KVM's
    // credentials to the file host or ask the device to fetch an arbitrary URL.
    public func importLink(_ url: URL, name: String, configuration: URLSessionConfiguration = .ephemeral) {
        guard canManage, let before = snapshot, Self.directLink(url.absoluteString) != nil,
              MediaFile.validName(name) else { return }
        run("Fetching \(name)…", transfer: true) {
            let state = try await self.read()
            guard state.canManage, state.volume == before.volume else { throw MediaIssue.changed }
            guard !state.files.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
                else { throw MediaIssue.duplicate(name) }
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let temp: URL
            do {
                let transfer = MediaTransferDelegate({ _ in }, maximum: state.free)
                let (file, response) = try await transfer.download(URLRequest(url: url), in: session)
                temp = file
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      response.mimeType != "text/html" else {
                    try? FileManager.default.removeItem(at: file)
                    throw MediaIssue.badLink
                }
            } catch { throw MediaIssue.badLink }
            defer { try? FileManager.default.removeItem(at: temp) }
            try await self.send(temp, name: name, drive: before, title: "Uploading \(name)")
            self.notice = "File imported"
        }
    }

    private func send(_ url: URL, name: String, drive: MediaSnapshot, title: String) async throws {
        try check()
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let bytes = values.fileSize else { throw MediaIssue.unsupportedFile }
        let current = try await read()
        guard current.volume == drive.volume, current.canManage else { throw MediaIssue.changed }
        guard !current.files.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { throw MediaIssue.duplicate(name) }
        if let free = current.free, bytes > free { throw MediaIssue.space }
        activity = title
        try await client.uploadMedia(file: url, name: name, size: Int64(bytes), progress: progress(Int64(bytes)))
        for delay in [0, 250, 600, 1200] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let result = try await read()
            guard result.volume == drive.volume else { throw MediaIssue.changed }
            if !result.busy && result.files.contains(where: { $0.name == name && $0.size == bytes && $0.complete }) {
                return
            }
        }
        throw MediaIssue.unconfirmed
    }

    public func upload(_ urls: [URL]) {
        guard canManage, !urls.isEmpty, let before = snapshot else { return }
        run("Preparing files…", transfer: true) {
            for (index, url) in urls.enumerated() {
                try self.check()
                guard url.isFileURL, MediaFile.validName(url.lastPathComponent) else { throw MediaIssue.unsupportedFile }
                let name = url.lastPathComponent
                let title = urls.count > 1 ? "Uploading \(index + 1) of \(urls.count) · \(name)" : "Uploading \(name)"
                #if os(iOS) || os(visionOS)
                self.activity = "Preparing \(name)…"
                self.transferID = nil
                self.fraction = nil
                let staged = try await MediaStagedFile.copyFromFiles(url)
                defer { withExtendedLifetime(staged) {} }
                try await self.send(staged.url, name: name, drive: before, title: title)
                #else
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try await self.send(url, name: name, drive: before, title: title)
                #endif
            }
            self.notice = urls.count == 1 ? "File uploaded" : "\(urls.count) files uploaded"
        }
    }

    public func download(_ file: MediaFile, to folder: URL) {
        guard canManage, let before = snapshot, file.complete, MediaFile.validName(file.name),
              folder.isFileURL, before.files.contains(file) else { return }
        run("Downloading \(file.name)", transfer: true) {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            let target = folder.appendingPathComponent(file.name, isDirectory: false)
            guard !FileManager.default.fileExists(atPath: target.path) else { throw MediaIssue.localExists }
            try await self.receive(file, drive: before, destination: target)
            self.notice = "Saved to \(folder.lastPathComponent)"
        }
    }

    private func receive(_ file: MediaFile, drive: MediaSnapshot, destination: URL) async throws {
        let current = try await read()
        guard current.canManage && current.volume == drive.volume && current.files.contains(file)
            else { throw MediaIssue.changed }
        try await client.downloadMedia(name: file.name, size: file.size, destination: destination,
                                       progress: progress(file.size))
        try check()
    }

    #if os(iOS) || os(visionOS)
    public func prepareExport(_ file: MediaFile, onReady: @escaping (MediaStagedFile) -> Void) {
        guard canManage, let before = snapshot, file.complete, MediaFile.validName(file.name),
              before.files.contains(file) else { return }
        run("Downloading \(file.name)", transfer: true) {
            let staged = try MediaStagedFile(name: file.name)
            try await self.receive(file, drive: before, destination: staged.url)
            onReady(staged)
        }
    }

    public func didExport() {
        if active { notice = "Saved to Files" }
    }
    #endif
}
