import Foundation

/// 自选股标准 XML 导入/导出（UTF-8、XML 1.0 声明、实体转义、XMLParser 解析）。
///
/// 导出格式示例：
/// ```xml
/// <?xml version="1.0" encoding="UTF-8"?>
/// <QuoteTerminal version="1.0" exportedAt="2026-12-25T13:45:00+08:00">
///   <Watchlist count="2">
///     <Stock>
///       <Code>hk00700</Code>
///       <Name>腾讯控股</Name>
///       <Market>HK</Market>
///     </Stock>
///   </Watchlist>
/// </QuoteTerminal>
/// ```
/// 导入除上述子元素形式外，也兼容 `<Stock code="..." name="..." market="..."/>`
/// 属性形式与 `<watchlist>/<item>` 等常见变体，便于与其它工具交换。
public enum WatchlistXML {
    public static let formatVersion = "1.0"

    public struct Document: Equatable {
        public let version: String?
        public let exportedAt: String?
        public let items: [WatchItem]
    }

    public enum ParseError: LocalizedError {
        case invalidXML(String)
        case unsupportedFormat

        public var errorDescription: String? {
            switch self {
            case .invalidXML(let msg): return L10n.t("XML 解析失败：%@", String(describing: (msg)))
            case .unsupportedFormat: return L10n.t("不是有效的 QuoteTerminal 自选股 XML 文件")
            }
        }
    }

    // MARK: - 导出

    public static func string(from items: [WatchItem], exportedAt: Date = Date()) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        let stamp = fmt.string(from: exportedAt)
        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<QuoteTerminal version=\"\(escape(formatVersion))\" exportedAt=\"\(escape(stamp))\">")
        lines.append("  <Watchlist count=\"\(items.count)\">")
        for item in items {
            lines.append("    <Stock>")
            lines.append("      <Code>\(escape(item.code))</Code>")
            lines.append("      <Name>\(escape(item.name))</Name>")
            lines.append("      <Market>\(escape(item.market))</Market>")
            lines.append("    </Stock>")
        }
        lines.append("  </Watchlist>")
        lines.append("</QuoteTerminal>")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func data(from items: [WatchItem], exportedAt: Date = Date()) -> Data {
        Data(string(from: items, exportedAt: exportedAt).utf8)
    }

    /// 写出到指定 URL（原子写，不覆盖半截文件）。
    public static func write(items: [WatchItem], to url: URL) throws {
        try data(from: items).write(to: url, options: .atomic)
    }

    // MARK: - 导入

    public static func parse(data: Data) throws -> Document {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        // 不解析外部实体，避免 XXE；只处理本地自选股清单。
        parser.delegate = delegate
        guard parser.parse() else {
            throw ParseError.invalidXML(parser.parserError?.localizedDescription ?? L10n.t("未知错误"))
        }
        guard delegate.foundRoot else { throw ParseError.unsupportedFormat }
        return Document(version: delegate.version,
                        exportedAt: delegate.exportedAt,
                        items: delegate.items)
    }

    public static func parse(string: String) throws -> Document {
        try parse(data: Data(string.utf8))
    }

    private static func escape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
           .replacingOccurrences(of: "<", with: "&lt;")
           .replacingOccurrences(of: ">", with: "&gt;")
           .replacingOccurrences(of: "\"", with: "&quot;")
           .replacingOccurrences(of: "'", with: "&apos;")
    }

    // MARK: - XMLParser delegate

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var foundRoot = false
        var version: String?
        var exportedAt: String?
        var items: [WatchItem] = []

        private var currentStock: (code: String?, name: String?, market: String?)?
        private var currentElement: String?
        private var textBuffer = ""

        func parser(_ parser: XMLParser,
                    didStartElement elementName: String,
                    namespaceURI: String?,
                    qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let tag = elementName.lowercased()
            switch tag {
            case "quoteterminal":
                foundRoot = true
                version = attributeDict["version"] ?? attributeDict["Version"]
                exportedAt = attributeDict["exportedAt"] ?? attributeDict["exportedat"]
            case "watchlist":
                // 兼容以 <watchlist> 作为根元素的简写文件
                if !foundRoot { foundRoot = true }
            case "stock", "item", "security":
                let lowerAttrs = Dictionary(uniqueKeysWithValues: attributeDict.map {
                    ($0.key.lowercased(), $0.value)
                })
                currentStock = (lowerAttrs["code"], lowerAttrs["name"], lowerAttrs["market"])
            case "code", "symbol":
                if currentStock != nil { currentElement = tag; textBuffer = "" }
            case "name":
                if currentStock != nil { currentElement = tag; textBuffer = "" }
            case "market":
                if currentStock != nil { currentElement = tag; textBuffer = "" }
            case "exportedat":
                currentElement = tag; textBuffer = ""
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard currentElement != nil else { return }
            textBuffer += string
        }

        func parser(_ parser: XMLParser,
                    didEndElement elementName: String,
                    namespaceURI: String?,
                    qualifiedName qName: String?) {
            let tag = elementName.lowercased()
            let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            switch tag {
            case "code", "symbol":
                if currentStock != nil, currentElement == tag, !value.isEmpty {
                    currentStock?.code = value
                }
            case "name":
                if currentStock != nil, currentElement == tag, !value.isEmpty {
                    currentStock?.name = value
                }
            case "market":
                if currentStock != nil, currentElement == tag, !value.isEmpty {
                    currentStock?.market = value
                }
            case "exportedat":
                if currentElement == tag, !value.isEmpty { exportedAt = value }
            case "stock", "item", "security":
                if let s = currentStock, let code = s.code?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !code.isEmpty {
                    let norm = SymbolSearch.normalize(code)
                    if CliLocalExecutor.isPlausibleCode(norm) {
                        items.append(WatchItem(code: norm,
                                               name: (s.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                               market: (s.market ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
                    }
                }
                currentStock = nil
            default:
                break
            }
            if currentElement == tag { currentElement = nil; textBuffer = "" }
        }
    }
}
