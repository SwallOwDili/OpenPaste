import AppKit
import CryptoKit
import Carbon
import ImageIO


struct GlobalShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var keyName: String
    static let standard = GlobalShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey), keyName: "V")
    var label: String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        return result + keyName
    }
    var valid: Bool {
        let allowed = UInt32(cmdKey | shiftKey | optionKey | controlKey)
        let hasRequiredModifier = modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
        return keyCode < 128 && ![53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63].contains(keyCode) && modifiers & ~allowed == 0 && hasRequiredModifier && !keyName.isEmpty
    }
    static func from(_ event: NSEvent) -> GlobalShortcut {
        var mods: UInt32 = 0
        if event.modifierFlags.contains(.command) { mods |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.shift) { mods |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.option) { mods |= UInt32(optionKey) }
        if event.modifierFlags.contains(.control) { mods |= UInt32(controlKey) }
        let specials: [UInt16: String] = [36: "↵", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        let name = specials[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? "键\(event.keyCode)"
        return GlobalShortcut(keyCode: UInt32(event.keyCode), modifiers: mods, keyName: name)
    }
    static func load(from defaults: UserDefaults = AppEnvironment.current.defaults) -> GlobalShortcut {
        if let data = defaults.data(forKey: "globalShortcut"), let shortcut = try? JSONDecoder().decode(GlobalShortcut.self, from: data), shortcut.valid { return shortcut }
        return .standard
    }
    func save(to defaults: UserDefaults = AppEnvironment.current.defaults) { if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "globalShortcut") } }
}

struct ClipPart: Codable, Equatable {
    var type: String; var data: Data; var storageID: String? = nil
    static func == (lhs: ClipPart, rhs: ClipPart) -> Bool { lhs.type == rhs.type && lhs.data == rhs.data }
}
struct Clip: Codable, Identifiable {
    var id = UUID()
    var created = Date()
    var source: String
    var sourceID: String
    var kind: String
    var title: String
    var text: String
    var parts: [[ClipPart]]
    var boards: [UUID] = []
    var ocrText: String?
    var userLabel: String?
    var linkTitle: String?
    var cachedDigest: String?
    var cardTitle: String {
        if let label = userLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty { return label }
        if MapLink.parse(text) != nil { return "地图" }
        if source == "快速翻译" { return "翻译" }
        if kind == "文字", CodeSyntax.language(text) != nil { return "代码" }
        return kind
    }
    var byteCount: Int { parts.reduce(0) { total, item in item.reduce(total) { $0 + $1.data.count } } }
    var fingerprint: String {
        if let cachedDigest = cachedDigest { return cachedDigest }
        var bytes = Data()
        for item in parts { bytes.append(0); for part in item.sorted(by: { $0.type < $1.type }) { bytes.append(Data(part.type.utf8)); bytes.append(0); bytes.append(part.data) } }
        return HistoryStorage.hex(SHA256.hash(data: bytes))
    }
    var image: NSImage? {
        for item in parts { for part in item where ["public.png", "public.tiff", "public.jpeg"].contains(part.type) { if let image = NSImage(data: part.data) { return image } } }
        return nil
    }
}
struct Board: Codable, Identifiable, Equatable { var id = UUID(); var name: String; var color: String? = nil }
struct Archive: Codable { var clips: [Clip] = []; var boards: [Board] = [] }
struct ClipboardCaptureSource: Equatable {
    let name: String
    let bundleID: String
}
private final class PendingImageCapture {
    var clip: Clip?
    let preserveExisting: Bool
    let newlyObserved: Bool
    init(preserveExisting: Bool, newlyObserved: Bool) { self.preserveExisting = preserveExisting; self.newlyObserved = newlyObserved }
}

