import AppKit
import WebKit
import AVKit
import AVFoundation

@MainActor
final class Review: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    let target: SyncTarget
    private let state: ReviewData
    private let worker = DispatchQueue(label:"local.miaobox.review", qos:.userInitiated)
    private let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1190,height:780),
                                  styleMask:[.titled,.closable,.resizable,.miniaturizable], backing:.buffered, defer:false)
    private var playerWindow: NSWindow?
    private var player: AVPlayer?
    private var web: WKWebView?
    private let page = Bundle.main.url(forResource:"index", withExtension:"html", subdirectory:"Review")
    private(set) var writing = false
    var progress = "等待分析"

    init(_ target: SyncTarget) {
        self.target = target
        state = ReviewData(target)
        super.init()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width:780,height:560)
        window.title = "喵片库  ·  家庭镜头  ·  "+target.folder.lastPathComponent
        window.center()
        window.delegate = self
    }

    func show() {
        guard let page else { return }
        if web == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController.add(self, name:"family")
            let view = WKWebView(frame:window.contentView?.bounds ?? .zero, configuration:config)
            view.navigationDelegate = self
            web = view
            window.contentView = view
            view.loadFileURL(page, allowingReadAccessTo:page.deletingLastPathComponent())
        }
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !writing || sender !== window }
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        player?.pause()
        if closed === window {
            web?.configuration.userContentController.removeScriptMessageHandler(forName:"family")
            web = nil
            window.contentView = nil
            playerWindow?.close()
        }
    }
    func dismiss() { window.close() }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, url.isFileURL, url.standardizedFileURL == page?.standardizedFileURL
        else { return .cancel }
        return .allow
    }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if let page { view.loadFileURL(page, allowingReadAccessTo:page.deletingLastPathComponent()) }
    }

    private func preview(_ url: URL, _ message: Record) {
        guard let a = message["start"] as? Double, let b = message["end"] as? Double,
              a >= 0, b > a else { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
        playerWindow?.close()
        let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:820,height:530),
                             styleMask:[.titled,.closable,.resizable], backing:.buffered, defer:false)
        panel.isReleasedWhenClosed = false
        panel.title = String(format:"%.2f – %.2f 秒",a,b)
        panel.delegate = self
        let view = AVPlayerView()
        let item = AVPlayerItem(url:url)
        item.forwardPlaybackEndTime = CMTime(seconds:b, preferredTimescale:60000)
        let clip = AVPlayer(playerItem:item)
        player = clip
        view.player = clip
        panel.contentView = view
        playerWindow = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        clip.seek(to:CMTime(seconds:a, preferredTimescale:60000), toleranceBefore:.zero, toleranceAfter:.zero)
        clip.play()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = web, view === message.webView,
              let data = message.body as? Record, let token = data["token"] as? Int,
              let op = data["op"] as? String else { return }
        let mutating = op == "save" || op == "publish"
        if mutating { writing = true }
        let store = state
        worker.async {
            let response: Result<Any,Error> = Result {
                if op == "preview" || op == "reveal" { return try store.original(data) }
                return try store.request(data)
            }
            DispatchQueue.main.async {
                if mutating { self.writing = false }
                guard view === self.web else { return }
                var payload: Record = ["token":token,"progress":self.progress]
                switch response {
                case .failure(let error): payload["error"] = error.localizedDescription
                case .success(let value):
                    if let url = value as? URL {
                        if op == "preview" { self.preview(url,data) }
                        else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    } else {
                        payload["value"] = value
                        if op == "publish", let reply = value as? Record, let path = reply["folder"] as? String {
                            NSWorkspace.shared.open(URL(fileURLWithPath:path, isDirectory:true))
                        }
                    }
                }
                view.callAsyncJavaScript("window.familyReply(reply)", arguments:["reply":payload],
                                         in:nil, in:.page, completionHandler:nil)
            }
        }
    }
}
