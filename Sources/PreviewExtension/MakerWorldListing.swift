import Foundation

struct MakerWorldListing: Sendable {
    let url: URL
    fileprivate static let urlFields: Set<String> = [
        "origin", "source", "sourceurl", "url", "modelurl", "makerworldurl", "description",
    ]

    static func read(from archive: ThreeMFArchive, cancellation: ParseCancellation?) -> MakerWorldListing? {
        guard let data = try? ThreeMFMeshParser.rootModelPrefix(from: archive, cancellation: cancellation),
              ThreeMFMeshParser.isSafeXMLForFoundationParser(data) else { return nil }
        let reader = ListingMetadataReader(cancellation: cancellation)
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
        return cancellation?.isCancelled == true ? nil : reader.listing
    }

    init?(metadata: ThreeMFMetadata) {
        var ids = Set<Int64>()
        for (key, value) in metadata.other where Self.urlFields.contains(key.lowercased()) {
            if let id = Self.listingID(value) {
                ids.insert(id)
            }
        }
        // DesignModelId and DesignProfileId are not public listing numbers.
        if metadata.other["Origin"]?.lowercased() == "makerworld",
           let design = metadata.other["DesignId"], let id = Self.publicID(design)
        {
            ids.insert(id)
        }
        guard ids.count == 1, let id = ids.first,
              let url = URL(string: "https://makerworld.com/en/models/\(id)") else { return nil }
        self.url = url
    }

    private static func publicID(_ text: String) -> Int64? {
        guard text.utf8.allSatisfy({ (48 ... 57).contains($0) }), let id = Int64(text), id > 0 else { return nil }
        return id
    }

    private static func listingID(_ text: String) -> Int64? {
        // A description may advertise other designs. Only accept a complete listing URL.
        guard let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https",
              let host = parts.percentEncodedHost?.lowercased(),
              host == "makerworld.com" || host == "www.makerworld.com",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let match = parts.percentEncodedPath.wholeMatch(
                  of: #//(?:[a-zA-Z]{2}(?:-[a-zA-Z]{2})?/)?models/([0-9]+)(?:-[^/]+)?/?/#
              ) else { return nil }
        return publicID(String(match.1))
    }
}

/// Only a complete model header is authoritative. A prefix cut off before
/// <resources> may still contain a partial ID or omit a conflicting source.
private final class ListingMetadataReader: NSObject, XMLParserDelegate {
    private let cancellation: ParseCancellation?
    private var namespace: String?
    private var depth = 0
    private var fields = [String: String]()
    private var field: String?
    private var text = ""
    private var count = 0
    private(set) var listing: MakerWorldListing?

    init(cancellation: ParseCancellation?) {
        self.cancellation = cancellation
    }

    func parser(
        _ parser: XMLParser,
        didStartElement name: String,
        namespaceURI uri: String?,
        qualifiedName _: String?,
        attributes: [String: String]
    ) {
        guard cancellation?.isCancelled != true else { return parser.abortParsing() }
        depth += 1
        switch (depth, name) {
        case (1, "model"):
            namespace = uri
        case (2, "metadata") where uri == namespace:
            count += 1
            guard count <= ThreeMFMeshParser.maxMetadataOtherEntries else { return parser.abortParsing() }
            guard let key = attributes["name"], key.utf8.count <= 64,
                  key == "DesignId" || MakerWorldListing.urlFields.contains(key.lowercased()) else { return }
            field = key
            text = ""
        case (2, "resources") where uri == namespace:
            listing = MakerWorldListing(metadata: ThreeMFMetadata(other: fields))
            parser.abortParsing()
        default:
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let field else { return }
        guard text.utf8.count + string.utf8.count <= ThreeMFMeshParser.maxMetadataStringLength else {
            if field.lowercased() == "description" {
                self.field = nil
                return
            }
            return parser.abortParsing()
        }
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard field != nil else { return }
        guard let string = String(data: data, encoding: .utf8) else { return parser.abortParsing() }
        self.parser(parser, foundCharacters: string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement _: String,
        namespaceURI _: String?,
        qualifiedName _: String?
    ) {
        depth -= 1
        guard let field else { return }
        guard fields[field] == nil else { return parser.abortParsing() }
        fields[field] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.field = nil
    }
}