private final class SaveGeneration {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func isCurrent(_ generation: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return generation == value }
}
enum ShelfContentState: Equatable {
    case loading
    case loadFailed(String)
    case empty
    case items
}
/// Restored batches waiting for the main thread. Batches arriving faster than the main thread applies them are
/// coalesced, so a fast warm read does not publish the whole history dozens of times.
private final class RestoreBuffer {
    private let lock = NSLock()
    private var clips: [Clip] = []
    private var boards: [Board]?
    private var total = 0
    private var scheduled = false
    /// Returns true when the caller must schedule a drain.
    func add(_ batch: [Clip], boards: [Board], total: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        clips.append(contentsOf: batch); self.boards = boards; self.total = total
        if scheduled { return false }
        scheduled = true
        return true
    }
    func drain() -> (clips: [Clip], boards: [Board]?, total: Int) {
        lock.lock(); defer { lock.unlock() }
        let result = (clips, boards, total)
        clips = []; boards = nil; scheduled = false
        return result
    }
    func reset() { _ = drain() }
}
final class Store: ObservableObject {
    @Published var archive = Archive() { didSet { rebuildSources(); refreshResults() } }
    @Published var paused = false
    private var pauseReasons = RecordingPauseReasons()
    var userPaused: Bool { pauseReasons.userPaused }
    var recordingSafetyPaused: Bool { pauseReasons.hasStorageFailure }
    var recordingNeedsConsent: Bool { !pauseReasons.recordingAccepted }
    var historyModificationNotice: String { initialLoading ? "正在读取历史，请稍后再试" : (hasHistoryLoadFailure ? "请先恢复历史读取，再修改内容" : "正在处理数据，请稍后再试") }
    var hasHistoryLoadFailure: Bool { pauseReasons.loadFailure != nil }
    var canModifyHistory: Bool { !initialLoading && !hasHistoryLoadFailure && !changingDataDirectory && !importingPaste }
    /// New clipboard content may be recorded while the initial history load runs: it goes to the head of the shelf queue
    /// in memory and is merged and saved once the whole history is in.
    var canRecordHistory: Bool { canModifyHistory || (initialLoading && !hasHistoryLoadFailure && !importingPaste) }
    /// Only migrating or switching the data directory in Settings should redirect shelf presentation there;
    /// startup history loading shows its status in the shelf instead.
    var redirectsShelfToSettings: Bool { changingDataDirectory }
    var shelfContentState: ShelfContentState {
        if initialLoading && archive.clips.isEmpty { return .loading }
        if !filtered.isEmpty { return .items }
        if hasHistoryLoadFailure && archive.clips.isEmpty { return .loadFailed(recordingPauseControl.status) }
        return .empty
    }
    /// Restored history received so far and the manifest's total, for the "reading earlier history" hint.
    @Published private(set) var restoredCount = 0
    @Published private(set) var restoreTotal = 0
    /// Clips recorded while the initial load runs (the head of the shelf queue).
    private var loadSessionIDs: Set<UUID> = []
    /// Of those, forced captures of the clipboard current at startup: an equal older item wins over them.
    private var loadSessionPreserved: Set<UUID> = []
    /// Restored clips in manifest order (the tail of the shelf queue); main thread only.
    private var restoredSoFar: [Clip] = []
    /// Batches handed over by the persistence queue and not yet applied on the main thread.
    private let restoreBuffer = RestoreBuffer()
    var recordingPauseControl: RecordingPauseControl { pauseReasons.control }
    @Published var translating = false
    @Published var translationStatus = "" { didSet { translationStatusGeneration &+= 1 } }
    /// Counts every assignment of `translationStatus`, so a dismissal timer can tell whether its message was shown again
    /// (even with the same text) after it was scheduled.
    private var translationStatusGeneration = 0
    @Published var translationSelectionAuthorized = false
    var selectionCaptureActive = false
    @Published var message = "所有内容仅保存在这台 Mac"
    /// Card whose title is being edited in place; nil when no inline rename is active.
    @Published var renamingID: UUID?
    @Published var query = "" { didSet { if query != oldValue { filterValueChanged() } } }
    @Published var board: UUID? { didSet { if board != oldValue { filterValueChanged() } } }
    @Published var kind = "全部" { didSet { if kind != oldValue { filterValueChanged() } } }
    @Published var sourceFilter = "全部来源" { didSet { if sourceFilter != oldValue { filterValueChanged() } } }
    @Published var filtersExpanded = false
    /// Set when an arrow key actually changed the selection. The shelf reads and clears it once while it scrolls to the
    /// new selection and shows its magnification effect only then; clicks, search and board switches never set it.
    var keyboardNavigated = false
    /// Any filter besides the search text is on (type, source, today, date range).
    var filtersActive: Bool { kind != "全部" || sourceFilter != "全部来源" || todayOnly || dateRangeEnabled }
    @Published var dateRangeEnabled = false { didSet { if dateRangeEnabled != oldValue { filterValueChanged() } } }
    @Published var startDate = Date().addingTimeInterval(-7 * 86400) { didSet { if startDate != oldValue { filterValueChanged() } } }
    @Published var endDate = Date() { didSet { if endDate != oldValue { filterValueChanged() } } }
    @Published var todayOnly = false { didSet { if todayOnly != oldValue { filterValueChanged() } } }
    @Published var reverseHistory = false { didSet { if reverseHistory != oldValue { selection.removeAll(); selectionAnchor = nil; filterValueChanged(); if reverseHistory { selected = filtered.first?.id } } } }
    private(set) var visibleClips: [Clip] = []
    private var visibleIndexByID: [UUID: Int] = [:]
    private(set) var sourceNames: [String] = []
    private(set) var filterPasses = 0
    private(set) var sourcePasses = 0
    private var batchingFilterChanges = false
    private var filterRefreshPending = false
    @Published var selected: UUID?
    var storageLimitMB: Int
    var maxArchiveBytes: Int { storageLimitMB * 1024 * 1024 }
    @Published var importProgress = ImportProgress(phase: "", completed: 0, total: 0)
    var applyingImport = false
    @Published var importingPaste = false
    @Published var settings = false
    @Published var shortcutLabel: String
    /// Shelf-local shortcuts (board switching, quick paste and plain-text modifiers).
    @Published var shelfShortcuts: ShelfShortcuts { didSet { if usePreferences { shelfShortcuts.save(to: configurationDefaults) } } }
    @Published var recordingChord: ShelfChordTarget?
    @Published var chordNotice = ""
    @Published var recordingShortcut = false
    @Published var shortcutNotice = ""
    @Published var directPasteAuthorized = false
    @Published var permissionStatus = "未授权"
    @Published var searchFocused = false
    @Published var searchExpanded = false
    @Published var pasteQueue: [UUID] = []
    @Published var selection = Set<UUID>()
    @Published var compact = false
    @Published var networkPreviews: Bool { didSet { if usePreferences { configurationDefaults?.set(networkPreviews, forKey: "networkPreviews") }; LinkPreviewCache.shared.enabled = networkPreviews } }
    /// Dock-style magnification of the selected card while the arrow keys are used. Off unless the user turns it on.
    @Published var arrowKeyMagnification: Bool { didSet { if usePreferences { configurationDefaults?.set(arrowKeyMagnification, forKey: "arrowKeyMagnification") } } }
    /// Off by default: a short sound when a copy is saved to history and when OpenPaste pastes.
    @Published var clipboardSounds: Bool { didSet { if usePreferences { configurationDefaults?.set(clipboardSounds, forKey: "clipboardSounds") } } }
    /// Where a user's replacement sounds are kept; local to this Mac. Nil for throwaway stores.
    lazy var soundDirectory: URL? = ephemeral ? nil : DataDirectory.defaultRoot.appendingPathComponent("Sounds", isDirectory: true)
    /// Bumped when a replacement sound is imported or removed, so the settings rows refresh.
    @Published var soundRevision = 0
    /// Replaces real playback in tests.
    var soundPlayer: ((ClipboardSound) -> Void)?
    /// `force` plays regardless of the switch: the settings preview.
    func playClipboardSound(_ sound: ClipboardSound, force: Bool = false) {
        guard clipboardSounds || force else { return }
        if let soundPlayer { soundPlayer(sound) } else { sound.play(customDirectory: soundDirectory) }
    }
    @Published var indexingImages = false
    @Published var ocrProgress = ""
    var draggingIDs: [UUID] = []
    var dragStartedAt = Date.distantPast
    /// Drag pasteboard counter when a card drag began; the drag itself bumps it by one.
    var dragPasteboardCount: Int?
    func beginCardDrag(_ ids: [UUID], pasteboardCount: Int = NSPasteboard(name: .drag).changeCount, at date: Date = Date()) {
        draggingIDs = ids; dragStartedAt = date; dragPasteboardCount = pasteboardCount
    }
    /// The records of the card drag being dropped, once: only when no other drag happened since it began (the counter is
    /// exactly one past the one noted). A drop from another app, or a stale record from a drag that ended elsewhere, gets nil.
    func takeOwnDrag(pasteboardCount: Int = NSPasteboard(name: .drag).changeCount) -> [UUID]? {
        defer { draggingIDs.removeAll(); dragPasteboardCount = nil }
        guard !draggingIDs.isEmpty, let noted = dragPasteboardCount, pasteboardCount == noted + 1 else { return nil }
        return draggingIDs
    }
    var selectionAnchor: UUID?
    var undoItems: [ItemUndo] = []
    let ocrQueue = DispatchQueue(label: "openpaste.ocr", qos: .utility)
    @Published var retentionDays: Int { didSet { if usePreferences { configurationDefaults?.set(retentionDays, forKey: "retentionDays") }; prune(); save() } }
    @Published var currentClipID: UUID?
    @Published var captureNotice = ""
    private let saveGeneration = SaveGeneration()
    private(set) var storageCallbackGeneration = 0
    // Loads and saves create many autoreleased objects (file attributes, URLs). Without a pool per task they live until the
    // queue goes idle, which a slow iCloud folder with back-to-back saves and polls may never let happen (issue #33).
    let persistenceQueue = DispatchQueue(label: "openpaste.persistence", qos: .utility, autoreleaseFrequency: .workItem)
    let captureQueue = DispatchQueue(label: "openpaste.image-capture", qos: .userInitiated)
    private var captureGeneration = 0
    private var pendingImages: [Int: PendingImageCapture] = [:]
    var pauseBoundaryPasteboard: () -> NSPasteboard = { .general }
    private var resumeBoundary: (name: NSPasteboard.Name, change: Int)?
    private var persistedPauseExpiryPending = false
    @Published var root: URL
    @Published var initialLoading = false
    @Published var changingDataDirectory = false
    @Published var directoryStatus = ""
    @Published var directoryProgress = ImportProgress(phase: "", completed: 0, total: 0)
    var syncBaseline = DataDirectory.baseline(Archive())
    /// The other devices' manifest stamp whose content `syncBaseline` already includes; nil when unknown.
    var syncStamp: String?
    /// Persistence queue only: this device's manifest entry whose content the main thread already has, so a save may
    /// replace it without reading it back. Unknown (nil) after any write of merged content the main thread has not taken.
    var ownManifestKnown: (root: URL, entry: String?)?
    /// Automatic reads of a synchronized folder (poll, failed-load retry) wait longer after each failure.
    var syncBackoff = SyncRetryBackoff()
    var initialDirectoryLoadFailed = false
    @Published private(set) var storageRetryInFlight = false
    // Recording stays paused after a failed save, and only a save can clear that pause. Retry on a
    // growing delay so a transient failure (such as a momentarily full disk) cannot pause recording for good.
    private var storageRetryTimer: Timer?
    private var storageRetryDelay: TimeInterval = 1
    var syncChecking = false
    var directoryMutation = 0
    var syncTimer: Timer?
    var limit: Int { didSet { if usePreferences { configurationDefaults?.set(limit, forKey: "historyLimit") }; if !applyingImport { prune(); save() } } }
    var ignored: String { didSet { if usePreferences { configurationDefaults?.set(ignored, forKey: "ignoredApps") } } }
    var timer: Timer?
    var deletedCurrentChange: Int?
    var deletedCurrentID: UUID?
    var change = NSPasteboard.general.changeCount
    private var observedCaptureSources: [NSPasteboard.Name: [Int: ClipboardCaptureSource]] = [:]
    let ephemeral: Bool
    let usePreferences: Bool
    private let configurationDefaults: UserDefaults?
    private let injectedDeviceID: String?
    private var deferredInitialStart: (source: ClipboardCaptureSource?, changeCount: Int?)?
    init(root: URL? = nil, ephemeral: Bool = false, defaults: UserDefaults? = nil, deviceID: String? = nil,
         loadHistoryAsynchronously: Bool = false,
         initialHistoryLoader: ((URL) throws -> SyncSnapshot)? = nil,
         initialHistoryBatchLoader: ((URL, (_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void) throws -> SyncSnapshot)? = nil) {
        let persistsPreferences = root == nil && !ephemeral
        self.ephemeral = ephemeral
        self.usePreferences = persistsPreferences
        let configurationDefaults = defaults ?? (persistsPreferences ? AppEnvironment.current.defaults : nil)
        self.configurationDefaults = configurationDefaults
        self.injectedDeviceID = deviceID ?? (persistsPreferences ? nil : UUID().uuidString)
        storageLimitMB = max(200, configurationDefaults?.integer(forKey: "storageLimitMB") ?? 0)
        shortcutLabel = (configurationDefaults.map { GlobalShortcut.load(from: $0) } ?? .standard).label
        shelfShortcuts = ShelfShortcuts.load(from: configurationDefaults)
        networkPreviews = configurationDefaults?.object(forKey: "networkPreviews") as? Bool ?? true
        arrowKeyMagnification = configurationDefaults?.object(forKey: "arrowKeyMagnification") as? Bool ?? false
        clipboardSounds = configurationDefaults?.object(forKey: "clipboardSounds") as? Bool ?? false
        retentionDays = configurationDefaults?.integer(forKey: "retentionDays") ?? 0
        limit = configurationDefaults?.object(forKey: "historyLimit") as? Int ?? 1000
        ignored = configurationDefaults?.string(forKey: "ignoredApps") ?? "com.1password.1password\ncom.agilebits.onepassword7\ncom.bitwarden.desktop\ncom.apple.Passwords"
        let selectedRoot = root ?? (ephemeral ? DataDirectory.defaultRoot : configurationDefaults?.string(forKey: "dataDirectory").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? DataDirectory.defaultRoot)
        do { self.root = try AppEnvironment.current.validateDataRoot(selectedRoot) }
        catch { fatalError("OpenPaste data directory error: \(error.localizedDescription)") }
        if usePreferences, let configurationDefaults {
            pauseReasons.setRecordingAccepted(configurationDefaults.bool(forKey: "recordingAccepted"))
            pauseReasons.setUserPaused(RecordingPausePersistence(defaults: configurationDefaults).restore().isPaused)
            paused = pauseReasons.isPaused
        }
        let asynchronousInitialLoad = !ephemeral && loadHistoryAsynchronously
        if !ephemeral {
            do {
                try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                _ = try AppEnvironment.current.validateDataRoot(self.root)
                if asynchronousInitialLoad {
                    initialLoading = true
                    directoryStatus = "正在读取历史…"
                    directoryProgress = ImportProgress(phase: "正在读取历史", completed: 0, total: 0)
                    // Recording continues while history loads: new clips go to the head of the shelf queue in memory.
                } else {
                    let file = self.root.appendingPathComponent("history.json")
                    if DataDirectory.usesSync(self.root) || FileManager.default.fileExists(atPath: file.path) {
                        syncBaseline = try Self.loadInitialHistory(from: self.root)
                        archive = syncBaseline.archive
                        // A successful migration must survive a crash before preference updates.
                        storageLimitMB = max(storageLimitMB, (archive.clips.reduce(0) { $0 + $1.byteCount } + 1048575) / 1048576)
                        if limit != 0 { limit = max(limit, archive.clips.filter { $0.boards.isEmpty }.count) }
                        prune()
                    }
                }
            } catch {
                setRecordingLoadFailure(error.localizedDescription)
                if DataDirectory.isCloud(self.root) {
                    directoryStatus = "等待同步：\(error.localizedDescription)"; initialDirectoryLoadFailed = true
                    if let cached = try? DataDirectory.cached(self.root) { syncBaseline = cached; archive = cached.archive }
                }
            }
        }
        rebuildSources()
        refreshResults()
        if asynchronousInitialLoad, initialLoading {
            if let initialHistoryLoader { beginInitialHistoryLoad(using: { url, _ in try initialHistoryLoader(url) }) }
            else { beginInitialHistoryLoad(using: initialHistoryBatchLoader ?? Self.loadInitialHistory) }
        }
    }
    private static func loadInitialHistory(from root: URL, onBatch: (_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void) throws -> SyncSnapshot {
        // A synchronized folder merges several manifests first; its history reaches the queue in one piece at the end.
        let synchronized = DataDirectory.usesSync(root)
        var snapshot = try synchronized
            ? DataDirectory.load(root)
            : withoutActuallyEscaping(onBatch) { try DataDirectory.load(root, onBatch: $0) }
        if synchronized, let cached = try DataDirectory.cached(root) { snapshot = DataDirectory.merge(snapshot, cached) }
        return snapshot
    }
    private static func loadInitialHistory(from root: URL) throws -> SyncSnapshot {
        try loadInitialHistory(from: root, onBatch: { _, _, _ in })
    }
    private func beginInitialHistoryLoad(using loader: @escaping (URL, (_ clips: [Clip], _ boards: [Board], _ total: Int) -> Void) throws -> SyncSnapshot) {
        let folder = root
        let generation = directoryMutation
        let buffer = restoreBuffer
        buffer.reset()
        loadStartedAt = ProcessInfo.processInfo.systemUptime
        firstBatchRecorded = false
        persistenceQueue.async { [weak self] in
            let finishLoad = AcceptanceMetrics.begin("history.initial-load.background")
            var firstBatch = true
            let result = Result { try loader(folder) { clips, boards, total in
                guard buffer.add(clips, boards: boards, total: total) else { return }
                // The first batch shows at once; later ones are applied at most every 100 ms.
                let delay: TimeInterval = firstBatch ? 0 : 0.1
                firstBatch = false
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.applyRestoredBatches(folder: folder, generation: generation)
                }
            } }
            let cached: SyncSnapshot?
            if case .failure = result, DataDirectory.isCloud(folder) { cached = try? DataDirectory.cached(folder) }
            else { cached = nil }
            finishLoad()
            DispatchQueue.main.async {
                guard let self, self.initialLoading, self.root.standardizedFileURL == folder.standardizedFileURL,
                      self.directoryMutation == generation else { return }
                let finishInstall = AcceptanceMetrics.begin("history.initial-install")
                defer { finishInstall() }
                var loaded = false
                var recordedDuringLoad = false
                switch result {
                case .success(let snapshot):
                    buffer.reset()
                    self.syncBaseline = snapshot
                    recordedDuringLoad = self.installLoadedArchive(snapshot.archive)
                    self.initialDirectoryLoadFailed = false
                    self.directoryStatus = DataDirectory.usesSync(folder) ? "已读取 iCloud 历史；上传与下载由系统完成。" : ""
                    loaded = true
                case .failure(let error):
                    // Whatever arrived stays visible and read-only; recording pauses until a retry reads everything.
                    self.applyRestoredBatches(folder: folder, generation: generation)
                    if let cached {
                        self.syncBaseline = cached
                        self.installLoadedArchive(cached.archive, keepSession: true)
                    }
                    self.setRecordingLoadFailure(error.localizedDescription)
                    self.directoryStatus = ""
                    if DataDirectory.isCloud(folder) {
                        self.directoryStatus = "等待同步：\(error.localizedDescription)"
                        self.initialDirectoryLoadFailed = true
                    }
                    // Stop the capture started during loading; a successful retry starts it again.
                    self.timer?.invalidate(); self.timer = nil
                    self.syncTimer?.invalidate(); self.syncTimer = nil
                }
                self.initialLoading = false
                self.directoryProgress = ImportProgress(phase: "", completed: 0, total: 0)
                self.recordLoadDiagnostic("history.restore-done", [
                    "outcome": loaded ? "loaded" : "failed", "clips": String(self.archive.clips.count),
                    "recorded-during-load": recordedDuringLoad ? "yes" : "no"])
                if loaded {
                    // Capture already started during loading; nothing is left to resume.
                    self.deferredInitialStart = nil
                    if recordedDuringLoad { self.save() }
                    self.alignSelectionAfterLoad()
                }
                else if self.initialDirectoryLoadFailed, self.deferredInitialStart != nil { self.ensureSyncTimer() }
            }
        }
    }
    /// Applies the restored batches waiting in the buffer: they join the tail of the shelf queue.
    private func applyRestoredBatches(folder: URL, generation: Int) {
        let pending = restoreBuffer.drain()
        guard initialLoading, root.standardizedFileURL == folder.standardizedFileURL, directoryMutation == generation,
              !pending.clips.isEmpty || pending.boards != nil else { return }
        let finishApply = AcceptanceMetrics.begin("history.restore-batch"); defer { finishApply() }
        restoredSoFar.append(contentsOf: pending.clips)
        restoredCount = restoredSoFar.count
        restoreTotal = pending.total
        applyQueue(restoredSoFar, boards: pending.boards ?? archive.boards, prune: false)
        if !firstBatchRecorded {
            firstBatchRecorded = true
            recordLoadDiagnostic("history.restore-first", ["clips": String(restoredCount), "total": String(restoreTotal)])
        }
    }
    private var loadStartedAt: TimeInterval = 0
    private var firstBatchRecorded = false
    /// Startup read timings for the local diagnostic log (counts and durations only, never content).
    private func recordLoadDiagnostic(_ event: String, _ fields: [String: String]) {
        #if !OPENPASTE_TESTING
        var fields = fields
        fields["ms"] = String(Int((ProcessInfo.processInfo.systemUptime - loadStartedAt) * 1000))
        AppDiagnostics.record(event, fields)
        #endif
    }
    private struct ContentKey: Hashable { let kind: String; let text: String; let bytes: Int }
    /// Cheap key compared before the fingerprint, so restored clips are hashed only when they may match a recorded one.
    private static func contentKey(_ clip: Clip) -> ContentKey { ContentKey(kind: clip.kind, text: clip.text, bytes: clip.byteCount) }
    /// The shelf queue: clips recorded during loading at the head, `restored` history at the tail. A recorded clip equal
    /// to a restored one keeps its place at the head and takes the restored clip's identity, boards and name, as a new
    /// copy of an existing item does; a forced capture of the startup clipboard gives way to the restored item instead.
    private func queueMerging(_ restored: [Clip]) -> (clips: [Clip], adopted: [UUID: UUID], dropped: [UUID: UUID]) {
        var head = archive.clips.filter { loadSessionIDs.contains($0.id) }
        guard !head.isEmpty else { return (restored, [:], [:]) }
        var candidates: [ContentKey: [Int]] = [:]
        for (index, clip) in head.enumerated() { candidates[Self.contentKey(clip), default: []].append(index) }
        var droppedHead = Set<Int>()
        var adopted: [UUID: UUID] = [:], dropped: [UUID: UUID] = [:]
        var tail: [Clip] = []
        tail.reserveCapacity(restored.count)
        for item in restored {
            guard let indexes = candidates[Self.contentKey(item)],
                  let index = indexes.first(where: { !droppedHead.contains($0) && head[$0].fingerprint == item.fingerprint }) else { tail.append(item); continue }
            let recordedID = head[index].id
            if loadSessionPreserved.contains(recordedID) {
                droppedHead.insert(index); dropped[recordedID] = item.id
                tail.append(item)
                continue
            }
            if recordedID != item.id { adopted[recordedID] = item.id; head[index].id = item.id }
            for board in item.boards where !head[index].boards.contains(board) { head[index].boards.append(board) }
            if head[index].userLabel == nil, let label = item.userLabel {
                head[index].userLabel = label
                if !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { head[index].title = item.title }
            }
            // A clip matches at most one recorded head item.
            candidates[Self.contentKey(item)] = indexes.filter { $0 != index }
        }
        let kept = head.enumerated().filter { !droppedHead.contains($0.offset) }.map(\.element)
        return (kept + tail, adopted, dropped)
    }
    /// Publishes the shelf queue for `restored` and carries the current, selected and queued clips across identity changes.
    private func applyQueue(_ restored: [Clip], boards: [Board], prune: Bool) {
        let merged = queueMerging(restored)
        for (from, to) in merged.adopted {
            loadSessionIDs.remove(from); loadSessionIDs.insert(to)
            if loadSessionPreserved.remove(from) != nil { loadSessionPreserved.insert(to) }
        }
        for from in merged.dropped.keys { loadSessionIDs.remove(from); loadSessionPreserved.remove(from) }
        let remap = merged.adopted.merging(merged.dropped) { first, _ in first }
        let previousSelection = selected
        if let id = currentClipID, let target = remap[id] { currentClipID = target }
        let next = Archive(clips: merged.clips, boards: boards)
        archive = prune ? prunedArchive(next) : next
        if let id = previousSelection, let target = remap[id], visibleIndexByID[target] != nil { selected = target }
        if !remap.isEmpty {
            selection = Set(selection.map { remap[$0] ?? $0 }).intersection(visibleIndexByID.keys)
            pasteQueue = pasteQueue.map { remap[$0] ?? $0 }
        }
    }
    func resumeDeferredInitialStart() {
        guard !initialLoading, !changingDataDirectory, !hasHistoryLoadFailure,
              let deferred = deferredInitialStart else { return }
        deferredInitialStart = nil
        start(initialSource: deferred.source, initialChangeCount: deferred.changeCount)
    }
    func alignSelectionAfterLoad() {
        if let target = currentClipID, visibleIndexByID[target] != nil { selected = target }
        else if selected == nil { selected = visibleClips.first?.id }
    }
    func deviceIDForPersistence() -> String {
        if let injectedDeviceID { return injectedDeviceID }
        guard let configurationDefaults else { return UUID().uuidString }
        return DataDirectory.deviceID(defaults: configurationDefaults)
    }
    func persistSelectedDataRoot() {
        if usePreferences { configurationDefaults?.set(root.path, forKey: "dataDirectory") }
    }
    var filtered: [Clip] { visibleClips }
    func visibleIndex(of id: UUID) -> Int? { visibleIndexByID[id] }
    var sources: [String] { sourceNames }
    private func filterValueChanged() {
        if batchingFilterChanges { filterRefreshPending = true }
        else { refreshResults() }
    }
    private func rebuildSources() {
        sourcePasses += 1
        sourceNames = Array(Set(archive.clips.map(\.source))).sorted()
    }
    /// How long the "translation finished" hint stays on the shelf.
    static let translationDoneSeconds: TimeInterval = 5
    /// How long a skipped, canceled or failed translation hint stays (a little longer than "done", to read an error).
    static let translationNoticeSeconds: TimeInterval = 8
    /// Clears `text` from the translation status after `delay`, but only while it is still the message shown by that same
    /// assignment, so a newer message (a new translation, an error, or the same text shown again) is never wiped by an
    /// older timer.
    func dismissTranslationStatus(_ text: String, after delay: TimeInterval = Store.translationDoneSeconds) {
        let generation = translationStatusGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.translationStatus == text, self.translationStatusGeneration == generation else { return }
            self.translationStatus = ""
        }
    }
    /// Shows a translation hint that ends the attempt (skipped, canceled or failed) and clears it after
    /// `translationNoticeSeconds`. Such a hint has nothing left to act on, so it must not stay on the shelf until the
    /// next translation; a newer message is never cleared by its timer.
    func showTranslationNotice(_ text: String, after delay: TimeInterval = Store.translationNoticeSeconds) {
        translationStatus = text
        dismissTranslationStatus(text, after: delay)
    }
    /// The time filter as one choice. The date range wins if both flags are on, as the filter card shows it.
    var timeScope: FilterTimeScope { dateRangeEnabled ? .custom : (todayOnly ? .today : .any) }
    /// Switches between no time filter, today only and the custom date range in a single refresh, so the results never
    /// pass through a state where neither (or both) is on.
    func setTimeScope(_ scope: FilterTimeScope) {
        let today = scope == .today, custom = scope == .custom
        guard todayOnly != today || dateRangeEnabled != custom else { return }
        batchingFilterChanges = true
        if todayOnly != today { todayOnly = today }
        if dateRangeEnabled != custom { dateRangeEnabled = custom }
        batchingFilterChanges = false
        if filterRefreshPending { filterRefreshPending = false; refreshResults() }
    }
    /// Clears the filters of the filter card (type, source, today, date range) in one refresh. The search text, the board
    /// and the stored start/end dates are kept.
    func clearFilters() {
        guard filtersActive else { return }
        batchingFilterChanges = true
        if kind != "全部" { kind = "全部" }
        if sourceFilter != "全部来源" { sourceFilter = "全部来源" }
        if todayOnly { todayOnly = false }
        if dateRangeEnabled { dateRangeEnabled = false }
        batchingFilterChanges = false
        if filterRefreshPending { filterRefreshPending = false; refreshResults() }
    }
    /// Clears query, kind, source and today filters in one refresh. Board and the
    /// enabled date range are also cleared unless their preserve flags are set;
    /// stored start/end dates remain available for the next time the range is enabled.
    func resetFilters(preserveBoard: Bool = false, preserveDateRange: Bool = false) {
        batchingFilterChanges = true
        if !query.isEmpty { query = "" }
        if !preserveBoard, board != nil { board = nil }
        if kind != "全部" { kind = "全部" }
        if sourceFilter != "全部来源" { sourceFilter = "全部来源" }
        if todayOnly { todayOnly = false }
        if !preserveDateRange, dateRangeEnabled { dateRangeEnabled = false }
        batchingFilterChanges = false
        if filterRefreshPending { filterRefreshPending = false; refreshResults() }
    }
    private func refreshResults() {
        filterPasses += 1
        // Read every filter once: each @Published getter goes through key-path machinery, which dominated filtering
        // large histories when it ran per clip.
        let board = board, kind = kind, sourceFilter = sourceFilter, query = query
        let anyKind = kind == "全部", anySource = sourceFilter == "全部来源"
        let todayOnly = todayOnly
        let dateRange: (start: Date, end: Date)? = dateRangeEnabled
            ? (Calendar.current.startOfDay(for: startDate), Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate))!)
            : nil
        visibleClips = archive.clips.filter { c in
            (board == nil || c.boards.contains(board!)) && (anyKind || c.kind == kind) &&
            (anySource || c.source == sourceFilter) && (!todayOnly || Calendar.current.isDateInToday(c.created)) && (dateRange.map { c.created >= $0.start && c.created < $0.end } ?? true) &&
            (query.isEmpty || c.title.localizedCaseInsensitiveContains(query) || c.text.localizedCaseInsensitiveContains(query) || c.source.localizedCaseInsensitiveContains(query) || (c.ocrText?.localizedCaseInsensitiveContains(query) ?? false) || (c.linkTitle?.localizedCaseInsensitiveContains(query) ?? false) || (c.userLabel?.localizedCaseInsensitiveContains(query) ?? false))
        }
        if reverseHistory { visibleClips.reverse() }
        visibleIndexByID.removeAll(keepingCapacity: true)
        for (index, clip) in visibleClips.enumerated() where visibleIndexByID[clip.id] == nil { visibleIndexByID[clip.id] = index }
        selection.formIntersection(Set(visibleIndexByID.keys))
        if selected.flatMap({ visibleIndexByID[$0] }) == nil { selected = visibleClips.first?.id }
    }
    func moveSelection(_ delta: Int) {
        guard !visibleClips.isEmpty else { return }
        let index = selected.flatMap { visibleIndexByID[$0] } ?? 0
        selection.removeAll()
        let next = visibleClips[max(0, min(visibleClips.count - 1, index + delta))].id
        // At the first or last card the key cannot move anything, so there is nothing to magnify.
        if next != selected { keyboardNavigated = true }
        selected = next; selectionAnchor = selected
    }
    func prune() {
        guard canModifyHistory else { return }
        pruneLoadedArchive()
    }
    private func prunedArchive(_ source: Archive) -> Archive {
        var result = source
        let cutoff = retentionDays > 0 ? Date().addingTimeInterval(-Double(retentionDays * 86400)) : nil
        var count = 0
        var bytes = result.clips.filter { !$0.boards.isEmpty }.reduce(0) { $0 + $1.byteCount }
        result.clips = result.clips.filter { clip in
            if !clip.boards.isEmpty { return true }
            if let cutoff, clip.created < cutoff { return false }
            count += 1
            bytes += clip.byteCount
            return (limit == 0 || count <= limit) && bytes <= maxArchiveBytes
        }
        return result
    }
    private func pruneLoadedArchive() {
        // Assigning archive publishes and re-filters all history; do it only if something was removed.
        let pruned = prunedArchive(archive)
        if pruned.clips.count != archive.clips.count { archive = pruned }
        discardMissingQueueItems()
    }
    /// Decides after which saves unreferenced attachments are collected; used on the persistence queue only.
    struct BlobCleanupGate {
        var root: URL?
        var referenced: Set<String> = []
        var undoCount = 0
        var lastRun = Date.distantPast
        static let interval: TimeInterval = 3600
        /// True for the first save of a session or directory, when an attachment reference disappeared, when the undo
        /// history shrank, or when an hour has passed; the state is updated either way.
        mutating func shouldRun(root: URL, referenced now: Set<String>, undoCount count: Int, at date: Date = Date()) -> Bool {
            let first = self.root != root
            let dropped = !referenced.isSubset(of: now) || count < undoCount
            self.root = root; referenced = now; undoCount = count
            guard first || dropped || date.timeIntervalSince(lastRun) >= Self.interval else { return false }
            lastRun = date
            return true
        }
    }
    private var cleanupGate = BlobCleanupGate()
    /// Persistence queue only: whether this device's manifest is still the one whose content the main thread has.
    func ownManifestUnchanged(_ entries: [String: String], folder: URL, device: String) -> Bool {
        guard let known = ownManifestKnown, known.root == folder else { return false }
        return entries[DataDirectory.manifestName(device: device)] == known.entry
    }
    /// Link titles are applied to memory only; they are written by the next save, by `flush`, or after this delay.
    var linkTitleSaveDelay: TimeInterval = 30
    private(set) var hasUnsavedLinkTitles = false
    private var linkTitleSaveScheduled = false
    func noteUnsavedLinkTitle() {
        hasUnsavedLinkTitles = true
        guard !linkTitleSaveScheduled else { return }
        linkTitleSaveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + linkTitleSaveDelay) { [weak self] in
            guard let self else { return }
            self.linkTitleSaveScheduled = false
            if self.hasUnsavedLinkTitles { self.save() }
        }
    }
    func save() {
        guard !ephemeral, !initialLoading, !changingDataDirectory, !importingPaste, pauseReasons.loadFailure == nil else { return }
        directoryMutation += 1
        hasUnsavedLinkTitles = false
        let snapshot = archive
        let undoClips = undoItems.flatMap(\.clips)
        let folder = root
        let cloud = DataDirectory.usesSync(folder)
        if cloud { syncBaseline = DataDirectory.changes(snapshot, from: syncBaseline) }
        let baseline = syncBaseline
        let device = cloud ? deviceIDForPersistence() : ""
        let expectedRemote = syncStamp
        let mutation = directoryMutation
        let generation = saveGeneration.next()
        let gate = saveGeneration
        let url = root.appendingPathComponent("history.json")
        persistenceQueue.async { [weak self] in
            guard gate.isCurrent(generation) else { return }
            var savedBaseline: SyncSnapshot?
            var confirmedRemote: String?
            var mergedOwnEntry: String?
            do {
                if cloud {
                    try DataDirectory.cache(baseline, root: folder)
                    let before = try DataDirectory.stampEntries(folder)
                    let remoteBefore = DataDirectory.remoteStamp(before, device: device)
                    // Reading every manifest and attachment back is only needed when something on disk is newer than the
                    // baseline: another device wrote, or this device's own manifest is not the one this process knows.
                    let current = expectedRemote == remoteBefore && self?.ownManifestUnchanged(before, folder: folder, device: device) == true
                    let written = current ? baseline : DataDirectory.merge(try DataDirectory.load(folder), DataDirectory.changes(snapshot, from: baseline))
                    try DataDirectory.write(written, root: folder, device: device)
                    let ownEntry = DataDirectory.ownStampEntry(folder, device: device)
                    if current {
                        self?.ownManifestKnown = (folder, ownEntry)
                    } else {
                        // Merged content is known only once the main thread takes it.
                        self?.ownManifestKnown = nil
                        savedBaseline = written; mergedOwnEntry = ownEntry
                    }
                    if let after = try? DataDirectory.stampEntries(folder), DataDirectory.remoteStamp(after, device: device) == remoteBefore {
                        confirmedRemote = remoteBefore
                    }
                } else {
                    try DataDirectory.coordinated(url, writing: true) { path in try HistoryStorage.write(snapshot, to: path) }
                }
                // Collecting lists every attachment and decodes every manifest: only when something may have become unreferenced.
                if let self, self.cleanupGate.shouldRun(root: folder, referenced: HistoryStorage.referencedBlobs(snapshot), undoCount: undoClips.count) {
                    if cloud {
                        // Local indexes cannot prove that an offline device no longer needs a shared blob.
                        try? HistoryStorage.collectUnused(at: DataDirectory.cacheURL(folder).deletingLastPathComponent(), preserving: undoClips)
                    } else {
                        try? DataDirectory.coordinated(folder, writing: true) { path in
                            try HistoryStorage.collectUnused(at: path, preserving: undoClips)
                        }
                    }
                }
                DispatchQueue.main.async {
                    guard let self, gate.isCurrent(generation), self.root == folder, self.directoryMutation == mutation, !self.changingDataDirectory else { return }
                    if cloud {
                        self.syncBackoff.succeeded()
                        if let savedBaseline {
                            self.syncBaseline = savedBaseline; self.archive = savedBaseline.archive
                            self.syncStamp = confirmedRemote
                            self.persistenceQueue.async { [weak self] in self?.ownManifestKnown = (folder, mergedOwnEntry) }
                        }
                        self.directoryStatus = "已保存到 iCloud 目录；上传与下载由系统完成。"
                    }
                    self.storageRetryInFlight = false
                    let recovered = self.pauseReasons.saveFailure != nil
                    self.setRecordingSaveFailure(nil)
                    if recovered { AppDiagnostics.record("storage.save-recovered"); self.message = self.storageDescription }
                }
            } catch {
                let detail = error.localizedDescription
                // Only the error code is recorded (no paths or content), so a later report can tell a full disk from other failures.
                AppDiagnostics.record("storage.save-failed", ["code": String((error as NSError).code), "cloud": cloud ? "1" : "0"])
                DispatchQueue.main.async {
                    guard let self, gate.isCurrent(generation), self.root == folder, self.directoryMutation == mutation, !self.changingDataDirectory else { return }
                    self.storageRetryInFlight = false
                    if cloud {
                        self.syncBackoff.failed()
                        self.directoryStatus = "等待同步：\(detail)"
                    }
                    self.setRecordingSaveFailure(detail)
                }
            }
        }
    }
    func finishDirectoryCapture() {
        for generation in pendingImages.keys.sorted() { finishPendingImage(generation) }
    }
    func flush() {
        if hasUnsavedLinkTitles { save() }
        captureQueue.sync {}
        for generation in pendingImages.keys.sorted() { finishPendingImage(generation) }
        // Initial loading only reads history, while every mutation and save path is
        // gated. A termination flush therefore has no pending write to wait for.
        if !initialLoading { persistenceQueue.sync {} }
    }
    func start(initialSource: ClipboardCaptureSource? = nil, initialChangeCount: Int? = nil) {
        guard !ephemeral else { return }
        if hasHistoryLoadFailure {
            deferredInitialStart = (initialSource, initialChangeCount)
            if initialDirectoryLoadFailed { ensureSyncTimer() }
            return
        }
        // While the initial load runs, capture starts at once; remembering the request lets a retry start it again
        // should the load fail.
        if initialLoading { deferredInitialStart = (initialSource, initialChangeCount) }
        let pasteboard = capturePasteboard()
        let source = initialChangeCount == pasteboard.changeCount ? initialSource : nil
        capture(force: true, pasteboard: pasteboard, sourceOverride: source)
        ensureSyncTimer()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.capture(pasteboard: self.capturePasteboard())
        }
        if let timer = timer { RunLoop.main.add(timer, forMode: .common) }
    }
    /// The pasteboard that recording polls; replaceable for tests.
    var capturePasteboard: () -> NSPasteboard = { .general }
    private func ensureSyncTimer() {
        guard syncTimer == nil else { return }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.runSyncTimerAction() }
        if let syncTimer { RunLoop.main.add(syncTimer, forMode: .common) }
    }
    func runSyncTimerAction() {
        if hasHistoryLoadFailure {
            // Each attempt reads every manifest and attachment; repeated failures (an iCloud download that has not finished)
            // must not turn into a full read every 5 seconds. The user's own "retry" is not delayed.
            if initialDirectoryLoadFailed, syncBackoff.allows() { retryRecordingStorage() }
            return
        }
        pollDirectory()
    }
    func setUserPaused(_ value: Bool) {
        pauseReasons.setUserPaused(value)
        refreshPauseState()
    }
    func setRecordingAccepted(_ value: Bool) {
        pauseReasons.setRecordingAccepted(value)
        if usePreferences { configurationDefaults?.set(value, forKey: "recordingAccepted") }
        // First-time consent intentionally captures the current clipboard.
        refreshPauseState(freezeOnResume: false)
    }
    func setRecordingLoadFailure(_ detail: String?) {
        pauseReasons.setLoadFailure(detail)
        if let detail { message = "历史读取失败：\(detail)。修复数据后重试读取。" }
        refreshPauseState()
    }
    func setRecordingSaveFailure(_ detail: String?) {
        pauseReasons.setSaveFailure(detail)
        if let detail { message = "历史保存失败：\(detail)。内存中的更改仍保留，将自动重试，也可手动重试保存。" }
        if detail == nil {
            storageRetryTimer?.invalidate(); storageRetryTimer = nil; storageRetryDelay = 1
        } else {
            scheduleStorageRetry()
        }
        refreshPauseState()
    }
    private func scheduleStorageRetry() {
        guard !ephemeral, storageRetryTimer == nil, pauseReasons.saveFailure != nil else { return }
        let delay: TimeInterval
        if DataDirectory.usesSync(root) {
            delay = max(syncBackoff.delay, SyncRetryBackoff.first)
        } else {
            delay = storageRetryDelay
            storageRetryDelay = min(storageRetryDelay * 2, 30)
        }
        storageRetryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.storageRetryTimer = nil
            self.retryRecordingStorage()
            // Only re-arm immediately when retryRecordingStorage() was skipped by its guards;
            // an in-flight async save re-arms in setRecordingSaveFailure if it fails again.
            if !self.storageRetryInFlight { self.scheduleStorageRetry() }
        }
    }
    func retryRecordingStorage() {
        guard !ephemeral, !initialLoading, !storageRetryInFlight, !changingDataDirectory, !importingPaste else { return }
        if pauseReasons.loadFailure != nil {
            storageRetryInFlight = true
            let folder = root, mutation = directoryMutation
            persistenceQueue.async { [weak self] in
                let result = Result { () throws -> SyncSnapshot in
                    var snapshot = try DataDirectory.load(folder)
                    if DataDirectory.usesSync(folder), let cached = try DataDirectory.cached(folder) { snapshot = DataDirectory.merge(snapshot, cached) }
                    return snapshot
                }
                DispatchQueue.main.async {
                    guard let self, self.root == folder, self.directoryMutation == mutation, !self.changingDataDirectory else { return }
                    self.storageRetryInFlight = false
                    if case .failure = result { self.syncBackoff.failed() } else { self.syncBackoff.succeeded() }
                    switch result {
                    case .success(let snapshot):
                        self.syncBaseline = snapshot
                        let recordedDuringLoad = self.installLoadedArchive(snapshot.archive)
                        self.initialDirectoryLoadFailed = false
                        self.setRecordingLoadFailure(nil)
                        self.message = self.storageDescription
                        self.directoryStatus = DataDirectory.usesSync(folder) ? "已读取 iCloud 历史；上传与下载由系统完成。" : ""
                        self.resumeDeferredInitialStart()
                        if recordedDuringLoad { self.save() }
                        self.alignSelectionAfterLoad()
                    case .failure(let error): self.setRecordingLoadFailure(error.localizedDescription)
                    }
                }
            }
        } else if pauseReasons.saveFailure != nil {
            storageRetryInFlight = true
            save()
        }
    }
    /// Installs a loaded archive. Clips recorded while the initial load ran stay at the head (see `queueMerging`).
    /// Returns whether there were surviving recorded clips, which the caller saves once saving is allowed again.
    @discardableResult func installLoadedArchive(_ loaded: Archive, keepSession: Bool = false, discardSession: Bool = false) -> Bool {
        applyingImport = true
        defer { applyingImport = false }
        undoItems.removeAll()
        if discardSession {
            loadSessionIDs = []; loadSessionPreserved = []; restoredSoFar = []
            restoredCount = 0; restoreTotal = 0
        }
        deletedCurrentChange = nil
        deletedCurrentID = nil
        storageLimitMB = max(storageLimitMB, (loaded.clips.reduce(0) { $0 + $1.byteCount } + 1048575) / 1048576)
        if limit != 0 { limit = max(limit, loaded.clips.filter { $0.boards.isEmpty }.count) }
        if !loadSessionIDs.isEmpty {
            restoredSoFar = loaded.clips
            // A cached fallback after a failed load stays unpruned: the full history is still unknown.
            applyQueue(loaded.clips, boards: loaded.boards, prune: !keepSession)
        } else {
            archive = prunedArchive(loaded)
        }
        let recorded = !loadSessionIDs.isEmpty && archive.clips.contains { loadSessionIDs.contains($0.id) }
        if let id = currentClipID, !archive.clips.contains(where: { $0.id == id }) { currentClipID = nil }
        discardMissingQueueItems()
        if !keepSession {
            loadSessionIDs = []; loadSessionPreserved = []; restoredSoFar = []
            restoredCount = 0; restoreTotal = 0
        }
        return recorded
    }
    func persistStorageLimitPreference() {
        if usePreferences { configurationDefaults?.set(storageLimitMB, forKey: "storageLimitMB") }
    }
    func invalidatePendingStorageCallbacks() {
        directoryMutation += 1
        storageCallbackGeneration += 1
        _ = saveGeneration.next()
        storageRetryInFlight = false
    }
    func beginTemporaryPause() {
        pauseReasons.beginTemporaryPause()
        refreshPauseState()
    }
    func endTemporaryPause() {
        pauseReasons.endTemporaryPause()
        refreshPauseState()
    }
    func freezeCurrentPasteboardRevision(_ pasteboard: NSPasteboard? = nil) {
        let pasteboard = pasteboard ?? pauseBoundaryPasteboard()
        change = pasteboard.changeCount
        resumeBoundary = (pasteboard.name, change)
        persistedPauseExpiryPending = false
        currentClipID = nil
        deletedCurrentChange = nil
        deletedCurrentID = nil
    }
    func notePersistedPauseExpired() {
        persistedPauseExpiryPending = true
        if !paused { freezeCurrentPasteboardRevision() }
    }
    private func refreshPauseState(freezeOnResume: Bool = true) {
        let wasPaused = paused
        paused = pauseReasons.isPaused
        if freezeOnResume, !paused, wasPaused || persistedPauseExpiryPending { freezeCurrentPasteboardRevision() }
    }
    func capture(force: Bool = false, pasteboard pb: NSPasteboard = .general, sourceOverride: ClipboardCaptureSource? = nil) {
        guard !selectionCaptureActive else { return }
        let observedChange = pb.changeCount
        let changed = observedChange != change
        guard !paused, force || changed else { return }
        if let boundary = resumeBoundary, boundary.name == pb.name {
            if boundary.change == observedChange { return }
            resumeBoundary = nil
        }
        let source = captureSource(for: pb, changeCount: observedChange, changed: changed, override: sourceOverride)
        if deletedCurrentChange == observedChange { return }
        if deletedCurrentChange != nil { deletedCurrentChange = nil; deletedCurrentID = nil }
        if force, observedChange == change, pendingImages[captureGeneration] != nil { return }
        if force, observedChange == change, let id = currentClipID, archive.clips.contains(where: { $0.id == id }) { return }
        change = observedChange
        captureContents(pb, source: source.name, sourceID: source.bundleID, backgroundImages: true, preserveExisting: force, newlyObserved: changed)
    }
    private func captureSource(for pasteboard: NSPasteboard, changeCount: Int, changed: Bool, override: ClipboardCaptureSource?) -> ClipboardCaptureSource {
        if let source = observedCaptureSources[pasteboard.name]?[changeCount] { return source }
        let app = NSWorkspace.shared.frontmostApplication
        let source = override ?? ClipboardCaptureSource(name: changed ? app?.localizedName ?? "未知应用" : "当前剪贴板", bundleID: app?.bundleIdentifier ?? "")
        rememberCaptureSource(source, for: pasteboard, changeCount: changeCount)
        return source
    }
    private func rememberCaptureSource(_ source: ClipboardCaptureSource, for pasteboard: NSPasteboard, changeCount: Int) {
        var sources = observedCaptureSources[pasteboard.name] ?? [:]
        sources[changeCount] = source
        if sources.count > 64 {
            for key in sources.keys.sorted().prefix(sources.count - 64) { sources.removeValue(forKey: key) }
        }
        observedCaptureSources[pasteboard.name] = sources
    }
    func recordRestoredClipboardChange(from originalChangeCount: Int, pasteboard: NSPasteboard = .general) {
        let restoredChangeCount = pasteboard.changeCount
        if let source = observedCaptureSources[pasteboard.name]?[originalChangeCount] {
            rememberCaptureSource(source, for: pasteboard, changeCount: restoredChangeCount)
        }
        change = restoredChangeCount
    }
    func captureContents(_ pb: NSPasteboard, source: String, sourceID: String, backgroundImages: Bool = false, preserveExisting: Bool = false, newlyObserved: Bool? = nil) {
        // Whether this is a clipboard change seen for the first time, as opposed to a re-read of the same one.
        let newlyObserved = newlyObserved ?? !preserveExisting
        guard !paused else { return }
        captureGeneration += 1
        let generation = captureGeneration
        currentClipID = nil
        captureNotice = ""
        guard !ClipboardWrite.isRemoteClipboard(pb) else { return }
        let ignoredIDs = ignored.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !ignoredIDs.contains(sourceID) else { captureNotice = "当前来源应用已排除，不会保存到历史"; return }
        let prohibited = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        guard !(pb.pasteboardItems ?? []).contains(where: { item in item.types.contains { prohibited.contains($0.rawValue) } }) else { captureNotice = "当前内容带有敏感或临时标记，未保存"; return }
        let files = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if files.isEmpty {
            let items = pb.pasteboardItems ?? []
            // One lossless screenshot representation is enough. Do not add the
            // uncompressed TIFF and PNG sizes together and reject ordinary captures.
            let types = ["public.png", "public.jpeg", "public.tiff"]
            let image = types.lazy.compactMap { type -> ClipPart? in
                for item in items { if let data = item.data(forType: NSPasteboard.PasteboardType(type)) { return ClipPart(type: type, data: data) } }
                return nil
            }.first
            if let image = image {
                let created = Date()
                let makeClip: () -> Clip? = {
                    guard let part = ImageCapture.normalize(image), part.data.count <= 20 * 1024 * 1024 else { return nil }
                    var clip = Clip(created: created, source: source, sourceID: sourceID, kind: "图片", title: "复制的图片", text: "", parts: [[part]])
                    clip.cachedDigest = clip.fingerprint
                    return clip
                }
                if backgroundImages {
                    captureNotice = "正在保存图片到历史…"
                    let job = PendingImageCapture(preserveExisting: preserveExisting, newlyObserved: newlyObserved)
                    pendingImages[generation] = job
                    captureQueue.async { [weak self] in
                        job.clip = makeClip()
                        DispatchQueue.main.async { self?.finishPendingImage(generation) }
                    }
                } else { finishCapture(makeClip(), preserveExisting: preserveExisting, newlyObserved: newlyObserved, generation: generation) }
                return
            }
        }
        var total = 0
        let parts: [[ClipPart]] = (pb.pasteboardItems ?? []).compactMap { item in
            let p = item.types.compactMap { type -> ClipPart? in
                guard let data = item.data(forType: type) else { return nil }
                total += data.count
                guard total <= 20 * 1024 * 1024 else { return nil }
                return ClipPart(type: type.rawValue, data: data)
            }
            return p.isEmpty ? nil : p
        }
        guard total <= 20 * 1024 * 1024 else { captureNotice = "超过 20 MB，未保存到历史"; return }
        guard !parts.isEmpty else { return }
        let text = pb.string(forType: .string) ?? pb.string(forType: .URL) ?? ""
        let isImage = parts.flatMap { $0 }.contains { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) }
        let isLink = text.trimmingCharacters(in: .whitespacesAndNewlines).range(of: "^https?://[^\\s]+$", options: .regularExpression) != nil
        let isColor = CapturedColor.parse(text) != nil
        let kind = !files.isEmpty ? "文件" : (isImage ? "图片" : (isLink ? "链接" : (isColor ? "颜色" : "文字")))
        let title = !files.isEmpty ? files.map(\.lastPathComponent).joined(separator: ", ") : (isImage ? "复制的图片" : String(text.split(separator: "\n").first.map(String.init)?.prefix(100) ?? "内容"))
        finishCapture(Clip(source: source, sourceID: sourceID, kind: kind, title: title, text: files.isEmpty ? text : files.map(\.path).joined(separator: "\n"), parts: parts), preserveExisting: preserveExisting, newlyObserved: newlyObserved, generation: generation)
    }
    private func finishPendingImage(_ generation: Int) {
        guard let job = pendingImages.removeValue(forKey: generation) else { return }
        finishCapture(job.clip, preserveExisting: job.preserveExisting, newlyObserved: job.newlyObserved, generation: generation)
    }
    private func finishCapture(_ clip: Clip?, preserveExisting: Bool, newlyObserved: Bool, generation: Int) {
        guard !paused else { return }
        guard let clip = clip else { if generation == captureGeneration { captureNotice = "图片无法读取或压缩后超过 20 MB，未保存到历史" }; return }
        let id = ingest(clip, preserveExisting: preserveExisting)
        if generation == captureGeneration { currentClipID = id; captureNotice = id == nil ? "历史容量已满，未保存当前内容" : "" }
        // Only a newly observed copy that reached the history: not a re-read of the unchanged clipboard at launch
        // or on showing the shelf, and nothing that was skipped or rejected. A forced read that finds a new
        // change (the shelf opened before the next poll) still counts.
        if id != nil, newlyObserved { playClipboardSound(.copy) }
    }
    @discardableResult func ingest(_ clip: Clip, preserveExisting: Bool = false) -> UUID? {
        guard canRecordHistory else { return nil }
        var new = clip
        new.cachedDigest = new.fingerprint
        var items = archive.clips
        for index in items.indices where items[index].cachedDigest == nil { items[index].cachedDigest = items[index].fingerprint }
        let reserved = items.filter { !$0.boards.isEmpty && $0.fingerprint != new.fingerprint }.reduce(0) { $0 + $1.byteCount }
        guard reserved + clip.byteCount <= maxArchiveBytes else { message = "收藏内容已占满容量上限，请先清理部分内容"; return nil }
        if let i = items.firstIndex(where: { $0.fingerprint == new.fingerprint }) {
            if preserveExisting || items[i].created > new.created { return items[i].id }
            let old = items.remove(at: i); new.id = old.id; new.boards = old.boards
            new.userLabel = old.userLabel
            if let label = old.userLabel, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { new.title = old.title }
        }
        items.append(new); items.sort { $0.created > $1.created }
        if initialLoading {
            // The head of the shelf queue: kept in memory, merged with the restored history and saved once all of it is in.
            // Retention limits wait for the whole history, so nothing restored later is pruned against a partial list.
            loadSessionIDs.insert(new.id)
            if preserveExisting { loadSessionPreserved.insert(new.id) }
            archive = Archive(clips: items, boards: archive.boards)
            discardMissingQueueItems()
            if new.kind == "链接", networkPreviews, !ephemeral { enrichLink(new) }
            return new.id
        }
        // One assignment: prune before publishing instead of publishing, then pruning and publishing again.
        archive = prunedArchive(Archive(clips: items, boards: archive.boards))
        discardMissingQueueItems(); save()
        if new.kind == "链接", networkPreviews, !ephemeral { enrichLink(new) }
        return new.id
    }
    /// Link previews of this store's cards; replaceable for tests.
    var linkPreviews: LinkPreviewCache = .shared
    /// `saves: false` leaves the write to the caller (one save for a batch of deletions).
    func delete(_ id: UUID, recordUndo: Bool = true, saves: Bool = true) {
        guard canModifyHistory else { return }
        // Deleting a link drops its kept preview (result, failure cooldown, disk files): copying it again starts from nothing.
        if let clip = archive.clips.first(where: { $0.id == id }), clip.kind == "链接" { linkPreviews.forget(clip.text) }
        if recordUndo, let clip = archive.clips.first(where: { $0.id == id }) { remember([clip], label: "删除") }
        if currentClipID == id {
            deletedCurrentChange = change
            deletedCurrentID = id
            currentClipID = nil
        }
        let before = filtered
        let index = before.firstIndex(where: { $0.id == id })
        let wasSelected = selected == id
        archive.clips.removeAll { $0.id == id }
        pasteQueue.removeAll { $0 == id }
        if wasSelected, let index = index { let remaining = filtered; selected = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].id }
        if saves { save() }
    }
    func pin(_ clip: Clip, to board: UUID) {
        guard canModifyHistory, let i = archive.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        if archive.clips[i].boards.contains(board) { archive.clips[i].boards.removeAll { $0 == board } } else { archive.clips[i].boards.append(board) }; save()
    }
    func addBoard(_ name: String) { let name = name.trimmingCharacters(in: .whitespacesAndNewlines); guard canModifyHistory, !name.isEmpty else { return }; archive.boards.append(Board(name: name)); save() }
    func setBoardColor(_ id: UUID, color: String) { guard canModifyHistory, let i = archive.boards.firstIndex(where: { $0.id == id }) else { return }; archive.boards[i].color = color; save() }
    func renameBoard(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canModifyHistory, !name.isEmpty, let i = archive.boards.firstIndex(where: { $0.id == id }), archive.boards[i].name != name else { return }
        archive.boards[i].name = name; save()
    }
    func removeBoard(_ id: UUID) { guard canModifyHistory else { return }; archive.boards.removeAll { $0.id == id }; for i in archive.clips.indices { archive.clips[i].boards.removeAll { $0 == id } }; if board == id { board = nil }; prune(); save() }
    func clearHistory() {
        guard canModifyHistory else { return }
        if let id = currentClipID, archive.clips.contains(where: { $0.id == id && $0.boards.isEmpty }) {
            deletedCurrentChange = change; deletedCurrentID = id; currentClipID = nil
        }
        archive.clips.removeAll { $0.boards.isEmpty }; discardMissingQueueItems(); save()
    }
    func restore(_ clip: Clip, plain: Bool, pasteboard pb: NSPasteboard = .general) -> Bool {
        let objects: [NSPasteboardItem]
        if plain {
            guard !clip.text.isEmpty, clip.kind != "图片", clip.kind != "文件" else { return false }
            let p = NSPasteboardItem(); p.setString(clip.text, forType: .string); objects = [p]
        } else {
            objects = clip.exportParts().map { parts in let p = NSPasteboardItem(); for part in parts { p.setData(part.data, forType: NSPasteboard.PasteboardType(part.type)) }; return p }
        }
        let originalChangeCount = pb.changeCount
        let outcome = ClipboardWrite.attempt(objects, to: pb)
        AppDiagnostics.record("clipboard.restore", ["outcome": "\(outcome)", "items": "\(objects.count)"])
        let ok = outcome.succeeded
        if outcome == .restoredPrevious { recordRestoredClipboardChange(from: originalChangeCount, pasteboard: pb) }
        else if outcome != .superseded { change = pb.changeCount }
        currentClipID = ok && archive.clips.contains(where: { $0.id == clip.id }) ? clip.id : nil
        if ok { recordUse([clip]) }
        return ok
    }
    func recordUse(_ clips: [Clip]) {
        guard canModifyHistory else { return }
        var seen = Set<UUID>()
        let ids = clips.map(\.id).filter { seen.insert($0).inserted }
        var items = archive.clips
        let latest = items.map(\.created).max() ?? .distantPast
        let timestamp = max(Date(), latest.addingTimeInterval(0.001))
        var changed = false
        for (offset, id) in ids.enumerated() {
            guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
            items[index].created = timestamp.addingTimeInterval(Double(ids.count - offset) * 0.001)
            changed = true
        }
        guard changed else { return }
        items.sort { $0.created > $1.created }
        archive.clips = items
        save()
    }
    func demo() {
        guard canModifyHistory else { return }
        let board = Board(name: "常用内容"); archive.boards = [board, Board(name: "项目灵感")]
        let samples = [("文字", "产品设计笔记", "好的工具应该让操作变得自然。\n\n历史记录、即时搜索、收藏板。\n全部保存在本机，随时取用。", "备忘录"), ("链接", "Apple Developer", "https://developer.apple.com/documentation/appkit", "Safari"), ("文字", "一段常用代码", "struct Idea {\n    let title: String\n    let created: Date\n}\n\n// Keep it local.", "Xcode"), ("文字", "每周工作总结", "本周完成\n• 交互方案\n• 核心功能开发\n\n下周计划\n• 验证实际使用体验", "Pages")]
        archive.clips = samples.enumerated().map { i, s in Clip(created: Date().addingTimeInterval(Double(-i * 420)), source: s.3, sourceID: "", kind: s.0, title: s.1, text: s.2, parts: [[ClipPart(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(s.2.utf8))]], boards: i == 0 ? [board.id] : []) }
        selected = archive.clips.first?.id
    }
}

