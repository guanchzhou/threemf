import Foundation
import ZIPFoundation

/// One filament slot from `Metadata/slice_info.config` (`<filament …/>`). `id` is 1-based.
public struct BambuFilamentSlot: Sendable, Hashable, Codable {
    public let id: Int
    public let type: String?
    public let color: String?
    public let usedMeters: Double?
    public let usedGrams: Double?

    public init(
        id: Int,
        type: String? = nil,
        color: String? = nil,
        usedMeters: Double? = nil,
        usedGrams: Double? = nil
    ) {
        self.id = id
        self.type = BambuPlateInfo.sanitizedLine(type)
        self.color = BambuPlateInfo.sanitizedLine(color)
        self.usedMeters = usedMeters
        self.usedGrams = usedGrams
    }
}

/// Parsed `Metadata/slice_info.config` plate section (internal building block).
struct BambuSliceInfo: Sendable, Hashable {
    let printerModelId: String?
    let totalFilamentGrams: Double?
    let predictionSeconds: Int?
    let clientVersion: String?
    let nozzleDiameters: [Double]
    let warnings: [String]
    let filamentSlots: [BambuFilamentSlot]
    let filamentMaps: [Int]?
    let filamentMapMode: String?

    static func parse(_ data: Data, plateIndex: Int, cancellation: ParseCancellation? = nil) -> BambuSliceInfo? {
        guard plateIndex >= 1, plateIndex <= 1024,
              !data.isEmpty,
              data.count <= maxBytes,
              ThreeMFMeshParser.isSafeXMLForFoundationParser(data)
        else { return nil }
        let delegate = SliceInfoDelegate(targetPlateIndex: plateIndex, cancellation: cancellation)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !delegate.aborted else { return nil }
        return delegate.result
    }

    static let maxBytes = 1_048_576
}

/// Parsed subset of `Metadata/project_settings.config`.
struct BambuProjectSettings: Sendable, Hashable {
    let printerModel: String?
    let printerVariant: String?
    let filamentColours: [String]
    let filamentTypes: [String]
    let compatiblePrinters: [String]

    static func parse(_ data: Data) -> BambuProjectSettings? {
        guard !data.isEmpty, data.count <= maxBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let printerModel = BambuPlateInfo.sanitizedLine(root["printer_model"] as? String)
        let printerVariant = BambuPlateInfo.sanitizedLine(root["printer_variant"] as? String)
        let colours = Self.sanitizedStringList(root["filament_colour"], maxItems: ThreeMFMeshParser.maxMaterials)
        let types = Self.sanitizedStringList(root["filament_type"], maxItems: ThreeMFMeshParser.maxMaterials)
        let compatible = Self.sanitizedStringList(
            root["print_compatible_printers"] ?? root["compatible_printers"], maxItems: 64
        ).filter { !$0.isEmpty }
        let value = BambuProjectSettings(
            printerModel: printerModel,
            printerVariant: printerVariant,
            filamentColours: colours,
            filamentTypes: types,
            compatiblePrinters: compatible
        )
        return value.isEmpty ? nil : value
    }

    var isEmpty: Bool {
        printerModel == nil && printerVariant == nil && filamentColours.isEmpty && filamentTypes.isEmpty
            && compatiblePrinters.isEmpty
    }

    static let maxBytes = 4_194_304

    private static func sanitizedStringList(_ raw: Any?, maxItems: Int) -> [String] {
        guard let array = raw as? [Any] else { return [] }
        return array.prefix(maxItems).map { BambuPlateInfo.sanitizedLine($0 as? String) ?? "" }
    }
}

/// Per-plate filament change sequence from `Metadata/filament_sequence.json`.
struct BambuFilamentSequence: Sendable, Hashable {
    let filamentSequence: [Int]
    let nozzleSequence: [Int]

    static func parse(_ data: Data, plateIndex: Int) -> BambuFilamentSequence? {
        guard plateIndex >= 1, plateIndex <= 1024,
              !data.isEmpty,
              data.count <= maxBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let plateObject = root["plate_\(plateIndex)"] as? [String: Any]
        else { return nil }
        let seqKey = (plateObject["filament_sequence"] != nil) ? "filament_sequence" : "sequence"
        let filamentSeq = Self.parseIntList(plateObject[seqKey], minimum: 1)
        let nozzleSeq = Self.parseIntList(plateObject["nozzle_sequence"], minimum: 0)
        guard !filamentSeq.isEmpty || !nozzleSeq.isEmpty else { return nil }
        return BambuFilamentSequence(filamentSequence: filamentSeq, nozzleSequence: nozzleSeq)
    }

    static let maxBytes = 262_144

