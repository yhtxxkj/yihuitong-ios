import Foundation

/// 亿慧通 · iOS 版查询引擎
/// 逐行对应安卓版 MainActivity.java 的 uapiQuery 逻辑：
/// 单通道 UAPI（uapis.cn）本地直连，只转发真实返回，绝不伪造数据。
final class QueryEngine {

    static let shared = QueryEngine()

    private let uapiKey = "uapi-vb6w95m_g_5uDlpfeGSBflpcGcO3Z2ZDugjoMfIq"

    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// UAPI 承运商中文名 → 内部编码
    private let name2code: [(String, String)] = [
        ("京东", "jd"), ("顺丰", "shunfeng"), ("中通", "zhongtong"), ("圆通", "yuantong"),
        ("申通", "shentong"), ("韵达", "yunda"), ("邮政", "youzhengguonei"), ("EMS", "ems"),
        ("德邦", "debangkuaidi"), ("极兔", "jtexpress"), ("安能", "annengwuliu"),
        ("百世", "huitongkuaidi"), ("天天", "tiantian"), ("宅急送", "zjs")
    ]

    /// 智能查询。
    /// done(com, resultJSON, error)：成功 resultJSON 非 nil；失败 error 非 nil。
    func smartQuery(no: String, forced: String, done: @escaping (String, String?, String?) -> Void) {
        let forced = forced.trimmingCharacters(in: .whitespacesAndNewlines)
        var comps = URLComponents(string: "https://uapis.cn/api/v1/misc/tracking/query")!
        var items = [URLQueryItem(name: "tracking_number", value: no)]
        if !forced.isEmpty { items.append(URLQueryItem(name: "carrier_code", value: forced)) }
        comps.queryItems = items

        var req = URLRequest(url: comps.url!, timeoutInterval: 20)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(uapiKey, forHTTPHeaderField: "X-API-Key")
        req.setValue("Bearer " + uapiKey, forHTTPHeaderField: "Authorization")

        URLSession.shared.dataTask(with: req) { data, resp, err in
            guard let http = resp as? HTTPURLResponse else {
                done("", nil, "网络异常或通道无响应，请检查手机网络后重试")
                return
            }
            guard http.statusCode == 200, let data = data,
                  let body = String(data: data, encoding: .utf8) else {
                done("", nil, "通道响应异常（HTTP \(http.statusCode)），请稍后重试")
                return
            }
            // 整体兜底：任何解析异常都必须回传错误，绝不让页面转圈
            do {
                try self.parse(body: body, no: no, forced: forced, done: done)
            } catch {
                done("", nil, "引擎异常：\(error.localizedDescription)")
            }
        }.resume()
    }

    // MARK: - 解析（与安卓版逐行对应）

