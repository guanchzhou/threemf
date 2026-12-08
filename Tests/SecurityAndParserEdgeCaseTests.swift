import Darwin
import Foundation
import SceneKit
import simd
import XCTest
import ZIPFoundation
#if canImport(ThreeMFCore)
    @testable import ThreeMFCore
#endif

final class SecurityAndParserEdgeCaseTests: XCTestCase {
    // MARK: - Overflow & Non-Finite Guards

    func testBambuModelConfig_intMinExtruderDoesNotTrap() {
        let config = BambuModelConfig(
            plates: [],
            objectExtruder: [
                "badMin": Int.min,
                "badZero": 0,
                "badMax": Int.max,
                "valid": 2,
            ],
            filamentColours: [
                SIMD4<Float>(1, 0, 0, 1),
                SIMD4<Float>(0, 1, 0, 1),
            ]
        )

        let mapping = config.objectMaterialIndex
        XCTAssertEqual(mapping, ["valid": 1])
    }

    func testParseCancellation_extremeTimeoutsDoNotTrap() {
        let infToken = ParseCancellation(timeout: .infinity)
        XCTAssertFalse(infToken.isCancelled)

        let maxToken = ParseCancellation(timeout: .greatestFiniteMagnitude)
        XCTAssertFalse(maxToken.isCancelled)

        let nanToken = ParseCancellation(timeout: .nan)
        XCTAssertTrue(nanToken.isCancelled)

        let negativeToken = ParseCancellation(timeout: -5)
        XCTAssertTrue(negativeToken.isCancelled)
    }

    func testBambuPlateInfo_ignoresNegativeWeights() throws {
        let json = #"{"machine_id":"Bambu Lab X1C","filament_used_g":[-5.0, 12.5],"prediction":600}"#
        let info = try XCTUnwrap(BambuPlateInfo.parse(Data(json.utf8)))
        let grams = try XCTUnwrap(info.totalFilamentGrams)
        XCTAssertEqual(grams, 12.5, accuracy: 0.001)
    }

    // MARK: - Non-Standard XML Encoding & DTD Guards

    func testXMLPrecheck_rejectsExoticEncodingsAndDTDs() {
        // EBCDIC header for `<?xml` (`4C 6F A7 94 93`)
        let ebcdic = Data([0x4C, 0x6F, 0xA7, 0x94, 0x93])
        XCTAssertFalse(ThreeMFMeshParser.isSafeXMLForFoundationParser(ebcdic))

        // UTF-7 `+ADw-?xml`
        let utf7 = Data("+ADw-?xml version=\"1.0\"?>".utf8)
        XCTAssertFalse(ThreeMFMeshParser.isSafeXMLForFoundationParser(utf7))

        // Standard UTF-8 XML is accepted
        let utf8 = Data("  <?xml version=\"1.0\"?><model/>".utf8)
        XCTAssertTrue(ThreeMFMeshParser.isSafeXMLForFoundationParser(utf8))

        // UTF-8 BOM XML is accepted
        var utf8BOM = Data([0xEF, 0xBB, 0xBF])
        utf8BOM.append(Data("<model/>".utf8))
        XCTAssertTrue(ThreeMFMeshParser.isSafeXMLForFoundationParser(utf8BOM))

        // DTD / ENTITY declaration is rejected
        let dtd = Data("<?xml version=\"1.0\"?><!DOCTYPE lolz [<!ENTITY lol \"lol\">]><model/>".utf8)
        XCTAssertFalse(ThreeMFMeshParser.isSafeXMLForFoundationParser(dtd))
    }

    // MARK: - ByteScanner Namespace Closing Tags, Comments, Quotes, Self-Closing, Entities

