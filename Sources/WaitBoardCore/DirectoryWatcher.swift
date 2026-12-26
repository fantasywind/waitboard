// FSEvents watcher for ~/.claude/jobs: a change the handler cares about calls back (coalesced by the stream latency). Jobs write many
// other files there all the time; those must not cost a reload.
import Foundation
#if canImport(CoreServices)
import CoreServices

public final class DirectoryWatcher {
    private var stream: FSEventStreamRef?
    private let handler: () -> Void
    private let root: String
    private let matches: (String) -> Bool

    /// `matches` is asked about each changed path, relative to `path`; without it every change counts.
    public init(path: String, latency: TimeInterval = 0.4, queue: DispatchQueue, matches: @escaping (String) -> Bool = { _ in true },
                handler: @escaping () -> Void) {
        self.handler = handler
        self.matches = matches
        // FSEvents reports real paths
        root = realpath(path, nil).map { real in defer { free(real) }; return String(cString: real) } ?? path
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            // events were dropped or the directory itself moved: the paths do not tell what changed
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            if (0..<count).contains(where: { flags[$0] & lost != 0 || watcher.cares(about: String(cString: names[$0])) }) { watcher.handler() }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return }
        stream = s
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
    }

    /// A path outside `root` (another spelling of it) counts: better one reload too many.
    func cares(about path: String) -> Bool {
        guard path.hasPrefix(root + "/") else { return true }
        return matches(String(path.dropFirst(root.count + 1)))
    }

    public func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}
#endif