    private static func parseIntList(_ raw: Any?, minimum: Int) -> [Int] {
        guard let array = raw as? [Int] else { return [] }
        let values = array.prefix(256)
        return values.allSatisfy { (minimum ... 64).contains($0) } ? Array(values) : []
    }
}

/// Subset of fields from Bambu Studio's / OrcaSlicer's per-plate JSON
/// (`Metadata/plate_<N>.json`) plus fallbacks from `slice_info.config`,
/// `project_settings.config`, and `filament_sequence.json`. Every field is optional.
public struct BambuPlateInfo: Sendable, Hashable, Encodable {
    /// Printer model name (e.g. `Bambu Lab P1S`). From plate JSON, `printer_model_id`, or
    /// `project_settings` `printer_model`.
    public let machineId: String?
    /// Total filament weight across all extruders, in grams.
    public let totalFilamentGrams: Double?
    /// Estimated print time in seconds.
    public let predictionSeconds: Int?
    /// Display title from plate JSON, when present.
    public let title: String?

    public let printerModel: String?
    public let printerVariant: String?
    public let clientVersion: String?
    public let nozzleDiameters: [Double]?
    public let warnings: [String]?
    public let filamentSlots: [BambuFilamentSlot]?
    public let filamentColours: [String]?
    public let filamentTypes: [String]?
    public let compatiblePrinters: [String]?
    public let filamentMaps: [Int]?
    public let filamentMapMode: String?
    public let filamentSequence: [Int]?
    public let nozzleSequence: [Int]?

    public init(
        machineId: String? = nil,
        totalFilamentGrams: Double? = nil,
        predictionSeconds: Int? = nil,
        title: String? = nil,
        printerModel: String? = nil,
        printerVariant: String? = nil,
        clientVersion: String? = nil,
        nozzleDiameters: [Double]? = nil,
        warnings: [String]? = nil,
        filamentSlots: [BambuFilamentSlot]? = nil,
        filamentColours: [String]? = nil,
        filamentTypes: [String]? = nil,
        compatiblePrinters: [String]? = nil,
        filamentMaps: [Int]? = nil,
        filamentMapMode: String? = nil,
        filamentSequence: [Int]? = nil,
        nozzleSequence: [Int]? = nil
    ) {
        self.machineId = Self.sanitizedLine(machineId)
        self.totalFilamentGrams = totalFilamentGrams
        self.predictionSeconds = predictionSeconds
        self.title = Self.sanitizedLine(title)
        self.printerModel = Self.sanitizedLine(printerModel)
        self.printerVariant = Self.sanitizedLine(printerVariant)
        self.clientVersion = Self.sanitizedLine(clientVersion)
        self.nozzleDiameters = nozzleDiameters
        self.warnings = warnings?.map { Self.sanitizedLine($0) }.compactMap(\.self)
        self.filamentSlots = filamentSlots
        self.filamentColours = filamentColours?.map { Self.sanitizedLine($0) ?? "" }
        self.filamentTypes = filamentTypes?.map { Self.sanitizedLine($0) ?? "" }
        self.compatiblePrinters = compatiblePrinters?.compactMap { Self.sanitizedLine($0) }
        self.filamentMaps = filamentMaps
        self.filamentMapMode = Self.sanitizedLine(filamentMapMode)
        self.filamentSequence = filamentSequence
        self.nozzleSequence = nozzleSequence
    }

    enum CodingKeys: String, CodingKey {
        case machineId = "printer_model_id"
        case totalFilamentGrams = "weight_g"
        case predictionSeconds = "prediction_s"
        case title
        case printerModel = "printer_model"
        case printerVariant = "printer_variant"
        case clientVersion = "x_bbl_client_version"
        case nozzleDiameters = "nozzle_diameters"
        case warnings
        case filamentSlots = "filament_slots"
        case filamentColours = "filament_colour"
        case filamentTypes = "filament_type"
        case compatiblePrinters = "compatible_printers"
        case filamentMaps = "filament_maps"
        case filamentMapMode = "filament_map_mode"
        case filamentSequence = "filament_sequence"
        case nozzleSequence = "nozzle_sequence"
    }

    static func sanitizedLine(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = UntrustedTextSanitizer.singleLine(value, maxScalars: 256)
        return cleaned.isEmpty ? nil : cleaned
    }

