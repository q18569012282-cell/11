import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// One index row per approved shot, one Finder link per cat in that shot.
// Links always open the original. The edit points live in the index.
enum Desktop {
    private static let fm = FileManager.default
    private static let manifest = ".miaobox-desktop.json"

    private struct State: Codable, Equatable {
        let libraryID: String
        var links: [String: String] = [:]
        var previousTargets: [String: String] = [:]
        var digests: [String: String] = [:]

        func owns(_ url: URL, path: String) throws -> Bool {
            guard try Desktop.type(url) == .typeSymbolicLink else { return false }
            let target = try Desktop.fm.destinationOfSymbolicLink(atPath: url.path)
            return links[path] == target || previousTargets[path] == target
        }
    }

    static func folder(destination: URL, libraryID: String) -> URL {
        destination.appendingPathComponent("素材库-" + sourceKey(libraryID).prefix(10), isDirectory: true)
    }

    // Inspect the directory entry itself, even for dangling symlinks.
    private static func type(_ url: URL) throws -> FileAttributeType? {
        do {
            return try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private static func ensureDirectory(_ url: URL) throws {
        if try type(url) == nil { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        guard try type(url) == .typeDirectory else {
            throw SyncIssue("桌面目录与已有文件或链接冲突，请检查 " + url.path)
        }
    }

    private static func valid(_ part: String) -> Bool {
        !part.isEmpty && part != "." && part != ".." && !part.contains("\0") && !part.contains("/")
    }

    private static func originalURL(root: URL, relative: String) throws -> URL {
        let parts = relative.components(separatedBy: "/")
        guard parts.count >= 2, parts.first == "Originals", parts.allSatisfy(valid) else {
            throw SyncIssue("镜头清单中的原件路径无效。")
        }
        var url = root
        for (index, part) in parts.enumerated() {
            url.appendPathComponent(part)
            let expected: FileAttributeType = index == parts.count - 1 ? .typeRegular : .typeDirectory
            guard try type(url) == expected else {
                throw SyncIssue("原片不可用，请检查素材库或移动硬盘。" + relative)
            }
        }
        return url
    }

    private static func label(_ value: String, fallback: String, limit: Int = 42) -> String {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let clean = value.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var text = ""
        for char in clean {
            if text.utf8.count + char.utf8.count > limit { break }
            text.append(char)
        }
        return text.isEmpty ? fallback : text
    }

    private static func csvCell(_ value: String) -> String {
        // A spreadsheet should display free-form labels and notes as text.
        let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func seconds(_ time: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), time)
            .replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
    }

    private struct Plan {
        var state: State
        var tables = [String: Data]()
    }

    private static func prepare(_ root: URL, _ libraryID: String, _ shots: [Record]) throws -> Plan {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .current
        format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var plan = Plan(state: State(libraryID: libraryID))
        var items = [Record]()
        var csv = "\u{feff}出镜猫咪,镜头开始时间（本机时区）,地点,行为,景别,类型,入点秒,出点秒,时长秒,时间标记,抽帧间隔秒,收藏,备注,原文件名,原件路径,原件拍摄时间,素材编号\r\n"
        var originals = [String: URL]()
        let ordered = shots.sorted { left, right in
            let a = (left["taken"] as? NSNumber)?.doubleValue ?? 0
            let b = (right["taken"] as? NSNumber)?.doubleValue ?? 0
            if a != b { return a > b }
            let inA = (left["start"] as? NSNumber)?.doubleValue ?? 0
            let inB = (right["start"] as? NSNumber)?.doubleValue ?? 0
            return inA < inB
        }
        for shot in ordered {
            guard let id = shot["id"] as? String, id.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  let relative = shot["original"] as? String, let kind = shot["kind"] as? String,
                  let cats = shot["cats"] as? [String], !cats.isEmpty,
                  cats.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  let start = (shot["start"] as? NSNumber)?.doubleValue,
                  let end = (shot["end"] as? NSNumber)?.doubleValue,
                  start.isFinite, end.isFinite, start >= 0, end <= 1_000_000_000,
                  (kind == "video" && end > start) || (kind == "photo" && start == 0 && end == 0)
            else { throw SyncIssue("镜头的类型、猫名或时间范围无效，请重新确认。") }
            let source = try originals[relative] ?? originalURL(root: root, relative: relative)
            originals[relative] = source
            let ext = source.pathExtension
            guard ext.range(of: "^[A-Za-z0-9]{1,12}$", options: .regularExpression) != nil else {
                throw SyncIssue("原片扩展名无效。" + relative)
            }
            let ms = (shot["taken"] as? NSNumber)?.doubleValue ?? 0
            let date = ms > 0 && ms < 253402300800000 ? Date(timeIntervalSince1970: ms / 1000) : nil
            let captured = date.map { format.string(from: $0) } ?? ""
            let local = date.map { format.string(from: $0.addingTimeInterval(start)) } ?? ""
            let day = local.isEmpty ? "日期待定" : String(local.prefix(10))
            let clock = local.isEmpty ? "时间待定" : local.dropFirst(11).prefix(8).replacingOccurrences(of: ":", with: "-")
            let action = shot["action"] as? String ?? ""
            let place = shot["place"] as? String ?? ""
            let video = kind == "video"
            let estimated = shot["estimated"] as? Bool == true
            let from = video ? seconds(start) : ""
            let to = video ? seconds(end) : ""
            let length = video ? seconds(end - start) : ""
            let marker = video ? (estimated ? "估算" : "已标记") : ""
            let interval = video ? seconds((shot["step"] as? NSNumber)?.doubleValue ?? 0) : ""
            let timing = video ? "\(from)-\(to)s_\(estimated ? "约" : "")\(length)s" : "照片"
            let group = label(cats.joined(separator: "、"), fallback: "猫咪")
            let stem = [clock, group, label(place, fallback: "地点待定"), label(action, fallback: "行为待定"),
                        timing, String(id.prefix(12))].joined(separator: "_")
            var links = [String]()
            for cat in cats {
                let prefix = label(cat, fallback: "猫咪", limit: 120) + "/" + day + "/" + stem
                var path = prefix + "." + ext
                var counter = 1
                while plan.state.links[path] != nil {
                    counter += 1
                    path = prefix + "-\(counter)." + ext
                }
                plan.state.links[path] = source.path
                links.append(path)
            }
            var row = shot
            row["path"] = source.path
            row["takenLocal"] = captured
            row["startLocal"] = local
            row["links"] = links
            row["duration"] = video ? (end - start) as Any : NSNull()
            items.append(row)
            let values = [cats.joined(separator: "、"), local, place, action,
                          shot["framing"] as? String ?? "", video ? "视频" : "照片",
                          from, to, length, marker, interval, shot["favorite"] as? Bool == true ? "是" : "否",
                          shot["notes"] as? String ?? "", shot["name"] as? String ?? source.lastPathComponent,
                          source.path, captured, id]
            csv += values.map(csvCell).joined(separator: ",") + "\r\n"
        }
        let data: Record = ["app": "miaopianku", "version": 1, "libraryId": libraryID,
                            "root": root.path, "timeZone": TimeZone.current.identifier, "shots": items]
        guard JSONSerialization.isValidJSONObject(data) else { throw SyncIssue("镜头记录格式无效。") }
        plan.tables["镜头清单.json"] = try JSONSerialization.data(withJSONObject: data,
                                                       options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        plan.tables["镜头清单.csv"] = Data(csv.utf8)
        plan.state.digests = plan.tables.mapValues { sourceKey(String(decoding: $0, as: UTF8.self)) }
        return plan
    }

    // Always resolve each directory component independently. Never traverse a
    // Finder link substituted for a previous cat or date directory.
    private static func linkURL(_ relative: String, in base: URL, create: Bool) throws -> URL? {
        let parts = relative.components(separatedBy: "/")
        guard parts.count == 3, parts.allSatisfy(valid) else { throw SyncIssue("桌面链接清单有误。") }
        var dir = base
        for part in parts.prefix(2) {
            dir.appendPathComponent(part, isDirectory: true)
            if create { try ensureDirectory(dir) }
            else if try type(dir) != .typeDirectory { return nil }
        }
        return dir.appendingPathComponent(parts[2])
    }

    static func publish(root: URL, destination: URL, libraryID: String, shots: [Record]) throws {
        guard !libraryID.isEmpty, try type(root) == .typeDirectory,
              try type(root.appendingPathComponent("Originals")) == .typeDirectory else {
            throw SyncIssue("请先连接原片素材库。")
        }
        let plan = try prepare(root, libraryID, shots)
        try ensureDirectory(destination)
        let base = folder(destination: destination, libraryID: libraryID)
        try ensureDirectory(base)
        let lockURL = base.appendingPathComponent(".desktop.lock")
        if let entry = try type(lockURL), entry != .typeRegular { throw SyncIssue("剪辑目录锁文件无效。") }
        let lock = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw SyncIssue("请允许访问桌面剪辑目录。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw SyncIssue("另一项任务正在更新桌面剪辑目录。") }
        let stateURL = base.appendingPathComponent(manifest)
        let old: State
        if try type(stateURL) == .typeRegular {
            old = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))
            guard old.libraryID == libraryID else { throw SyncIssue("桌面子目录已属于另一座素材库。") }
        } else {
            guard try fm.contentsOfDirectory(atPath: base.path).allSatisfy({ $0 == ".DS_Store" || $0 == lockURL.lastPathComponent }) else {
                throw SyncIssue("桌面目标目录下有其他内容，请先移开 " + base.path)
            }
            old = State(libraryID: libraryID)
            try JSONEncoder().encode(old).write(to: stateURL, options: .withoutOverwriting)
        }

        var pending = plan.state
        var additions = [String]()
        for (path, target) in plan.state.links {
            guard let url = try linkURL(path, in: base, create: true) else { continue }
            if try type(url) != nil {
                guard try old.owns(url, path: path) else {
                    throw SyncIssue("同名文件已由你修改，请移开后重试。" + url.path)
                }
                let owned = try fm.destinationOfSymbolicLink(atPath: url.path)
                if owned == target { continue }
                pending.previousTargets[path] = owned
            }
            additions.append(path)
        }
        let stale = old.links.filter { plan.state.links[$0.key] == nil }
        pending.links.merge(stale) { new, _ in new }
        for path in stale.keys { pending.previousTargets[path] = old.previousTargets[path] }
        var updates = [String: Data]()
        for (name, data) in plan.tables {
            let url = base.appendingPathComponent(name)
            if let existing = try type(url) {
                guard existing == .typeRegular else { throw SyncIssue("请移开同名的清单链接或文件夹。" + name) }
                let actual = try contentHash(url)
                if actual == plan.state.digests[name] { continue }
                if actual != old.digests[name] {
                    // Preserve hand-edited tables beside the regenerated copy.
                    let backup = base.appendingPathComponent("手工备份-" + UUID().uuidString + "-" + name)
                    try fm.copyItem(at: url, to: backup)
                }
            }
            updates[name] = data
        }
        // Leave enough bookkeeping to finish any interrupted link additions
        // or removals on the next pass. Only our own unchanged links can go.
        if pending != old {
            try JSONEncoder().encode(pending).write(to: stateURL, options: .atomic)
        }
        for path in additions {
            guard let url = try linkURL(path, in: base, create: true), let target = plan.state.links[path] else { continue }
            if try old.owns(url, path: path), unlink(url.path) != 0 { throw SyncIssue("无法更新链接 " + path) }
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }
        for (name, data) in updates { try data.write(to: base.appendingPathComponent(name), options: .atomic) }
        for path in stale.keys {
            guard let url = try linkURL(path, in: base, create: false), try old.owns(url, path: path) else { continue }
            guard unlink(url.path) == 0 else { throw SyncIssue("无法移除旧链接 " + path) }
            // rmdir is intentionally non-recursive and fails for nonempty folders.
            let day = url.deletingLastPathComponent()
            _ = rmdir(day.path)
            _ = rmdir(day.deletingLastPathComponent().path)
        }
        if pending != plan.state { try JSONEncoder().encode(plan.state).write(to: stateURL, options: .atomic) }
    }
}
