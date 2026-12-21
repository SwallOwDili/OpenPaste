import AppKit

struct SyncRevision: Codable, Equatable {
    var time: Double
    var deleted: Bool
    var signature: String
}
struct SyncIndex: Codable {
    var clips: [String: SyncRevision] = [:]
    var boards: [String: SyncRevision] = [:]
}
struct SyncSnapshot {
    var archive: Archive
    var index: SyncIndex
}
/// Spacing of automatic reads after failures: 5 s, doubling, at most 5 minutes; a success resets it.
struct SyncRetryBackoff {
    static let first: TimeInterval = 5
    static let limit: TimeInterval = 300
    private(set) var delay: TimeInterval = 0
    private(set) var notBefore = Date.distantPast
    func allows(_ now: Date = Date()) -> Bool { now >= notBefore }
    mutating func failed(at now: Date = Date()) {
        delay = min(max(delay * 2, Self.first), Self.limit)
        notBefore = now.addingTimeInterval(delay)
    }
    mutating func succeeded() { delay = 0; notBefore = .distantPast }
}
enum DataDirectory {
    static var defaultRoot: URL { AppEnvironment.current.defaultDataRoot }
    static func deviceID(defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: "dataDeviceID"), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString; defaults.set(id, forKey: "dataDeviceID"); return id
    }
    static func isCloud(_ root: URL) -> Bool {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents").path + "/"
        return root.standardizedFileURL.path.hasPrefix(cloud) || (try? root.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
    }
    static func cacheURL(_ root: URL) -> URL {
        defaultRoot.deletingLastPathComponent().appendingPathComponent("OpenPaste-sync-cache").appendingPathComponent(HistoryStorage.digest(Data(root.standardizedFileURL.path.utf8))).appendingPathComponent("history.json")
    }
    static func cached(_ root: URL) throws -> SyncSnapshot? {
        let url = cacheURL(root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let read = try HistoryStorage.readSnapshot(from: url)
        return SyncSnapshot(archive: read.archive, index: read.sync ?? baseline(read.archive).index)
    }
    static func cache(_ snapshot: SyncSnapshot, root: URL) throws {
        try HistoryStorage.write(snapshot.archive, to: cacheURL(root), sync: snapshot.index)
    }
    static func ready(_ url: URL) throws {
        let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
        if FileManager.default.fileExists(atPath: placeholder.path) {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw PasteImport.failure("iCloud 内容正在下载，请稍后重试")
        }
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]), values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus, status != .current {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw PasteImport.failure("iCloud 内容正在下载，请稍后重试")
        }
    }
    static func coordinated<T>(_ url: URL, writing: Bool, _ action: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<T, Error>?
        let accessor: (URL) -> Void = { path in result = Result { try action(path) } }
        if writing { coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError, byAccessor: accessor) }
        else { coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor) }
        if let error = coordinationError { throw error }
        guard let result else { throw PasteImport.failure("无法访问数据目录") }
        return try result.get()
    }
    static func manifests(_ root: URL) throws -> [URL] {
        try ready(root)
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        for file in files where file.lastPathComponent.hasPrefix(".device-") && file.lastPathComponent.hasSuffix(".json.icloud") {
            let name = String(file.lastPathComponent.dropFirst().dropLast(7))
            try ready(root.appendingPathComponent(name))
        }
        return files.filter { $0.lastPathComponent.hasPrefix("device-") && $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }
    static func usesSync(_ root: URL) -> Bool { isCloud(root) || ((try? manifests(root).isEmpty) == false) }
    static func stamp(_ root: URL) throws -> String {
        try stampEntries(root).sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "|")
    }
    static func manifestName(device: String) -> String { "device-\(device).json" }
    /// Modification time and size of every device manifest, by file name.
    static func stampEntries(_ root: URL) throws -> [String: String] {
        var entries: [String: String] = [:]
        for url in try manifests(root) { entries[url.lastPathComponent] = try stampEntry(url) }
        return entries
    }
    static func stampEntry(_ url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return "\(values.contentModificationDate?.timeIntervalSince1970 ?? 0):\(values.fileSize ?? 0)"
    }
    /// This device's manifest entry right now; nil when it does not exist.
    static func ownStampEntry(_ root: URL, device: String) -> String? {
        let url = root.appendingPathComponent(manifestName(device: device))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? stampEntry(url)
    }
    /// The stamp of the other devices' manifests only: this device's own writes do not change it.
    static func remoteStamp(_ entries: [String: String], device: String) -> String {
        let own = manifestName(device: device)
        return entries.filter { $0.key != own }.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "|")
    }
    static func clipSignature(_ clip: Clip) -> String {
        var metadata = clip; metadata.cachedDigest = clip.fingerprint; metadata.parts = []; metadata.boards.sort { $0.uuidString < $1.uuidString }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return HistoryStorage.digest((try? encoder.encode(metadata)) ?? Data())
    }
    static func boardSignature(_ board: Board) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return HistoryStorage.digest((try? encoder.encode(board)) ?? Data())
    }
    static func baseline(_ archive: Archive) -> SyncSnapshot {
        SyncSnapshot(archive: archive, index: SyncIndex(clips: Dictionary(archive.clips.map { ($0.id.uuidString, SyncRevision(time: 0, deleted: false, signature: clipSignature($0))) }, uniquingKeysWith: { a, _ in a }), boards: Dictionary(archive.boards.map { ($0.id.uuidString, SyncRevision(time: 0, deleted: false, signature: boardSignature($0))) }, uniquingKeysWith: { a, _ in a })))
    }
    static func newer(_ a: SyncRevision, _ b: SyncRevision) -> Bool {
        if a.time != b.time { return a.time > b.time }
        if a.deleted != b.deleted { return a.deleted }
        return a.signature > b.signature
    }
    static func merge(_ a: SyncSnapshot, _ b: SyncSnapshot) -> SyncSnapshot {
        var index = a.index
        var clips = Dictionary(a.archive.clips.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { x, _ in x })
        var boards = Dictionary(a.archive.boards.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { x, _ in x })
        let otherClips = Dictionary(b.archive.clips.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { x, _ in x })
        let otherBoards = Dictionary(b.archive.boards.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { x, _ in x })
        for (id, revision) in b.index.clips where index.clips[id].map({ newer(revision, $0) }) ?? true { index.clips[id] = revision; clips[id] = revision.deleted ? nil : otherClips[id] }
        for (id, revision) in b.index.boards where index.boards[id].map({ newer(revision, $0) }) ?? true { index.boards[id] = revision; boards[id] = revision.deleted ? nil : otherBoards[id] }
        let validBoards = Set(boards.values.map(\.id))
        let validClips: [Clip] = clips.values.map { item in
            var clip = item
            clip.boards.removeAll { !validBoards.contains($0) }
            return clip
        }
        let orderedClips = validClips.sorted { lhs, rhs in
            if lhs.created == rhs.created { return lhs.id.uuidString < rhs.id.uuidString }
            return lhs.created > rhs.created
        }
        return SyncSnapshot(archive: Archive(clips: orderedClips, boards: boards.values.sorted { $0.id.uuidString < $1.id.uuidString }), index: index)
    }
    static func equivalent(_ a: Clip, _ b: Clip) -> Bool {
        guard a.created == b.created, a.source == b.source, a.sourceID == b.sourceID, a.kind == b.kind, a.title == b.title, a.text == b.text, Set(a.boards) == Set(b.boards), a.ocrText == b.ocrText, a.userLabel == b.userLabel, a.linkTitle == b.linkTitle else { return false }
        if let first = a.cachedDigest, let second = b.cachedDigest { return first == second }
        return a.parts == b.parts
    }
    static func changes(_ archive: Archive, from baseline: SyncSnapshot, at time: Double = Date().timeIntervalSince1970) -> SyncSnapshot {
        var next = SyncSnapshot(archive: archive, index: baseline.index)
        let previousClips = Dictionary(baseline.archive.clips.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let previousBoards = Dictionary(baseline.archive.boards.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let ids = Set(archive.clips.map { $0.id.uuidString }), boardIDs = Set(archive.boards.map { $0.id.uuidString })
        for clip in archive.clips {
            let id = clip.id.uuidString
            if let previous = previousClips[id], baseline.index.clips[id]?.deleted == false, equivalent(clip, previous) { continue }
            let signature = clipSignature(clip)
            if baseline.index.clips[id]?.signature != signature || baseline.index.clips[id]?.deleted == true { next.index.clips[id] = SyncRevision(time: max(time, (baseline.index.clips[id]?.time ?? 0) + 0.000001), deleted: false, signature: signature) }
        }
        for (id, revision) in baseline.index.clips where !revision.deleted && !ids.contains(id) { next.index.clips[id] = SyncRevision(time: max(time, revision.time + 0.000001), deleted: true, signature: "") }
        for board in archive.boards {
            let id = board.id.uuidString
            if let previous = previousBoards[id], baseline.index.boards[id]?.deleted == false, previous.name == board.name, previous.color == board.color { continue }
            let signature = boardSignature(board)
            if baseline.index.boards[id]?.signature != signature || baseline.index.boards[id]?.deleted == true { next.index.boards[id] = SyncRevision(time: max(time, (baseline.index.boards[id]?.time ?? 0) + 0.000001), deleted: false, signature: signature) }
        }
        for (id, revision) in baseline.index.boards where !revision.deleted && !boardIDs.contains(id) { next.index.boards[id] = SyncRevision(time: max(time, revision.time + 0.000001), deleted: true, signature: "") }
        return next
    }
    static func load(_ root: URL, onBatch: ((_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void)? = nil) throws -> SyncSnapshot {
        try load(root, manifestFiles: manifests(root), onBatch: onBatch)
    }
    /// Only a single local `history.json` is delivered in batches; synchronized manifests are merged first and
    /// delivered whole by the caller.
    private static func load(_ root: URL, manifestFiles files: [URL], onBatch: ((_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void)? = nil) throws -> SyncSnapshot {
        if files.isEmpty {
            let url = root.appendingPathComponent("history.json")
            try ready(url)
            return try FileManager.default.fileExists(atPath: url.path) ? baseline(HistoryStorage.readSnapshot(from: url, onBatch: onBatch).archive) : baseline(Archive())
        }
        var snapshot = baseline(Archive())
        for file in files {
            let other = try coordinated(file, writing: false) { path -> SyncSnapshot in
                try ready(path)
                let read = try HistoryStorage.readSnapshot(from: path)
                return SyncSnapshot(archive: read.archive, index: read.sync ?? baseline(read.archive).index)
            }
            snapshot = merge(snapshot, other)
            // iCloud may retain a conflicting version when a device identity was cloned.
            for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: file) ?? [] {
                let read = try HistoryStorage.readSnapshot(from: version.url, contentRoot: root)
                snapshot = merge(snapshot, SyncSnapshot(archive: read.archive, index: read.sync ?? baseline(read.archive).index))
            }
        }
        return snapshot
    }
    static func loadRecoveryTarget(_ root: URL) throws -> SyncSnapshot {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
        if exists, !isDirectory.boolValue { throw PasteImport.failure("目标路径不是文件夹") }
        var snapshot: SyncSnapshot
        if exists {
            let files = try manifests(root)
            snapshot = try load(root, manifestFiles: files)
        } else {
            snapshot = baseline(Archive())
        }
        if let cached = try cached(root) { snapshot = merge(snapshot, cached) }
        return snapshot
    }
    static func write(_ snapshot: SyncSnapshot, root: URL, device: String, progress: ((ImportProgress) -> Void)? = nil) throws {
        let url = root.appendingPathComponent(manifestName(device: device))
        try coordinated(url, writing: true) { path in try HistoryStorage.write(snapshot.archive, to: path, phase: "保存同步历史", progress: progress, sync: snapshot.index) }
    }
    static func migrate(_ archive: Archive, from source: URL, to destination: URL, device: @autoclosure () -> String, environment: AppEnvironment = .current, destinationIsCloud: Bool? = nil, manifestEnumerator: (URL) throws -> [URL] = DataDirectory.manifests, progress: ((ImportProgress) -> Void)? = nil) throws -> SyncSnapshot {
        let source = try environment.validateDataRoot(source).standardizedFileURL.resolvingSymlinksInPath()
        let destination = try environment.validateDataRoot(destination).standardizedFileURL.resolvingSymlinksInPath()
        guard destination.path != source.path, !destination.path.hasPrefix(source.path + "/"), !source.path.hasPrefix(destination.path + "/") else { throw PasteImport.failure("请选择独立的数据文件夹，不能使用当前目录或它的上级、子目录") }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = try environment.validateDataRoot(destination)
        let cloudDestination = destinationIsCloud ?? isCloud(destination)
        var existing = try load(destination)
        let files = try manifestEnumerator(destination)
        if (cloudDestination || !files.isEmpty), let cached = try cached(destination) { existing = merge(existing, cached) }
        let local = changes(archive, from: baseline(Archive()))
        let merged = merge(existing, local)
        // The source remains a complete backup; also snapshot destination before changing it.
        let history = destination.appendingPathComponent("history.json")
        if FileManager.default.fileExists(atPath: history.path) { try FileManager.default.copyItem(at: history, to: destination.appendingPathComponent("before-directory-change-\(UUID()).json")) }
        let stagingManifest = destination.appendingPathComponent("migration-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: stagingManifest) }
        try HistoryStorage.write(merged.archive, to: stagingManifest, phase: "迁移历史与附件", progress: progress, sync: merged.index)
        let verified = try HistoryStorage.read(from: stagingManifest)
        guard verified.clips.count == merged.archive.clips.count else { throw PasteImport.failure("迁移校验失败") }
        let shared = cloudDestination || !files.isEmpty
        if shared { try write(merged, root: destination, device: device()); try cache(merged, root: destination) }
        else { try coordinated(history, writing: true) { path in try HistoryStorage.write(merged.archive, to: path) } }
        return SyncSnapshot(archive: verified, index: merged.index)
    }
}

extension Store {
    var storageDescription: String { DataDirectory.isCloud(root) ? "由 iCloud Drive 同步" : "保存在所选目录" }
    func chooseDataDirectory() {
        guard !initialLoading, !changingDataDirectory, !importingPaste else { return }
        let picker = NSOpenPanel(); picker.title = "选择 OpenPaste 数据目录"; picker.prompt = "使用此目录"
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.canCreateDirectories = true; picker.allowsMultipleSelection = false; picker.directoryURL = root
        if let parent = Controller.shared.settingsWindow { picker.beginSheetModal(for: parent) { response in if response == .OK, let url = picker.url { self.changeDataDirectory(to: url) } } }
    }
    func changeDataDirectory(to destination: URL, environment: AppEnvironment = .current) {
        guard !ephemeral, !initialLoading, !changingDataDirectory, !importingPaste else { return }
        let validatedDestination: URL
        do {
            validatedDestination = try environment.validateDataRoot(destination).standardizedFileURL.resolvingSymlinksInPath()
            let source = try environment.validateDataRoot(root).standardizedFileURL.resolvingSymlinksInPath()
            guard validatedDestination.path != source.path,
                  !validatedDestination.path.hasPrefix(source.path + "/"),
                  !source.path.hasPrefix(validatedDestination.path + "/") else {
                throw PasteImport.failure("请选择独立的数据文件夹，不能使用当前目录或它的上级、子目录")
            }
        }
        catch { directoryStatus = "切换失败：\(error.localizedDescription)。仍使用原目录。"; return }
        let recoveringFromLoadFailure = hasHistoryLoadFailure
        // Finish capture while recording still has its previous state; then freeze migration.
        captureQueue.sync {}
        finishDirectoryCapture()
        invalidatePendingStorageCallbacks()
        let operationGeneration = directoryMutation
        changingDataDirectory = true
        beginTemporaryPause()
        directoryStatus = recoveringFromLoadFailure ? "正在读取目标目录，损坏的原目录不会迁移…" : "正在迁移，原目录会保留…"
        directoryProgress = ImportProgress(phase: recoveringFromLoadFailure ? "读取目标目录" : "准备迁移", completed: 0, total: recoveringFromLoadFailure ? 0 : archive.clips.count)
        let snapshot = archive, source = root
        persistenceQueue.async {
            let result = Result { () throws -> (SyncSnapshot, Bool) in
                let destinationIsCloud = DataDirectory.isCloud(validatedDestination)
                if recoveringFromLoadFailure {
                    return (try DataDirectory.loadRecoveryTarget(validatedDestination), destinationIsCloud)
                }
                return (try DataDirectory.migrate(snapshot, from: source, to: validatedDestination, device: self.deviceIDForPersistence(), environment: environment, destinationIsCloud: destinationIsCloud, progress: { progress in
                    DispatchQueue.main.async {
                        guard self.root.standardizedFileURL == source.standardizedFileURL,
                              self.directoryMutation == operationGeneration,
                              self.changingDataDirectory else { return }
                        self.directoryProgress = progress
                    }
                }), destinationIsCloud)
            }
            DispatchQueue.main.async {
                guard self.root.standardizedFileURL == source.standardizedFileURL,
                      self.directoryMutation == operationGeneration,
                      self.changingDataDirectory else { return }
                var completedRecovery = false
                switch result {
                case .success(let (migrated, destinationIsCloud)):
                    self.root = validatedDestination.standardizedFileURL
                    self.syncBaseline = migrated
                    self.syncStamp = nil
                    self.syncBackoff.succeeded()
                    if recoveringFromLoadFailure { self.installLoadedArchive(migrated.archive, discardSession: true) }
                    else { self.installImportedArchive(migrated.archive) }
                    self.persistSelectedDataRoot()
                    self.initialDirectoryLoadFailed = false
                    self.directoryStatus = (recoveringFromLoadFailure ? "目录已切换；未迁移读取失败的原目录。" : "目录已切换，原目录保留为备份。") + (destinationIsCloud ? " iCloud 上传与下载由系统完成。" : "")
                    self.message = destinationIsCloud ? "由 iCloud Drive 同步" : "保存在所选目录"
                    self.setRecordingLoadFailure(nil)
                    self.setRecordingSaveFailure(nil)
                    completedRecovery = recoveringFromLoadFailure
                case .failure(let error): self.directoryStatus = "切换失败：\(error.localizedDescription)。仍使用原目录。"
                }
                self.changingDataDirectory = false; self.endTemporaryPause()
                if completedRecovery { self.resumeDeferredInitialStart() }
                else if !recoveringFromLoadFailure { self.save() }
            }
        }
    }
    func pollDirectory(usesSync: @escaping (URL) -> Bool = DataDirectory.usesSync) {
        guard !ephemeral, !initialLoading, !changingDataDirectory, !importingPaste, !syncChecking, syncBackoff.allows() else { return }
        syncChecking = true
        let folder = root, local = archive, baseline = syncBaseline, generation = directoryMutation
        let previousStamp = syncStamp, retry = directoryStatus.hasPrefix("等待同步")
        persistenceQueue.async {
            let result = Result { () throws -> (snapshot: SyncSnapshot, stamp: String?, ownEntry: String?)? in
                guard usesSync(folder) else { return nil }
                let device = self.deviceIDForPersistence()
                let entries = try DataDirectory.stampEntries(folder)
                let remoteStamp = DataDirectory.remoteStamp(entries, device: device)
                // This process's own saves change only its own manifest, whose content it already has: no full read for them.
                if remoteStamp == previousStamp, self.ownManifestUnchanged(entries, folder: folder, device: device), !retry { return nil }
                let remote = try DataDirectory.load(folder)
                let merged = DataDirectory.merge(remote, DataDirectory.changes(local, from: baseline))
                var ownEntry = entries[DataDirectory.manifestName(device: device)]
                if merged.index.clips != remote.index.clips || merged.index.boards != remote.index.boards {
                    try DataDirectory.write(merged, root: folder, device: device)
                    self.ownManifestKnown = nil
                    ownEntry = DataDirectory.ownStampEntry(folder, device: device)
                }
                try DataDirectory.cache(merged, root: folder)
                // A device that wrote during the read is read again on the next poll.
                let after = try? DataDirectory.stampEntries(folder)
                return (merged, after.map { DataDirectory.remoteStamp($0, device: device) } == remoteStamp ? remoteStamp : nil, ownEntry)
            }
            DispatchQueue.main.async {
                defer { self.syncChecking = false }
                if case .failure = result { self.syncBackoff.failed() } else { self.syncBackoff.succeeded() }
                guard self.root == folder, !self.initialLoading, !self.changingDataDirectory, self.directoryMutation == generation else { return }
                switch result {
                case .success(let update):
                    if let (snapshot, stamp, ownEntry) = update {
                        self.syncBaseline = snapshot; self.syncStamp = stamp
                        self.persistenceQueue.async { self.ownManifestKnown = (folder, ownEntry) }
                        if self.initialDirectoryLoadFailed {
                            let recordedDuringLoad = self.installLoadedArchive(snapshot.archive)
                            self.initialDirectoryLoadFailed = false; self.setRecordingLoadFailure(nil)
                            self.message = self.storageDescription
                            self.resumeDeferredInitialStart()
                            if recordedDuringLoad { self.save() }
                            self.alignSelectionAfterLoad()
                        } else {
                            self.archive = snapshot.archive; self.discardMissingQueueItems()
                        }
                        self.directoryStatus = "已读取 iCloud 历史；上传与下载由系统完成。"
                    }
                case .failure(let error):
                    self.directoryStatus = "等待同步：\(error.localizedDescription)"
                    if self.initialDirectoryLoadFailed { self.setRecordingLoadFailure(error.localizedDescription) }
                }
            }
        }
    }
}

#if OPENPASTE_TESTING
func runDataDirectoryTests() {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("OpenPaste-directory-tests-\(UUID())")
    defer { try? fm.removeItem(at: sandbox) }
    var passed = 0
    func check(_ condition: Bool, _ label: String) {
        guard condition else { print("FAIL: \(label)"); exit(1) }
        passed += 1; print("PASS: \(label)")
    }
    func clip(_ text: String) -> Clip { Clip(source: "Fixture", sourceID: "test.fixture", kind: "文字", title: text, text: text, parts: [[ClipPart(type: "public.utf8-plain-text", data: Data(text.utf8))]]) }
    do {
        let source = sandbox.appendingPathComponent("original"), destination = sandbox.appendingPathComponent("chosen")
        let a = clip("源目录内容"), b = clip("目标目录已有内容")
        try HistoryStorage.write(Archive(clips: [a]), to: source.appendingPathComponent("history.json"))
        try HistoryStorage.write(Archive(clips: [b]), to: destination.appendingPathComponent("history.json"))
        let migrated = try DataDirectory.migrate(Archive(clips: [a]), from: source, to: destination, device: "A")
        check(migrated.archive.clips.count == 2, "迁移合并目标目录已有历史")
        check(try HistoryStorage.read(from: source.appendingPathComponent("history.json")).clips.count == 1, "源目录完整保留")
        check(try DataDirectory.load(destination).archive.clips.count == 2, "重新加载迁移目录")
        check(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix("before-directory-change-") }, "目标原索引已备份")
        check(migrated.archive.clips.first { $0.id == a.id }?.parts.first?.first?.data == Data(a.text.utf8), "附件内容校验")
        do { _ = try DataDirectory.migrate(migrated.archive, from: source, to: source.appendingPathComponent("nested"), device: "A"); check(false, "拒绝嵌套目录") } catch { check(true, "拒绝嵌套目录") }
        let broken = sandbox.appendingPathComponent("broken")
        try fm.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("invalid json".utf8).write(to: broken.appendingPathComponent("history.json"))
        do { _ = try DataDirectory.migrate(migrated.archive, from: source, to: broken, device: "A"); check(false, "失败不切换") } catch { check(try HistoryStorage.read(from: source.appendingPathComponent("history.json")).clips.count == 1, "目标损坏时原历史仍完好") }
        let enumerationFailureTarget = sandbox.appendingPathComponent("enumeration-failure")
        let enumerationTargetClip = clip("枚举失败时必须保留")
        let enumerationManifest = enumerationFailureTarget.appendingPathComponent("history.json")
        try HistoryStorage.write(Archive(clips: [enumerationTargetClip]), to: enumerationManifest)
        let enumerationFilesBefore = try fm.subpathsOfDirectory(atPath: enumerationFailureTarget.path).sorted()
        let enumerationManifestHash = HistoryStorage.digest(try Data(contentsOf: enumerationManifest))
        do {
            _ = try DataDirectory.migrate(Archive(clips: [a]), from: source, to: enumerationFailureTarget, device: "A", manifestEnumerator: { _ in
                throw PasteImport.failure("fixture manifest enumeration failed")
            })
            check(false, "缓存判定枚举错误必须抛出")
        } catch {
            check(error.localizedDescription.contains("fixture manifest enumeration failed"), "缓存判定不吞瞬时枚举错误")
        }
        let enumerationFilesAfter = try fm.subpathsOfDirectory(atPath: enumerationFailureTarget.path).sorted()
        let enumerationManifestHashAfter = HistoryStorage.digest(try Data(contentsOf: enumerationManifest))
        check(enumerationManifestHashAfter == enumerationManifestHash && enumerationFilesAfter == enumerationFilesBefore,
              "枚举错误发生在写入前且保留目标目录原文件")
        let shared = sandbox.appendingPathComponent("shared")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        let empty = DataDirectory.baseline(Archive())
        let board = Board(name: "收藏", color: "blue")
        var pinned = a; pinned.boards = [board.id]
        let deviceA = DataDirectory.changes(Archive(clips: [pinned], boards: [board]), from: empty, at: 10)
        let deviceB = DataDirectory.changes(Archive(clips: [b]), from: empty, at: 11)
        try DataDirectory.write(deviceA, root: shared, device: "A")
        try DataDirectory.write(deviceB, root: shared, device: "B")
        let both = try DataDirectory.load(shared)
        check(both.archive.clips.count == 2 && both.archive.boards.count == 1, "两台设备独立索引合并历史与收藏")
        let cacheMergeTarget = sandbox.appendingPathComponent("migration-cache-merge")
        let cacheTargetClip = clip("目标同步历史")
        let cachedTargetClip = clip("目标缓存历史")
        try DataDirectory.write(DataDirectory.changes(Archive(clips: [cacheTargetClip]), from: empty, at: 12), root: cacheMergeTarget, device: "target")
        try DataDirectory.cache(DataDirectory.changes(Archive(clips: [cachedTargetClip]), from: empty, at: 13), root: cacheMergeTarget)
        defer { try? fm.removeItem(at: DataDirectory.cacheURL(cacheMergeTarget).deletingLastPathComponent()) }
        let cacheMergedMigration = try DataDirectory.migrate(Archive(clips: [a]), from: source, to: cacheMergeTarget, device: "migrating")
        check(Set(cacheMergedMigration.archive.clips.map(\.id)) == Set([a.id, cacheTargetClip.id, cachedTargetClip.id]),
              "迁移保留并合并目标同步历史与本地缓存")
        let deleted = DataDirectory.changes(Archive(clips: [b], boards: []), from: both, at: 20)
        try DataDirectory.write(deleted, root: shared, device: "A")
        let afterDelete = try DataDirectory.load(shared)
        check(afterDelete.archive.clips.map(\.id) == [b.id] && afterDelete.archive.boards.isEmpty, "删除标记阻止旧设备恢复已删内容")
        let staleNew = clip("离线新增")
        var staleArchive = both.archive; staleArchive.clips.append(staleNew)
        let stale = DataDirectory.changes(staleArchive, from: both, at: 21)
        try DataDirectory.write(stale, root: shared, device: "B")
        let offline = try DataDirectory.load(shared)
        check(Set(offline.archive.clips.map(\.id)) == Set([b.id, staleNew.id]), "离线新增保留，同时不复活已删除条目")
        let undone = DataDirectory.changes(Archive(clips: [a, b, staleNew]), from: offline, at: 30)
        try DataDirectory.write(undone, root: shared, device: "A")
        check(try DataDirectory.load(shared).archive.clips.count == 3, "显式撤销可重新恢复条目")
        var edited = b; edited.text = "修改后的内容"; edited.userLabel = "重命名"
        let newer = DataDirectory.changes(Archive(clips: [edited, a, staleNew]), from: try DataDirectory.load(shared), at: 40)
        try DataDirectory.write(newer, root: shared, device: "B")
        check(try DataDirectory.load(shared).archive.clips.first { $0.id == b.id }?.userLabel == "重命名", "编辑与重命名传播")
        check(DataDirectory.merge(deviceA, deviceB).index.clips == DataDirectory.merge(deviceB, deviceA).index.clips, "合并顺序不影响结果")
        let live = Store(root: shared)
        let rapid = clip("快速复制再删除")
        live.ingest(rapid); live.delete(rapid.id); live.flush()
        check(try DataDirectory.load(shared).archive.clips.allSatisfy { $0.id != rapid.id }, "连续保存与快速删除不会复活条目")
        let cachedHistory = try DataDirectory.cached(shared)
        check(cachedHistory?.index.clips[rapid.id.uuidString]?.deleted == true, "离线缓存保留尚待上传的删除标记")
        let localRoot = sandbox.appendingPathComponent("store-original"), newRoot = sandbox.appendingPathComponent("store-new")
        let migratingStore = Store(root: localRoot); migratingStore.ingest(clip("真实迁移工作流")); migratingStore.flush()
        migratingStore.changeDataDirectory(to: newRoot)
        var deadline = Date().addingTimeInterval(8)
        while migratingStore.changingDataDirectory && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        migratingStore.flush()
        check(migratingStore.root.path == newRoot.path && !migratingStore.changingDataDirectory, "Store 异步迁移后切换目录")
        check(Store(root: newRoot).archive.clips.count == 1, "Store 重启读取新目录")
        migratingStore.changeDataDirectory(to: broken)
        deadline = Date().addingTimeInterval(8)
        while migratingStore.changingDataDirectory && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        migratingStore.flush()
        check(migratingStore.root.path == newRoot.path && migratingStore.directoryStatus.hasPrefix("切换失败"), "Store 迁移失败恢复原目录与状态")
        let pollRoot = sandbox.appendingPathComponent("poll-local")
        let pollStore = Store(root: pollRoot)
        let pollStarted = DispatchSemaphore(value: 0), releasePoll = DispatchSemaphore(value: 0)
        let pollLock = NSLock()
        var pollCalls = 0, pollRanOffMain = true, coalescedProbeCalls = 0
        let pollContentsBefore = try fm.subpathsOfDirectory(atPath: pollRoot.path)
        let pollBegan = ProcessInfo.processInfo.systemUptime
        pollStore.pollDirectory(usesSync: { _ in
            pollLock.lock(); pollCalls += 1; pollRanOffMain = pollRanOffMain && !Thread.isMainThread; pollLock.unlock()
            pollStarted.signal(); releasePoll.wait()
            return false
        })
        check(ProcessInfo.processInfo.systemUptime - pollBegan < 0.05, "目录同步判定不阻塞主线程")
        check(pollStarted.wait(timeout: .now() + 1) == .success, "目录同步判定进入持久化后台队列")
        pollStore.pollDirectory(usesSync: { _ in pollLock.lock(); coalescedProbeCalls += 1; pollLock.unlock(); return false })
        releasePoll.signal()
        deadline = Date().addingTimeInterval(1)
        while pollStore.syncChecking && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        pollLock.lock(); let finalPollCalls = pollCalls, finalPollOffMain = pollRanOffMain, finalCoalescedCalls = coalescedProbeCalls; pollLock.unlock()
        check(finalPollCalls == 1 && finalPollOffMain && finalCoalescedCalls == 0 && !pollStore.syncChecking, "慢目录判定期间的重复轮询被合并且正确收尾")
        check(try fm.subpathsOfDirectory(atPath: pollRoot.path) == pollContentsBefore && pollStore.archive.clips.isEmpty, "普通目录轮询不进入同步读写分支")
        let acceptanceProfile = UUID()
        let acceptanceWorkingDirectory = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        let acceptanceRoot = acceptanceWorkingDirectory.appendingPathComponent("build/acceptance/\(acceptanceProfile.uuidString)")
        defer { try? fm.removeItem(at: acceptanceRoot) }
        let acceptanceSuite = "io.github.SwallOwDili.OpenPaste.acceptance.\(acceptanceProfile.uuidString.lowercased())"
        let acceptanceEnvironment = try AppEnvironment.resolve(
            arguments: ["OpenPaste", AppEnvironment.acceptanceArgument, acceptanceProfile.uuidString],
            environment: [AppEnvironment.acceptanceRootVariable: acceptanceRoot.path],
            fileManager: fm,
            currentDirectory: acceptanceWorkingDirectory
        )
        defer { acceptanceEnvironment.defaults.removePersistentDomain(forName: acceptanceSuite) }
        let acceptanceSource = acceptanceEnvironment.defaultDataRoot
        let outsideAcceptance = sandbox.appendingPathComponent("outside-acceptance")
        let acceptanceStore = Store(root: acceptanceSource)
        acceptanceStore.changeDataDirectory(to: outsideAcceptance, environment: acceptanceEnvironment)
        check(acceptanceStore.root == acceptanceSource && !acceptanceStore.changingDataDirectory && acceptanceStore.directoryStatus.hasPrefix("切换失败"), "验收目录越界失败时不切换 Store 根目录")
        do {
            _ = try DataDirectory.migrate(Archive(), from: acceptanceSource, to: outsideAcceptance, device: "A", environment: acceptanceEnvironment)
            check(false, "迁移入口拒绝验收根目录外目标")
        } catch {
            check(!fm.fileExists(atPath: outsideAcceptance.path), "迁移越界在写入前失败")
        }
        defer { try? fm.removeItem(at: DataDirectory.cacheURL(shared).deletingLastPathComponent()) }
        // Issue #33: automatic reads back off after failures.
        var backoff = SyncRetryBackoff()
        let t0 = Date(timeIntervalSince1970: 1000)
        check(backoff.allows(t0), "未失败时自动读取不等待")
        var delays: [TimeInterval] = []
        for step in 0..<8 { backoff.failed(at: t0); delays.append(backoff.delay); _ = step }
        check(delays == [5, 10, 20, 40, 80, 160, 300, 300] && !backoff.allows(t0.addingTimeInterval(299)) && backoff.allows(t0.addingTimeInterval(300)),
              "自动读取失败后按 5 秒起翻倍、最长 5 分钟退避")
        backoff.succeeded()
        check(backoff.allows(t0) && backoff.delay == 0, "读取成功后退避复位")

        // Issue #33: the persistence queue releases each task's autoreleased objects when the task ends, even while more work waits.
        do {
            final class Box { weak var value: NSObject? }
            let box = Box(), queued = DispatchSemaphore(value: 0), hold = DispatchSemaphore(value: 0)
            let queueStore = Store(root: sandbox.appendingPathComponent("autorelease-queue"))
            queueStore.persistenceQueue.async {
                let object = NSObject(); box.value = object
                _ = Unmanaged.passRetained(object).autorelease()
            }
            queueStore.persistenceQueue.async { queued.signal(); hold.wait() }
            queued.wait()
            check(box.value == nil, "持久化队列非空时上一任务的自动释放对象已释放")
            hold.signal(); queueStore.flush()
        }

        // Legacy history without a version is still read after the single-parse change.
        do {
            let legacy = sandbox.appendingPathComponent("legacy-history.json")
            let legacyClip = clip("旧版内联历史")
            try JSONEncoder().encode(Archive(clips: [legacyClip])).write(to: legacy)
            let read = try HistoryStorage.readSnapshot(from: legacy)
            check(read.archive.clips.map(\.id) == [legacyClip.id] && read.sync == nil, "无版本号的旧版历史仍可读取")
            let corrupt = sandbox.appendingPathComponent("corrupt-history.json")
            try Data("{\"version\": 2, \"clips\": 1}".utf8).write(to: corrupt)
            do { _ = try HistoryStorage.read(from: corrupt); check(false, "损坏清单报错") } catch { check(true, "损坏清单报错") }
        }

        // Issue #33: saves and polls do not read every manifest back when nothing on disk is newer than what is in memory.
        do {
            let fast = sandbox.appendingPathComponent("save-fast-path")
            defer { try? fm.removeItem(at: DataDirectory.cacheURL(fast).deletingLastPathComponent()) }
            let remoteClip = clip("另一台设备的内容")
            let remoteSnapshot = DataDirectory.changes(Archive(clips: [remoteClip]), from: empty, at: 1)
            try DataDirectory.write(remoteSnapshot, root: fast, device: "B")
            let remoteBlob = fast.appendingPathComponent("blobs").appendingPathComponent(HistoryStorage.digest(remoteClip.parts[0][0].data))
            let remoteBlobData = try Data(contentsOf: remoteBlob)
            let store = Store(root: fast, deviceID: "A")
            func settle(_ condition: () -> Bool = { true }) {
                store.flush()
                let deadline = Date().addingTimeInterval(5)
                repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } while (!condition() || store.syncChecking) && Date() < deadline
                store.flush(); RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            func ownIndex() throws -> SyncIndex? { try HistoryStorage.syncIndex(from: fast.appendingPathComponent("device-A.json")) }
            check(store.archive.clips.map(\.id) == [remoteClip.id], "同步目录读取另一设备的历史")
            let first = clip("首次保存")
            store.ingest(first); settle()
            check(store.syncStamp != nil && store.directoryStatus.hasPrefix("已保存"), "首次保存合并磁盘后记下其他设备档案状态")
            // A full read would now fail on the missing attachment: saving and polling must not need one.
            try fm.removeItem(at: remoteBlob)
            let second = clip("快速保存")
            store.ingest(second); settle()
            let secondWritten = try ownIndex()?.clips[second.id.uuidString] != nil
            check(store.directoryStatus.hasPrefix("已保存") && store.recordingSafetyPaused == false && secondWritten,
                  "其他设备档案未变时保存只写本机档案、不重读全部档案与附件")
            // The save writes back attachments it still holds in memory; take it away again so a full read would fail.
            try? fm.removeItem(at: remoteBlob)
            store.pollDirectory(); settle()
            check(!store.directoryStatus.hasPrefix("等待同步") && store.archive.clips.contains { $0.id == second.id },
                  "本进程自己的保存不触发轮询完整重读")
            // Failure backoff: the next automatic poll waits instead of reading again at once.
            store.directoryStatus = "等待同步：fixture"
            store.pollDirectory(); settle()
            check(store.directoryStatus.hasPrefix("等待同步") && store.syncBackoff.delay == 5, "轮询完整读取失败后进入退避")
            var probed = 0
            store.pollDirectory(usesSync: { _ in probed += 1; return true }); settle()
            check(probed == 0 && !store.syncChecking, "退避期间自动轮询不再读取")
            store.syncBackoff.succeeded()
            // Save failure on a synchronized folder also enters the 5-minute backoff and blocks immediate poll re-reads;
            // manual retry ignores the backoff and resets it once the save succeeds.
            store.syncStamp = nil
            let failingSaveClip = clip("同步保存失败待重试")
            store.ingest(failingSaveClip); settle()
            check(store.recordingSafetyPaused && store.syncBackoff.delay == 5, "同步目录保存失败后同样进入 5 秒起退避")
            var probedAfterSaveFailure = 0
            store.pollDirectory(usesSync: { _ in probedAfterSaveFailure += 1; return true }); settle()
            check(probedAfterSaveFailure == 0, "同步目录保存失败后的退避期内不触发轮询重读")
            try remoteBlobData.write(to: remoteBlob)
            store.retryRecordingStorage(); settle { !store.recordingSafetyPaused }
            let retriedSaveWritten = try ownIndex()?.clips[failingSaveClip.id.uuidString] != nil
            check(!store.recordingSafetyPaused && store.syncBackoff.delay == 0 && retriedSaveWritten,
                  "手动重试保存立即执行并在成功后复位退避")
            // Paste import into a synchronized folder updates ownManifestKnown & syncStamp so the trailing save stays on the fast path.
            var pasteImported = PasteImportResult()
            let importedClip = clip("同步目录导入条目")
            pasteImported.clips = [importedClip]
            pasteImported.storageBytes = importedClip.byteCount
            check(try store.applyPasteImport(pasteImported) == 1, "同步目录可执行 Paste 导入")
            settle()
            try fm.removeItem(at: remoteBlob)
            let postImportFastClip = clip("导入后免重读保存")
            store.ingest(postImportFastClip); settle()
            let postImportFastWritten = try ownIndex()?.clips[postImportFastClip.id.uuidString] != nil
            check(!store.recordingSafetyPaused && postImportFastWritten,
                  "同步目录导入后保存走快路径，不重复全量重读")
            try remoteBlobData.write(to: remoteBlob)
            // Another device writes: the next poll merges it.
            let remoteNew = clip("另一台设备新增")
            try DataDirectory.write(DataDirectory.changes(Archive(clips: [remoteNew, remoteClip]), from: remoteSnapshot, at: Date().timeIntervalSince1970), root: fast, device: "B")
            store.pollDirectory(); settle { store.archive.clips.contains { $0.id == remoteNew.id } }
            check(store.archive.clips.contains { $0.id == remoteNew.id } && store.syncBackoff.delay == 0, "其他设备档案变化后轮询合并其内容")
            // A copy of this device's identity on another Mac rewrites device-A.json: the next save must merge, not overwrite.
            let onDisk = try DataDirectory.load(fast)
            let cloneClip = clip("复制了设备标识的另一台 Mac")
            try DataDirectory.write(DataDirectory.changes(Archive(clips: [cloneClip] + onDisk.archive.clips), from: onDisk, at: Date().timeIntervalSince1970 + 1), root: fast, device: "A")
            let third = clip("外部改写后的保存")
            store.ingest(third); settle()
            let reloaded = try DataDirectory.load(fast)
            check(reloaded.archive.clips.contains { $0.id == cloneClip.id } && reloaded.archive.clips.contains { $0.id == third.id } &&
                  store.archive.clips.contains { $0.id == cloneClip.id },
                  "本机档案被外部改写时保存先合并，不覆盖丢失")
            let restarted = Store(root: fast, deviceID: "A")
            check(Set(restarted.archive.clips.map(\.id)) == Set([remoteClip.id, first.id, second.id, failingSaveClip.id, importedClip.id, postImportFastClip.id, remoteNew.id, cloneClip.id, third.id]), "重启后历史完整")
        }

        let benchmark = Archive(clips: (0..<7500).map { clip("性能测试 \($0)") })
        let benchmarkBaseline = DataDirectory.baseline(benchmark)
        let began = Date()
        _ = DataDirectory.changes(benchmark, from: benchmarkBaseline)
        print(String(format: "7500 条索引比较耗时 %.3f 秒", Date().timeIntervalSince(began)))
        let manifest = shared.appendingPathComponent("device-A.json")
        check(try HistoryStorage.syncIndex(from: manifest)?.clips[a.id.uuidString] != nil, "同步索引可持久化")
        let id = HistoryStorage.digest(a.parts[0][0].data)
        try fm.removeItem(at: shared.appendingPathComponent("blobs").appendingPathComponent(id))
        do { _ = try DataDirectory.load(shared); check(false, "缺失附件阻止覆盖") } catch { check(fm.fileExists(atPath: manifest.path), "缺失附件阻止空历史覆盖") }
        print("Data directory: \(passed) checks passed")
    } catch { print("FAIL: \(error)"); exit(1) }
}
#endif
