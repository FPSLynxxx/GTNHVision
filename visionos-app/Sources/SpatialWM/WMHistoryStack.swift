import Foundation

/// Immutable snapshot-based Undo / Redo history stack for `WMStore`.
/// Every structural or spatial edit pushes a clean `WMLayoutSnapshot` so undo & redo are
/// 100% deterministic across opens, closes, drags, resizes, docks, duplicates, tidy, and presets.
struct WMHistoryEntry: Equatable {
    let label: String
    let snapshot: WMLayoutSnapshot
    let timestamp: Date
}

final class WMHistoryStack {
    private let maxDepth: Int
    private(set) var undoStack: [WMHistoryEntry] = []
    private(set) var redoStack: [WMHistoryEntry] = []

    init(maxDepth: Int = 50) {
        self.maxDepth = max(5, maxDepth)
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoLabel: String? { undoStack.last?.label }
    var redoLabel: String? { redoStack.last?.label }

    /// Records the state *before* a mutation occurs and clears the redo branch.
    func record(label: String, before snapshot: WMLayoutSnapshot) {
        if let last = undoStack.last, last.snapshot == snapshot {
            return
        }
        undoStack.append(WMHistoryEntry(label: label, snapshot: snapshot, timestamp: Date()))
        if undoStack.count > maxDepth {
            undoStack.removeFirst(undoStack.count - maxDepth)
        }
        redoStack.removeAll(keepingCapacity: true)
    }

    /// Pops the latest undo entry, pushing `current` onto `redoStack`, and returns the restored snapshot.
    func undo(current: WMLayoutSnapshot) -> WMLayoutSnapshot? {
        guard let entry = undoStack.popLast() else { return nil }
        redoStack.append(WMHistoryEntry(label: entry.label, snapshot: current, timestamp: Date()))
        if redoStack.count > maxDepth {
            redoStack.removeFirst(redoStack.count - maxDepth)
        }
        return entry.snapshot
    }

    /// Pops the latest redo entry, pushing `current` back onto `undoStack`, and returns the restored snapshot.
    func redo(current: WMLayoutSnapshot) -> WMLayoutSnapshot? {
        guard let entry = redoStack.popLast() else { return nil }
        undoStack.append(WMHistoryEntry(label: entry.label, snapshot: current, timestamp: Date()))
        if undoStack.count > maxDepth {
            undoStack.removeFirst(undoStack.count - maxDepth)
        }
        return entry.snapshot
    }

    func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
    }
}
