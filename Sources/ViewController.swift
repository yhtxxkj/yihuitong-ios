import UIKit
import WebKit

/// 亿慧通 · iOS 外壳
/// 与安卓 MainActivity 对应：
/// - 自定义协议 app://www/ 加载内置页面（localStorage 持久化、无 file:// 限制）
/// - JS 桥 window.Android：smartQuery / selfTest / share / copy / callPhone
/// - 结果回调 window.onSmartResult({...})（payload 与安卓完全一致）
final class ViewController: UIViewController, WKScriptMessageHandler {

    private var webView: WKWebView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0x1E/255.0, green: 0x4F/255.0, blue: 0xB8/255.0, alpha: 1)

        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(SchemeHandler(), forURLScheme: "app")
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        /* 注入 window.Android 桥（与安卓 JsBridge 同名同方法，网页零改动） */
        let shim = """
        window.Android = {
          statusBarHeight: function(){ return 0; },
          smartQuery: function(no, forced){
            webkit.messageHandlers.android.postMessage({m:"smartQuery", no:String(no||""), forced:String(forced||"")});
          },
          selfTest: function(){ webkit.messageHandlers.android.postMessage({m:"selfTest"}); },
          submitOrder: function(url, payload){ webkit.messageHandlers.android.postMessage({m:"submitOrder", url:String(url||""), payload:String(payload||"")}); },
          httpReq: function(spec){ webkit.messageHandlers.android.postMessage({m:"httpReq", spec:String(spec||"{}")}); },
          share: function(t){ webkit.messageHandlers.android.postMessage({m:"share", text:String(t||"")}); },
          copy: function(t){ webkit.messageHandlers.android.postMessage({m:"copy", text:String(t||"")}); },
          callPhone: function(n){ webkit.messageHandlers.android.postMessage({m:"callPhone", num:String(n||"")}); }
        };
        """
        cfg.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController.add(self, name: "android")

        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        if let url = URL(string: "app://www/index.html") {
            webView.load(URLRequest(url: url))
        }
    }

    // MARK: - JS 桥

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "android", let body = message.body as? [String: Any],
              let m = body["m"] as? String else { return }
        let text = (body["text"] as? String) ?? ""
        switch m {
        case "smartQuery":
            let no = (body["no"] as? String) ?? ""
            let forced = (body["forced"] as? String) ?? ""
            QueryEngine.shared.smartQuery(no: no, forced: forced) { code, result, error in
                self.respond(json: ["code": code, "body": result ?? NSNull(),
                                    "error": error ?? NSNull()])
            }
        case "selfTest":
            QueryEngine.shared.smartQuery(no: "704001607140", forced: "") { _, result, error in
                let ok = result != nil
                let detail = ok
                    ? "通道正常（测试单号返回\(self.countTracks(result!))条轨迹）"
                    : (error ?? "无响应")
                self.respond(json: ["ok": ok, "detail": detail], window: "window.onSelfTest")
            }
        case "submitOrder":
            let url = (body["url"] as? String) ?? ""
            let payload = (body["payload"] as? String) ?? "{}"
            self.submitOrder(url: url, payload: payload)
        case "httpReq":
            self.httpReq(spec: (body["spec"] as? String) ?? "{}")
        case "share":
            let vc = UIActivityViewController(activityItems: [text], applicationActivities: nil)
            self.present(vc, animated: true)
        case "copy":
            UIPasteboard.general.string = text
        case "callPhone":
            if let url = URL(string: "tel://" + ((body["num"] as? String) ?? "")) {
                UIApplication.shared.open(url)
            }
        default:
            break
        }
    }

    /// 寄件下单：POST JSON 到本地服务器，回调 window.onOrderResult(...)
    private func submitOrder(url urlStr: String, payload: String) {
        guard let url = URL(string: urlStr), url.scheme?.hasPrefix("http") == true else {
            self.respond(json: ["ok": false, "body": NSNull(),
                                "error": "服务器地址无效，请在寄件页填写完整地址（http://...）"],
                         window: "window.onOrderResult")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload.data(using: .utf8)
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let e = err {
                self.respond(json: ["ok": false, "body": NSNull(),
                                    "error": "连接服务器失败：\(e.localizedDescription)"],
                             window: "window.onOrderResult")
                return
            }
            guard let data = data, let s = String(data: data, encoding: .utf8), !s.isEmpty else {
                self.respond(json: ["ok": false, "body": NSNull(), "error": "服务器无返回内容"],
                             window: "window.onOrderResult")
                return
            }
            self.respond(json: ["ok": true, "body": s, "error": NSNull()],
                         window: "window.onOrderResult")
        }.resume()
    }

    /// 通用HTTP请求桥（安能下单API）：spec = {cb, m, url, headers{}, body}
    /// 回调 window.<cb>({"ok":true,"body":..,"error":null})；readTimeout 200s 覆盖同步查价
    private func httpReq(spec specStr: String) {
        var cb = "onHttpResult", method = "GET", urlStr = "", bodyStr: String? = nil
        var headers: [String: String] = [:]
        if let d = specStr.data(using: .utf8),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            if let c = o["cb"] as? String, c.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) != nil { cb = c }
            if let m = o["m"] as? String { method = m.uppercased() }
            if let u = o["url"] as? String { urlStr = u }
            bodyStr = o["body"] as? String
            if let h = o["headers"] as? [String: String] { headers = h }
        }
        guard let url = URL(string: urlStr), url.scheme?.hasPrefix("http") == true else {
            self.respond(json: ["ok": false, "body": NSNull(), "error": "服务器地址无效（http://...）"],
                         window: "window." + cb)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = (method == "GET") ? "GET" : "POST"
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if method != "GET" { req.httpBody = (bodyStr ?? "{}").data(using: .utf8) }
        req.timeoutInterval = 200
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let e = err {
                self.respond(json: ["ok": false, "body": NSNull(),
                                    "error": "连接服务器失败：\(e.localizedDescription)"],
                             window: "window." + cb)
                return
            }
            guard let data = data, let s = String(data: data, encoding: .utf8), !s.isEmpty else {
                self.respond(json: ["ok": false, "body": NSNull(), "error": "服务器无返回内容"],
                             window: "window." + cb)
                return
            }
            self.respond(json: ["ok": true, "body": s, "error": NSNull()],
                         window: "window." + cb)
        }.resume()
    }

    private func countTracks(_ body: String) -> Int {
        var n = 0, i = body.startIndex
        while let r = body[i...].range(of: "\"context\":\"") {
            n += 1
            i = r.upperBound
        }
        return n
    }

    /// 回调前端：window.onSmartResult({"code":..,"body":字符串或null,"error":..或null})
    private func respond(json: [String: Any], window fn: String = "window.onSmartResult") {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: []),
              let s = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("\(fn)(\(s));", completionHandler: nil)
        }
    }
}

