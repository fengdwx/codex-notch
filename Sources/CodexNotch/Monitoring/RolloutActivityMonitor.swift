import Foundation

final class RolloutActivityMonitor {
    static let eventScanCoalescingInterval: TimeInterval = 0.1

    // Delivered on the main queue after the ordered store update has committed.
    var onChange: (() -> Void)?
    var onInitialScanCompleted: ((ActiveSessionStoreSnapshot) -> Void)?

    private let rootURL: URL
    private let store: ActiveSessionStore
    private let reader: IncrementalReading
    private let changeSource: FSEventChangeSource
    private let scanQueue = DispatchQueue(label: "com.david.codexnotch.rollout-scan")
    private let fileManager = FileManager.default

    private var cursors: [URL: FileCursor] = [:]
    private var eventsByFile: [URL: [RolloutEvent]] = [:]
    private var isSubagentByFile: [URL: Bool] = [:]
    private var sessionMetaByFile: [URL: (threadID: String, originator: String?)] = [:]
    private var latestRateLimitByFile: [URL: RolloutRateLimitObservation] = [:]
    private var completionDatesByFile: [URL: [String: Date]] = [:]
    private var pendingScan: DispatchWorkItem?
    private var pendingURLs: Set<URL> = []
    private var needsFullScan = false
    private var running = false
    private var initialScanPublished = false
    private var initialScanHandler: ((ActiveSessionStoreSnapshot) -> Void)?
    private var publicationTask: Task<Void, Never>?
    private var fingerprints: [URL: FileFingerprint] = [:]

