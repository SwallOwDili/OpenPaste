import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Short feedback sounds for "saved to history" and "pasted". The defaults are the two files in
/// `Assets/Sounds`, copied into the application bundle by the build script. A user may replace
/// either with an audio file of their own, which is copied into the local sound directory.
enum ClipboardSound: String, CaseIterable {
    case copy = "Copy"
    case paste = "Paste"

    /// Used when the bundled file is missing, as in an unpackaged development binary.
    static let fallbackSystemSound = "Tink"
    static let maxCustomBytes = 5 * 1024 * 1024
    static let maxCustomDuration: TimeInterval = 5
    enum ImportError: Error, Equatable {
        case unreadable, tooLarge, tooLong, copyFailed
        var message: String {
            switch self {
            case .unreadable: return "无法读取该音频文件"
            case .tooLarge: return "音频文件超过 5 MB"
            case .tooLong: return "音频超过 5 秒，请选择更短的提示音"
            case .copyFailed: return "无法保存该音频文件"
            }
        }
    }
    private static var loaded: [ClipboardSound: NSSound] = [:]

    /// The bundled sound file, or nil when the resource directory or the file is missing.
    func bundledURL(resourceDirectory: URL?, fileManager: FileManager = .default) -> URL? {
        guard let url = resourceDirectory?.appendingPathComponent("\(rawValue).aiff"), fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }
    /// The user's replacement: the file in `directory` named after this sound, whatever its extension.
    func customURL(in directory: URL?, fileManager: FileManager = .default) -> URL? {
        guard let directory, let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return nil }
        return names.sorted().first { ($0 as NSString).deletingPathExtension == rawValue }.map { directory.appendingPathComponent($0) }
    }
    /// Validates and copies `source` into `directory`, replacing an earlier replacement only once the copy succeeded.
    func importCustom(from source: URL, into directory: URL, fileManager: FileManager = .default) -> Result<URL, ImportError> {
        guard let size = (try? fileManager.attributesOfItem(atPath: source.path))?[.size] as? Int, size > 0 else { return .failure(.unreadable) }
        guard size <= Self.maxCustomBytes else { return .failure(.tooLarge) }
        guard let sound = NSSound(contentsOf: source, byReference: true), sound.duration > 0 else { return .failure(.unreadable) }
        guard sound.duration <= Self.maxCustomDuration else { return .failure(.tooLong) }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let ext = source.pathExtension.isEmpty ? "aiff" : source.pathExtension.lowercased()
            let staged = directory.appendingPathComponent(".import-\(UUID().uuidString).\(ext)")
            try fileManager.copyItem(at: source, to: staged)
            let destination = directory.appendingPathComponent("\(rawValue).\(ext)")
            do {
                if fileManager.fileExists(atPath: destination.path) { _ = try fileManager.replaceItemAt(destination, withItemAt: staged) }
                else { try fileManager.moveItem(at: staged, to: destination) }
            } catch { try? fileManager.removeItem(at: staged); throw error }
            // The new file is in place; only now drop an earlier replacement kept under another extension.
            for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
            where (name as NSString).deletingPathExtension == rawValue && name != destination.lastPathComponent {
                try? fileManager.removeItem(at: directory.appendingPathComponent(name))
            }
            Self.loaded[self] = nil
            return .success(destination)
        } catch { return .failure(.copyFailed) }
    }
    func removeCustom(in directory: URL, fileManager: FileManager = .default) {
        while let url = customURL(in: directory, fileManager: fileManager) {
            guard (try? fileManager.removeItem(at: url)) != nil else { break }
        }
        Self.loaded[self] = nil
    }

    /// Main thread only. Order: the user's file, the bundled default, the system sound.
    func play(customDirectory: URL?) {
        let sound: NSSound
        if let cached = Self.loaded[self] { sound = cached } else {
            let file = customURL(in: customDirectory).flatMap { NSSound(contentsOf: $0, byReference: false) }
                ?? bundledURL(resourceDirectory: Bundle.main.resourceURL).flatMap { NSSound(contentsOf: $0, byReference: false) }
            guard let created = file ?? NSSound(named: Self.fallbackSystemSound) else { return }
            Self.loaded[self] = created
            sound = created
        }
        if sound.isPlaying { sound.stop() }
        sound.play()
    }
}

/// One settings row: which file a sound uses, with preview, import and reset.
struct ClipboardSoundRow: View {
    @ObservedObject var store: Store
    let sound: ClipboardSound
    let title: String
    @State private var error = ""

    var body: some View {
        let _ = store.soundRevision
        let custom = sound.customURL(in: store.soundDirectory) != nil
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Text(custom ? "自定义音频" : "默认").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("试听") { store.playClipboardSound(sound, force: true) }
                Button("选择音频…") { choose() }
                if custom { Button("恢复默认") { reset() } }
            }
            if !error.isEmpty { Text(error).font(.system(size: 11)).foregroundStyle(.orange) }
        }
    }
    private func choose() {
        guard let directory = store.soundDirectory else { return }
        let panel = NSOpenPanel()
        panel.title = "选择\(title)"
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch sound.importCustom(from: url, into: directory) {
        case .success:
            error = ""; store.soundRevision += 1; store.playClipboardSound(sound, force: true)
        case .failure(let failure):
            error = failure.message
        }
    }
    private func reset() {
        guard let directory = store.soundDirectory else { return }
        sound.removeCustom(in: directory); error = ""; store.soundRevision += 1
    }
}
