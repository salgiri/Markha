import Foundation
import CoreServices

final class FileWatcher {
    private let path: String
    private let debounceInterval: TimeInterval
    private let onChange: () -> Void

    private var stream: FSEventStreamRef?
    private var debounceWork: DispatchWorkItem?
    private var paused = false
    private let mainQueue = DispatchQueue.main

    init(path: String, debounce: TimeInterval, onChange: @escaping () -> Void) {
        self.path = path
        self.debounceInterval = debounce
        self.onChange = onChange
    }

    func start() {
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info = info else { return }
            let me = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            me.scheduleDebounced()
        }

        let paths = [path] as CFArray
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf)
        stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0, flags
        )

        guard let stream else {
            Logger.shared.error("failed to create FSEventStream for \(path)")
            return
        }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        Logger.shared.info("watching \(path) (debounce \(debounceInterval)s)")
    }

    func stop() {
        mainQueue.async { [weak self] in
            self?.debounceWork?.cancel()
            self?.debounceWork = nil
        }
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    func setPaused(_ p: Bool) {
        mainQueue.async { [weak self] in
            guard let self else { return }
            if self.paused == p { return }
            self.paused = p
            if p {
                self.debounceWork?.cancel()
                self.debounceWork = nil
                Logger.shared.info("file watcher paused (sync in progress)")
            } else {
                Logger.shared.info("file watcher resumed")
            }
        }
    }

    private func scheduleDebounced() {
        mainQueue.async { [weak self] in
            guard let self else { return }
            if self.paused { return }
            self.debounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.onChange() }
            self.debounceWork = work
            self.mainQueue.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
        }
    }
}
