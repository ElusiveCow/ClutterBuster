import CoreServices
import Foundation

/// Notices when a fenced file may have been renamed or moved, so its item can follow it.
///
/// An FSEvents stream over the Desktop and the folders that hold the other fenced files wakes
/// it, debounced, whenever something in one of them changes. It also checks at launch and
/// whenever the app becomes active, which catches changes made while Clutter Buster wasn't
/// running and in folders it can't watch, such as a renamed parent folder. Finding the
/// file's new place is up to `check`: it resolves each missing item's bookmark and updates
/// the item (see `FenceCoordinator.followMissingItems`).
///
/// A file that vanishes and comes back under its name a moment later, as a "safe save"
/// does, isn't followed: a missing item has to stay missing for `settleTime` first.
@MainActor
final class ItemTracker {
    /// How long a fenced file has to stay missing before its item follows it.
    static var settleTime: TimeInterval = 0.75
    /// How long the stream's events are gathered, and then debounced, before checking.
    static let eventDelay: TimeInterval = 0.3

    /// The folders to watch: the Desktop and the parents of the other fenced files.
    var folders: () -> Set<String> = { [] }
    /// Looks for fenced files that moved. `immediate` skips the wait for a missing file to
    /// settle. Returns true while some item is missing but not settled yet.
    var check: (_ immediate: Bool, _ reason: String) -> Bool = { _, _ in false }

    private var stream: FSEventStreamRef?
    private var watched: Set<String> = []
    private var checkWork: DispatchWorkItem?
    private var rebuildWork: DispatchWorkItem?
    private var running = false

    func start() {
        guard !running else { return }
        running = true
        rebuild()
    }

    func stop() {
        running = false
        checkWork?.cancel()
        rebuildWork?.cancel()
        checkWork = nil
        rebuildWork = nil
        stopStream()
    }

    /// Fences changed, so the folders to watch may have too. Rebuilds the stream after a
    /// short wait if they did.
    func fencesChanged() {
        guard running else { return }
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.rebuildWork = nil
                guard let self, self.running, self.folders() != self.watched else { return }
                self.rebuild()
            }
        }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Checks right now, for launch, activation, and the new-file watcher, which has to know
    /// before it decides a Desktop item is new. Returns true while an item is still settling.
    @discardableResult
    func checkNow(reason: String, immediate: Bool = false) -> Bool {
        checkWork?.cancel()
        checkWork = nil
        let unsettled = check(immediate, reason)
        if unsettled { scheduleCheck(after: Self.settleTime + 0.1, reason: "a missing file settled") }
        return unsettled
    }

    private func scheduleCheck(after delay: TimeInterval, reason: String) {
        checkWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.checkWork = nil
                _ = self?.checkNow(reason: reason)
            }
        }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Events

    private func rebuild() {
        stopStream()
        let wanted = folders()
        // A folder that's gone can't be watched; its items are found by the other checks.
        let existing = wanted.filter { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        watched = wanted
        guard !existing.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let tracker = Unmanaged<ItemTracker>.fromOpaque(info).takeUnretainedValue()
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let flags = Array(UnsafeBufferPointer(start: flags, count: count))
            MainActor.assumeIsolated { tracker.eventsArrived(changed, flags: flags) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, existing.sorted() as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.eventDelay, flags
        ) else {
            Log.write("item tracker: couldn't watch \(existing.count) folder(s)")
            return
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
        Log.write("item tracker: watching \(existing.count) folder(s)")
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func eventsArrived(_ paths: [String], flags: [FSEventStreamEventFlags]) {
        let lost = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
        )
        // Events inside a watched folder's subfolders are about other folders.
        let relevant = zip(paths, flags).contains { path, flag in
            flag & lost != 0 || watched.contains(URL(fileURLWithPath: path).standardizedFileURL.path)
        }
        if relevant { scheduleCheck(after: Self.eventDelay, reason: "a watched folder changed") }
    }
}