    func testParse3MF_namespacedClosingTagsCommentsQuotesAndEntities() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- Header comment with > and fake <m:object id="999"><m:mesh><m:vertices>
             <m:vertex x="999" y="999" z="999"/></m:vertices></m:mesh></m:object> -->
        <m:model xmlns:m="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <m:metadata name="Title"> Benchy &amp; &quot;Friends&quot; &#x2605; </m:metadata>
          <m:metadata name="Designer">R&amp;D &lt;Lab&gt;</m:metadata>
          <m:resources>
            <m:basematerials id="10">
              <m:base name="PLA &amp; PETG" displaycolor="#FF0000" />
              <m:base name="Matte &apos;Blue&apos;" displaycolor="#0000FF" />
            </m:basematerials>
            <m:object id="empty" name="self-closing > tag" />
            <m:object id="1" name="part A > 5mm" pid="10" pindex="0">
              <m:mesh>
                <m:vertices>
                  <m:vertex x="0" y="0" z="0" />
                  <m:vertex x="10" y="0" z="0" />
                  <m:vertex x="0" y="10" z="0" />
                </m:vertices>
                <m:triangles>
                  <m:triangle v1="0" v2="1" v3="2" />
                </m:triangles>
              </m:mesh>
            </m:object>
            <m:object id="2" name="part B > 5mm" pid="10" pindex="1">
              <m:mesh>
                <m:vertices>
                  <m:vertex x="20" y="0" z="0" />
                  <m:vertex x="30" y="0" z="0" />
                  <m:vertex x="20" y="10" z="0" />
                </m:vertices>
                <m:triangles>
                  <m:triangle v1="0" v2="1" v3="2" />
                </m:triangles>
              </m:mesh>
            </m:object>
          </m:resources>
          <m:build>
            <m:item objectid="1" />
            <m:item objectid="2" />
          </m:build>
        </m:model>
        """
        let url = try makeArchive(entries: [("3D/3dmodel.model", Data(xml.utf8))])
        defer { try? FileManager.default.removeItem(at: url) }

        let mesh = try ThreeMFMeshParser.parseMesh(from: url)
        XCTAssertEqual(mesh.vertices.count, 6, "both namespaced <m:object> meshes must close and emit cleanly")
        XCTAssertEqual(mesh.indices.count, 6)
        XCTAssertEqual(mesh.triangleMaterials, [0, 1])
        XCTAssertEqual(mesh.materials.map(\.name), ["PLA & PETG", "Matte 'Blue'"])
        XCTAssertEqual(mesh.metadata?.title, "Benchy & \"Friends\" ★")
        XCTAssertEqual(mesh.metadata?.designer, "R&D <Lab>")
    }

    func testParse3MF_parallelMultiComponentScanIsDeterministic() throws {
        let root = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"
               xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
          <resources>
            <object id="10" type="model">
              <components>
                <component objectid="1" p:path="/3D/Objects/c1.model" transform="1 0 0 0 1 0 0 0 1 10 0 0" />
                <component objectid="2" p:path="/3D/Objects/c2.model" transform="1 0 0 0 1 0 0 0 1 20 0 0" />
                <component objectid="3" p:path="/3D/Objects/c3.model" transform="1 0 0 0 1 0 0 0 1 30 0 0" />
              </components>
            </object>
          </resources>
          <build>
            <item objectid="10" />
          </build>
        </model>
        """
        func componentXML(id: Int, z: Float) -> Data {
            Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
              <resources>
                <object id="\(id)" type="model">
                  <mesh>
                    <vertices>
                      <vertex x="0" y="0" z="\(z)" />
                      <vertex x="1" y="0" z="\(z)" />
                      <vertex x="0" y="1" z="\(z)" />
                    </vertices>
                    <triangles><triangle v1="0" v2="1" v3="2" /></triangles>
                  </mesh>
                </object>
              </resources>
            </model>
            """.utf8)
        }

        let url = try makeArchive(entries: [
            ("3D/3dmodel.model", Data(root.utf8)),
            ("3D/Objects/c1.model", componentXML(id: 1, z: 1)),
            ("3D/Objects/c2.model", componentXML(id: 2, z: 2)),
            ("3D/Objects/c3.model", componentXML(id: 3, z: 3)),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let mesh = try ThreeMFMeshParser.parseMesh(from: url)
        XCTAssertEqual(mesh.vertices.count, 9)
        XCTAssertEqual(mesh.indices.count, 9)
        XCTAssertEqual(mesh.vertices[0], simd_float3(10, 0, 1))
        XCTAssertEqual(mesh.vertices[3], simd_float3(20, 0, 2))
        XCTAssertEqual(mesh.vertices[6], simd_float3(30, 0, 3))
    }

    func testMultiBatchComponentStreamingAndSingleEntryCap() throws {
        // 12 components force >1 parallel batch (maxComponentBatchCount == 8).
        var compXML = ""
        var entries: [(String, Data)] = []
        for idx in 1 ... 12 {
            let objId = idx + 10
            compXML += "<component objectid=\"\(objId)\" p:path=\"/3D/Objects/object_\(objId).model\" />\n"
            let part = """
            <model><resources><object id="\(objId)"><mesh>
              <vertices>
                <vertex x="\(idx)" y="0" z="0"/>
                <vertex x="\(idx)" y="1" z="0"/>
                <vertex x="\(idx)" y="0" z="1"/>
              </vertices>
              <triangles><triangle v1="0" v2="1" v3="2"/></triangles>
            </mesh></object></resources></model>
            """
            entries.append(("3D/Objects/object_\(objId).model", Data(part.utf8)))
        }
        let root = """
        <model xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
          <resources><object id="1"><components>\(compXML)</components></object></resources>
          <build><item objectid="1"/></build>
        </model>
        """
        entries.insert(("3D/3dmodel.model", Data(root.utf8)), at: 0)
        let url = try makeArchive(entries: entries)
        defer { try? FileManager.default.removeItem(at: url) }

        // Aggregate XML across 12 components (~3 KB) exceeds maxSingleModelExtractBytes (1 KB)
        // while each individual entry (~260 B) fits inside 1 KB.
        var customLimits = ResourceLimits.quickLook
        customLimits.maxSingleModelExtractBytes = 1024
        customLimits.maxModelExtractBytes = 16384
        let mesh = try ThreeMFMeshParser.parseMesh(from: url, limits: customLimits)
        XCTAssertEqual(mesh.vertices.count, 36)
        XCTAssertEqual(mesh.indices.count, 36)
        XCTAssertEqual(mesh.vertices[0].x, 1)
        XCTAssertEqual(mesh.vertices[33].x, 12)

        // Lowering maxSingleModelExtractBytes below one entry's size rejects with sizeLimitExceeded.
        customLimits.maxSingleModelExtractBytes = 100
        XCTAssertThrowsError(try ThreeMFMeshParser.parseMesh(from: url, limits: customLimits)) { error in
            XCTAssertEqual(error as? ThreeMFMeshParserError, .sizeLimitExceeded)
        }
    }

    func testExtractThumbnail_supportsAuxiliariesThumbnailsDirectory() throws {
        let url = try makeArchive(entries: [
            ("3D/3dmodel.model", Data("<model/>".utf8)),
            ("Auxiliaries/.thumbnails/thumbnail_small.png", TestPNG.tiny1x1),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let thumb = try ThreeMFExtractor.extractThumbnail(from: url, preferredMaxPixelSize: 64)
        XCTAssertEqual(thumb, TestPNG.tiny1x1)
    }

    func testThreeMFArchive_ignoresDirectoryEntries() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dir-entries-\(UUID().uuidString).3mf")
        defer { try? FileManager.default.removeItem(at: url) }

        let raw = try Archive(url: url, accessMode: .create)
        try raw.addEntry(with: "3D/", type: .directory, uncompressedSize: Int64(0)) { _, _ in Data() }
        let payload = Data("<model/>".utf8)
        try raw.addEntry(
            with: "3D/3dmodel.model",
            type: .file,
            uncompressedSize: Int64(payload.count)
        ) { pos, size in
            payload.subdata(in: Int(pos) ..< Int(pos) + size)
        }

        let indexed = try ThreeMFArchive(url: url)
        XCTAssertEqual(indexed.entries.count, 1)
        XCTAssertNotNil(indexed.entry("3D/3dmodel.model"))
        XCTAssertNil(indexed.entry("3D/"))
    }

    // MARK: - G-code Sticky Feedrate, Zero-Budget Streaming, & Finite Lengths

    func testGCodeParser_ignoresInvalidStickyFeedrateAndClampsTotals() throws {
        let gcode = """
        G0 X0 Y0 Z0.2 F600
        G1 X10 Y0 E1 F1e999
        G1 X20 Y0 E2 F-50
        """
        let toolpath = try GCodeParser.parse(data: Data(gcode.utf8))
        XCTAssertEqual(toolpath.segments.count, 3)
        // Both malformed F words (`1e999` -> Inf and `-50`) must leave sticky feedrate at 600.
        XCTAssertTrue(toolpath.segments.allSatisfy { $0.feedrate == 600 })
        XCTAssertTrue(toolpath.totalExtrudedMM.isFinite)
        XCTAssertTrue(toolpath.totalTravelMM.isFinite)
        XCTAssertTrue(toolpath.estimatedSeconds.isFinite)
    }

    func testGCodeParser_zeroSegmentBudgetRetainsNoSegmentsButComputesExactMetadata() throws {
        let gcode = """
        G0 X-5 Y-10 Z0.2 F600
        G1 X15 Y0 E1
        G0 X15 Y25 Z0.4
        G1 X0 Y25 E2
        """
        let toolpath = try GCodeParser.parse(
            data: Data(gcode.utf8),
            outputSegmentBudget: 0,
            computesStatistics: false
        )
        XCTAssertTrue(toolpath.segments.isEmpty)
        XCTAssertEqual(toolpath.totalSegmentCount, 4)
        XCTAssertEqual(toolpath.layerCount, 2)
        XCTAssertEqual(toolpath.boundingBox.min, simd_float3(-5, -10, 0))
        XCTAssertEqual(toolpath.boundingBox.max, simd_float3(15, 25, 0.4))
    }

    // MARK: - UntrustedTextSanitizer, FastFloatParser, XMLEntityDecoder

    func testUntrustedTextSanitizer_stripsControlEscapesBiDiAndTruncates() {
        let raw = "line\u{1B}[31mred\u{07}\u{202E}evil\nsecond"
        let single = UntrustedTextSanitizer.singleLine(raw)
        XCTAssertFalse(single.unicodeScalars.contains(where: { $0.value == 0x1B }))
        XCTAssertFalse(single.unicodeScalars.contains(where: { $0.value == 0x07 }))
        XCTAssertFalse(single.unicodeScalars.contains(where: { $0.value == 0x202E }))
        XCTAssertFalse(single.contains("\n"))
        XCTAssertTrue(single.contains("line"))
        XCTAssertTrue(single.contains("red"))
        XCTAssertTrue(single.contains("second"))

        let long = String(repeating: "A", count: 400)
        let truncated = UntrustedTextSanitizer.singleLine(long, maxScalars: 20)
        XCTAssertTrue(truncated.hasSuffix("\u{2026}"))
        XCTAssertLessThanOrEqual(truncated.count, 22)

        let terminal = UntrustedTextSanitizer.terminalSafe("\u{1B}[1mOops\u{202E}X")
        XCTAssertFalse(terminal.unicodeScalars.contains(where: { $0.value == 0x1B }))
        XCTAssertFalse(terminal.unicodeScalars.contains(where: { $0.value == 0x202E }))
    }

    func testFastFloatParser_extremeExponentReturnsFiniteZero() {
        func parse(_ text: String) -> Float {
            let bytes = Array(text.utf8)
            return bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return Float(0) }
                return FastFloatParser.parse(base: base, start: 0, end: buffer.count)
            }
        }
        XCTAssertEqual(parse("0e309"), 0, accuracy: 0)
        XCTAssertEqual(parse("-0e500"), 0, accuracy: 0)
        XCTAssertTrue(parse("0e309").isFinite)
    }

    func testXMLEntityDecoder_rejectsControlAndBiDiNumericEntities() {
        XCTAssertFalse(
            XMLEntityDecoder.decode("before &#x1B; after").unicodeScalars.contains(where: { $0.value == 0x1B })
        )
        XCTAssertFalse(
            XMLEntityDecoder.decode("&#x00;null").unicodeScalars.contains(where: { $0.value == 0x00 })
        )
        XCTAssertFalse(
            XMLEntityDecoder.decode("&#x202E;reversed").unicodeScalars.contains(where: { $0.value == 0x202E })
        )
        XCTAssertEqual(XMLEntityDecoder.decode("safe &#38; ok"), "safe & ok")
    }

    func testThreeMFMeshParser_rejectsUTF7EncodingDeclarationBeforeXMLParser() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-7"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <resources />
          <build />
        </model>
        """
        let data = Data(xml.utf8)
        XCTAssertFalse(ThreeMFMeshParser.isSafeXMLForFoundationParser(data))

        let url = try makeArchive(entries: [("3D/3dmodel.model", data)])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ThreeMFMeshParser.parseMesh(from: url)) { error in
            XCTAssertEqual(error as? ThreeMFMeshParserError, .noMeshData)
        }
    }

    func testGCodeParser_hugeArcRespectsSegmentBudgetAndCap() throws {
        var limits = ResourceLimits.cli
        limits.maxGCodeSegments = 2000
        let gcode = """
        G0 X100000 Y0 Z0.2 F600
        G2 X100000 Y0 I-100000 J0 E1
        """
        let data = Data(gcode.utf8)

        let downsampled = try GCodeParser.parse(
            data: data,
            limits: limits,
            outputSegmentBudget: 1000,
            computesStatistics: true
        )
        XCTAssertLessThanOrEqual(downsampled.segments.count, 1000)
        XCTAssertLessThanOrEqual(downsampled.totalSegmentCount, limits.maxGCodeSegments)
        XCTAssertTrue(downsampled.segments.allSatisfy(\.start.x.isFinite))

        let zeroBudget = try GCodeParser.parse(
            data: data,
            limits: limits,
            outputSegmentBudget: 0,
            computesStatistics: false
        )
        XCTAssertTrue(zeroBudget.segments.isEmpty)
        XCTAssertLessThanOrEqual(zeroBudget.totalSegmentCount, limits.maxGCodeSegments)
    }

    func testToolpathSceneBuilder_buckets5000LayersAndTogglesVisibility() throws {
        var segments: [ToolpathSegment] = []
        segments.reserveCapacity(5000)
        for layer in 0 ..< 5000 {
            let z = Float(layer) * 0.2
            segments.append(
                ToolpathSegment(
                    start: simd_float3(0, 0, z),
                    end: simd_float3(1, 0, z),
                    extrudes: true,
                    feedrate: 600,
                    layerIndex: layer
                )
            )
        }
        let toolpath = ToolpathData(
            segments: segments,
            totalSegmentCount: segments.count,
            layerCount: 5000
        )
        let scene = ToolpathSceneBuilder.buildScene(from: toolpath)
        let modelNode = scene.rootNode.childNode(withName: "toolpath", recursively: false)
        XCTAssertNotNil(modelNode)
        let layerChildren = try XCTUnwrap(modelNode?.childNodes.filter { $0.name?.hasPrefix("layer-") == true })
        XCTAssertLessThanOrEqual(layerChildren.count, ToolpathSceneBuilder.maxSceneLayerNodes)
        XCTAssertGreaterThan(layerChildren.count, 1)

        try ToolpathSceneBuilder.setVisibleLayers(range: 2500 ... 2500, on: XCTUnwrap(modelNode))
        let visible = layerChildren.filter { !$0.isHidden }
        XCTAssertFalse(visible.isEmpty)
        XCTAssertTrue(visible.allSatisfy { !$0.isHidden })

        try ToolpathSceneBuilder.setVisibleLayers(through: 100, on: XCTUnwrap(modelNode))
        let cumulativeVisible = layerChildren.filter { !$0.isHidden }
        XCTAssertFalse(cumulativeVisible.isEmpty)
        XCTAssertLessThan(cumulativeVisible.count, layerChildren.count)
    }

    func testThreeMFArchive_rejectsFIFOWithoutBlocking() throws {
        let fifoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-fifo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fifoURL) }
        XCTAssertEqual(mkfifo(fifoURL.path, 0o600), 0)

        XCTAssertThrowsError(try ThreeMFArchive(url: fifoURL))
    }

    // MARK: - Helpers

    private func makeArchive(entries: [(String, Data)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("edge-\(UUID().uuidString).3mf")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count)
            ) { pos, size in
                data.subdata(in: Int(pos) ..< Int(pos) + size)
            }
        }
        return url
    }
}
