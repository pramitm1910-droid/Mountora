// Parse one canonical DAV request in a disposable process. The parent enforces
// the wall clock deadline and accepts only the bounded element-name projection.
import Foundation
import Darwin

private final class RequestElements: NSObject, XMLParserDelegate {
    private(set) var rows: [[String]] = []
    private(set) var refused = false
    private var depth = 0
    private var namespaceCount = 0
    private var nameBytes = 0
    private var prefixDepths = ["xml": 1]

    private func refuse(_ parser: XMLParser) {
        refused = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        namespaceCount += 1
        if namespaceCount > 32 { refuse(parser) }
        prefixDepths[prefix, default: 0] += 1
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        prefixDepths[prefix, default: 0] -= 1
    }

    private func hasBoundPrefix(_ qualifiedName: String) -> Bool {
        guard let separator = qualifiedName.firstIndex(of: ":") else { return true }
        let prefix = String(qualifiedName[..<separator])
        return !prefix.isEmpty && prefixDepths[prefix, default: 0] > 0
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let uri = namespaceURI ?? ""
        nameBytes += elementName.utf8.count + uri.utf8.count
        // Foundation can report unbound prefixes as successful parses.
        guard depth < 24, rows.count < 256, attributes.count <= 32, nameBytes <= 131_072,
              hasBoundPrefix(qualifiedName ?? elementName), attributes.keys.allSatisfy(hasBoundPrefix) else {
            refuse(parser)
            return
        }
        rows.append([String(depth), uri, elementName])
        depth += 1
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }
}

@main private enum DAVRequestXML {
    static func main() {
        let limit = 65_536 // Canonical UTF-8 may be longer than its UTF-16 wire form.
        do {
            var data = Data()
            while let block = try FileHandle.standardInput.read(upToCount: min(4096, limit + 1 - data.count)),
                  !block.isEmpty {
                data.append(block)
                if data.count > limit { exit(2) }
            }
            guard let text = String(data: data, encoding: .utf8),
                  !text.contains("\u{0}"), !text.uppercased().contains("<!DOCTYPE"),
                  !text.uppercased().contains("<!ENTITY") else { exit(2) }
            let delegate = RequestElements()
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.shouldReportNamespacePrefixes = true
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = delegate
            guard parser.parse(), parser.parserError == nil, !delegate.refused, !delegate.rows.isEmpty else { exit(2) }
            let reply = try JSONEncoder().encode(delegate.rows)
            guard reply.count <= 1_048_576 else { exit(2) }
            try FileHandle.standardOutput.write(contentsOf: reply)
        } catch {
            exit(2)
        }
    }
}
