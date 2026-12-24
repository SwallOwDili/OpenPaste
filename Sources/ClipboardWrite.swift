import AppKit
import Carbon

enum ClipboardWrite {
    static let remoteClipboardType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")

    static func isRemoteClipboard(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(remoteClipboardType) == true
            || (pasteboard.pasteboardItems ?? []).contains { $0.types.contains(remoteClipboardType) }
    }

    typealias Writer = (NSPasteboard, [NSPasteboardItem]) -> Bool
    enum FailureRecovery {
        case none
        case restorePrevious
    }
    struct Snapshot {
        fileprivate let items: [NSPasteboardItem]
        let changeCount: Int
        fileprivate let isComplete: Bool
        /// Every representation of every item, in order, when at least one of them could only be read through
        /// the legacy pasteboard interface. Such a snapshot must be written back through the same interface.
        fileprivate var legacyItems: [[LegacyFlavor]]? = nil
    }
    typealias LegacyFlavor = (type: String, data: Data)

    /// Some applications (WeChat's Qt input box: `com.trolltech.anymime.WeChat_RichEdit_Format`) publish types whose
    /// names are not valid uniform type identifiers. `NSPasteboardItem` refuses to read or write those, so a
    /// snapshot through it alone can never be complete. The legacy pasteboard interface handles them verbatim.
    static func isInvalidTypeIdentifier(_ type: NSPasteboard.PasteboardType) -> Bool {
        type.rawValue.unicodeScalars.contains { scalar in
            scalar.isASCII && !(CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == ".")
        }
    }
    private static func legacyPasteboard(_ pasteboard: NSPasteboard) -> Pasteboard? {
        var board: Pasteboard?
        let name = pasteboard.name == .general ? kPasteboardClipboard as CFString : pasteboard.name.rawValue as CFString
        guard PasteboardCreate(name, &board) == noErr, let board else { return nil }
        PasteboardSynchronize(board)
        return board
    }
    static func legacyData(_ pasteboard: NSPasteboard, itemIndex: Int, itemCount: Int, type: String) -> Data? {
        guard let board = legacyPasteboard(pasteboard) else { return nil }
        var count = 0
        guard PasteboardGetItemCount(board, &count) == noErr, count == itemCount else { return nil }
        var identifier: PasteboardItemID?
        guard PasteboardGetItemIdentifier(board, itemIndex + 1, &identifier) == noErr, let identifier else { return nil }
        var data: CFData?
        guard PasteboardCopyItemFlavorData(board, identifier, type as CFString, &data) == noErr, let data else { return nil }
        return data as Data
    }
    /// Takes ownership and writes every representation. Returns `.written`, `.superseded` when another owner
    /// wrote before or during the write, or `.writeFailed` when the pasteboard is still ours (untouched, or
    /// cleared by us) but the write did not complete.
    @discardableResult
    static func writeLegacy(_ items: [[LegacyFlavor]], to pasteboard: NSPasteboard, expectedChangeCount: Int? = nil) -> Outcome {
        // Create and synchronize the reference first so the version check sits next to the destructive clear.
        guard let board = legacyPasteboard(pasteboard) else { return .writeFailed }
        let before = pasteboard.changeCount
        guard expectedChangeCount.map({ before == $0 }) ?? true else { return .superseded }
        guard PasteboardClear(board) == noErr else { return pasteboard.changeCount == before ? .writeFailed : .superseded }
        // Our clear advances the count by exactly one; any other value means another owner wrote meanwhile.
        let owned = before + 1
        PasteboardSynchronize(board)
        for (index, flavors) in items.enumerated() {
            for flavor in flavors {
                guard let identifier = UnsafeMutableRawPointer(bitPattern: index + 1),
                      PasteboardPutItemFlavor(board, identifier, flavor.type as CFString, flavor.data as CFData, PasteboardFlavorFlags(rawValue: 0)) == noErr else {
                    return pasteboard.changeCount == owned ? .writeFailed : .superseded
                }
            }
        }
        return .written
    }
    enum Outcome: Equatable {
        case written
        case rejected
        case writeFailed
        case restoredPrevious
        case superseded
        case restoreFailed

        var succeeded: Bool { self == .written }
    }

