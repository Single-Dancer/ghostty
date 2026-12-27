import CoreServices
import Foundation

/// Observe only while a review is open. A file event offers a refresh instead
/// of re-running status or replacing the lines currently being read.
final class WorkspaceGitPreviewWatch {
    // A callback already queued when refresh stops the stream may outlive the
    // watch. CoreServices retains only this weak reference, never the watch.
    @MainActor private final class Observer {
        weak var watch: WorkspaceGitPreviewWatch?
    }

    private var stream: FSEventStreamRef?
    private let changed: @MainActor () -> Void
    private let observer: Observer

    @MainActor
    init?(
        root: URL, checkout: WorkspaceCheckoutIdentity, since: FSEventStreamEventId,
        changed: @escaping @MainActor () -> Void
    ) {
        self.changed = changed
        observer = Observer()
        observer.watch = self
        let paths = Set([root.path, checkout.gitDirectory.path, checkout.commonDirectory.path])
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(observer).toOpaque(),
            retain: { pointer in
                if let pointer { _ = Unmanaged<Observer>.fromOpaque(pointer).retain() }
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<Observer>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        guard let stream = FSEventStreamCreate(
            nil, { _, info, count, _, flags, _ in
                // Replaying from a saved ID ends with a history marker, even
                // when the directory hasn't changed since the scan started.
                let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
                guard let info, (0..<count).contains(where: { flags[$0] != historyDone }) else { return }
                let observer = Unmanaged<Observer>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated { observer.watch?.changed() }
            }, &context, Array(paths) as CFArray, since,
            0.4, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else { return nil }
    }

    /// Include buffered Git writes in the starting point of the next scan.
    func flush() -> FSEventStreamEventId {
        guard let stream else { return 0 }
        return FSEventStreamFlushAsync(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
