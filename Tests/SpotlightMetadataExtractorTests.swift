import Darwin
import XCTest
import ZIPFoundation
#if canImport(ThreeMFCore)
    @testable import ThreeMFCore
#endif

final class SpotlightMetadataExtractorTests: XCTestCase {
    func testUnknownFileSize_failsClosed() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)")
            .appendingPathExtension("gcode")

        let attrs = NSMutableDictionary()
        XCTAssertFalse(SpotlightMetadataExtractor.populate(attributes: attrs, fileURL: url))
        XCTAssertEqual(attrs.count, 0)
    }

    func testLargeGCode_skipsSegmentCount() {
        let url = sparseFile(ext: "gcode", logicalSize: Int64(SpotlightIndexing.largeFileFastPathByteCount) + 1)
        defer { try? FileManager.default.removeItem(at: url) }

        let attrs = NSMutableDictionary()
        XCTAssertTrue(SpotlightMetadataExtractor.populate(attributes: attrs, fileURL: url))
        XCTAssertNil(attrs["com_andreymaltsev_threemf_segmentCount"])
        let desc = attrs[kMDItemDescription as String] as? String
        XCTAssertEqual(desc, "Large G-code (\(SpotlightIndexing.largeFileFastPathByteCount + 1) bytes)")
    }

    func testLargeSTL_skipsTriangleCount() {
        let url = sparseFile(ext: "stl", logicalSize: Int64(SpotlightIndexing.largeFileFastPathByteCount) + 1)
        defer { try? FileManager.default.removeItem(at: url) }

        let attrs = NSMutableDictionary()
        XCTAssertTrue(SpotlightMetadataExtractor.populate(attributes: attrs, fileURL: url))
        XCTAssertNil(attrs["com_andreymaltsev_threemf_triangleCount"])
        let desc = attrs[kMDItemDescription as String] as? String
        XCTAssertEqual(desc, "Large STL (\(SpotlightIndexing.largeFileFastPathByteCount + 1) bytes)")
    }

    func testSmall3MF_sliceInfo_enrichesDescriptionWithoutNewKeys() throws {
        let url = try makeMinimalSliced3MF()
        defer { try? FileManager.default.removeItem(at: url) }

        let attrs = NSMutableDictionary()
        XCTAssertTrue(SpotlightMetadataExtractor.populate(attributes: attrs, fileURL: url))

        let desc = try XCTUnwrap(attrs[kMDItemDescription as String] as? String)
        XCTAssertTrue(desc.contains("Bambu Lab P1S"))
        XCTAssertTrue(desc.contains("42.5 g"))
        XCTAssertTrue(desc.contains("1h 1m"))
        XCTAssertNil(attrs["com_andreymaltsev_threemf_prediction"])
    }

    func testMeshlessSlicedPlateUsesExistingDescriptionKey() throws {
        let url = try makeMinimalSliced3MF(meshless: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let attrs = NSMutableDictionary()
        XCTAssertTrue(SpotlightMetadataExtractor.populate(attributes: attrs, fileURL: url))
        let description = try XCTUnwrap(attrs[kMDItemDescription as String] as? String)
        XCTAssertTrue(description.contains("42.5 g"))
        XCTAssertNil(attrs["com_andreymaltsev_threemf_triangleCount"])
    }

    private func makeMinimalSliced3MF(meshless: Bool = false) throws -> URL {
        let rootModel = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
         <resources>
          <object id="1" type="model"><mesh>
            <vertices><vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
            <triangles><triangle v1="0" v2="1" v3="2"/></triangles>
          </mesh></object>
         </resources>
         <build><item objectid="1" transform="1 0 0 0 1 0 0 0 1 0 0 0"/></build>
        </model>
        """
        let sliceInfo = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config><plate>
          <metadata key="index" value="1"/>
          <metadata key="prediction" value="3661"/>
          <metadata key="weight" value="42.5"/>
          <metadata key="printer_model_id" value="Bambu Lab P1S"/>
        </plate></config>
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-slice-\(UUID().uuidString)")
            .appendingPathExtension("3mf")
        let archive = try Archive(url: url, accessMode: .create, pathEncoding: nil)
        func add(_ path: String, _ string: String) throws {
            let data = Data(string.utf8)
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start ..< start + size)
                }
            )
        }
        if meshless {
            try add("Metadata/plate_1.gcode", "G1 X10 E1\n")
        } else {
            try add("3D/3dmodel.model", rootModel)
        }
        try add("Metadata/slice_info.config", sliceInfo)
        return url
    }

    private func sparseFile(ext: String, logicalSize: Int64) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        precondition(fd >= 0)
        precondition(ftruncate(fd, logicalSize) == 0)
        close(fd)
        return url
    }
}
