import Foundation
#if canImport(Photos)
import Photos
#endif

struct SyncTarget: Codable {
    let folder: URL
    let libraryID: String
    let albumID: String?
    let albumTitle: String
}

// Each scan has one worker. PhotoKit and WebKit callbacks can run on the main
// queue because no blocking wait takes place on the UI thread.
final class Scan {
    private let lock = NSLock()
    private var cancelled = false
    var stopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        PhotoSource.cancelPending()
    }

    func run(target: SyncTarget, classifier: Classifier,
             report: (String) -> Void) throws -> SyncStats {
        let catalog = try Catalog(root: target.folder, id: target.libraryID)
        var stats = SyncStats()
        var lastProgress = Date.distantPast
        var classifierFailures = 0
        do {
            try catalog.status("scanning", stats, message: "正在检查新增照片与视频")
            try catalog.verifyDisk()
            let assets = try PhotoSource.list(albumID: target.albumID)
            var todo: [(Int, String)] = []
            for (i, asset) in assets.enumerated() {
                if stopped { break }
                let key = sourceKey(asset.localIdentifier)
                if !catalog.checked(key) { todo.append((i,key)) }
            }
            stats.total = todo.count
            for (i,key) in todo {
                if stopped { break }
                let asset = assets[i]
                do {
                    try autoreleasepool {
                        let frames = try PhotoSource.previews(asset)
                        guard !stopped, let preview = frames.dropFirst(frames.count/2).first else {
                            throw SyncIssue("暂时无法读取预览")
                        }
                        let result: Analysis
                        do {
                            result = try classifier.analyze(frames)
                            classifierFailures = 0
                        } catch {
                            classifierFailures += 1
                            throw error
                        }
                        if stopped { return }
                        if result.cat == true {
                            stats.included += 1
                            try catalog.transaction { dir in
                                let originals = try PhotoSource.originals(asset, into: dir)
                                guard !originals.isEmpty else { throw SyncIssue("未取得原片") }
                                for file in originals {
                                    if stopped { return }
                                    let info = PhotoSource.info(asset, file: file)
                                    if try catalog.save(file, media: info, analysis: result, preview: preview) {
                                        stats.imported += 1
                                    }
                                }
                            }
                        } else if result.cat == nil {
                            stats.uncertain += 1
                        }
                        // Failed and cancelled items never get a receipt. A Live Photo
                        // is complete only when all of its resources are archived.
                        if !stopped { catalog.mark(key) }
                    }
                } catch {
                    if stopped { break }
                    stats.failed += 1
                    stats.error = error.localizedDescription
                    if classifierFailures >= 2 {
                        throw SyncIssue("本地识别暂不可用。"+error.localizedDescription)
                    }
                    try catalog.verifyDisk()
                }
                stats.scanned += 1
                if catalog.checkpointDue { try catalog.checkpoint() }
                if Date().timeIntervalSince(lastProgress) >= 4 {
                    lastProgress = Date()
                    report(stats.summary)
                    try catalog.status("scanning",stats)
                }
            }
            try catalog.checkpoint()
            try catalog.status(stopped ? "paused" : "idle", stats, message: stats.error ?? "")
            return stats
        } catch {
            try? catalog.checkpoint()
            try? catalog.status(stopped ? "paused" : "error", stats,
                                message: stopped ? "" : error.localizedDescription)
            throw error
        }
    }
}
