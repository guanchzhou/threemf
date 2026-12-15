import Foundation
import Testing
import ZIPFoundation
#if canImport(ThreeMFCore)
    @testable import ThreeMFCore
#endif

@Suite("BambuPlateInfo")
struct BambuPlateInfoTests {
    private static let sliceInfo = """
    <?xml version="1.0" encoding="UTF-8"?>
    <config>
      <header>
        <header_item key="X-BBL-Client-Type" value="slicer"/>
        <header_item key="X-BBL-Client-Version" value="02.00.00.59"/>
      </header>
      <plate>
        <metadata key="index" value="1"/>
        <metadata key="prediction" value="3661"/>
        <metadata key="weight" value="42.5"/>
        <metadata key="printer_model_id" value="Bambu Lab P1S"/>
        <metadata key="nozzle_diameters" value="0.4 0.6"/>
        <metadata key="filament_maps" value="2 1"/>
        <warning msg="Bed temperature may be low" level="1"/>
        <filament id="1" type="PLA" color="#FF0000" used_m="12.3" used_g="41.2"/>
        <filament id="2" type="PETG" color="#00FF00" used_m="0.5" used_g="1.3"/>
      </plate>
      <plate>
        <metadata key="index" value="2"/>
        <metadata key="prediction" value="120"/>
        <metadata key="weight" value="5.0"/>
        <metadata key="printer_model_id" value="Bambu Lab X1 Carbon"/>
      </plate>
    </config>
    """

