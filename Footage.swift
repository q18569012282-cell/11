import Foundation
#if canImport(AVFoundation)
import AVFoundation
import CoreGraphics
import ImageIO
#endif

enum Footage {
    struct Sample {
        let analysis: Analysis
        let thumbnail: Data
    }

    // Each sample represents one interval, including the tail of the video.
    // The upper bound limits CPU and memory on long recordings. Consumers
    // show the actual interval alongside the estimated timecodes.
    static func sampleCount(seconds: Double) throws -> Int {
        guard seconds.isFinite, seconds > 0 else { throw SyncIssue("视频时长无效") }
        return Int(min(600, ceil(seconds)))
    }

    private struct Labels: Equatable {
        let detected: Bool
        let multiple: Bool
        var breed: String
        var action: String
        var place: String

        init(_ value: Analysis) {
            detected = value.cat == true
            multiple = detected && value.multiple
            breed = detected && !multiple ? value.breed : ""
            action = detected ? value.action : ""
            place = detected ? value.place : ""
        }
    }

    private static func cosine(_ lhs: [Double], _ rhs: [Double]) -> Double {
        zip(lhs, rhs).reduce(0.0) { $0 + $1.0 * $1.1 }
    }

    // Bridge a single missing label only when both neighbours agree and
    // the images are very similar. Do not erase a brief positive action,
    // a missing cat, a different breed, or a multiple-cat appearance.
    private static func bridge(_ before: Labels, _ current: Labels, _ after: Labels) -> Labels {
        guard current.detected, before.detected, after.detected,
              before.multiple == current.multiple, after.multiple == current.multiple,
              before.breed == after.breed, current.breed.isEmpty || current.breed == before.breed
        else { return current }
        var value = current
        value.breed = before.breed
        if value.action.isEmpty && before.action == after.action { value.action = before.action }
        if value.place.isEmpty && before.place == after.place { value.place = before.place }
        return value
    }

    // Grouping is independent of AVFoundation so the same logic can run
    // against sampled fixtures. Keep even undetected spans for review.
    static func timeline(_ samples: [Sample], duration: Double) throws -> Record {
        guard !samples.isEmpty, duration.isFinite, duration >= 0,
              duration > 0 || samples.count == 1,
              samples.allSatisfy({ $0.analysis.vector.count == 512 && $0.analysis.vector.allSatisfy(\.isFinite) })
        else { throw SyncIssue("没有完整的镜头分析结果") }
        let step = duration / Double(samples.count)
        var labels = samples.map { Labels($0.analysis) }
        let similarity = zip(samples, samples.dropFirst()).map {
            cosine($0.analysis.vector, $1.analysis.vector)
        }
        if samples.count >= 3 {
            let original = labels
            for i in 1..<(samples.count - 1) where similarity[i-1] >= 0.90 && similarity[i] >= 0.90 {
                labels[i] = bridge(original[i-1], original[i], original[i+1])
            }
        }

        var shots: [Record] = []
        var first = 0
        for end in 1...samples.count {
            if end < samples.count && labels[end] == labels[first] && similarity[end-1] >= 0.82 {
                continue
            }
            let group = samples[first..<end]
            let label = labels[first]
            var sum = Array(repeating: 0.0, count: 512)
            for frame in group {
                for j in sum.indices { sum[j] += frame.analysis.vector[j] }
            }
            let magnitude = sqrt(sum.reduce(0) { $0 + $1 * $1 })
            guard magnitude.isFinite && magnitude > 0 else { throw SyncIssue("画面特征无效") }
            let vector = sum.map { ($0 / magnitude * 100000).rounded() / 100000 }
            // Pick the real frame most representative of the pooled feature.
            var best = samples[(first + end) / 2]
            var score = cosine(best.analysis.vector, vector)
            for frame in group {
                let similarity = cosine(frame.analysis.vector, vector)
                if similarity > score { best = frame; score = similarity }
            }
            let shot: Record = [
                "start": Double(first) * step,
                "end": end == samples.count ? duration : Double(end) * step,
                "action": label.action, "place": label.place, "breed": label.breed,
                "framing": label.detected ? best.analysis.framing : "",
                "multiple": label.multiple, "cat": label.detected,
                "vector": vector, "thumbnail": best.thumbnail
            ]
            shots.append(shot)
            first = end
        }
        return ["duration": duration, "step": step, "shots": shots]
    }