struct ImageCapture {
    static func normalize(_ part: ClipPart) -> ClipPart? {
        guard part.data.count <= 256 * 1024 * 1024 else { return nil }
        if part.type != "public.tiff" { return part }
        guard let source = CGImageSourceCreateWithData(part.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Double(width) * Double(height) <= 80_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ClipPart(type: "public.png", data: data as Data)
    }
}

struct MapLink {
    let url: URL
    let name: String
    let coordinate: String?
    let route: String?
    static func parse(_ text: String) -> MapLink? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host?.lowercased(), ["maps.apple.com", "www.maps.apple.com"].contains(host), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        func value(_ key: String) -> String? { items.first { $0.name == key }?.value }
        let raw = value("ll") ?? value("center") ?? value("coordinate")
        var coordinate: String?
        if let raw { let pair = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }; if pair.count == 2, pair.allSatisfy({ $0.isFinite }), abs(pair[0]) <= 90, abs(pair[1]) <= 180 { coordinate = String(format: "%.6f, %.6f", pair[0], pair[1]) } }
        let destination = value("daddr") ?? value("destination")
        let route = destination.map { (value("saddr") ?? value("source") ?? "当前位置") + " → " + $0 }
        let name = [value("name"), value("q"), value("query"), value("address"), destination].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? (coordinate == nil ? "Apple 地图链接" : "地图位置")
        return MapLink(url: url, name: name, coordinate: coordinate, route: route)
    }
}