    public var isEmpty: Bool {
        machineId == nil && totalFilamentGrams == nil && predictionSeconds == nil && title == nil
            && printerModel == nil && printerVariant == nil && clientVersion == nil
            && (nozzleDiameters?.isEmpty ?? true) && (warnings?.isEmpty ?? true)
            && (filamentSlots?.isEmpty ?? true) && (filamentColours?.isEmpty ?? true)
            && (filamentTypes?.isEmpty ?? true) && (compatiblePrinters?.isEmpty ?? true)
            && filamentMapMode == nil && (filamentMaps?.isEmpty ?? true) && (filamentSequence?.isEmpty ?? true)
            && (nozzleSequence?.isEmpty ?? true)
    }

    /// Parses `Metadata/plate_<N>.json` bytes. Returns nil if the JSON is malformed.
    public static func parse(_ data: Data) -> BambuPlateInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let machineRaw = (object["printer_model_id"] as? String) ?? (object["machine_id"] as? String)
        let titleRaw = object["title"] as? String
        let machine = sanitizedLine(machineRaw)
        let title = sanitizedLine(titleRaw)

        var weight: Double?
        if let used = object["filament_used_g"] as? [Double] {
            let sum = used.reduce(0.0) { acc, item in
                guard item.isFinite, item >= 0 else { return acc }
                return acc + item
            }
            if sum.isFinite, sum >= 0 {
                weight = sum
            }
        } else if let total = object["weight"] as? Double, total.isFinite, total >= 0 {
            weight = total
        }

        let prediction = Self.parsePrediction(object["prediction"])

        let info = BambuPlateInfo(
            machineId: machine,
            totalFilamentGrams: weight,
            predictionSeconds: prediction,
            title: title
        )
        return info.isEmpty ? nil : info
    }

    /// Loads plate metadata from archive sidecars, merging with optional plate JSON (`fallback`).
    static func load(
        plateIndex: Int,
        from archive: ThreeMFArchive,
        fallback: BambuPlateInfo?,
        cancellation: ParseCancellation? = nil
    ) -> BambuPlateInfo? {
        guard cancellation?.isCancelled != true else { return nil }
        let modelData = try? readEntry(
            path: "Metadata/model_settings.config", maxBytes: BambuSliceInfo.maxBytes,
            from: archive, cancellation: cancellation
        )
        let sliceData = try? readEntry(
            path: "Metadata/slice_info.config",
            maxBytes: BambuSliceInfo.maxBytes,
            from: archive,
            cancellation: cancellation
        )
        let projectData = try? readEntry(
            path: "Metadata/project_settings.config",
            maxBytes: BambuProjectSettings.maxBytes,
            from: archive,
            cancellation: cancellation
        )
        let sequenceData = try? readEntry(
            path: "Metadata/filament_sequence.json",
            maxBytes: BambuFilamentSequence.maxBytes,
            from: archive,
            cancellation: cancellation
        )
        return load(
            plateIndex: plateIndex,
            sliceInfo: sliceData,
            modelSettings: modelData,
            projectSettings: projectData,
            filamentSequence: sequenceData,
            fallback: fallback,
            cancellation: cancellation,
            hasPlateEntry: {
                archive.gcodePlateNumbers.contains(plateIndex)
                    || ThreeMFExtractor.listPlates(from: archive).contains { $0.index == plateIndex }
            }
        )
    }

    /// Merge plate JSON with bounded sidecar bytes (unit-test entry point).
    static func load(
        plateIndex: Int,
        sliceInfo: Data?,
        modelSettings: Data? = nil,
        projectSettings: Data?,
        filamentSequence: Data?,
        fallback: BambuPlateInfo?,
        cancellation: ParseCancellation?,
        hasPlateEntry: () -> Bool = { false }
    ) -> BambuPlateInfo? {
        guard plateIndex >= 1, plateIndex <= 1024 else { return fallback?.isEmpty == false ? fallback : nil }
        guard cancellation?.isCancelled != true else { return nil }
        let slice = sliceInfo.flatMap { BambuSliceInfo.parse($0, plateIndex: plateIndex, cancellation: cancellation) }
        let model = modelSettings
            .flatMap { BambuSliceInfo.parse($0, plateIndex: plateIndex, cancellation: cancellation) }
        guard cancellation?.isCancelled != true else { return nil }
        let sequence = filamentSequence.flatMap { BambuFilamentSequence.parse($0, plateIndex: plateIndex) }
        // Project-wide settings can enrich a plate but cannot establish its existence.
        guard fallback != nil || slice != nil || model != nil || sequence != nil
            || (projectSettings != nil && hasPlateEntry()) else { return nil }
        let project = projectSettings.flatMap { BambuProjectSettings.parse($0) }
        guard cancellation?.isCancelled != true else { return nil }

        let machineId = fallback?.machineId ?? slice?.printerModelId ?? project?.printerModel
        let grams = fallback?.totalFilamentGrams
            ?? slice?.totalFilamentGrams
            ?? slice?.filamentSlots.compactMap(\.usedGrams).reduce(0, +).nonZeroOrNil()
        let prediction = fallback?.predictionSeconds ?? slice?.predictionSeconds
        let title = fallback?.title

        let merged = BambuPlateInfo(
            machineId: machineId,
            totalFilamentGrams: grams,
            predictionSeconds: prediction,
            title: title,
            printerModel: project?.printerModel,
            printerVariant: project?.printerVariant,
            clientVersion: slice?.clientVersion,
            nozzleDiameters: slice?.nozzleDiameters.isEmpty == false ? slice?.nozzleDiameters : nil,
            warnings: slice?.warnings.isEmpty == false ? slice?.warnings : nil,
            filamentSlots: slice?.filamentSlots.isEmpty == false ? slice?.filamentSlots : nil,
            filamentColours: project?.filamentColours.isEmpty == false ? project?.filamentColours : nil,
            filamentTypes: project?.filamentTypes.isEmpty == false ? project?.filamentTypes : nil,
            compatiblePrinters: project?.compatiblePrinters.isEmpty == false ? project?.compatiblePrinters : nil,
            filamentMaps: slice?.filamentMaps ?? model?.filamentMaps,
            filamentMapMode: model?.filamentMapMode,
            filamentSequence: sequence?.filamentSequence.isEmpty == false ? sequence?.filamentSequence : nil,
            nozzleSequence: sequence?.nozzleSequence.isEmpty == false ? sequence?.nozzleSequence : nil
        )
        return merged.isEmpty ? nil : merged
    }

    private static func parsePrediction(_ raw: Any?) -> Int? {
        if let p = raw as? Int {
            if p >= 0, p <= 3_153_600_000 { return p }
        } else if let p = raw as? Double, p.isFinite, p >= 0, p <= 3_153_600_000 {
            return Int(p.rounded())
        }
        return nil
    }

    private static func readEntry(
        path: String,
        maxBytes: Int,
        from archive: ThreeMFArchive,
        cancellation: ParseCancellation?
    ) throws -> Data? {
        try cancellation?.check()
        guard let entry = archive.entry(path),
              entry.uncompressedSize > 0,
              entry.uncompressedSize <= UInt64(maxBytes)
        else { return nil }
        var data = Data()
        _ = try archive.archive.extract(entry) { chunk in
            try cancellation?.check()
            if data.count + chunk.count > maxBytes {
                throw CocoaError(.fileReadTooLarge)
            }
            data.append(chunk)
        }
        return data.isEmpty ? nil : data
    }
}

