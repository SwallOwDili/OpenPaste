import Foundation
import CryptoKit

struct ImportProgress {
    var phase: String
    var completed: Int
    var total: Int
    var bytes: Int = 0
    var fraction: Double { total > 0 ? min(1, Double(completed) / Double(total)) : 0 }
}
private struct DiskPart: Codable { let type: String; let blob: String; let size: Int }
private struct DiskClip: Codable { var clip: Clip; let parts: [[DiskPart]] }
private struct DiskArchive: Codable { let version: Int; let clips: [DiskClip]; let boards: [Board]; var sync: SyncIndex? = nil }
final class ImportStaging {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenPaste-import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func store(_ parts: [[ClipPart]]) throws -> [[ClipPart]] {
        try parts.map { try $0.map { part in
            let id = HistoryStorage.digest(part.data)
            let url = root.appendingPathComponent(id)
            if !FileManager.default.fileExists(atPath: url.path) {
                try part.data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            return ClipPart(type: part.type, data: try Data(contentsOf: url, options: .mappedIfSafe), storageID: id)
        } }
    }
}
enum HistoryStorage {
    private static let hexDigits = Array("0123456789abcdef".utf8)
    // Table lookup is ~25x faster than String(format:) per byte; digests are computed for every clip on load.
    static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in bytes { out.append(hexDigits[Int(byte >> 4)]); out.append(hexDigits[Int(byte & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }
    static func digest(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    static func validID(_ id: String) -> Bool { id.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func freeBytes(at root: URL) throws -> Int {
        let values = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let value = values.volumeAvailableCapacityForImportantUsage { return Int(clamping: value) }
        return (try FileManager.default.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber)?.intValue ?? 0
    }
    private enum BlobState { case missing, invalid, regular(size: Int) }
    /// The one rule shared by read and write for an attachment path: it must be a regular file
    /// inside the blobs folder; a symlink is accepted only if it resolves to such a file there.
    private static func blobState(_ file: URL, resolvedFolder: URL) -> BlobState {
        var link = stat()
        guard lstat(file.path, &link) == 0 else { return .missing }
        var info = link
        if link.st_mode & S_IFMT == S_IFLNK {
            guard stat(file.path, &info) == 0 else { return .missing }
            guard file.resolvingSymlinksInPath().deletingLastPathComponent() == resolvedFolder else { return .invalid }
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .invalid }
        return .regular(size: Int(info.st_size))
    }
    static func read(from url: URL, contentRoot: URL? = nil) throws -> Archive {
        try readSnapshot(from: url, contentRoot: contentRoot).archive
    }
    /// The archive and, for synchronized manifests, its sync index, from a single parse of the manifest.
    /// `onBatch` receives the verified clips in manifest order, a small first batch and then larger ones, as soon as each
    /// batch is read; the full archive is still returned (or an error thrown) at the end.
    static func readSnapshot(from url: URL, contentRoot: URL? = nil, onBatch: ((_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void)? = nil) throws -> (archive: Archive, sync: SyncIndex?) {
        try DataDirectory.ready(url)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let disk: DiskArchive
        do {
            disk = try JSONDecoder().decode(DiskArchive.self, from: data)
        } catch DecodingError.keyNotFound(let key, let context) where key.stringValue == "version" && context.codingPath.isEmpty {
            // Older releases stored all clipboard bytes inline and had no version; keep that migration path.
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            onBatch?(archive.clips, archive.boards, archive.clips.count)
            return (archive, nil)
        }
        guard disk.version == 2 else { throw PasteImport.failure("历史数据版本不受支持") }
        let folder = (contentRoot ?? url.deletingLastPathComponent()).appendingPathComponent("blobs", isDirectory: true)
        // Per-attachment filesystem probes dominated cold start (~1.1 s for 7,500 files):
        // resolve the folder and iCloud state once, and avoid URL calls that stat the disk.
        let resolvedFolder = folder.resolvingSymlinksInPath()
        let folderPath = folder.path
        let checkPlaceholders = DataDirectory.isCloud(folder)
        func verified(_ item: DiskClip) throws -> Clip {
            // Each attachment's download-state query leaves autoreleased file attributes; drop them per clip, not per read.
            try autoreleasepool {
                var clip = item.clip
                clip.parts = try item.parts.map { try $0.map { part in
                    guard validID(part.blob) else { throw PasteImport.failure("历史内容路径无效") }
                    let path = URL(fileURLWithPath: folderPath + "/" + part.blob, isDirectory: false)
                    if checkPlaceholders { try DataDirectory.ready(path) }
                    guard case .regular(let size) = blobState(path, resolvedFolder: resolvedFolder), size == part.size,
                          let content = try? Data(contentsOf: path, options: .mappedIfSafe), content.count == part.size else {
                        // Missing placeholders must still report the iCloud download state, as before.
                        if !checkPlaceholders { try DataDirectory.ready(path) }
                        throw PasteImport.failure("历史内容文件缺失或损坏")
                    }
                    return ClipPart(type: part.type, data: content, storageID: part.blob)
                } }
                return clip
            }
        }
        // A cold start pays one metadata read per attachment. Local folders read each batch on several threads, which
        // lets the disk serve the reads concurrently; iCloud folders stay serial because placeholder queries may
        // start downloads.
        let workers = checkPlaceholders ? 1 : max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let total = disk.clips.count
        var clips: [Clip] = []
        clips.reserveCapacity(total)
        var start = 0
        while start < total {
            let end = min(total, start + (start == 0 ? firstBatchSize : batchSize))
            let count = end - start
            var batch = [Clip?](repeating: nil, count: count)
            var failures = [Error?](repeating: nil, count: count)
            if workers == 1 || count < 2 {
                for offset in 0..<count {
                    do { batch[offset] = try verified(disk.clips[start + offset]) } catch { failures[offset] = error; break }
                }
            } else {
                batch.withUnsafeMutableBufferPointer { results in
                    failures.withUnsafeMutableBufferPointer { errors in
                        let results = results, errors = errors
                        DispatchQueue.concurrentPerform(iterations: min(workers, count)) { worker in
                            var offset = worker
                            while offset < count {
                                do { results[offset] = try verified(disk.clips[start + offset]) } catch { errors[offset] = error }
                                offset += workers
                            }
                        }
                    }
                }
            }
            // Report the first failure in manifest order, so the message does not depend on thread timing.
            if let failure = failures.lazy.compactMap({ $0 }).first { throw failure }
            let ready = batch.map { $0! }
            clips.append(contentsOf: ready)
            onBatch?(ready, disk.boards, total)
            start = end
        }
        if total == 0 { onBatch?([], disk.boards, 0) }
        return (Archive(clips: clips, boards: disk.boards), disk.sync)
    }
    /// The first batch is small so the newest history appears at once; later batches amortize the main-thread install.
    static let firstBatchSize = 50
    static let batchSize = 500
    static func syncIndex(from url: URL) throws -> SyncIndex? {
        try JSONDecoder().decode(DiskArchive.self, from: Data(contentsOf: url)).sync
    }
    static func write(_ archive: Archive, to url: URL, phase: String = "保存内容", progress: ((ImportProgress) -> Void)? = nil, sync: SyncIndex? = nil) throws {
        let folder = url.deletingLastPathComponent().appendingPathComponent("blobs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let resolvedFolder = folder.resolvingSymlinksInPath()
        var written = 0
        var records: [DiskClip] = []
        var lastUpdate = Date.distantPast
        progress?(ImportProgress(phase: phase, completed: 0, total: archive.clips.count))
        for (index, clip) in archive.clips.enumerated() {
            try autoreleasepool {
                let parts = try clip.parts.map { try $0.map { part -> DiskPart in
                    let id = part.storageID.flatMap { validID($0) ? $0 : nil } ?? digest(part.data)
                    let file = folder.appendingPathComponent(id, isDirectory: false)
                    // Same rule as read: an existing attachment must be a regular file inside blobs
                    // (symlinks only if they resolve inside it) with the expected size. A dangling
                    // link counts as missing and is replaced by the atomic write.
                    switch blobState(file, resolvedFolder: resolvedFolder) {
                    case .regular(let size):
                        guard size == part.data.count else { throw PasteImport.failure("已有内容文件损坏") }
                    case .invalid:
                        throw PasteImport.failure("已有内容文件损坏")
                    case .missing:
                        try part.data.write(to: file, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                    }
                    written += part.data.count
                    return DiskPart(type: part.type, blob: id, size: part.data.count)
                } }
                var metadata = clip; metadata.parts = []
                records.append(DiskClip(clip: metadata, parts: parts))
            }
            if Date().timeIntervalSince(lastUpdate) > 0.1 || index == archive.clips.count - 1 {
                lastUpdate = Date(); progress?(ImportProgress(phase: phase, completed: index + 1, total: archive.clips.count, bytes: written))
            }
        }
        progress?(ImportProgress(phase: "保存索引", completed: 0, total: 0, bytes: written))
        let data = try JSONEncoder().encode(DiskArchive(version: 2, clips: records, boards: archive.boards, sync: sync))
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// Every attachment the archive refers to (the stored id, or the content digest for parts not yet written back).
    static func referencedBlobs(_ archive: Archive) -> Set<String> {
        Set(archive.clips.flatMap(\.parts).flatMap { $0 }.map { $0.storageID.flatMap { validID($0) ? $0 : nil } ?? digest($0.data) })
    }
    // Preserve references in every manifest/backup and the in-memory undo history.
    // Automatic callers must only collect local roots/caches, never shared cloud attachments.
    static func managedManifest(_ name: String) -> Bool {
        name == "history.json" || (["device-", "before-directory-change-", "before-paste-import-", "migration-"].contains { name.hasPrefix($0) } && name.hasSuffix(".json"))
    }
    static func collectUnused(at root: URL, preserving clips: [Clip] = [], now: Date = Date(), grace: TimeInterval = 0,
                              conflicts: (URL) -> [URL] = { (NSFileVersion.unresolvedConflictVersionsOfItem(at: $0) ?? []).map(\.url) }) throws {
        let fm = FileManager.default
        var retained = Set(clips.flatMap(\.parts).flatMap { $0 }.map { $0.storageID ?? digest($0.data) })
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        // Placeholder backups matter too: never infer their references from absence.
        for file in files where file.lastPathComponent.hasPrefix(".") && file.lastPathComponent.hasSuffix(".icloud") {
            let name = String(file.lastPathComponent.dropFirst().dropLast(7))
            if managedManifest(name) { throw PasteImport.failure("iCloud 索引或备份未下载，暂停附件清理") }
        }
        func retain(_ file: URL) throws {
            try DataDirectory.ready(file)
            let data = try Data(contentsOf: file)
            if let disk = try? JSONDecoder().decode(DiskArchive.self, from: data) {
                guard disk.version == 2 else { throw PasteImport.failure("不支持的索引版本，停止附件清理") }
                retained.formUnion(disk.clips.flatMap(\.parts).flatMap { $0 }.map(\.blob))
            } else {
                // An unreadable manifest must never be interpreted as an empty history.
                _ = try JSONDecoder().decode(Archive.self, from: data)
            }
        }
        for file in files where managedManifest(file.lastPathComponent) {
            try retain(file)
            for version in conflicts(file) { try retain(version) }
        }
        let folder = root.appendingPathComponent("blobs")
        guard fm.fileExists(atPath: folder.path) else { return }
        for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]) {
            let values = try file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard validID(file.lastPathComponent), !retained.contains(file.lastPathComponent), values.isRegularFile == true, values.isSymbolicLink != true,
                  now.timeIntervalSince(values.contentModificationDate ?? now) >= grace else { continue }
            try fm.removeItem(at: file)
        }
    }

}
