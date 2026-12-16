import Foundation

// The sync writer owns iCloud.json, the browser owns index.json, and only the
// review window edits decisions.json. Per-original analysis is immutable.
struct FamilyStore {
    let root: URL
    let libraryID: String
    let family: URL
    let cache: URL
    let decisions: URL
    private let manager = FileManager.default

    init(_ target: SyncTarget) throws {
        root = target.folder
        libraryID = target.libraryID
        guard try validatedIndex(root)["libraryId"] as? String == libraryID else {
            throw SyncIssue("所选素材库已更换，请重新连接。")
        }
        family = try directory(root, "Family")
        cache = try directory(directory(root, "Cache"), "Shots-v2")
        decisions = family.appendingPathComponent("decisions.json")
    }

    func entries() throws -> [Record] {
        let primary = try validatedIndex(root)
        guard primary["libraryId"] as? String == libraryID else { throw SyncIssue("素材库已更换") }
        var list = primary["items"] as? [Record] ?? []
        let sidecar = root.appendingPathComponent("iCloud.json")
        if manager.fileExists(atPath: sidecar.path) {
            let sync = try object(sidecar)
            guard sync["libraryId"] as? String == libraryID, let synced = sync["items"] as? [Record] else {
                throw SyncIssue("同步清单与素材库不匹配")
            }
            list += synced
        }
        let removed = primary["removed"] as? [Record] ?? []
        var ids = Set(removed.compactMap { $0["id"] as? String })
        var paths = Set(removed.compactMap { $0["original"] as? String })
        var result = [Record]()
        for item in list {
            guard let id = item["id"] as? String, Self.validID(id),
                  let path = item["original"] as? String, path.hasPrefix("Originals/"),
                  !ids.contains(id), !paths.contains(path) else { continue }
            ids.insert(id)
            paths.insert(path)
            result.append(item)
        }
        return result.sorted { ($0["taken"] as? Double ?? 0) > ($1["taken"] as? Double ?? 0) }
    }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func original(_ row: Record) throws -> URL {
        let parts = (row["original"] as? String ?? "").components(separatedBy:"/")
        guard parts.first == "Originals", parts.count > 1 else { throw SyncIssue("原件路径错误") }
        var url = root
        for (i, part) in parts.enumerated() {
            guard !["", ".", ".."].contains(part), !part.contains("\\"), !part.contains(":") else {
                throw SyncIssue("原件路径错误")
            }
            url.appendPathComponent(part)
            try checkURL(url, folder:i < parts.count - 1)
        }
        return url
    }

    func dataURL(_ id: String) -> URL { cache.appendingPathComponent(id + ".json") }
    func imageURL(_ id: String, _ i: Int) -> URL { cache.appendingPathComponent("\(id)-\(i).jpg") }

    func analyze(_ row: Record, classifier: Classifier, stopped: () -> Bool) throws {
        guard let id = row["id"] as? String, Self.validID(id) else { throw SyncIssue("素材 ID 无效") }
        let url = try original(row)
        guard try contentHash(url) == id else { throw SyncIssue("原片已更换，请重新导入") }
        var data = try Footage.inspect(file:url, isVideo:row["kind"] as? String == "video",
                                       classifier:classifier, stopped:stopped)
        guard var shots = data["shots"] as? [Record], !shots.isEmpty else { throw SyncIssue("没有可读取的画面") }
        try checkURL(cache, folder:true)
        for index in shots.indices {
            guard !stopped() else { return }
            if let image = shots[index].removeValue(forKey:"thumbnail") as? Data {
                try image.write(to:imageURL(id,index), options:.atomic)
            }
            if let vector = shots[index].removeValue(forKey:"vector") as? [Double] {
                let bytes = vector.map { UInt8(bitPattern:Int8(clamping:Int(($0 * 128).rounded()))) }
                shots[index]["feature"] = Data(bytes).base64EncodedString()
            }
        }
        data["shots"] = shots
        try writeJSON(data, to:dataURL(id))
    }

    func readDecisions() throws -> Record {
        try checkURL(family, folder:true)
        if !manager.fileExists(atPath:decisions.path) {
            return ["libraryId":libraryID, "revision":"", "profiles":[String](), "edits":Record(), "shots":[Record]()]
        }
        let state = try object(decisions)
        guard state["libraryId"] as? String == libraryID, state["revision"] is String,
              state["edits"] is Record, state["profiles"] is [String], state["shots"] is [Record] else {
            throw SyncIssue("家庭镜头清单无法读取，请从备份恢复。")
        }
        return state
    }

