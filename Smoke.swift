import AppKit
import WebKit
import Foundation

@main struct Smoke {
    @MainActor static var review: Review?
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline:.now()+180) { print("Timed out"); exit(2) }
        DispatchQueue.global().async {
            do {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
                let libraryID = try Catalog.prepare(root)
                let target = SyncTarget(folder:root,libraryID:libraryID,albumID:nil,albumTitle:"Test")
                var list = [Record]()
                for name in ["play.jpg","v9.mp4"] {
                    let src = URL(fileURLWithPath:"MiaoBox/assets/gallery/"+name)
                    let dest = "Originals/"+name
                    try FileManager.default.copyItem(at:src,to:root.appendingPathComponent(dest))
                    list.append(["name":name,"taken":1708600000123,"cats":[String](),"kind":name.hasSuffix(".jpg") ? "photo":"video","id":try contentHash(src),"original":dest])
                }
                var primary = try validatedIndex(root)
                primary["items"] = list
                try writeJSON(primary,to:root.appendingPathComponent("index.json"))
                print(try ShotScan().run(target,classifier:Classifier()){print($0)})
                let store = try FamilyStore(target)
                for row in list {
                    let timeline = try object(store.dataURL(row["id"] as! String))
                    print("timeline",timeline["duration"]!, (timeline["shots"] as! [Record]).count)
                }
                DispatchQueue.main.async {
                    let window = Review(target)
                    review = window
                    window.show()
                    DispatchQueue.main.asyncAfter(deadline:.now()+5) {
                        guard let view = NSApp.windows.compactMap({$0.contentView as? WKWebView}).first else {exit(3)}
                        let test = """
                        const pause=()=>new Promise(r=>setTimeout(r,1000));
                        const need=(s)=>{let n=document.querySelector(s); if(!n)throw Error(s+' missing '+document.body.innerText); return n;};
                        need('#setup[open]');
                        document.querySelectorAll('#profile input').forEach((n,i)=>n.value='Test'+i);
                        need('#profile button[type=submit]').click();
                        await pause();
                        need('article').click();
                        need('#catChoice button').click();
                        need('#accept').click();
                        await pause();
                        need('[data-tab=yes]').click();
                        await pause();
                        if(need('#notice').innerText)throw Error('Desktop: '+need('#notice').innerText);
                        return need('article').innerText;
                        """
                        view.callAsyncJavaScript(test,arguments:[:],in:nil,in:.page) { reply in
                            switch reply {
                            case .success(let result): print("Verified",result as Any); exit(0)
                            case .failure(let error): print((error as NSError).userInfo); exit(4)
                            }
                        }
                    }
                }
            } catch { print("Smoke failure",error); exit(1) }
        }
        app.run()
    }
}