/// app://www/ → App 包内置资源（index.html / logos / leaflet 等）
final class SchemeHandler: NSObject, WKURLSchemeHandler {

    private let mimes: [String: String] = [
        "html": "text/html", "js": "application/javascript", "css": "text/css",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "svg": "image/svg+xml", "json": "application/json",
        "woff": "font/woff", "woff2": "font/woff2"
    ]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(NSError(domain: "yht", code: 400)); return
        }
        var rel = url.path
        if rel.hasPrefix("/") { rel.removeFirst() }
        if rel.isEmpty { rel = "index.html" }
        rel = rel.removingPercentEncoding ?? rel
        /* 防目录穿越 */
        if rel.contains("..") {
            task.didFailWithError(NSError(domain: "yht", code: 403)); return
        }

        let ns = rel as NSString
        let ext = ns.pathExtension
        /* 子目录资源（如 logos/jd.png）：先按末级文件名查（XcodeGen 组会把文件拍平进包根），
           查不到再按完整子目录路径查（文件夹引用方式打包） */
        let baseName = ns.lastPathComponent as String
        let resName = (baseName as NSString).deletingPathExtension
        let dir = ns.deletingLastPathComponent as String
        var fileURL = Bundle.main.url(forResource: resName,
                                      withExtension: ext.isEmpty ? nil : ext)
        if fileURL == nil && !dir.isEmpty {
            fileURL = Bundle.main.url(forResource: resName,
                                      withExtension: ext.isEmpty ? nil : ext,
                                      subdirectory: dir)
        }
        guard let fileURL = fileURL else {
            task.didFailWithError(NSError(domain: "yht", code: 404)); return
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            task.didFailWithError(NSError(domain: "yht", code: 500)); return
        }

        let resp = URLResponse(url: url, mimeType: mimes[ext.lowercased()] ?? "application/octet-stream",
                               expectedContentLength: data.count, textEncodingName: "utf-8")
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { }
}