    // Materialize only explicitly confirmed shots. Never trust paths, names,
    // timestamps or detection metadata supplied by a web view.
    func save(_ request: Record) throws -> Record {
        let state = try readDecisions()
        guard request["revision"] as? String == state["revision"] as? String else {
            throw SyncIssue("清单已在另一处修改，请重新打开窗口。")
        }
        guard let profiles = request["profiles"] as? [String], profiles.count == 3,
              Set(profiles).count == 3,
              profiles.allSatisfy({ !$0.isEmpty && $0.count <= 24 && $0 != "." && $0 != ".." &&
                  $0.range(of:"[/\\\\:\\p{Cc}]",options:.regularExpression) == nil }),
              let incoming = request["edits"] as? [String:Record] else { throw SyncIssue("请填写三个不同的有效猫名") }
        let byID = Dictionary(uniqueKeysWithValues:try entries().map { ($0["id"] as! String, $0) })
        var approved = [Record]()
        var edits = [String:Record]()
        var lastID = ""
        var analysis = Record()
        for key in incoming.keys.sorted() {
            guard let edit = incoming[key], let id = key.split(separator:":").first.map(String.init),
                  let row = byID[id] else { continue }
            guard let status = edit["status"] as? String, ["yes","no","wait"].contains(status) else {
                throw SyncIssue("镜头状态异常")
            }
            edits[key] = edit
            if status != "yes" { continue }
            if lastID != id {
                analysis = try object(dataURL(id))
                lastID = id
            }
            let video = row["kind"] as? String == "video"
            let duration = analysis["duration"] as? Double ?? 0
            guard let cats = edit["cats"] as? [String], !cats.isEmpty, Set(cats).isSubset(of:profiles),
                  let start = edit["start"] as? Double, let end = edit["end"] as? Double,
                  video ? (start >= 0 && end > start && end <= duration + 0.0001) : (start == 0 && end == 0)
            else { throw SyncIssue("请检查所选猫名和视频起止秒数") }
            var shot = row.filter { ["id","original","name","kind","width","height","taken","favorite"].contains($0.key) }
            shot["cats"] = cats
            shot["start"] = start
            shot["end"] = end
            shot["sourceDuration"] = duration
            shot["step"] = analysis["step"] as? Double ?? 0
            shot["estimated"] = video && edit["timed"] as? Bool != true
            for field in ["action","place","notes","framing"] { shot[field] = edit[field] as? String ?? "" }
            approved.append(shot)
        }
        let revision = UUID().uuidString
        let document: Record = ["libraryId":libraryID, "revision":revision, "profiles":profiles,
                                 "edits":edits, "shots":approved]
        try writeJSON(document, to:decisions)
        return document
    }

    func publishedShots(_ state: Record) throws -> [Record] {
        let rows = Dictionary(uniqueKeysWithValues:try entries().map { ($0["id"] as! String,$0) })
        return (state["shots"] as? [Record] ?? []).filter { shot in
            guard let id = shot["id"] as? String, let row = rows[id] else { return false }
            return row["original"] as? String == shot["original"] as? String
        }
    }
}

final class ShotScan {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func run(_ target: SyncTarget, classifier: Classifier, progress: (String) -> Void) throws -> String {
        let store = try FamilyStore(target)
        let entries = try store.entries()
        let pending = entries.filter { row in
            !FileManager.default.fileExists(atPath:store.dataURL(row["id"] as! String).path)
        }
        var count = entries.count - pending.count
        var errors = 0
        var reason = ""
        for row in pending {
            if stopped { return "镜头分析已暂停" }
            progress("已分析 \(count)/\(entries.count) 份原片")
            do {
                try autoreleasepool { try store.analyze(row, classifier:classifier, stopped:{ self.stopped }) }
                count += 1
            } catch {
                errors += 1
                reason = error.localizedDescription
                try checkURL(store.cache, folder:true)
            }
        }
        return "已分析 \(count)/\(entries.count) 份原片" + (errors == 0 ? "" : " · \(errors) 项待重试 · "+reason)
    }
}