    private static let projectSettings = ##"""
    {
      "printer_model": "Bambu Lab P1S",
      "printer_variant": "0.4 nozzle",
      "compatible_printers": ["Bambu Lab P1S", "Bambu Lab P1P"],
      "filament_colour": ["#898989", "#000000"],
      "filament_type": ["PLA", "PLA"]
    }
    """##

    private static let filamentSequence = """
    {
      "plate_1": {
        "sequence": [1, 2, 1],
        "nozzle_sequence": [0, 1]
      },
      "plate_2": {
        "filament_sequence": [2]
      }
    }
    """

    @Test("slice_info.config yields per-plate time, weight, slots, and header version")
    func sliceInfoPlate() throws {
        let plate = try #require(BambuSliceInfo.parse(Data(Self.sliceInfo.utf8), plateIndex: 1))
        #expect(plate.predictionSeconds == 3661)
        #expect(plate.totalFilamentGrams == 42.5)
        #expect(plate.printerModelId == "Bambu Lab P1S")
        #expect(plate.clientVersion == "02.00.00.59")
        #expect(plate.nozzleDiameters == [0.4, 0.6])
        #expect(plate.filamentMaps == [2, 1])
        #expect(plate.warnings == ["Bed temperature may be low"])
        #expect(plate.filamentSlots.count == 2)
        #expect(plate.filamentSlots[0].id == 1)
        #expect(plate.filamentSlots[0].usedGrams == 41.2)
        #expect(plate.filamentSlots[1].usedMeters == 0.5)
    }

    @Test("project_settings supplies printer model, variant, palette, and compatible printers")
    func projectSettingsParse() throws {
        let proj = try #require(BambuProjectSettings.parse(Data(Self.projectSettings.utf8)))
        #expect(proj.printerModel == "Bambu Lab P1S")
        #expect(proj.printerVariant == "0.4 nozzle")
        #expect(proj.filamentColours == ["#898989", "#000000"])
        #expect(proj.filamentTypes == ["PLA", "PLA"])
        #expect(proj.compatiblePrinters == ["Bambu Lab P1S", "Bambu Lab P1P"])
    }

    @Test("filament_sequence.json accepts sequence or filament_sequence keys")
    func filamentSequenceParse() throws {
        let seq1 = try #require(BambuFilamentSequence.parse(Data(Self.filamentSequence.utf8), plateIndex: 1))
        #expect(seq1.filamentSequence == [1, 2, 1])
        #expect(seq1.nozzleSequence == [0, 1])
        let seq2 = try #require(BambuFilamentSequence.parse(Data(Self.filamentSequence.utf8), plateIndex: 2))
        #expect(seq2.filamentSequence == [2])
    }

    @Test("load prefers plate JSON fallback over slice_info fields")
    func loadMergePrefersFallback() throws {
        let fallback = BambuPlateInfo(
            machineId: "From JSON",
            totalFilamentGrams: 99.0,
            predictionSeconds: 60,
            title: "My plate"
        )
        let merged = try #require(
            BambuPlateInfo.load(
                plateIndex: 1,
                sliceInfo: Data(Self.sliceInfo.utf8),
                projectSettings: nil,
                filamentSequence: nil,
                fallback: fallback,
                cancellation: nil
            )
        )
        #expect(merged.machineId == "From JSON")
        #expect(merged.totalFilamentGrams == 99.0)
        #expect(merged.predictionSeconds == 60)
        #expect(merged.title == "My plate")
        #expect(merged.clientVersion == "02.00.00.59")
        #expect(merged.filamentSlots?.count == 2)
    }

    @Test("load fills core fields from slice_info when fallback is nil")
    func loadFromSliceOnly() throws {
        let merged = try #require(
            BambuPlateInfo.load(
                plateIndex: 2,
                sliceInfo: Data(Self.sliceInfo.utf8),
                projectSettings: Data(Self.projectSettings.utf8),
                filamentSequence: Data(Self.filamentSequence.utf8),
                fallback: nil,
                cancellation: nil
            )
        )
        #expect(merged.machineId == "Bambu Lab X1 Carbon")
        #expect(merged.totalFilamentGrams == 5.0)
        #expect(merged.predictionSeconds == 120)
        #expect(merged.printerModel == "Bambu Lab P1S")
        #expect(merged.filamentSequence == [2])
    }

    @Test("Slots are one-based, nozzle identifiers are not, and palette positions stay stable")
    func slotSemantics() throws {
        let settings = ##"""
        {"printer_model":"Bambu Lab H2D","filament_type":["PLA","","ABS"],
         "print_compatible_printers":["Bambu Lab H2D 0.4 nozzle"]}
        """##
        let project = try #require(BambuProjectSettings.parse(Data(settings.utf8)))
        #expect(project.compatiblePrinters == ["Bambu Lab H2D 0.4 nozzle"])
        #expect(project.filamentTypes == ["PLA", "", "ABS"])
        let data = Data(#"{"plate_1":{"sequence":[0,1],"nozzle_sequence":[0,1]}}"#.utf8)
        let sequence = try #require(BambuFilamentSequence.parse(data, plateIndex: 1))
        #expect(sequence.filamentSequence.isEmpty)
        #expect(sequence.nozzleSequence == [0, 1])
    }

    @Test("Cancellation skips optional plate metadata")
    func cancelledMetadata() {
        let token = ParseCancellation()
        token.cancel()
        let info = BambuPlateInfo.load(
            plateIndex: 1, sliceInfo: Data(Self.sliceInfo.utf8), projectSettings: nil,
            filamentSequence: nil, fallback: nil, cancellation: token
        )
        #expect(info == nil)
    }

    @Test("slice_info rejects unsafe XML and negative filament weights")
    func sliceInfoGuards() {
        let utf7 = Data("+ADw-config+AD4-".utf8)
        #expect(BambuSliceInfo.parse(utf7, plateIndex: 1) == nil)

        let badFilament = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config><plate>
          <metadata key="index" value="1"/>
          <filament id="1" type="PLA" color="#FFF" used_g="-1" used_m="1"/>
          <filament id="2" type="PLA" color="#FFF" used_g="2" used_m="1"/>
        </plate></config>
        """
        let plate = BambuSliceInfo.parse(Data(badFilament.utf8), plateIndex: 1)
        #expect(plate?.filamentSlots.count == 2)
        #expect(plate?.filamentSlots[0].usedGrams == nil)
        #expect(plate?.filamentSlots[1].usedGrams == 2)
    }

    @Test("load reads Metadata paths from a single opened archive")
    func loadFromArchive() throws {
        let url = try makeArchive()
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try ThreeMFArchive(url: url)
        let info = try #require(
            BambuPlateInfo.load(plateIndex: 1, from: archive, fallback: nil, cancellation: nil)
        )
        #expect(info.predictionSeconds == 3661)
        #expect(info.filamentSlots?.first?.type == "PLA")
        #expect(info.filamentSequence == [1, 2, 1])
        #expect(info.filamentMapMode == "Manual")
        #expect(info.filamentMaps == [2, 1])
    }

    private func makeArchive() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bambu-plate-info-\(UUID().uuidString)")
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
        try add("Metadata/slice_info.config", Self.sliceInfo)
        try add("Metadata/model_settings.config", """
        <config><plate><metadata key="plater_id" value="1"/>
        <metadata key="filament_map_mode" value="Manual"/>
        <metadata key="filament_maps" value="1 2"/></plate></config>
        """)
        try add("Metadata/project_settings.config", Self.projectSettings)
        try add("Metadata/filament_sequence.json", Self.filamentSequence)
        return url
    }
}