    private struct FileFingerprint: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let inode: UInt64
    }

    init(
        rootURL: URL,
        store: ActiveSessionStore = ActiveSessionStore(),
        reader: IncrementalReading = IncrementalJSONLReader()
    ) {
        self.rootURL = rootURL.resolvingSymlinksInPath()
        self.store = store
        self.reader = reader
        self.changeSource = FSEventChangeSource(rootURL: self.rootURL)
        self.changeSource.onChange = { [weak self] urls in
            self?.filesDidChange(urls)
        }
    }

    func start() {
        let initialScanHandler = onInitialScanCompleted
        scanQueue.async { [weak self] in
            self?.running = true
            self?.initialScanPublished = false
            self?.initialScanHandler = initialScanHandler
        }
        scheduleScan(urls: nil, after: 0)
        changeSource.start()
    }

    func rescan() {
        // Also retry a stream that could not start before the directory existed.
        changeSource.start()
        scheduleScan(urls: nil, after: Self.eventScanCoalescingInterval)
    }

    func filesDidChange(_ urls: [URL]) {
        scheduleScan(urls: urls, after: Self.eventScanCoalescingInterval)
    }

    func stop() {
        changeSource.stop()
        scanQueue.async { [weak self] in
            self?.running = false
            self?.pendingScan?.cancel()
            self?.pendingScan = nil
            self?.pendingURLs.removeAll()
            self?.needsFullScan = false
        }
    }

    private func scheduleScan(urls: [URL]?, after delay: TimeInterval) {
        scanQueue.async { [weak self] in
            guard let self, self.running else { return }
            if let urls {
                for url in urls {
                    let resolved = url.resolvingSymlinksInPath()
                    if resolved == self.rootURL {
                        self.needsFullScan = true
                    } else if resolved.path.hasPrefix(self.rootURL.path + "/") {
                        if resolved.pathExtension == "jsonl" {
                            if self.fingerprints[resolved] == nil {
                                // An unknown path may be old history delivered by a
                                // delayed event. Apply the same discovery bound as startup.
                                self.needsFullScan = true
                            } else {
                                self.pendingURLs.insert(resolved)
                            }
                        } else if resolved.pathExtension.isEmpty {
                            self.needsFullScan = true
                        }
                    }
                }
            } else {
                self.needsFullScan = true
            }
            guard self.pendingScan == nil,
                  self.needsFullScan || !self.pendingURLs.isEmpty else { return }
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.running else { return }
                self.pendingScan = nil
                let fullScan = self.needsFullScan
                let changedURLs = self.pendingURLs
                self.needsFullScan = false
                self.pendingURLs.removeAll()
                if fullScan {
                    self.scanRollouts()
                } else {
                    for url in changedURLs { self.process(url: url) }
                }
            }
            self.pendingScan = workItem
            self.scanQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func scanRollouts() {
        defer { publishInitialScanCompletionIfNeeded() }
        let trackedURLs = Set(eventsByFile.keys).union(latestRateLimitByFile.keys)
        guard fileManager.fileExists(atPath: rootURL.path) else {
            for url in trackedURLs { remove(url: url) }
            return
        }

        let activeCutoff = Date().addingTimeInterval(-ActiveSessionStore.defaultStaleAfter)
        var retainedURLs = Set<URL>()
        var completionDates: [String: Date] = [:]
        for (url, modifiedAt) in rolloutFiles() {
            // Local rollout writes are chronological. Once five distinct
            // completions are newer than every remaining file, older files
            // cannot add a visible history row. Always discover active work.
            let requiredDates = completionDates.values.sorted(by: >)
            if modifiedAt < activeCutoff,
               requiredDates.count >= RecentConversationLimit.five.rawValue,
               modifiedAt < requiredDates[RecentConversationLimit.five.rawValue - 1] {
                break
            }
            retainedURLs.insert(url)
            process(url: url)
            completionDates.merge(completionDatesByFile[url] ?? [:], uniquingKeysWith: max)
        }

        for knownURL in Set(eventsByFile.keys).union(latestRateLimitByFile.keys)
            where !retainedURLs.contains(knownURL) {
            remove(url: knownURL)
        }
    }

    private func publishInitialScanCompletionIfNeeded() {
        guard !initialScanPublished else { return }
        initialScanPublished = true
        let previous = publicationTask
        let notify = initialScanHandler
        let store = store
        publicationTask = Task {
            await previous?.value
            let snapshot = await store.snapshot()
            DispatchQueue.main.async { notify?(snapshot) }
        }
    }

    private func rolloutFiles() -> [(URL, Date)] {
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let files: [(URL, Date)] = enumerator.compactMap { item in
            guard let url = item as? URL,
                  url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate else {
                return nil
            }
            return (url.resolvingSymlinksInPath(), modifiedAt)
        }
        // Publish the newest task before parsing older, potentially large logs.
        return files.sorted { $0.1 > $1.1 }
    }

    private func process(url: URL) {
        do {
            guard fileManager.fileExists(atPath: url.path) else {
                remove(url: url)
                return
            }
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let modifiedAt = attributes[.modificationDate] as? Date else {
                remove(url: url)
                return
            }
            let fingerprint = FileFingerprint(
                size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                modifiedAt: modifiedAt,
                inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            )
            guard fingerprint != fingerprints[url] else { return }
            var cursor = cursors[url] ?? FileCursor()
            if fingerprint.size < cursor.offset
                || (fingerprints[url].map { $0.inode != fingerprint.inode } ?? false) {
                eventsByFile[url] = []
                isSubagentByFile[url] = false
                sessionMetaByFile[url] = nil
                latestRateLimitByFile[url] = nil
                cursor = FileCursor()
            }

            let lines = try reader.readNewLines(at: url, cursor: &cursor)
            cursors[url] = cursor
            fingerprints[url] = fingerprint
            if !lines.isEmpty {
                var newEvents: [RolloutEvent] = []
                var isSubagent = isSubagentByFile[url] ?? false
                var sessionMeta = sessionMetaByFile[url]
                var latestRateLimit = latestRateLimitByFile[url]
                for line in lines {
                    guard let record = RolloutEventParser.parseRecord(line) else { continue }
                    switch record {
                    case let .event(event):
                        switch event.kind {
                        case let .sessionMeta(threadID, _, originator):
                            isSubagent = false
                            sessionMeta = (threadID: threadID, originator: originator)
                            if let existing = latestRateLimit {
                                latestRateLimit = existing.withSessionContext(
                                    threadID: threadID,
                                    originator: originator
                                )
                            }
                        case .subagentSessionMeta:
                            isSubagent = true
                            sessionMeta = nil
                            latestRateLimit = nil
                        case .taskStarted, .taskCompleted, .turnAborted:
                            break
                        }
                        newEvents.append(event)
                    case let .rateLimit(observation):
                        guard !isSubagent else { continue }
                        let contextualized = observation.withSessionContext(
                            threadID: sessionMeta?.threadID,
                            originator: sessionMeta?.originator
                        )
                        if latestRateLimit.map({ contextualized.observedAt >= $0.observedAt }) ?? true {
                            latestRateLimit = contextualized
                        }
                    }
                }
                if !newEvents.isEmpty {
                    eventsByFile[url, default: []].append(contentsOf: newEvents)
                }
                isSubagentByFile[url] = isSubagent
                sessionMetaByFile[url] = sessionMeta
                latestRateLimitByFile[url] = latestRateLimit
            }

            let reduction = ActiveSessionReducer.reduce(eventsByFile[url, default: []])
            let latestRateLimit = (isSubagentByFile[url] == true) ? nil : latestRateLimitByFile[url]
            completionDatesByFile[url] = Dictionary(
                reduction.completed.map { ($0.threadID, $0.lastActivityAt) },
                uniquingKeysWith: max
            )
            let previous = publicationTask
            let store = store
            let notify = onChange
            publicationTask = Task {
                await previous?.value
                await store.replace(
                    rolloutID: url.path,
                    reduction: reduction,
                    lastModifiedAt: modifiedAt,
                    latestRateLimit: latestRateLimit
                )
                DispatchQueue.main.async { notify?() }
            }
        } catch {
            // A rollout may be rotated or partially written while Codex is appending.
            // A later filesystem event or recovery scan retries it.
        }
    }

    private func remove(url: URL) {
        guard eventsByFile.removeValue(forKey: url) != nil
            || latestRateLimitByFile.removeValue(forKey: url) != nil else { return }
        isSubagentByFile.removeValue(forKey: url)
        sessionMetaByFile.removeValue(forKey: url)
        latestRateLimitByFile.removeValue(forKey: url)
        cursors.removeValue(forKey: url)
        fingerprints.removeValue(forKey: url)
        completionDatesByFile.removeValue(forKey: url)
        let previous = publicationTask
        let store = store
        let notify = onChange
        publicationTask = Task {
            await previous?.value
            await store.remove(rolloutID: url.path)
            DispatchQueue.main.async { notify?() }
        }
    }
}
