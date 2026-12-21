import AppKit

private final class TrackingPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    let delay: TimeInterval
    let payload: (NSPasteboard.PasteboardType) -> Data?
    private let lock = NSLock()
    private var requested: [String] = []

    init(delay: TimeInterval = 0, payload: @escaping (NSPasteboard.PasteboardType) -> Data? = { _ in nil }) {
        self.delay = delay
        self.payload = payload
    }

    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.lock(); requested.append(type.rawValue); lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if let data = payload(type) { item.setData(data, forType: type) }
    }

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return requested.count
    }
}

private func runStalledRemoteProviderHelperIfRequested() {
    let env = ProcessInfo.processInfo.environment
    guard let boardName = env["OPENPASTE_STALLED_REMOTE_PB"], !boardName.isEmpty else { return }
    let delay = env["OPENPASTE_STALLED_REMOTE_DELAY"].flatMap(Double.init) ?? 1.2
    let pb = NSPasteboard(name: .init(boardName))
    let provider = TrackingPasteboardProvider(delay: delay, payload: { _ in nil })
    let item = NSPasteboardItem()
    item.setData(Data(), forType: ClipboardWrite.remoteClipboardType)
    _ = item.setDataProvider(provider, forTypes: [
        .string,
        .rtf,
        .html,
        NSPasteboard.PasteboardType("com.example.remote.a"),
        NSPasteboard.PasteboardType("com.example.remote.b")
    ])
    pb.clearContents()
    _ = pb.writeObjects([item])
    print("HELPER_READY:\(pb.changeCount)")
    fflush(stdout)
    RunLoop.main.run(until: Date().addingTimeInterval(delay + 1.5))
    exit(0)
}

