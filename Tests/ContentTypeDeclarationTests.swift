import Foundation
import XCTest

final class ContentTypeDeclarationTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testAllTargetsDeclareIdenticalSupportedContentTypesIncludingShapr3D() throws {
        let previewPlist = try loadPlist("Sources/PreviewExtension/Info.plist")
        let thumbnailPlist = try loadPlist("Sources/ThumbnailExtension/Info.plist")
        let importerPlist = try loadPlist("Sources/MDImporter/Info.plist")
        let hostPlist = try loadPlist("Sources/HostApp/Info.plist")
        let schemaTypes = try loadSpotlightSchemaTypes("Sources/MDImporter/Schema.xml")

        let previewTypes = try extractExtensionContentTypes(from: previewPlist, label: "PreviewExtension")
        let thumbnailTypes = try extractExtensionContentTypes(from: thumbnailPlist, label: "ThumbnailExtension")
        let importerTypes = try XCTUnwrap(
            importerPlist["LSItemContentTypes"] as? [String],
            "Missing LSItemContentTypes in MDImporter/Info.plist"
        )
        let docTypes = try XCTUnwrap(
            hostPlist["CFBundleDocumentTypes"] as? [[String: Any]],
            "Missing CFBundleDocumentTypes in HostApp/Info.plist"
        )
        XCTAssertEqual(docTypes.count, 1)
        XCTAssertEqual(docTypes.first?["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(docTypes.first?["LSHandlerRank"] as? String, "Alternate")
        let hostDocContentTypes = try XCTUnwrap(
            docTypes.first?["LSItemContentTypes"] as? [String],
            "Missing LSItemContentTypes in HostApp/Info.plist"
        )

        assertNoDuplicates(previewTypes, label: "PreviewExtension QLSupportedContentTypes")
        assertNoDuplicates(thumbnailTypes, label: "ThumbnailExtension QLSupportedContentTypes")
        assertNoDuplicates(importerTypes, label: "MDImporter LSItemContentTypes")
        assertNoDuplicates(hostDocContentTypes, label: "HostApp LSItemContentTypes")
        assertNoDuplicates(schemaTypes.map(\.name), label: "MDImporter Schema.xml types")

        let expectedThreeMFTypes: Set = [
            "com.andreymaltsev.threemf",
            "org.3mfconsortium.3mf",
            "public.3mf",
            "com.bambulab.3mf",
            "com.prusaslicer.3mf",
            "com.orcaslicer.3mf",
            "com.shapr3d.3d-manufacturing.3mf"
        ]
        let previewSet = Set(previewTypes)
        XCTAssertTrue(
            expectedThreeMFTypes.isSubset(of: previewSet),
            "Missing expected .3mf UTIs: \(expectedThreeMFTypes.subtracting(previewSet))"
        )

        XCTAssertEqual(Set(thumbnailTypes), previewSet, "ThumbnailExtension UTIs drifted from PreviewExtension")
        XCTAssertEqual(Set(importerTypes), previewSet, "MDImporter Info.plist UTIs drifted from PreviewExtension")
        XCTAssertEqual(Set(hostDocContentTypes), previewSet, "HostApp Info.plist UTIs drifted from PreviewExtension")
        XCTAssertEqual(Set(schemaTypes.map(\.name)), previewSet, "Schema.xml types drifted from PreviewExtension")

        let schemaByName = Dictionary(uniqueKeysWithValues: schemaTypes.map { ($0.name, $0) })
        let canonicalThreeMFSchema = try XCTUnwrap(schemaByName["com.andreymaltsev.threemf"])
        for uti in expectedThreeMFTypes {
            let entry = try XCTUnwrap(schemaByName[uti], "Missing Schema.xml entry for \(uti)")
            XCTAssertEqual(entry.allAttrs, canonicalThreeMFSchema.allAttrs, "Schema allattrs mismatch for \(uti)")
            XCTAssertEqual(
                entry.displayAttrs,
                canonicalThreeMFSchema.displayAttrs,
                "Schema displayattrs mismatch for \(uti)"
            )
        }

        let exportedDecls = try XCTUnwrap(hostPlist["UTExportedTypeDeclarations"] as? [[String: Any]])
        let importedDecls = try XCTUnwrap(hostPlist["UTImportedTypeDeclarations"] as? [[String: Any]])
        let exportedIDs = exportedDecls.compactMap { $0["UTTypeIdentifier"] as? String }
        let importedIDs = importedDecls.compactMap { $0["UTTypeIdentifier"] as? String }
        assertNoDuplicates(exportedIDs, label: "HostApp UTExportedTypeDeclarations")
        assertNoDuplicates(importedIDs, label: "HostApp UTImportedTypeDeclarations")
        XCTAssertTrue(Set(exportedIDs).isDisjoint(with: Set(importedIDs)))
        XCTAssertEqual(
            Set(exportedIDs).union(Set(importedIDs)),
            previewSet,
            "HostApp exported + imported UTI declarations must match supported content types"
        )

        let shaprDecl = try XCTUnwrap(
            importedDecls.first { ($0["UTTypeIdentifier"] as? String) == "com.shapr3d.3d-manufacturing.3mf" },
            "Missing UTImportedTypeDeclarations entry for com.shapr3d.3d-manufacturing.3mf"
        )
        let conformsTo = try XCTUnwrap(shaprDecl["UTTypeConformsTo"] as? [String])
        XCTAssertEqual(Set(conformsTo), ["public.data", "public.3d-content"])
        let tagSpec = try XCTUnwrap(shaprDecl["UTTypeTagSpecification"] as? [String: Any])
        XCTAssertEqual(tagSpec["public.filename-extension"] as? [String], ["3mf"])
    }

    private func loadPlist(_ relativePath: String) throws -> [String: Any] {
        let url = repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(plist as? [String: Any], "Root of \(relativePath) is not a dictionary")
    }

    private func extractExtensionContentTypes(
        from plist: [String: Any],
        label: String
    ) throws -> [String] {
        let ext = try XCTUnwrap(plist["NSExtension"] as? [String: Any], "Missing NSExtension in \(label)")
        let attrs = try XCTUnwrap(
            ext["NSExtensionAttributes"] as? [String: Any],
            "Missing NSExtensionAttributes in \(label)"
        )
        return try XCTUnwrap(
            attrs["QLSupportedContentTypes"] as? [String],
            "Missing QLSupportedContentTypes in \(label)"
        )
    }

    private func assertNoDuplicates(_ items: [String], label: String) {
        XCTAssertEqual(items.count, Set(items).count, "Duplicate entries in \(label): \(items)")
    }

    private func loadSpotlightSchemaTypes(_ relativePath: String) throws -> [SchemaTypeEntry] {
        let url = repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let parser = XMLParser(data: data)
        let delegate = SchemaParserDelegate()
        parser.delegate = delegate
        XCTAssertTrue(parser.parse(), "Failed to parse \(relativePath): \(String(describing: parser.parserError))")
        return delegate.entries
    }
}

private struct SchemaTypeEntry {
    var name: String
    var allAttrs: String = ""
    var displayAttrs: String = ""
}

private final class SchemaParserDelegate: NSObject, XMLParserDelegate {
    var entries: [SchemaTypeEntry] = []
    private var currentType: SchemaTypeEntry?
    private var currentElement: String?
    private var textBuffer = ""

    func parser(
        _: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "type", let name = attributeDict["name"] {
            currentType = SchemaTypeEntry(name: name)
        } else if currentType != nil, elementName == "allattrs" || elementName == "displayattrs" {
            currentElement = elementName
            textBuffer = ""
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        if currentElement != nil {
            textBuffer += string
        }
    }

    func parser(
        _: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?
    ) {
        if elementName == "allattrs" {
            currentType?.allAttrs = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            currentElement = nil
        } else if elementName == "displayattrs" {
            currentType?.displayAttrs = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            currentElement = nil
        } else if elementName == "type", let finished = currentType {
            entries.append(finished)
            currentType = nil
        }
    }
}
