import Foundation
import WebKit

struct Analysis: Decodable {
    let cat: Bool?
    let tags: [String]
    let vector: [Double]
    let breed: String
    let action: String
    let place: String
    let framing: String
    let multiple: Bool
}

final class Classifier {
    private static func error(_ message: String) -> NSError {
        NSError(domain: "Miaopianku.Classifier", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // Exactly one serial background caller waits for each main-queue reply.
    private final class Job {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Analysis, Error>?
        let images: [String]
        init(_ frames: [Data]) { images = frames.map { $0.base64EncodedString() } }

        func finish(_ value: Result<Analysis, Error>) {
            result = value
            done.signal()
        }
    }

    private var browser: Browser? // Only touched on the main queue.
    init() {}

    func analyze(_ frames: [Data]) throws -> Analysis {
        guard !Thread.isMainThread else { throw Self.error("请在后台线程运行本地识别。") }
        guard (1...3).contains(frames.count), frames.allSatisfy({ !$0.isEmpty }) else {
            throw Self.error("本地识别需要 1 至 3 张有效的预览图。")
        }
        let job = Job(frames)
        DispatchQueue.main.async { [self] in
            let session = browser ?? Browser()
            browser = session
            session.start(job)
        }
        guard job.done.wait(timeout: .now() + 120) == .success, let result = job.result else {
            DispatchQueue.main.async { [self] in browser?.cancel(job) }
            throw Self.error("本地识别超时，下次识别将重新加载模型。")
        }
        return try result.get()
    }

    @MainActor private final class Browser: NSObject, WKNavigationDelegate {
        private var web: WKWebView?
        private var active: Job?
        private let page = Bundle.main.url(forResource: "native", withExtension: "html", subdirectory: "ai")

        func start(_ job: Job) {
            guard active == nil else {
                job.finish(.failure(Classifier.error("识别任务尚未完成。")))
                return
            }
            guard let page = page, page.isFileURL else {
                job.finish(.failure(Classifier.error("应用内缺少 ai/native.html。")))
                return
            }
            active = job
            if let web = web {
                evaluate(web, job)
                return
            }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            #if compiler(>=5.9)
            if #available(macOS 14.0, *) { config.preferences.inactiveSchedulingPolicy = .none }
            #endif
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            web = view
            if view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent()) == nil {
                failed(view, Classifier.error("无法打开应用内的本地识别页面。"))
            }
        }

        func cancel(_ job: Job) {
            if active === job { reset() }
        }

        private func reset() {
            active = nil
            web?.navigationDelegate = nil
            web?.stopLoading()
            web = nil
        }

        private func failed(_ view: WKWebView, _ error: Error) {
            guard view === web else { return }
            let job = active
            reset()
            job?.finish(.failure(error))
        }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let url = action.request.url
            let local = url?.isFileURL == true && url?.standardizedFileURL == page?.standardizedFileURL
            return local && view === web ? .allow : .cancel
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard view === web, let job = active else { return }
            evaluate(view, job)
        }

        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(view, error)
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(view, error)
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            failed(view, Classifier.error("本地识别进程已退出，下次识别将重新加载模型。"))
        }

        private struct Reply: Decodable {
            let result: Analysis?
            let error: String?
        }

        private func evaluate(_ view: WKWebView, _ job: Job) {
            // Pass previews as structured arguments, never as generated JS source.
            let body = """
                try { return JSON.stringify({result: await window.classifyJPEG(frames)}); }
                catch (e) { return JSON.stringify({error: String(e.message || e)}); }
                """
            view.callAsyncJavaScript(body, arguments: ["frames": job.images], in: nil, in: .page) {
                [weak self, weak view] reply in
                guard let self = self, let view = view, self.web === view, self.active === job else { return }
                do {
                    guard let text = try reply.get() as? String else {
                        throw Classifier.error("本地识别未返回结果。")
                    }
                    let answer = try JSONDecoder().decode(Reply.self, from: Data(text.utf8))
                    if let reason = answer.error { throw Classifier.error(reason) }
                    guard let result = answer.result, result.vector.count == 512,
                          result.vector.allSatisfy({ $0.isFinite }) else {
                        throw Classifier.error("本地识别返回的画面特征无效。")
                    }
                    self.active = nil
                    job.finish(.success(result))
                } catch {
                    self.failed(view, error)
                }
            }
        }
    }
}