    private func parse(body: String, no: String, forced: String,
                       done: @escaping (String, String?, String?) -> Void) throws {
        /* 失败响应：{"code":"NO_TRACKING_DATA","message":"暂无物流信息..."} */
        guard body.contains("\"tracks\":[{") else {
            var msg = extractJsonString(body, "message") ?? ""
            if msg.isEmpty { msg = "官方通道暂无此单号的物流数据" }
            done("", nil, msg)
            return
        }

        let carrierName = extractJsonString(body, "carrier_name") ?? ""
        let nu = { () -> String in
            let v = extractJsonString(body, "tracking_number") ?? ""
            return v.isEmpty ? no : v
        }()

        var com = nameToCode(carrierName)
        if com.isEmpty { com = forced }

        /* 提取轨迹节点：逐个 {} 对象整体解析，兼容字段顺序任意/字段名变体 */
        guard let tracksRange = body.range(of: "\"tracks\":[") else {
            done(com, nil, "官方通道返回的轨迹为空，该单号可能尚未揽收")
            return
        }
        let arr = Array(body[tracksRange.upperBound...].utf16)
        var data = ""
        var latestCtx = ""
        var anySigned = false
        var pos = 0
        var first = true
        var nodeCount = 0

        while true {
            guard let ob = indexOf(arr: arr, char: 0x7B /* { */, from: pos) else { break }
            guard let obEnd = indexOf(arr: arr, char: 0x7D /* } */, from: ob) else { break }
            let node = String(decoding: arr[ob...(obEnd)], as: UTF16.self)
            pos = obEnd + 1

            let rawCtx = extractStr(node, "context") ?? ""
            if rawCtx.isEmpty { continue }
            if latestCtx.isEmpty { latestCtx = rawCtx }
            if rawCtx.contains("签收") { anySigned = true }
            var rawTime = extractStr(node, "ftime") ?? ""
            if rawTime.isEmpty { rawTime = extractStr(node, "time") ?? "" }
            if rawTime.isEmpty { rawTime = extractStr(node, "acceptTime") ?? "" }
            if !first { data += "," }
            first = false
            data += "{\"context\":\"\(rawCtx)\",\"time\":\"\(rawTime)\",\"ftime\":\"\(rawTime)\",\"location\":\"\"}"
            nodeCount += 1
        }
        if nodeCount == 0 {
            done(com, nil, "官方通道返回的轨迹为空，该单号可能尚未揽收")
            return
        }

        /* 状态判定：以轨迹关键词为准，接口状态码仅作参考。
         * 安能等快运公司的 "delivered" 实为"运单完结"而非"包裹签收"。 */
        let lc = latestCtx
        let state: String
        if anySigned { state = "3" }
        else if lc.contains("派送") || lc.contains("派件") || lc.contains("投递") || lc.contains("配送") { state = "2" }
        else if lc.contains("已揽收") || lc.contains("已揽件") || lc.contains("已收取") || lc.contains("已取件") { state = "0" }
        else { state = "1" }

        let result = "{\"message\":\"ok\",\"nu\":\"\(jsonEsc(nu))\",\"com\":\"\(com)\","
            + "\"state\":\"\(state)\",\"ischeck\":\"\(state == "3" ? "1" : "0")\","
            + "\"status\":\"200\",\"data\":[\(data)],\"source\":\"UAPI\"}"
        done(com, result, nil)
    }

    // MARK: - 工具（UTF-16 扫描，行为与安卓版一致）

    private func indexOf(arr: [UInt16], char: UInt16, from: Int) -> Int? {
        guard from >= 0 && from < arr.count else { return nil }
        for i in from..<arr.count where arr[i] == char { return i }
        return nil
    }

    /// 从 JSON 文本提取 "key":"value" 的 value（保留原始转义）
    private func extractJsonString(_ json: String, _ key: String) -> String? {
        guard let i = json.range(of: "\"\(key)\":\"") else { return nil }
        let arr = Array(json.utf16)
        let s = json.distance(from: json.startIndex, to: i.upperBound)
        guard let (_, e) = scanString(arr, from: s) else { return nil }
        return String(decoding: arr[s..<e], as: UTF16.self)
    }

    /// 从 JSON 对象片段提取字符串字段：兼容 "key":"v" 与 "key": "v"
    private func extractStr(_ node: String, _ key: String) -> String? {
        for pat in ["\"\(key)\":\"", "\"\(key)\": \""] {
            guard let r = node.range(of: pat) else { continue }
            let arr = Array(node.utf16)
            let s = node.distance(from: node.startIndex, to: r.upperBound)
            guard let (_, e) = scanString(arr, from: s) else { continue }
            return String(decoding: arr[s..<min(e, arr.count)], as: UTF16.self)
        }
        return nil
    }

    /// 从 from 起扫描 JSON 字符串值，返回结束位置（不处理首尾引号，转义成对跳过）
    private func scanString(_ arr: [UInt16], from: Int) -> (Int, Int)? {
        var e = from
        while e < arr.count {
            let c = arr[e]
            if c == 0x5C /* \ */ { e += 2; continue }
            if c == 0x22 /* " */ { break }
            e += 1
        }
        if e > arr.count { return nil }
        return (from, e)
    }

    private func nameToCode(_ name: String) -> String {
        for (kw, code) in name2code where name.contains(kw) { return code }
        return ""
    }

    private func jsonEsc(_ raw: String) -> String {
        var sb = ""
        for ch in raw.unicodeScalars {
            if ch.value == 0x22 || ch.value == 0x5C {
                sb.append("\\")
                sb.unicodeScalars.append(ch)
            } else if ch.value < 0x20 {
                sb += String(format: "\\u%04x", ch.value)
            } else {
                sb.unicodeScalars.append(ch)
            }
        }
        return sb
    }
}