func runCaptureBoundaryTests() {
    runStalledRemoteProviderHelperIfRequested()
    var checks = 0
    func check(_ value: @autoclosure () -> Bool, _ label: String) {
        guard value() else { print("FAIL: \(label)"); exit(1) }
        checks += 1
        print("PASS: \(label)")
    }

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let store = Store(ephemeral: true)
    let ignored = ClipboardCaptureSource(name: "Ignored Fixture", bundleID: "example.capture.ignored")
    let allowed = ClipboardCaptureSource(name: "Allowed Fixture", bundleID: "example.capture.allowed")
    store.ignored = ignored.bundleID

    pasteboard.clearContents()
    pasteboard.setString("ignored first capture", forType: .string)
    let ignoredChange = pasteboard.changeCount
    store.capture(force: true, pasteboard: pasteboard, sourceOverride: ignored)
    check(store.archive.clips.isEmpty && store.captureNotice.contains("已排除"), "ignored source rejects the first forced capture")

    store.capture(force: true, pasteboard: pasteboard, sourceOverride: allowed)
    check(pasteboard.changeCount == ignoredChange && store.archive.clips.isEmpty && store.captureNotice.contains("已排除"), "same change count keeps its ignored source ownership")

    pasteboard.clearContents()
    pasteboard.setString("temporary selection", forType: .string)
    pasteboard.clearContents()
    pasteboard.setString("ignored first capture", forType: .string)
    store.recordRestoredClipboardChange(from: ignoredChange, pasteboard: pasteboard)
    store.capture(force: true, pasteboard: pasteboard, sourceOverride: allowed)
    check(store.archive.clips.isEmpty && store.captureNotice.contains("已排除"), "restored change count inherits ignored source ownership")

    let sensitiveItem = NSPasteboardItem()
    sensitiveItem.setString("sensitive fixture", forType: .string)
    sensitiveItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    pasteboard.clearContents()
    pasteboard.writeObjects([sensitiveItem])
    store.capture(force: true, pasteboard: pasteboard, sourceOverride: allowed)
    check(store.archive.clips.isEmpty && store.captureNotice.contains("敏感或临时标记"), "sensitive marker rejects capture")

    pasteboard.clearContents()
    pasteboard.setString("allowed after real change", forType: .string)
    store.capture(pasteboard: pasteboard, sourceOverride: allowed)
    check(store.archive.clips.count == 1, "a real clipboard change can be captured")
    check(store.archive.clips.first?.text == "allowed after real change", "captured content comes from the changed pasteboard")
    check(store.archive.clips.first?.source == allowed.name && store.archive.clips.first?.sourceID == allowed.bundleID, "new change records the correct source name and bundle ID")

    let allowedChange = pasteboard.changeCount
    let allowedID = store.archive.clips[0].id
    store.delete(allowedID)
    pasteboard.clearContents()
    pasteboard.setString("temporary selection", forType: .string)
    pasteboard.clearContents()
    pasteboard.setString("allowed after real change", forType: .string)
    store.recordRestoredClipboardChange(from: allowedChange, pasteboard: pasteboard)
    store.capture(force: true, pasteboard: pasteboard, sourceOverride: ignored)
    check(store.archive.clips.first?.source == allowed.name && store.archive.clips.first?.sourceID == allowed.bundleID, "restored allowed content retains its original source")

    let newSource = ClipboardCaptureSource(name: "New Fixture", bundleID: "example.capture.new")
    pasteboard.clearContents()
    pasteboard.setString("genuinely new copy", forType: .string)
    store.capture(pasteboard: pasteboard, sourceOverride: newSource)
    check(store.archive.clips.first?.text == "genuinely new copy" && store.archive.clips.first?.sourceID == newSource.bundleID, "genuinely new clipboard content can acquire a new source")

    // Issue #38: Every Universal Clipboard item (com.apple.is-remote-clipboard) — whether a 3 GB Finder file,
    // a 2 GB raw bitmap image, or multi-format text — must be silently skipped from type inspection alone,
    // making zero dataForType: requests, showing no shelf warning notice, and leaving the pasteboard intact.
    let remoteBoard = NSPasteboard.withUniqueName()
    defer { remoteBoard.releaseGlobally() }
    let remoteStore = Store(ephemeral: true)
    remoteStore.ignored = ignored.bundleID
    let remoteFileProvider = TrackingPasteboardProvider(delay: 0.25) { _ in Data("should-never-read".utf8) }
    let remoteFinderFile = NSPasteboardItem()
    remoteFinderFile.setData(Data(), forType: ClipboardWrite.remoteClipboardType)
    check(remoteFinderFile.setDataProvider(remoteFileProvider, forTypes: [
        .fileURL,
        .tiff,
        .string,
        NSPasteboard.PasteboardType("com.apple.icns")
    ]), "remote Finder file fixture installs lazy flavors")
    remoteBoard.clearContents()
    check(remoteBoard.writeObjects([remoteFinderFile]), "remote Finder file fixture writes to isolated pasteboard")
    let remoteFileCount = remoteBoard.changeCount
    let skipStart = ProcessInfo.processInfo.systemUptime
    remoteStore.capture(pasteboard: remoteBoard, sourceOverride: allowed)
    let skipElapsedMs = (ProcessInfo.processInfo.systemUptime - skipStart) * 1000
    check(remoteStore.archive.clips.isEmpty, "remote file copy is skipped from history")
    check(remoteFileProvider.requestCount == 0, "remote file skip makes zero dataForType requests")
    check(remoteBoard.changeCount == remoteFileCount, "remote file skip leaves pasteboard changeCount intact")
    check(remoteStore.captureNotice.isEmpty, "remote file skip is silent without shelf warning notice")
    check(skipElapsedMs < 50, "remote file skip completes synchronously in under 50 ms (\(String(format: "%.2f", skipElapsedMs)) ms)")

    let forceSkipStart = ProcessInfo.processInfo.systemUptime
    remoteStore.capture(force: true, pasteboard: remoteBoard, sourceOverride: allowed)
    let forceSkipElapsedMs = (ProcessInfo.processInfo.systemUptime - forceSkipStart) * 1000
    check(remoteFileProvider.requestCount == 0 && remoteStore.captureNotice.isEmpty, "reopening shelf on same remote file revision stays silent with zero data requests")
    check(forceSkipElapsedMs < 50, "forced capture on skipped remote file returns in under 50 ms")

    // Remote 2 GB-style pure bitmap image (no file-url, only TIFF/PNG + remote marker) and remote text are also silently skipped with zero requests.
    let remoteBitmapProvider = TrackingPasteboardProvider(delay: 0.25) { _ in Data("2gb-bitmap-placeholder".utf8) }
    let remoteBitmapItem = NSPasteboardItem()
    remoteBitmapItem.setData(Data(), forType: ClipboardWrite.remoteClipboardType)
    check(remoteBitmapItem.setDataProvider(remoteBitmapProvider, forTypes: [.tiff, .png]), "remote pure bitmap fixture installs")
    remoteBoard.clearContents()
    check(remoteBoard.writeObjects([remoteBitmapItem]), "remote pure bitmap fixture writes")
    remoteStore.capture(pasteboard: remoteBoard, sourceOverride: ignored)
    remoteStore.capture(force: true, pasteboard: remoteBoard, sourceOverride: ignored)
    check(remoteBitmapProvider.requestCount == 0 && remoteStore.archive.clips.isEmpty && remoteStore.captureNotice.isEmpty, "remote pure bitmap makes zero dataForType requests and stays silent even when an ignored app is frontmost")

    let remoteTextProvider = TrackingPasteboardProvider(delay: 0.25) { _ in Data("remote text".utf8) }
    let remoteTextItem = NSPasteboardItem()
    remoteTextItem.setData(Data(), forType: ClipboardWrite.remoteClipboardType)
    check(remoteTextItem.setDataProvider(remoteTextProvider, forTypes: [.string, .rtf, .html]), "remote multi-format text fixture installs")
    remoteBoard.clearContents()
    check(remoteBoard.writeObjects([remoteTextItem]), "remote multi-format text fixture writes")
    remoteStore.capture(pasteboard: remoteBoard, sourceOverride: allowed)
    check(remoteTextProvider.requestCount == 0 && remoteStore.archive.clips.isEmpty && remoteStore.captureNotice.isEmpty, "remote text makes zero dataForType requests and stays silent")

    // Cross-process stalled remote provider (1.5s sleep): capture, forced capture, local override, and flush() complete in milliseconds with zero waits.
    let crossBoard = NSPasteboard.withUniqueName()
    defer { crossBoard.releaseGlobally() }
    let helper = Process()
    helper.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    helper.arguments = ["--capture-boundary-test"]
    var helperEnv = ProcessInfo.processInfo.environment
    helperEnv["OPENPASTE_STALLED_REMOTE_PB"] = crossBoard.name.rawValue
    helperEnv["OPENPASTE_STALLED_REMOTE_DELAY"] = "1.5"
    helper.environment = helperEnv
    let helperPipe = Pipe()
    helper.standardOutput = helperPipe
    do {
        try helper.run()
    } catch {
        print("FAIL: failed to launch stalled remote provider helper: \(error)")
        exit(1)
    }
    try? helperPipe.fileHandleForWriting.close()
    defer {
        if helper.isRunning { helper.terminate() }
        helper.waitUntilExit()
    }
    var banner = ""
    let readyDeadline = Date().addingTimeInterval(3.0)
    while Date() < readyDeadline, !banner.contains("HELPER_READY:") {
        let chunk = helperPipe.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        banner += String(decoding: chunk, as: UTF8.self)
    }
    check(banner.contains("HELPER_READY:"), "cross-process stalled remote pasteboard helper is ready")

    let flushRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OpenPaste-remote-flush-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: flushRoot) }
    let crossStore = Store(root: flushRoot)
    let captureCallStart = ProcessInfo.processInfo.systemUptime
    crossStore.capture(pasteboard: crossBoard, sourceOverride: allowed)
    crossStore.capture(force: true, pasteboard: crossBoard, sourceOverride: allowed)
    let mainCaptureMs = (ProcessInfo.processInfo.systemUptime - captureCallStart) * 1000
    check(mainCaptureMs < 50 && crossStore.archive.clips.isEmpty && crossStore.captureNotice.isEmpty, "cross-process stalled remote clipboard is skipped silently in under 50 ms (\(String(format: "%.2f", mainCaptureMs)) ms)")

    crossBoard.clearContents()
    crossBoard.setString("local copy after remote skip", forType: .string)
    let localCaptureStart = ProcessInfo.processInfo.systemUptime
    crossStore.capture(pasteboard: crossBoard, sourceOverride: allowed)
    let localCaptureMs = (ProcessInfo.processInfo.systemUptime - localCaptureStart) * 1000
    check(crossStore.archive.clips.first?.text == "local copy after remote skip" && localCaptureMs < 50, "local copy on same pasteboard is captured immediately (\(String(format: "%.1f", localCaptureMs)) ms)")

    let flushStart = ProcessInfo.processInfo.systemUptime
    crossStore.flush()
    let flushMs = (ProcessInfo.processInfo.systemUptime - flushStart) * 1000
    check(flushMs < 200, "Store.flush() finishes promptly (\(String(format: "%.1f", flushMs)) ms)")
    check(Store(root: flushRoot).archive.clips.first?.text == "local copy after remote skip", "local copy persists on disk")

    print("\(checks) capture boundary tests passed")
}
