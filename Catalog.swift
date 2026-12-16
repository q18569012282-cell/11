import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct SyncIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

typealias Record = [String: Any]

struct MediaInfo {
    let taken: Date
    let width: Int
    let height: Int
    let duration: Double
    let favorite: Bool
    let isVideo: Bool
}

struct SyncStats {
    var total = 0, scanned = 0, included = 0, imported = 0, failed = 0, uncertain = 0
    var error: String?
    var summary: String {
        "已检查 \(scanned)/\(total) · 新增 \(imported) 个文件 · 待重试 \(failed)"
    }
}

func millis(_ time: Date = Date()) -> Int64 { Int64(time.timeIntervalSince1970 * 1000) }

private let files = FileManager.default
func checkURL(_ url: URL, folder: Bool) throws {
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
    guard values.isSymbolicLink != true, folder ? values.isDirectory == true : values.isRegularFile == true
    else { throw SyncIssue("目录或文件不安全，请检查素材库位置。") }
}

func directory(_ parent: URL, _ name: String) throws -> URL {
    try checkURL(parent, folder: true)
    let url = parent.appendingPathComponent(name, isDirectory: true)
    if !files.fileExists(atPath: url.path) {
        do { try files.createDirectory(at: url, withIntermediateDirectories: false) }
        catch let error as CocoaError where error.code == .fileWriteFileExists { /* another worker created it */ }
    }
    try checkURL(url, folder: true)
    return url
}

func object(_ url: URL) throws -> Record {
    try checkURL(url, folder: false)
    guard let data = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Record
    else { throw SyncIssue("索引格式错误，未改动已有素材。") }
    return data
}

func writeJSON(_ value: Any, to url: URL) throws {
    if files.fileExists(atPath: url.path) { try checkURL(url, folder: false) }
    let data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
    try data.write(to: url, options: .atomic)
}

func validatedIndex(_ root: URL) throws -> Record {
    try checkURL(root, folder: true)
    let index = try object(root.appendingPathComponent("index.json"))
    guard index["app"] as? String == "miaopianku", index["version"] as? Int == 1,
          let id = index["libraryId"] as? String, !id.isEmpty,
          index["items"] is [Record], index["names"] is [String] else {
        throw SyncIssue("请选择喵片库的磁盘素材库，所选目录的索引不匹配。")
    }
    try checkURL(root.appendingPathComponent("Originals"), folder: true)
    return index
}

// The desktop assistant only creates index.json in a user-selected empty folder.
// After that Chrome owns index.json. This process publishes its own snapshot.
final class Catalog {
    let root: URL
    let libraryID: String
    let control: URL
    private let originals: URL
    private let thumbs: URL
    private let vectors: URL
    private let workLock: Int32
    private var rows = [Record]()
    private var indexed = Set<String>()
    private var removedPaths = Set<String>()
    private var seen = Set<String>()
    private var pending = [String]()
    private var dirty = false
    private var revision = ""
    private var lastCheck = Date.distantPast

    static func prepare(_ root: URL) throws -> String {
        try checkURL(root, folder: true)
        let indexURL = root.appendingPathComponent("index.json")
        if !files.fileExists(atPath: indexURL.path) {
            let names = try files.contentsOfDirectory(atPath: root.path).filter { $0 != ".DS_Store" }
            guard names.isEmpty else {
                throw SyncIssue("请选择空文件夹，或选择含有 index.json 和 Originals 的喵片库。")
            }
            let id = UUID().uuidString
            let header: Record = ["app":"miaopianku", "version":1, "libraryId":id,
                "revision":UUID().uuidString, "names":[String](), "items":[Record](),
                "removed":[Record](), "ai":true]
            _ = try directory(root, "Originals")
            try JSONSerialization.data(withJSONObject: header).write(to: indexURL, options: .withoutOverwriting)
            let intro = """
            喵片库磁盘素材库
            本机 Codex 可从 index.json 和 iCloud.json 的 items 取用原件，按 id 去重。
            首选 index.json 中人工确认过的标记，忽略其中 removed 列出的路径及 ID。
            original 为相对路径。inSec 与 outSec 为用户标记的剪辑起止秒数。
            在程序目录中使用 edit/find_clips.py 查询即可自动合并两个索引。
            请单独保存成片，保留 Originals 原件和完整的素材库备份。
            """
            try Data(intro.utf8).write(to: root.appendingPathComponent("使用说明.txt"), options: .withoutOverwriting)
            return id
        }
        let index = try validatedIndex(root)
        return index["libraryId"] as! String
    }

