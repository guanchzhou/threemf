import Foundation

struct MakerWorldListing: Sendable {
    let url: URL

    init?(metadata: ThreeMFMetadata) {
        var ids = Set<Int64>()
        for (key, value) in metadata.other {
            switch key.lowercased() {
            case "origin", "source", "sourceurl", "url", "modelurl", "makerworldurl", "description":
                if let id = Self.listingID(value) {
                    ids.insert(id)
                }
            default:
                continue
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