    #if canImport(AVFoundation)
    // The serial scan worker can block. Decoding is asynchronous and must
    // never block the main thread where the WebKit classifier runs.
    private final class Request<Value>: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        var result: Result<Value, Error>?
    }

    private static func load<Value>(stopped: () -> Bool,
                                    _ read: @escaping () async throws -> Value) throws -> Value {
        let request = Request<Value>()
        let task = Task.detached(priority: .utility) {
            do { request.result = .success(try await read()) }
            catch { request.result = .failure(error) }
            request.ready.signal()
        }
        let deadline = DispatchTime.now() + .seconds(45)
        while request.ready.wait(timeout: .now() + .milliseconds(150)) == .timedOut {
            if stopped() || DispatchTime.now() >= deadline {
                task.cancel()
                throw SyncIssue(stopped() ? "已停止镜头分析" : "读取视频超时")
            }
        }
        guard let result = request.result else { throw SyncIssue("无法读取视频") }
        return try result.get()
    }

    private static func photo(_ file: URL) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw SyncIssue("无法读取原片预览") }
        return try PhotoSource.jpeg(image)
    }

    static func inspect(file: URL, isVideo: Bool, classifier: Classifier,
                        stopped: () -> Bool) throws -> Record {
        guard file.isFileURL, !Thread.isMainThread else { throw SyncIssue("请在后台分析本地原片") }
        guard !stopped() else { throw SyncIssue("已停止镜头分析") }
        if !isVideo {
            let data = try photo(file)
            let analysis = try classifier.analyze([data])
            guard !stopped() else { throw SyncIssue("已停止镜头分析") }
            return try timeline([Sample(analysis: analysis, thumbnail: data)], duration: 0)
        }

        let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try load(stopped: stopped) { try await asset.load(.duration) }.seconds
        let count = try sampleCount(seconds: duration)
        let step = duration / Double(count)
        let generator = AVAssetImageGenerator(asset: asset)
        defer { generator.cancelAllCGImageGeneration() }
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let tolerance = CMTime(seconds: min(step / 2, 0.12), preferredTimescale: 60000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var samples: [Sample] = []
        for i in 0..<count {
            guard !stopped() else { throw SyncIssue("已停止镜头分析") }
            let time = CMTime(seconds: (Double(i) + 0.5) * step, preferredTimescale: 60000)
            let data = try load(stopped: stopped) {
                let image: CGImage
                do {
                    image = try await generator.image(at: time).image
                } catch {
                    // Sparse recordings can lack a frame near the midpoint.
                    // Retry within this interval only, never borrow the next shot.
                    try Task.checkCancellation()
                    guard step / 2 > 0.12 else { throw error }
                    let wide = CMTime(seconds: step / 2, preferredTimescale: 60000)
                    generator.requestedTimeToleranceBefore = wide
                    generator.requestedTimeToleranceAfter = wide
                    defer {
                        generator.requestedTimeToleranceBefore = tolerance
                        generator.requestedTimeToleranceAfter = tolerance
                    }
                    image = try await generator.image(at: time).image
                }
                return try autoreleasepool { try PhotoSource.jpeg(image) }
            }
            guard !stopped() else { throw SyncIssue("已停止镜头分析") }
            let analysis = try classifier.analyze([data])
            samples.append(Sample(analysis: analysis, thumbnail: data))
        }
        guard !stopped() else { throw SyncIssue("已停止镜头分析") }
        return try timeline(samples, duration: duration)
    }
    #endif
}
