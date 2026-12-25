#if os(iOS)
import Foundation

/// A store that receives changes from other devices while the app runs.
protocol LiveStore: SaveStore {
    /// Can block, so call it off the main thread.
    func open() -> SaveSync.Availability
    /// True after the store listed its files for the first time.
    var isReady: Bool { get }
    /// Called on the main thread when the files in the store change.
    var onChange: (() -> Void)? { get set }
    /// True if the last set of this device reached the server.
    func isUploaded(device: String) -> Bool
}

/// Keeps the sets in the app's iCloud container, in a folder that the Files app
/// does not show.
final class ICloudStore: LiveStore {
    private struct Closed: Error {}

    private let query = NSMetadataQuery()
    private let lock = NSLock()
    private var folder: URL?
    /// The files that iCloud knows by name, and whether the newest contents are here.
    private var listed: [String: (url: URL, isCurrent: Bool)] = [:]
    private var gathered = false
    var onChange: (() -> Void)?

    var isReady: Bool { lock.withLock { gathered } }

    func open() -> SaveSync.Availability {
        if lock.withLock({ folder != nil }) { return .available }
        // nil selects the first container in the app's entitlements.
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
            return FileManager.default.ubiquityIdentityToken == nil ? .signedOut : .notInBuild
        }
        let folder = container.appendingPathComponent("SaveSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.withLock { self.folder = folder }
        DispatchQueue.main.async { self.startQuery() }
        return .available
    }

    private func startQuery() {
        query.searchScopes = [NSMetadataQueryUbiquitousDataScope]
        query.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*.\(SaveSet.fileExtension)")
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in self?.list() }
        }
        query.start()
    }

    private func list() {
        query.disableUpdates()
        var files: [String: (url: URL, isCurrent: Bool)] = [:]
        for case let item as NSMetadataItem in query.results {
            guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { continue }
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            files[url.lastPathComponent] = (url, status == NSMetadataUbiquitousItemDownloadingStatusCurrent)
        }
        query.enableUpdates()
        lock.withLock { (listed, gathered) = (files, true) }
        onChange?()
    }

    func read() throws -> StoreContents {
        let (folder, listed) = lock.withLock { (self.folder, self.listed) }
        guard let folder else { throw Closed() }
        var files = listed
        // A file that this device just wrote can be missing from the query.
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where url.pathExtension == SaveSet.fileExtension && files[url.lastPathComponent] == nil {
            let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
            files[url.lastPathComponent] = (url, status == nil || status == .current)
        }
        var contents = StoreContents()
        for (url, isCurrent) in files.values {
            contents.add(device: url.deletingPathExtension().lastPathComponent) {
                guard isCurrent else {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    throw Closed()
                }
                return try coordinatedRead(url)
            }
        }
        return contents
    }

    private func coordinatedRead(_ url: URL) throws -> Data {
        var result = Result<Data, Error>.failure(Closed()), failure: NSError?
        // Without this option, the coordinator can wait for a download.
        NSFileCoordinator().coordinate(readingItemAt: url, options: .immediatelyAvailableMetadataOnly, error: &failure) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let failure { throw failure }
        return try result.get()
    }

    private func file(_ device: String) -> URL? {
        lock.withLock { folder }?.appendingPathComponent("\(device).\(SaveSet.fileExtension)")
    }

    func write(_ set: SaveSet) throws {
        guard let url = file(set.device) else { throw Closed() }
        let data = try set.encoded()
        var result = Result<Void, Error>.failure(Closed()), failure: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &failure) { url in
            result = Result { try data.write(to: url, options: .atomic) }
        }
        if let failure { throw failure }
        try result.get()
    }

    func isUploaded(device: String) -> Bool {
        guard let url = file(device) else { return false }
        return (try? url.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]).ubiquitousItemIsUploaded) == true
    }
}

#if targetEnvironment(simulator)
/// For tests: two apps or two Simulators share a folder on the Mac.
extension FolderStore: LiveStore {
    func open() -> SaveSync.Availability { .available }
    var isReady: Bool { true }
    var onChange: (() -> Void)? { get { nil } set {} }
    func isUploaded(device: String) -> Bool { true }
}
#endif
#endif
