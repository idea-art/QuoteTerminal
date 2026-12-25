import Foundation
import CoreFoundation

/// AH 两地上市股基本面镜像回退。
///
/// stockanalysis.com 常只收录 AH 两地上市公司的主上市地（多为 A 股），
/// 例如 hk09980 东鹏饮料的 `/quote/hkg/9980/statistics/` 返回 404，
/// 而 sh605499 的 `/quote/sha/605499/statistics/` 正常提供 68 项字段。
///
/// 通用解法（不依赖硬编码表）：
/// 1. 腾讯行情 `qt.gtimg.cn` 取 H 股中文名（GB18030 解码）；
/// 2. smartbox 词表按中文名反查同名 A/H 对应代码；
/// 3. 调用方试抓另一上市地的 statistics 页，成功则仍以原代码保存，
///    并在 Snapshot.primary 记录镜像来源代码。
public enum AHMirror {

    private static let quoteEndpoint = "https://qt.gtimg.cn/q=%@"
    private static let searchEndpoint = "https://smartbox.gtimg.cn/s3/?t=all&q=%@"
    /// kCFStringEncodingGB_18030_2000 = 0x0632（GBK 超集，兼容腾讯行情与 smartbox）。
    private static let gbkEncoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x0632)))

    /// 从腾讯行情取中文名称；失败返回空串。
    public static func chineseName(for code: String) async -> String {
        let api = QuickQuote.tencentCode(for: code)
        guard let pct = api.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: String(format: quoteEndpoint, pct)) else { return "" }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return "" }
            let text = String(data: data, encoding: gbkEncoding)
                ?? String(decoding: data, as: UTF8.self)
            guard let a = text.firstIndex(of: "\""),
                  let b = text.lastIndex(of: "\""), a < b else { return "" }
            let parts = String(text[text.index(after: a)..<b])
                .split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            return parts.count > 1
                ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        } catch {
            return ""
        }
    }

    /// 按中文名反查同名 A/H 对应代码（不含自身）。
    public static func mirrorCandidates(for code: String) async -> [String] {
        let name = await chineseName(for: code)
        guard !name.isEmpty,
              let pct = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: String(format: searchEndpoint, pct)) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let raw = String(data: data, encoding: gbkEncoding)
                ?? String(decoding: data, as: UTF8.self)
            return parseCandidates(raw, for: code, name: name)
        } catch {
            return []
        }
    }

    /// 纯函数：从 smartbox `v_hint="..."` 文本中解析同名股票的另一上市地代码。
    /// 接受 GBK 原始中文或 `\uXXXX` 转义两种编码，便于离线单测。
    public static func parseCandidates(_ text: String, for code: String, name: String) -> [String] {
        guard let a = text.firstIndex(of: "\""),
              let b = text.lastIndex(of: "\""), a < b else { return [] }
        let body = String(text[text.index(after: a)..<b])
        let norm: (String) -> String = {
            $0.replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\t", with: "")
        }
        let target = norm(name)
        let plain = target.replacingOccurrences(of: "股份", with: "")
        let selfCode = code.lowercased()
        var out: [String] = []
        for seg in body.split(separator: "^", omittingEmptySubsequences: true) {
            let f = seg.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            // smartbox 类型为 GP / GP-A / GP-HK 等，均以 GP 开头。
            guard f.count >= 5, f[4].uppercased().hasPrefix("GP") else { continue }
            let mkt = f[0].trimmingCharacters(in: .whitespaces).lowercased()
            let num = f[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard mkt == "sh" || mkt == "sz" || mkt == "hk" else { continue }
            let full = mkt + num
            guard full != selfCode, !out.contains(full) else { continue }
            let nm = norm(SymbolSearch.decodeUnicodeEscapes(f[2]))
            guard nm == target
                    || (!plain.isEmpty && nm.replacingOccurrences(of: "股份", with: "") == plain)
            else { continue }
            out.append(full)
        }
        return out
    }
}