    static func snapshot(_ pasteboard: NSPasteboard, requireComplete: Bool = true) -> Snapshot? {
        let changeCount = pasteboard.changeCount
        guard let sources = pasteboard.pasteboardItems else {
            let complete = pasteboard.types?.isEmpty != false
            guard pasteboard.changeCount == changeCount else { return nil }
            return requireComplete && !complete ? nil : Snapshot(items: [], changeCount: changeCount, isComplete: complete)
        }
        if isRemoteClipboard(pasteboard) {
            guard pasteboard.changeCount == changeCount else { return nil }
            return requireComplete ? nil : Snapshot(items: [], changeCount: changeCount, isComplete: false)
        }
        var items: [NSPasteboardItem] = []
        var legacyItems: [[LegacyFlavor]] = []
        var usedLegacy = false
        var complete = true
        for (index, source) in sources.enumerated() {
            guard !source.types.isEmpty else {
                complete = false
                if requireComplete { return nil }
                continue
            }
            let item = NSPasteboardItem()
            var flavors: [LegacyFlavor] = []
            for type in source.types {
                if let data = source.data(forType: type), item.setData(data, forType: type) {
                    flavors.append((type.rawValue, data))
                } else if isInvalidTypeIdentifier(type), let data = legacyData(pasteboard, itemIndex: index, itemCount: sources.count, type: type.rawValue) {
                    flavors.append((type.rawValue, data))
                    usedLegacy = true
                } else {
                    complete = false
                    if requireComplete { return nil }
                }
            }
            if flavors.isEmpty {
                complete = false
                if requireComplete { return nil }
            } else {
                // An item whose every type has an invalid identifier exists only in `legacyItems`.
                if !item.types.isEmpty { items.append(item) }
                legacyItems.append(flavors)
            }
        }
        guard pasteboard.changeCount == changeCount else { return nil }
        return Snapshot(items: items, changeCount: changeCount, isComplete: complete, legacyItems: usedLegacy ? legacyItems : nil)
    }

    static func attempt(
        _ items: [NSPasteboardItem],
        to pasteboard: NSPasteboard,
        expectedChangeCount: Int? = nil,
        failureRecovery: FailureRecovery = .none,
        using writer: Writer = { pasteboard, items in pasteboard.writeObjects(items) }
    ) -> Outcome {
        guard !items.isEmpty, items.allSatisfy({ !$0.types.isEmpty }) else { return .rejected }
        let previous: Snapshot?
        switch failureRecovery {
        case .none:
            previous = nil
        case .restorePrevious:
            guard let captured = snapshot(pasteboard, requireComplete: false) else { return .superseded }
            previous = captured
        }
        // NSPasteboard has no cross-process compare-and-swap operation. Keeping the
        // version check adjacent to clearContents narrows, but cannot remove, the
        // interval in which another process could take ownership.
        guard expectedChangeCount.map({ pasteboard.changeCount == $0 }) ?? true else { return .superseded }
        let clearedChangeCount = pasteboard.clearContents()
        guard writer(pasteboard, items) else {
            // A changed count means another owner wrote after our clear/failure.
            // Restoring here would overwrite that newer clipboard content.
            guard pasteboard.changeCount == clearedChangeCount else { return .superseded }
            guard let previous else { return .writeFailed }
            guard !previous.items.isEmpty else { return previous.isComplete ? .restoredPrevious : .restoreFailed }
            // The board is already empty and still has our clear's change count. Avoid
            // opening another check/clear window before putting the snapshot back.
            return pasteboard.writeObjects(previous.items) && previous.isComplete ? .restoredPrevious : .restoreFailed
        }
        return .written
    }

    static func restore(
        _ snapshot: Snapshot,
        to pasteboard: NSPasteboard,
        expectedChangeCount: Int,
        using writer: Writer? = nil
    ) -> Outcome {
        guard pasteboard.changeCount == expectedChangeCount else { return .superseded }
        if let legacyItems = snapshot.legacyItems, writer == nil {
            guard let previous = self.snapshot(pasteboard, requireComplete: false) else { return .superseded }
            let outcome = writeLegacy(legacyItems, to: pasteboard, expectedChangeCount: expectedChangeCount)
            // `.writeFailed` means the board is still ours; anything else is final.
            guard outcome == .writeFailed else { return outcome }
            var clearedChangeCount = pasteboard.clearContents()
            if !snapshot.items.isEmpty {
                // Put the original back through NSPasteboard: it loses only the invalid-identifier types, which
                // is better than leaving the temporary selection. Still reported as a failed restoration.
                if pasteboard.writeObjects(snapshot.items) { return .restoreFailed }
                guard pasteboard.changeCount == clearedChangeCount else { return .superseded }
                clearedChangeCount = pasteboard.clearContents()
            }
            guard !previous.items.isEmpty else { return previous.isComplete ? .restoredPrevious : .restoreFailed }
            return pasteboard.writeObjects(previous.items) && previous.isComplete ? .restoredPrevious : .restoreFailed
        }
        if snapshot.items.isEmpty {
            // NSPasteboard has no compare-and-swap operation. This ownership check is
            // intentionally adjacent to the destructive call, but another process can
            // still win the unavoidable interval between them.
            guard pasteboard.changeCount == expectedChangeCount else { return .superseded }
            pasteboard.clearContents()
            return .written
        }
        return attempt(
            snapshot.items,
            to: pasteboard,
            expectedChangeCount: expectedChangeCount,
            failureRecovery: .restorePrevious,
            using: writer ?? { pasteboard, items in pasteboard.writeObjects(items) }
        )
    }

    static func write(
        _ items: [NSPasteboardItem],
        to pasteboard: NSPasteboard,
        using writer: Writer = { pasteboard, items in pasteboard.writeObjects(items) }
    ) -> Bool {
        attempt(items, to: pasteboard, using: writer).succeeded
    }
}
