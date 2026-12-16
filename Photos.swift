import Foundation
import AppKit
import Photos
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Darwin

// Run blocking methods on the scan queue, never the AppKit event loop.
// A new generation cancels in-flight work without poisoning subsequent scans.
struct PhotoSource {
    private static let lock = NSLock()
    private static var generation = 0
    private static var epoch: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }
    static func cancelPending() {
        lock.lock(); generation &+= 1; lock.unlock()
    }
    private struct Problem: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    private final class Reply<T>: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let mutex = NSLock()
        private var value: Result<T, Error>?
        let start = PhotoSource.epoch

        func send(_ result: Result<T, Error>) {
            mutex.lock(); defer { mutex.unlock() }
            guard value == nil else { return }
            value = result
            semaphore.signal()
        }

        func get(_ seconds: Int, cancel: () -> Void = {}) throws -> T {
            let deadline = DispatchTime.now() + .seconds(seconds)
            while true {
                if start != PhotoSource.epoch || Thread.current.isCancelled {
                    cancel()
                    throw Problem("已取消照片读取")
                }
                if DispatchTime.now() >= deadline {
                    cancel()
                    throw Problem("读取照片或 iCloud 原片超时，请稍后重试")
                }
                if semaphore.wait(timeout: .now() + .milliseconds(200)) == .success {
                    if start != PhotoSource.epoch || Thread.current.isCancelled { continue }
                    mutex.lock(); let result = value; mutex.unlock()
                    if let result { return try result.get() }
                }
            }
        }
    }

    static func authorize() throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            let result = Reply<PHAuthorizationStatus>()
            DispatchQueue.main.async {
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { result.send(.success($0)) }
            }
            status = try result.get(180)
        }
        guard status == .authorized || status == .limited else {
            throw Problem("请在“系统设置 → 隐私与安全性 → 照片”中允许喵片库读取照片")
        }
    }

    private static func usable(_ album: PHAssetCollection) -> Bool {
        album.assetCollectionSubtype != .smartAlbumAllHidden &&
        album.assetCollectionSubtype != .smartAlbumUserLibrary
    }

    static func albums() -> [(String, String)] {
        var result: [(String, String)] = []
        for type in [PHAssetCollectionType.album, .smartAlbum] {
            let albums = PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil)
            albums.enumerateObjects { album, _, _ in
                if usable(album), let title = album.localizedTitle, !title.isEmpty {
                    result.append((album.localIdentifier, title))
                }
            }
        }
        return result.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    static func list(albumID: String?) throws -> [PHAsset] {
        try authorize()
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.includeAllBurstAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets: PHFetchResult<PHAsset>
        if let id = albumID {
            guard !id.isEmpty else { throw Problem("请重新选择相簿") }
            let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            guard let album, album.localIdentifier == id, usable(album) else {
                throw Problem("所选相簿已移除或无权访问，请重新选择相簿")
            }
            assets = PHAsset.fetchAssets(in: album, options: options)
        } else {
            assets = PHAsset.fetchAssets(with: options)
        }
        let start = epoch
        var rows: [PHAsset] = []
        for i in 0..<assets.count {
            if start != epoch || Thread.current.isCancelled { throw Problem("已取消照片读取") }
            let a = assets.object(at: i)
            if !a.isHidden && (a.mediaType == .image || a.mediaType == .video) { rows.append(a) }
        }
        return rows
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let ratio = min(1.0, 640.0 / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * ratio))
        let h = max(1, Int(Double(image.height) * ratio))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Problem("无法创建预览画面") }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = CFDataCreateMutable(nil, 0), let frame = context.makeImage(),
              let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Problem("无法生成预览") }
        CGImageDestinationAddImage(out, frame, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw Problem("无法编码预览") }
        return data as Data
    }

    private static func problem(_ info: [AnyHashable: Any]?) -> Error? {
        if (info?[PHImageCancelledKey] as? Bool) == true { return Problem("系统取消了下载，请重试") }
        return info?[PHImageErrorKey] as? Error
    }

    static func previews(_ asset: PHAsset) throws -> [Data] {
        guard !asset.isHidden else { throw Problem("无法读取已隐藏的素材") }
        let manager = PHImageManager.default()
        let size = CGSize(width: 640, height: 640)
        if asset.mediaType == .image {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .exact
            let reply = Reply<CGImage>()
            let request = manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                               options: options) { image, info in
                if let error = problem(info) { reply.send(.failure(error)); return }
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    reply.send(.failure(Problem("照片预览暂不可用，请检查 iCloud 连接后重试"))); return
                }
                reply.send(.success(cg))
            }
            let cg = try reply.get(180) { manager.cancelImageRequest(request) }
            return [try jpeg(cg)]
        }

        guard asset.mediaType == .video else { throw Problem("不支持此素材类型") }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .original
        options.deliveryMode = .highQualityFormat
        let video = Reply<AVAsset>()
        let request = manager.requestAVAsset(forVideo: asset, options: options) { clip, _, info in
            if let error = problem(info) { video.send(.failure(error)) }
            else if let clip { video.send(.success(clip)) }
            else { video.send(.failure(Problem("视频暂不可用，请检查 iCloud 连接后重试"))) }
        }
        let clip = try video.get(900) { manager.cancelImageRequest(request) }
        let generator = AVAssetImageGenerator(asset: clip)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = size
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        let reply = Reply<[Data]>()
        let task = Task {
            do {
                let duration = try await clip.load(.duration)
                let seconds = duration.seconds
                guard seconds.isFinite && seconds > 0 else { throw Problem("无法读取视频时长") }
                var frames: [Data] = []
                for point in [0.15, 0.50, 0.85] {
                    try Task.checkCancellation()
                    let time = CMTime(seconds: seconds * point, preferredTimescale: 600)
                    let frame = try await generator.image(at: time)
                    frames.append(try jpeg(frame.image))
                }
                reply.send(.success(frames))
            } catch { reply.send(.failure(error)) }
        }
        return try reply.get(120) { task.cancel(); generator.cancelAllCGImageGeneration() }
    }

    // A Live Photo's PHAsset describes its still, not the accompanying movie.
    // Read dimensions from each staged resource, including RAW alternates.
    static func info(_ asset: PHAsset, file: URL) -> MediaInfo {
        let type = UTType(filenameExtension: file.pathExtension)
        let movie = asset.mediaType == .video || type?.conforms(to: .movie) == true
        var width = asset.pixelWidth, height = asset.pixelHeight
        var duration = movie && asset.duration.isFinite ? max(0, asset.duration) : 0
        if movie {
            let clip = AVURLAsset(url: file)
            let reply = Reply<(Int, Int, Double)>()
            let task = Task {
                do {
                    let time = try await clip.load(.duration)
                    let tracks = try await clip.loadTracks(withMediaType: .video)
                    guard let track = tracks.first else { throw Problem("未找到视频轨道") }
                    let size = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let rect = CGRect(origin: .zero, size: size).applying(transform)
                    guard rect.width > 0, rect.height > 0, rect.width < 1_000_000, rect.height < 1_000_000,
                          time.seconds.isFinite, time.seconds >= 0 else { throw Problem("视频尺寸或时长无效") }
                    reply.send(.success((Int(rect.width.rounded()), Int(rect.height.rounded()), time.seconds)))
                } catch { reply.send(.failure(error)) }
            }
            if let meta = try? reply.get(30, cancel: { task.cancel() }) {
                (width, height, duration) = meta
            }
        } else if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetCount(source) > 0,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int,
                  let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
            let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            (width, height) = (5...8).contains(orientation) ? (h, w) : (w, h)
        }
        let taken = asset.creationDate ?? asset.modificationDate ?? Date(timeIntervalSince1970: 0)
        return MediaInfo(taken: taken, width: width, height: height, duration: duration,
                         favorite: asset.isFavorite, isVideo: movie)
    }

    // Stream original bytes directly into an exclusive file. A late callback
    // after cancellation cannot reopen the stream or write into a later job.
    private final class Sink {
        private let mutex = NSLock()
        private var file: FileHandle?
        private var nonempty = false
        let reply = Reply<Void>()

        init(_ url: URL) throws {
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Problem("无法新建临时文件，请检查权限和可用空间") }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        func append(_ data: Data) {
            mutex.lock(); defer { mutex.unlock() }
            guard let file, !data.isEmpty else { return }
            do { try file.write(contentsOf: data); nonempty = true }
            catch {
                try? file.close()
                self.file = nil
                reply.send(.failure(error))
            }
        }

        func finish(_ error: Error?) {
            mutex.lock(); defer { mutex.unlock() }
            guard let file else { return }
            self.file = nil
            do {
                try file.close()
                if let error { throw error }
                guard nonempty else { throw Problem("原片数据为空，请稍后重试") }
                reply.send(.success(()))
            } catch { reply.send(.failure(error)) }
        }
    }

    private static func destination(_ resource: PHAssetResource, _ dir: URL) -> URL {
        let bad = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let clean = resource.originalFilename.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var stem = (clean as NSString).deletingPathExtension
        while stem.decomposedStringWithCanonicalMapping.utf8.count > 175 { stem.removeLast() }
        if stem.isEmpty { stem = "IMG" }
        var ext = (clean as NSString).pathExtension
        if ext.range(of: "^[A-Za-z0-9]{1,12}$", options: .regularExpression) == nil {
            let candidate = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "bin"
            ext = candidate.range(of: "^[A-Za-z0-9]{1,12}$", options: .regularExpression) == nil ? "bin" : candidate
        }
        if resource.type == .pairedVideo && UTType(filenameExtension: ext)?.conforms(to: .movie) != true {
            ext = "mov"
        }
        let base = dir.appendingPathComponent(stem)
        var url = base.appendingPathExtension(ext)
        var counter = 1
        while FileManager.default.fileExists(atPath: url.path) {
            counter += 1
            url = dir.appendingPathComponent("\(stem)-\(counter)").appendingPathExtension(ext)
        }
        return url
    }

    // The caller owns a fresh staging directory and discards it on failure.
    // Edited renditions, adjustment files and thumbnails are deliberately skipped.
    static func originals(_ asset: PHAsset, into dir: URL) throws -> [URL] {
        guard !asset.isHidden, dir.isFileURL else { throw Problem("素材不可用或目录无效") }
        let values = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Problem("临时目录无效") }
        let resources = PHAssetResource.assetResources(for: asset)
        let types: [PHAssetResourceType] = asset.mediaType == .image
            ? [.photo, .alternatePhoto, .pairedVideo] : [.video]
        guard resources.contains(where: { $0.type == types[0] }),
              !asset.mediaSubtypes.contains(.photoLive) || resources.contains(where: { $0.type == .pairedVideo })
        else { throw Problem("原片资源尚未就绪，请完成照片同步后重试") }
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        var files: [URL] = []
        let start = epoch
        for type in types {
            for resource in resources where resource.type == type {
                guard start == epoch else { throw Problem("已取消原片导出") }
                let url = destination(resource, dir)
                let sink = try Sink(url)
                let id = manager.requestData(for: resource, options: options,
                                             dataReceivedHandler: sink.append, completionHandler: sink.finish)
                do { try sink.reply.get(1800) }
                catch {
                    manager.cancelDataRequest(id)
                    sink.finish(error)
                    throw error
                }
                files.append(url)
            }
        }
        return files
    }
}
