import AppKit
import ServiceManagement

@main
struct MiaoSyncMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = MenuController()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class MenuController: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let worker = DispatchQueue(label: "local.miaobox.photos.scan", qos: .utility)
    private let classifier = Classifier()
    private let shotWorker = DispatchQueue(label:"local.miaobox.shots", qos:.utility)
    private let shotClassifier = Classifier()
    private var shotTask: ShotScan?
    private var shotTimer: Timer?
    private var shotStatus = "等待镜头分析"
    private var review: Review?
    private let defaults = UserDefaults.standard
    private var target: SyncTarget?
    private var operation: Scan?
    private var next: Timer?
    private var quitting = false
    private var configuring = false
    private var headline = "请选择素材库"
    private var explanation = ""
    private var paused: Bool {
        get { defaults.bool(forKey:"paused") }
        set { defaults.set(newValue, forKey:"paused") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let data = defaults.data(forKey:"target") {
            target = try? JSONDecoder().decode(SyncTarget.self, from:data)
        }
        refresh()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector:#selector(woke(_:)),
            name:NSWorkspace.didWakeNotification, object:nil)
        if target == nil { configure() }
        else if paused { update("已暂停") }
        else { check() }
        if target != nil && !defaults.bool(forKey:"seenReview2") { showReview() }
        shotTimer = Timer.scheduledTimer(timeInterval:60, target:self, selector:#selector(analyzeLibrary),
                                         userInfo:nil, repeats:true)
        analyzeLibrary()
    }

    @objc private func showReview() {
        guard let dest = target else { return }
        if review == nil { review = Review(dest) }
        review?.progress = shotStatus
        review?.show()
        defaults.set(true,forKey:"seenReview2")
        analyzeLibrary()
    }

    @objc private func analyzeLibrary() {
        guard let dest = target, !paused, !quitting, !configuring, shotTask == nil else { return }
        let job = ShotScan()
        shotTask = job
        let model = shotClassifier
        shotWorker.async {
            let result: String
            do {
                result = try job.run(dest,classifier:model) { text in
                    DispatchQueue.main.async {
                        if self.shotTask === job && !job.stopped {
                            self.shotStatus = text
                            self.review?.progress = text
                            self.item.button?.toolTip = self.headline+" · "+text
                        }
                    }
                }
            } catch { result = "镜头分析中断 · "+error.localizedDescription }
            DispatchQueue.main.async {
                self.shotTask = nil
                self.shotStatus = job.stopped ? "镜头分析已暂停" : result
                self.review?.progress = self.shotStatus
                self.refresh()
                self.finishQuit()
                if job.stopped && !self.paused { self.analyzeLibrary() }
            }
        }
    }

    private func finishQuit() {
        if quitting && operation == nil && shotTask == nil { NSApp.reply(toApplicationShouldTerminate:true) }
    }

    @objc private func woke(_ notification: Notification) { check() }
    private func update(_ text: String) { headline = text; refresh() }
    private func refresh() {
        let icon = (paused && target != nil) ? "pause.circle" : "pawprint.fill"
        item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription:"喵片库同步")
        item.button?.title = " 喵片库"
        item.button?.toolTip = headline
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ label: String, _ action: Selector? = nil, _ enabled: Bool = true) {
            let entry = NSMenuItem(title:label, action:action, keyEquivalent:"")
            entry.target = self
            entry.isEnabled = enabled && action != nil
            menu.addItem(entry)
        }
        let ready = target != nil && !configuring
        add("家庭镜头与桌面归类…", #selector(showReview), ready)
        add(shotStatus)
        menu.addItem(.separator())
        add(headline)
        if let target {
            add("来源 · "+target.albumTitle)
            add("位置 · "+target.folder.lastPathComponent)
        }
        add("查看同步详情…", #selector(showInfo))
        menu.addItem(.separator())
        add("立即检查", #selector(check), ready && operation == nil && !paused)
        add(paused ? "继续同步" : "暂停同步", #selector(togglePause), ready && !(paused && operation != nil))
        add("选择素材库与相簿…", #selector(configure), operation == nil && !configuring)
        add("在访达中显示素材库", #selector(reveal), ready)
        menu.addItem(.separator())
        let login = SMAppService.mainApp.status
        let label = login == .enabled ? "取消登录时打开" :
            (login == .requiresApproval ? "系统设置中允许登录时打开…" : "登录时自动打开")
        add(label, #selector(toggleLogin))
        add("退出喵片库同步", #selector(quit))
        item.menu = menu
    }

    private func notify(_ title: String, _ content: String) {
        NSApp.activate(ignoringOtherApps:true)
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = content
        panel.addButton(withTitle:"知道了")
        panel.runModal()
    }
    @objc private func showInfo() {
        let whereTo = target.map { "\n\n来源　"+$0.albumTitle+"\n素材库　"+$0.folder.path } ?? ""
        notify(headline, shotStatus+"\n"+explanation+whereTo+"\n\n助手在运行时每 5 分钟检查一次，睡眠唤醒后补查。视频初筛取三帧，入库后约每秒分析一次，每条最多 600 帧。打开「家庭镜头」核对猫名、动作和时间。停止同步不会删除原片。")
    }
    @objc private func reveal() {
        if let target { NSWorkspace.shared.activateFileViewerSelecting([target.folder]) }
    }
    @objc private func toggleLogin() {
        let login = SMAppService.mainApp
        do {
            if login.status == .enabled { try login.unregister() }
            else if login.status != .requiresApproval { try login.register() }
            if login.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            notify("请在系统设置中管理登录项", "前往「通用 → 登录项」，手动添加或移除「喵片库同步」。\n"+error.localizedDescription)
        }
        refresh()
    }

    @objc private func configure() {
        guard !configuring, operation == nil else { return }
        guard review?.writing != true else { notify("正在保存镜头","请稍后再选择素材库。"); return }
        configuring = true
        next?.invalidate()
        update("正在选择素材库")
        NSApp.activate(ignoringOtherApps:true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择素材库"
        panel.message = "请选择已有的喵片库，或在本机或移动硬盘上新建空文件夹。请勿选择系统照片图库或程序文件夹。"
        if let target { panel.directoryURL = target.folder }
        guard panel.runModal() == .OK, let url = panel.url else {
            finishedSetup(); return
        }
        let folder = url.standardizedFileURL.resolvingSymlinksInPath()
        if folder.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }) {
            notify("无法使用系统照片图库目录", "请在图库外单独新建文件夹。")
            finishedSetup(); return
        }
        update("正在请求照片权限")
        worker.async {
            do {
                try PhotoSource.authorize()
                let albums = PhotoSource.albums()
                DispatchQueue.main.async { self.confirm(folder, albums) }
            } catch {
                DispatchQueue.main.async {
                    self.notify("没有取得照片访问权限", error.localizedDescription)
                    self.finishedSetup()
                }
            }
        }
    }

    private func confirm(_ folder: URL, _ albums: [(String,String)]) {
        let panel = NSAlert()
        NSApp.activate(ignoringOtherApps:true)
        panel.messageText = "自动归档猫咪照片和视频"
        panel.informativeText = """
        选择要检查的来源。首次从新到旧检查已有项目，以后检查新增项。隐藏的素材会跳过。

        识别在 Mac 上进行。视频抽帧可能需要系统从 iCloud 下载视频。仅将识别为含猫的原片复制到所选位置，不修改苹果「照片」。整个图库首次检查可能较久，请留意流量与磁盘空间。

        保存到　\(folder.path)
        """
        let picker = NSPopUpButton(frame:NSRect(x:0,y:0,width:320,height:28), pullsDown:false)
        picker.addItem(withTitle:"全部可见照片和视频")
        for (offset, album) in albums.enumerated() {
            picker.addItem(withTitle:"相簿 \(offset + 1) · "+album.1)
            if album.0 == target?.albumID { picker.selectItem(at:offset+1) }
        }
        panel.accessoryView = picker
        panel.addButton(withTitle:"开始同步")
        panel.addButton(withTitle:"取消")
        guard panel.runModal() == .alertFirstButtonReturn else { finishedSetup(); return }
        let choice = picker.indexOfSelectedItem
        let album = choice > 0 ? albums[choice-1] : nil
        do {
            let id = try Catalog.prepare(folder)
            let dest = SyncTarget(folder:folder,libraryID:id,albumID:album?.0,
                                  albumTitle:album?.1 ?? "全部可见照片和视频")
            defaults.set(try JSONEncoder().encode(dest), forKey:"target")
            paused = false
            review?.dismiss()
            review = nil
            shotTask?.cancel()
            target = dest
            explanation = ""
            configuring = false
            showReview()
            check()
        } catch {
            notify("无法建立或读取素材库",error.localizedDescription)
            finishedSetup()
        }
    }

    private func finishedSetup() {
        configuring = false
        update(target == nil ? "尚未启用同步" : paused ? "已暂停" : "等待下次检查")
        schedule()
    }
    private func schedule() {
        next?.invalidate()
        guard target != nil && !paused && !quitting && !configuring else { return }
        next = Timer.scheduledTimer(timeInterval:300, target:self, selector:#selector(timerFired(_:)),
                                    userInfo:nil, repeats:false)
    }
    @objc private func timerFired(_ timer: Timer) { check() }
    @objc private func check() {
        guard let dest = target, !paused, !quitting, !configuring, operation == nil else { return }
        next?.invalidate()
        let job = Scan()
        operation = job
        update("正在检查照片与视频…")
        let model = classifier
        worker.async {
            let result: Result<SyncStats, Error> = Result {
                try job.run(target:dest, classifier:model) { text in
                    DispatchQueue.main.async {
                        if self.operation === job && !job.stopped { self.update(text) }
                    }
                }
            }
            DispatchQueue.main.async {
                self.operation = nil
                if self.quitting { self.finishQuit(); return }
                self.analyzeLibrary()
                if self.paused { self.update("已暂停"); return }
                switch result {
                case .success(let stats):
                    self.explanation = "本轮"+stats.summary+"\n疑似但未收录 \(stats.uncertain) 项"
                    if let error = stats.error { self.explanation += "\n上次出错　"+error }
                    let time = DateFormatter.localizedString(from:Date(),dateStyle:.none,timeStyle:.short)
                    self.update(stats.failed == 0 ? time+" 已检查 · 新增 \(stats.imported) 个文件" :
                                "\(stats.failed) 项将在下次重试")
                case .failure(let error):
                    self.explanation = error.localizedDescription+"\n请检查照片权限、iCloud 网络与磁盘是否已连接。"
                    self.update("检查未完成 · 稍后重试")
                }
                self.schedule()
            }
        }
    }

    private func setStatus(_ state:String) {
        guard let dest = target else { return }
        worker.async {
            if let store = try? Catalog(root:dest.folder, id:dest.libraryID) {
                try? store.status(state, SyncStats())
            }
        }
    }
    @objc private func togglePause() {
        paused.toggle()
        if paused {
            shotTask?.cancel()
            shotStatus = "镜头分析已暂停"
            review?.progress = shotStatus
            next?.invalidate()
            if let job = operation { job.cancel(); update("正在暂停…") }
            else { setStatus("paused"); update("已暂停") }
        } else { check(); analyzeLibrary() }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if review?.writing == true { notify("正在保存镜头","请在保存完成后退出。"); return .terminateCancel }
        guard operation != nil || shotTask != nil else { return .terminateNow }
        quitting = true
        operation?.cancel()
        shotTask?.cancel()
        return .terminateLater
    }
}