    init(root: URL, id: String) throws {
        self.root = root
        self.libraryID = id
        let primary = try validatedIndex(root)
        guard primary["libraryId"] as? String == id else {
            throw SyncIssue("挂载位置的素材库已变更，请重新选择。")
        }
        let cache = try directory(root, "Cache")
        control = try directory(cache, "iCloud")
        originals = try directory(root.appendingPathComponent("Originals"), "MiaoSync")
        thumbs = try directory(cache, "Thumbs")
        vectors = try directory(cache, "Vectors")
        let fd = open(control.appendingPathComponent("sync.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SyncIssue("无法写入磁盘，请检查文件夹权限。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SyncIssue("另一个同步任务正在使用这个素材库。")
        }
        workLock = fd
        try loadState(primary)
    }

    deinit { _ = flock(workLock, LOCK_UN); close(workLock) }

    private func loadState(_ primary: Record) throws {
        let url = root.appendingPathComponent("iCloud.json")
        if files.fileExists(atPath: url.path) {
            let previous = try object(url)
            guard previous["app"] as? String == "miaopianku",
                  previous["version"] as? Int == 1,
                  previous["libraryId"] as? String == libraryID,
                  let items = previous["items"] as? [Record],
                  let version = previous["revision"] as? String, !version.isEmpty
            else { throw SyncIssue("iCloud.json 不属于当前素材库，未覆盖该文件。") }
            rows = items
            revision = version
        }
        for row in rows + (primary["items"] as? [Record] ?? []) {
            if let id = row["id"] as? String { indexed.insert(id) }
        }
        for row in primary["removed"] as? [Record] ?? [] {
            if let path = row["original"] as? String { removedPaths.insert(path) }
            if let id = row["id"] as? String { indexed.insert(id) }
        }
        let receipt = control.appendingPathComponent("checked.txt")
        if files.fileExists(atPath: receipt.path) {
            try checkURL(receipt, folder: false)
            let content = try String(contentsOf: receipt, encoding: .utf8)
            seen = Set(content.split(separator:"\n").filter { $0.count == 64 }.map(String.init))
        }
        lastCheck = Date()
    }

    func checked(_ key: String) -> Bool { seen.contains(key) }
    func mark(_ key: String) {
        if seen.insert(key).inserted { pending.append(key) }
    }

    func verifyDisk() throws {
        try checkURL(root, folder: true)
        try checkURL(root.appendingPathComponent("Originals"), folder: true)
        try checkURL(root.appendingPathComponent("Cache"), folder: true)
        for dir in [control, originals, thumbs, vectors] { try checkURL(dir, folder: true) }
        let url = root.appendingPathComponent("index.json")
        try checkURL(url, folder: false)
        let space = try files.attributesOfFileSystem(forPath: root.path)
        if let n = space[.systemFreeSize] as? NSNumber, n.int64Value < 512 * 1024 * 1024 {
            throw SyncIssue("可用空间不足 512 MB，已暂停本轮同步。")
        }
    }

    // A partial download is never visible in Originals. Stage under Cache on the same disk.
    func transaction<T>(_ body: (URL) throws -> T) throws -> T {
        try verifyDisk()
        let staging = control.appendingPathComponent("Incoming-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        return try body(staging)
    }

    func save(_ file: URL, media: MediaInfo, analysis: Analysis, preview: Data) throws -> Bool {
        let ext = file.pathExtension.lowercased()
        guard ext.range(of: "^[a-z0-9]{1,12}$", options:.regularExpression) != nil
        else { throw SyncIssue("无法辨认某个原件的文件后缀。") }
        try checkURL(file, folder: false)
        let hash = try contentHash(file)
        let part = hash + "." + ext
        let relative = "Originals/MiaoSync/" + part
        if indexed.contains(hash) || removedPaths.contains(relative) { return false }
        let target = originals.appendingPathComponent(part)
        if files.fileExists(atPath: target.path) {
            // Crash recovery: only adopt the exact same bytes. Never replace originals.
            try checkURL(target, folder: false)
            guard try contentHash(target) == hash else { throw SyncIssue("原片路径冲突，未覆盖文件。") }
        } else {
            try files.moveItem(at: file, to: target)
        }
        let attr = try files.attributesOfItem(atPath: target.path)
        let modified = millis(attr[.modificationDate] as? Date ?? Date())
        guard let bytes = attr[.size] as? NSNumber, bytes.int64Value > 0 else { throw SyncIssue("原件为空。") }
        let thumbURL = thumbs.appendingPathComponent(hash+".jpg")
        if !files.fileExists(atPath: thumbURL.path) {
            try preview.write(to: thumbURL, options: .atomic)
        }
        let vectorURL = vectors.appendingPathComponent(hash+".json")
        if !files.fileExists(atPath: vectorURL.path) { try writeJSON(analysis.vector, to: vectorURL) }
        let item: Record = [
            "source":"icloud", "id":hash, "name":file.lastPathComponent, "original":relative,
            "size":bytes, "kind":media.isVideo ? "video" : "photo", "taken":millis(media.taken),
            "modified":modified, "diskModified":modified, "imported":millis(),
            "duration":media.duration, "width":media.width, "height":media.height,
            "folder":"iCloud 照片", "notes":"", "tags":analysis.tags, "auto":analysis.tags,
            "cats":[String](), "cat":true, "favorite":media.favorite, "review":true,
            "hasVector":true, "hasThumb":true
        ]
        guard JSONSerialization.isValidJSONObject(item) else { throw SyncIssue("素材信息无效。") }
        rows.append(item)
        indexed.insert(hash)
        dirty = true
        return true
    }

    var checkpointDue: Bool { pending.count >= 40 || Date().timeIntervalSince(lastCheck) >= 20 }

    func checkpoint() throws {
        try verifyDisk()
        if dirty {
            let url = root.appendingPathComponent("iCloud.json")
            if files.fileExists(atPath: url.path) {
                let stored = try object(url)
                guard !revision.isEmpty, stored["revision"] as? String == revision,
                      stored["libraryId"] as? String == libraryID
                else { throw SyncIssue("同步索引已变更，请重新打开同步助手。") }
            } else if !revision.isEmpty { throw SyncIssue("同步索引不在原位置。") }
            let next = UUID().uuidString
            let data: Record = ["app":"miaopianku", "version":1, "libraryId":libraryID,
                                "revision":next, "items":rows]
            try writeJSON(data, to:url)
            revision = next
            dirty = false
        }
        // Commit receipts only after the corresponding index is safely published.
        if !pending.isEmpty {
            let url = control.appendingPathComponent("checked.txt")
            let lines = Data(("\n"+pending.joined(separator:"\n")+"\n").utf8)
            if !files.fileExists(atPath: url.path) {
                try lines.write(to:url, options:.withoutOverwriting)
            } else {
                try checkURL(url, folder:false)
                let log = try FileHandle(forWritingTo:url)
                defer { try? log.close() }
                try log.seekToEnd()
                try log.write(contentsOf:lines)
                try log.synchronize()
            }
            pending.removeAll()
        }
        lastCheck = Date()
    }

    func status(_ state: String, _ stats: SyncStats, message: String = "") throws {
        let data: Record = ["app":"miaopianku","libraryId":libraryID,"state":state,"updated":millis(),
            "total":stats.total,"scanned":stats.scanned,"matches":stats.included,"added":stats.imported,
            "failed":stats.failed,"uncertain":stats.uncertain,"message":message]
        try writeJSON(data, to:control.appendingPathComponent("status.json"))
    }
}