private extension Double {
    func nonZeroOrNil() -> Double? {
        guard isFinite, self > 0 else { return nil }
        return self
    }
}

// MARK: - slice_info.config XML

private final class SliceInfoDelegate: NSObject, XMLParserDelegate {
    private static let maxElements = 100_000
    private static let maxDepth = 64
    private static let maxWarnings = 32
    private static let maxFilamentSlots = 32

    private let targetPlateIndex: Int
    private let cancellation: ParseCancellation?
    private(set) var aborted = false
    private(set) var result: BambuSliceInfo?

    private var elementCount = 0
    private var stack: [String] = []
    private var clientVersion: String?
    private var currentPlateIndex: Int?
    private var capturingTargetPlate = false
    private var platePrediction: String?
    private var plateWeight: String?
    private var platePrinterModelId: String?
    private var plateNozzleDiameters: String?
    private var plateFilamentMaps: String?
    private var plateFilamentMapMode: String?
    private var warnings: [String] = []
    private var filamentSlots: [BambuFilamentSlot] = []

    init(targetPlateIndex: Int, cancellation: ParseCancellation?) {
        self.targetPlateIndex = targetPlateIndex
        self.cancellation = cancellation
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String]
    ) {
        elementCount += 1
        if elementCount > Self.maxElements || stack.count >= Self.maxDepth ||
            (elementCount % 256 == 1 && cancellation?.isCancelled == true)
        {
            aborted = true
            parser.abortParsing()
            return
        }
        switch elementName {
        case "header_item":
            if let key = attributeDict["key"], key == "X-BBL-Client-Version",
               let value = attributeDict["value"]
            {
                clientVersion = BambuPlateInfo.sanitizedLine(value)
            }
        case "plate":
            currentPlateIndex = nil
            capturingTargetPlate = false
            platePrediction = nil
            plateWeight = nil
            platePrinterModelId = nil
            plateNozzleDiameters = nil
            plateFilamentMaps = nil
            plateFilamentMapMode = nil
            warnings = []
            filamentSlots = []
        case "metadata" where stack.last == "plate":
            handlePlateMetadata(key: attributeDict["key"], value: attributeDict["value"])
        case "warning":
            guard capturingTargetPlate, warnings.count < Self.maxWarnings else { break }
            if let msg = attributeDict["msg"] ?? attributeDict["message"],
               let cleaned = BambuPlateInfo.sanitizedLine(msg)
            {
                warnings.append(cleaned)
            }
        case "filament":
            guard capturingTargetPlate, filamentSlots.count < Self.maxFilamentSlots else { break }
            if let slot = Self.parseFilamentAttributes(attributeDict) {
                filamentSlots.append(slot)
            }
        default:
            break
        }
        stack.append(elementName)
    }

    func parser(
        _ parser: XMLParser,
        foundInternalEntityDeclarationWithName _: String,
        value _: String?
    ) {
        aborted = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName _: String,
        publicID _: String?,
        systemID _: String?
    ) {
        aborted = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser,
        foundElementDeclarationWithName _: String,
        model _: String
    ) {
        aborted = true
        parser.abortParsing()
    }

    private func handlePlateMetadata(key: String?, value: String?) {
        guard let key, let value else { return }
        switch key {
        case "index", "plater_id":
            if let idx = Int(value), idx >= 1, idx <= 1024 {
                currentPlateIndex = idx
                capturingTargetPlate = (idx == targetPlateIndex)
            } else {
                capturingTargetPlate = false
            }
        case "prediction":
            if capturingTargetPlate { platePrediction = value }
        case "weight":
            if capturingTargetPlate { plateWeight = value }
        case "printer_model_id":
            if capturingTargetPlate { platePrinterModelId = value }
        case "nozzle_diameters":
            if capturingTargetPlate { plateNozzleDiameters = value }
        case "filament_maps":
            if capturingTargetPlate { plateFilamentMaps = value }
        case "filament_map_mode":
            if capturingTargetPlate { plateFilamentMapMode = value }
        default:
            break
        }
    }

    func parser(
        _: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?
    ) {
        if !stack.isEmpty {
            stack.removeLast()
        }
        guard elementName == "plate", capturingTargetPlate, currentPlateIndex == targetPlateIndex else {
            return
        }
        result = BambuSliceInfo(
            printerModelId: BambuPlateInfo.sanitizedLine(platePrinterModelId),
            totalFilamentGrams: Self.parseNonNegativeDouble(plateWeight),
            predictionSeconds: Self.parsePredictionSeconds(platePrediction),
            clientVersion: clientVersion,
            nozzleDiameters: Self.parseDoubleList(plateNozzleDiameters),
            warnings: warnings,
            filamentSlots: filamentSlots,
            filamentMaps: Self.parseIntList(plateFilamentMaps),
            filamentMapMode: BambuPlateInfo.sanitizedLine(plateFilamentMapMode)
        )
    }

    private static func parseFilamentAttributes(_ attrs: [String: String]) -> BambuFilamentSlot? {
        guard let idRaw = attrs["id"], let id = Int(idRaw), id >= 1, id <= 64 else { return nil }
        let usedG = parseNonNegativeDouble(attrs["used_g"])
        let usedM = parseNonNegativeDouble(attrs["used_m"])
        guard usedG != nil || usedM != nil || attrs["type"] != nil || attrs["color"] != nil else {
            return nil
        }
        return BambuFilamentSlot(
            id: id,
            type: attrs["type"],
            color: attrs["color"],
            usedMeters: usedM,
            usedGrams: usedG
        )
    }

    private static func parseNonNegativeDouble(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw.trimmingCharacters(in: .whitespaces)), value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }

    private static func parsePredictionSeconds(_ raw: String?) -> Int? {
        guard let raw, let value = Double(raw.trimmingCharacters(in: .whitespaces)), value.isFinite,
              value >= 0, value <= 3_153_600_000
        else { return nil }
        return Int(value.rounded())
    }

    private static func parseDoubleList(_ raw: String?) -> [Double] {
        guard let raw else { return [] }
        var out: [Double] = []
        for field in raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            guard let value = Double(field), value.isFinite, value >= 0, value <= 10 else { return [] }
            out.append(value)
            if out.count >= 16 { break }
        }
        return out
    }

    private static func parseIntList(_ raw: String?) -> [Int]? {
        guard let raw else { return nil }
        var out: [Int] = []
        for field in raw.split(whereSeparator: \.isWhitespace) {
            guard let value = Int(field), value >= 0, value <= 64 else { return nil }
            out.append(value)
            if out.count >= 64 { break }
        }
        return out.isEmpty ? nil : out
    }
}
