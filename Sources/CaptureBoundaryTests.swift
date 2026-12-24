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
    do {
        // Issue #42: feedback sounds. Off by default; the copy sound marks "saved to history".
        let soundStore = Store(ephemeral: true)
        let soundBoard = NSPasteboard.withUniqueName()
        defer { soundBoard.releaseGlobally() }
        var played: [ClipboardSound] = []
        soundStore.soundPlayer = { played.append($0) }
        let soundSource = ClipboardCaptureSource(name: "Sound Fixture", bundleID: "example.sound.allowed")
        soundBoard.clearContents(); soundBoard.setString("sound off", forType: .string)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: soundSource)
        soundStore.playClipboardSound(.paste)
        check(soundStore.archive.clips.count == 1 && !soundStore.clipboardSounds && played.isEmpty, "clipboard sounds are off by default")
        soundStore.clipboardSounds = true
        soundBoard.clearContents(); soundBoard.setString("sound on", forType: .string)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: soundSource)
        check(soundStore.archive.clips.count == 2 && played == [.copy], "an observed copy saved to history plays the copy sound once")
        soundStore.capture(force: true, pasteboard: soundBoard, sourceOverride: soundSource)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: soundSource)
        check(played == [.copy], "re-reading the unchanged clipboard plays nothing")
        soundBoard.clearContents(); soundBoard.setString("sound before the next poll", forType: .string)
        soundStore.capture(force: true, pasteboard: soundBoard, sourceOverride: soundSource)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: soundSource)
        check(soundStore.archive.clips.count == 3 && played == [.copy, .copy], "a new copy first seen by the forced read on showing the shelf plays once")
        played = [.copy]
        soundStore.ignored = "example.sound.ignored"
        soundBoard.clearContents(); soundBoard.setString("sound ignored", forType: .string)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: ClipboardCaptureSource(name: "Ignored Sound Fixture", bundleID: "example.sound.ignored"))
        check(soundStore.archive.clips.count == 3 && played == [.copy], "a copy that is not saved plays nothing")
        soundBoard.clearContents(); soundBoard.setString("sound on", forType: .string)
        soundStore.capture(pasteboard: soundBoard, sourceOverride: soundSource)
        check(soundStore.archive.clips.count == 3 && played == [.copy, .copy], "copying content already in history plays the copy sound")
        soundStore.playClipboardSound(.paste)
        check(played == [.copy, .copy, .paste], "pasting plays the paste sound when enabled")
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent("openpaste-sound-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        FileManager.default.createFile(atPath: resources.appendingPathComponent("Copy.aiff").path, contents: Data([0]))
        check(ClipboardSound.copy.bundledURL(resourceDirectory: resources)?.lastPathComponent == "Copy.aiff" && ClipboardSound.paste.bundledURL(resourceDirectory: resources) == nil && ClipboardSound.copy.bundledURL(resourceDirectory: nil) == nil, "a bundled sound is used only when its file exists; otherwise the system sound is the fallback")
        // User-imported replacement sounds.
        func wav(seconds: Double) -> Data {
            let rate = 8000, frames = Int(Double(rate) * seconds)
            var data = Data("RIFF".utf8)
            func le32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
            func le16(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(value).littleEndian) { Data($0) } }
            data.append(le32(36 + frames * 2)); data.append(Data("WAVEfmt ".utf8)); data.append(le32(16))
            data.append(le16(1)); data.append(le16(1)); data.append(le32(rate)); data.append(le32(rate * 2))
            data.append(le16(2)); data.append(le16(16))
            data.append(Data("data".utf8)); data.append(le32(frames * 2)); data.append(Data(count: frames * 2))
            return data
        }
        let sources = resources.appendingPathComponent("sources"), custom = resources.appendingPathComponent("custom")
        try? FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let short = sources.appendingPathComponent("My Short.WAV"), long = sources.appendingPathComponent("long.wav"), text = sources.appendingPathComponent("notes.wav"), second = sources.appendingPathComponent("second.wav")
        try? wav(seconds: 0.2).write(to: short); try? wav(seconds: 6).write(to: long); try? Data("not audio".utf8).write(to: text); try? wav(seconds: 0.4).write(to: second)
        check(ClipboardSound.copy.customURL(in: custom) == nil && ClipboardSound.copy.customURL(in: nil) == nil, "no replacement sound exists before an import")
        let tooLong: Result<URL, ClipboardSound.ImportError> = ClipboardSound.copy.importCustom(from: long, into: custom)
        let notAudio: Result<URL, ClipboardSound.ImportError> = ClipboardSound.copy.importCustom(from: text, into: custom)
        let missing: Result<URL, ClipboardSound.ImportError> = ClipboardSound.copy.importCustom(from: sources.appendingPathComponent("missing.wav"), into: custom)
        let nothingLeft: Bool = ClipboardSound.copy.customURL(in: custom) == nil
        check(tooLong == .failure(.tooLong) && notAudio == .failure(.unreadable) && missing == .failure(.unreadable) && nothingLeft, "too long, non-audio and missing files are rejected and leave nothing behind")
        let imported: URL? = try? ClipboardSound.copy.importCustom(from: short, into: custom).get()
        let onlyCopy: Bool = ClipboardSound.copy.customURL(in: custom) == imported && ClipboardSound.paste.customURL(in: custom) == nil
        check(imported?.lastPathComponent == "Copy.wav" && onlyCopy && FileManager.default.fileExists(atPath: short.path), "a valid audio file is copied in for that sound only and the original stays")
        let rejectedAgain: Result<URL, ClipboardSound.ImportError> = ClipboardSound.copy.importCustom(from: long, into: custom)
        let keptData: Data? = try? Data(contentsOf: custom.appendingPathComponent("Copy.wav"))
        check(rejectedAgain == .failure(.tooLong) && keptData == wav(seconds: 0.2), "a rejected import keeps the earlier replacement")
        _ = ClipboardSound.copy.importCustom(from: second, into: custom)
        let names: [String]? = try? FileManager.default.contentsOfDirectory(atPath: custom.path)
        let replacedData: Data? = try? Data(contentsOf: custom.appendingPathComponent("Copy.wav"))
        check(names == ["Copy.wav"] && replacedData == wav(seconds: 0.4), "a second import replaces the first and leaves no staging file")
        let aiffSource: URL = sources.appendingPathComponent("third.aiff")
        try? FileManager.default.copyItem(at: short, to: aiffSource)
        let otherExtension: URL? = try? ClipboardSound.copy.importCustom(from: aiffSource, into: custom).get()
        let namesAfter: [String]? = try? FileManager.default.contentsOfDirectory(atPath: custom.path)
        check(otherExtension?.lastPathComponent == "Copy.aiff" && namesAfter == ["Copy.aiff"], "an import under another extension replaces the earlier file once the new one is in place")
        ClipboardSound.copy.removeCustom(in: custom)
        check(ClipboardSound.copy.customURL(in: custom) == nil, "restoring the default removes the replacement")
        soundStore.clipboardSounds = false
        soundStore.playClipboardSound(.copy, force: true)
        check(played == [.copy, .copy, .paste, .copy] && soundStore.soundDirectory == nil, "the settings preview plays even while the switch is off")
    }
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
