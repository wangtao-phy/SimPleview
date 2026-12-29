import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// 逐个读取 DAV:response，只使用成功的 propstat，避免把缺失属性误当成目录信息。
final class WebDAVListing: NSObject, XMLParserDelegate {
    struct Item {
        var href = ""
        var name: String?
        var contentType: String?
        var entityTag: String?
        var syncToken: String?
        var isDirectory: Bool?
        var status: Int?
        var hasProperties = false
    }

    struct Response {
        let items: [Item]
        let syncToken: String?
        let hasIncompleteItems: Bool
    }

    private var items: [Item] = []
    private var syncToken: String?
    private var hasIncompleteItems = false
    private var stack: [String] = []
    private var item = Item()
    private var properties = Item()
    private var propertyStatus = 0
    private var text = ""
    private var isMultiStatus = false

    static func parse(_ data: Data) throws -> [Item] {
        try parseResponse(data).items
    }

    static func parseResponse(_ data: Data) throws -> Response {
        let delegate = WebDAVListing()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), delegate.isMultiStatus else { throw WebDAVFailure.response }
        return Response(items: delegate.items, syncToken: delegate.syncToken,
                        hasIncompleteItems: delegate.hasIncompleteItems)
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let name = namespaceURI == "DAV:" || namespaceURI == nil || namespaceURI == "" ? element : ""
        stack.append(name)
        guard stack.count <= 32 else { parser.abortParsing(); return }
        text = ""
        switch stack {
        case ["multistatus"]: isMultiStatus = true
        case ["multistatus", "response"]: item = Item()
        case ["multistatus", "response", "propstat"]:
            properties = Item()
            propertyStatus = 0
        case ["multistatus", "response", "propstat", "prop", "resourcetype"]:
            properties.isDirectory = false
        case ["multistatus", "response", "propstat", "prop", "resourcetype", "collection"]:
            properties.isDirectory = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        switch stack.last {
        case "href", "displayname", "getcontenttype", "getetag", "sync-token", "status": break
        default: return
        }
        guard text.utf8.count + string.utf8.count <= 16_384 else { parser.abortParsing(); return }
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if let string = String(data: data, encoding: .utf8) {
            self.parser(parser, foundCharacters: string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        switch stack {
        case ["multistatus", "sync-token"]:
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { syncToken = token }
        case ["multistatus", "response", "href"]:
            item.href = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case ["multistatus", "response", "propstat", "prop", "displayname"]:
            if !text.isEmpty { properties.name = text }
        case ["multistatus", "response", "propstat", "prop", "getcontenttype"]:
            if !text.isEmpty { properties.contentType = text }
        case ["multistatus", "response", "propstat", "prop", "getetag"]:
            properties.entityTag = text
        case ["multistatus", "response", "propstat", "prop", "sync-token"]:
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { properties.syncToken = token }
        case ["multistatus", "response", "status"]:
            item.status = statusCode
        case ["multistatus", "response", "propstat", "status"]:
            propertyStatus = statusCode ?? 0
        case ["multistatus", "response", "propstat"] where (200..<300).contains(propertyStatus):
            item.name = properties.name ?? item.name
            item.contentType = properties.contentType ?? item.contentType
            item.entityTag = properties.entityTag ?? item.entityTag
            item.syncToken = properties.syncToken ?? item.syncToken
            item.isDirectory = properties.isDirectory ?? item.isDirectory
            item.hasProperties = true
        case ["multistatus", "response"]:
            if !item.href.isEmpty, item.hasProperties || item.status != nil { items.append(item) }
            else { hasIncompleteItems = true }
        default: break
        }
        stack.removeLast()
        text = ""
    }

    private var statusCode: Int? {
        text.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }
}
