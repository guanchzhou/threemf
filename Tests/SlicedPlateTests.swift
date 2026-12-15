import Foundation
import XCTest
import ZIPFoundation
#if canImport(ThreeMFCore)
    @testable import ThreeMFCore
#endif

final class SlicedPlateTests: XCTestCase {
    private func fixture(_ entries: [(String, String)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gcode.3mf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create, pathEncoding: nil)
        for (path, text) in entries {
            let data = Data(text.utf8)
            try archive.addEntry(
                with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate
            ) { position, count in
                data.subdata(in: Int(position) ..< Int(position) + count)
            }
        }
        return url
    }

    func testSparseSlicedPlateSelection() throws {
        let slice = """
        <config><plate><metadata key="index" value="5"/><metadata key="prediction" value="123"/></plate></config>
        """
        let url = try fixture([
            ("Metadata/plate_12.gcode", "G1 X12 E1\n"),
            ("METADATA/PLATE_5.GCODE", "G1 X5 E1\n"),
            ("Metadata/plate_12.gcode.md5", "checksum"),
            ("Metadata/plate_01.gcode", "G1 X1 E1\n"),
            ("Metadata/plate_+3.gcode", "G1 X3 E1\n"),
            ("other/plate_4.gcode", "G1 X4 E1\n"),
            ("Metadata/slice_info.config", slice),
        ])
        let archive = try ThreeMFArchive(url: url)
        XCTAssertEqual(archive.gcodePlateNumbers, [5, 12])
        let first = try ThreeMFExtractor.slicedToolpath(from: url, plate: nil, outputSegmentBudget: 100)
        XCTAssertEqual(first?.segments.last?.end.x, 5)
        let last = try ThreeMFExtractor.slicedToolpath(from: url, plate: 12, outputSegmentBudget: 100)
        XCTAssertEqual(last?.segments.last?.end.x, 12)
        XCTAssertThrowsError(try ThreeMFExtractor.slicedToolpath(from: url, plate: 2, outputSegmentBudget: 100)) {
            XCTAssertEqual($0 as? ThreeMFArchiveError, .gcodePlateNotFound(2))
        }
        XCTAssertEqual(ThreeMFExtractor.extractPlateInfo(plateIndex: 5, from: url)?.predictionSeconds, 123)
    }

    func testProjectSettingsOnlyEnrichKnownPlates() throws {
        let url = try fixture([
            ("Metadata/project_settings.config", #"{"printer_model":"Bambu Lab A1"}"#),
            (
                "Metadata/model_settings.config",
                #"<config><plate><metadata key="plater_id" value="7"/></plate></config>"#
            ),
            ("Metadata/plate_5.json", #"{"title":"Base"}"#),
            ("Metadata/filament_sequence.json", #"{"plate_3":{"sequence":[1]}}"#),
        ])
        for number in [3, 5, 7] {
            XCTAssertEqual(
                ThreeMFExtractor.extractPlateInfo(plateIndex: number, from: url)?.printerModel,
                "Bambu Lab A1"
            )
        }
        XCTAssertNil(ThreeMFExtractor.extractPlateInfo(plateIndex: 1, from: url))
    }

    func testPlateLimitsApplyOnlyToSelectedEntry() throws {
        let url = try fixture([
            ("Metadata/plate_1.gcode", "G1 X5 E1\n"),
            ("Metadata/plate_2.gcode", String(repeating: "G1 X6 E2\n", count: 10)),
        ])
        let archive = try ThreeMFArchive(url: url)
        let limits = ResourceLimits(
            maxModelExtractBytes: 1024, maxMetadataSidecarBytes: 1024,
            maxVertices: 1000, maxTriangles: 1000, maxSTLTriangles: 1000, maxSTLFileBytes: 1024,
            maxGCodeFileBytes: 64, maxGCodeSegments: 1000, previewGCodeSegments: 100
        )
        func read(_ plate: Int, cancellation: ParseCancellation? = nil) throws -> ToolpathData {
            try archive.parsePlateToolpath(
                plate, limits: limits, cancellation: cancellation, outputSegmentBudget: 0, computesStatistics: false
            )
        }
        let summary = try read(1)
        XCTAssertTrue(summary.segments.isEmpty)
        XCTAssertEqual(summary.totalSegmentCount, 1)
        XCTAssertThrowsError(try read(2)) { XCTAssertEqual($0 as? GCodeParserError, .fileTooLarge) }
        let token = ParseCancellation()
        token.cancel()
        XCTAssertThrowsError(try read(1, cancellation: token)) { XCTAssertTrue($0 is CancellationError) }
    }
}
