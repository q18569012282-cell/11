import Foundation

// One instance per window, accessed only on its serial I/O queue.
final class ReviewData {
    private let target: SyncTarget
    private var loadedStore: FamilyStore?
    private var rows = [String: Record]()
    private var delivered = Set<String>()
    init(_ target: SyncTarget) { self.target = target }

    func original(_ message: Record) throws -> URL {
        guard let id = message["id"] as? String, let row = rows[id] else { throw SyncIssue("原片不可用") }
        return try FamilyStore(target).original(row)
    }

    func request(_ message: Record) throws -> Any {
        // Thumbnails are paged in batches. Avoid parsing the entire library for each image.
        if message["op"] as? String != "thumb" || loadedStore == nil { loadedStore = try FamilyStore(target) }
        guard let store = loadedStore else { throw SyncIssue("请重新打开家庭镜头") }
        switch message["op"] as? String {
        case "load", "more":
            let entries = try store.entries()
            let initial = message["op"] as? String == "load"
            if initial { delivered.removeAll() }
            let keys = Set(entries.map { $0["id"] as! String })
            let removed = delivered.subtracting(keys)
            delivered.subtract(removed)
            rows = Dictionary(uniqueKeysWithValues:entries.map { ($0["id"] as! String, $0) })
            var records = [Record]()
            var count = 0
            for item in entries {
                let id = item["id"] as! String
                guard !delivered.contains(id), FileManager.default.fileExists(atPath:store.dataURL(id).path) else {
                    continue
                }
                let data = try object(store.dataURL(id))
                var record = item.filter { ["id","name","taken","kind","cats","favorite","notes","width","height"].contains($0.key) }
                record["analysis"] = data
                records.append(record)
                count += (data["shots"] as? [Record])?.count ?? 1
                delivered.insert(id)
                if count >= 750 { break }
            }
            var reply: Record = ["items":records, "total":entries.count, "ready":delivered.count,
                                  "removed":Array(removed), "again":count >= 750]
            if initial {
                let state = try store.readDecisions()
                reply["state"] = state.filter { $0.key != "shots" }
            }
            return reply
        case "thumb":
            guard let id = message["id"] as? String, let index = message["index"] as? Int,
                  rows[id] != nil, (0..<600).contains(index) else { throw SyncIssue("没有预览") }
            try checkURL(store.cache, folder:true)
            let image = store.imageURL(id,index)
            try checkURL(image, folder:false)
            return try Data(contentsOf:image).base64EncodedString()
        case "save", "publish":
            let saved = message["op"] as? String == "save"
            let state = try saved ? store.save(message) : store.readDecisions()
            var reply: Record = ["revision":state["revision"] as? String ?? ""]
            do {
                let base = try FileManager.default.url(for:.desktopDirectory, in:.userDomainMask,
                                                       appropriateFor:nil, create:false)
                    .appendingPathComponent("喵片库剪辑", isDirectory:true)
                let shots = try store.publishedShots(state)
                try Desktop.publish(root:target.folder, destination:base, libraryID:target.libraryID, shots:shots)
                reply["count"] = shots.count
                reply["folder"] = Desktop.folder(destination:base, libraryID:target.libraryID).path
            } catch {
                reply["warning"] = "桌面更新失败，请检查磁盘与桌面权限，点「更新桌面」重试。"+error.localizedDescription
            }
            return reply
        default: throw SyncIssue("无法识别操作")
        }
    }
}
