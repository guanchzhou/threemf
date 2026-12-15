import Foundation
import simd

/// Bambu Studio / OrcaSlicer per-project configuration that lives **outside** the model XML:
/// `Metadata/model_settings.config` (plate ↔ object layout, per-object extruder assignment)
/// and `Metadata/project_settings.config` (the `filament_colour` palette).
///
/// These files carry the multi-color/plate intent for Bambu 3MFs, which do **not** use
/// core-spec `<basematerials displaycolor>` or per-triangle paint. Color is assigned
/// per object via an extruder index that maps into the filament palette.
///
/// Parsing is pure (`Data` in, value out) and tolerant: missing files, missing keys, or
/// malformed content yield an empty/partial config, never a throw.
public struct BambuModelConfig: Sendable, Hashable {
    /// One print plate, in `plater_id` order.
    public struct ResolvedPlate: Sendable, Hashable {
        /// 1-based `plater_id`.
        public let id: Int
        /// `plater_name` (e.g. "Body and Head"). May be empty.
        public let name: String
        /// Object ids (matching 3MF `<object id>` / build-item `objectid`) placed on this plate.
        public let objectIds: [String]

        public init(id: Int, name: String, objectIds: [String]) {
            self.id = id
            self.name = name
            self.objectIds = objectIds
        }
    }

    /// Plates in display order (sorted by `plater_id`). Empty for single-plate / non-Bambu files.
    public let plates: [ResolvedPlate]
    /// Object id → 1-based extruder index (from `<metadata key="extruder">` on `<object>`).
    public let objectExtruder: [String: Int]
    /// Per-object parts from `<part id subtype>` in `model_settings.config`.
    public let objectParts: [String: [ObjectPart]]
    /// Filament palette in extruder order (index 0 = extruder 1). RGBA in 0...1.
    public let filamentColours: [SIMD4<Float>]

    /// One mesh volume under a Bambu `<object>` in `model_settings.config`.
    public struct ObjectPart: Sendable, Hashable {
        public let id: String
        /// e.g. `normal_part`, `negative_part`, `modifier_part`, …
        public let subtype: String
        /// Optional 1-based extruder override when in palette range.
        public let extruder: Int?

        public init(id: String, subtype: String, extruder: Int? = nil) {
            self.id = id
            self.subtype = subtype
            self.extruder = extruder
        }
    }

    public init(
        plates: [ResolvedPlate] = [],
        objectExtruder: [String: Int] = [:],
        objectParts: [String: [ObjectPart]] = [:],
        filamentColours: [SIMD4<Float>] = []
    ) {
        self.plates = plates
        self.objectExtruder = objectExtruder
        self.objectParts = objectParts
        self.filamentColours = filamentColours
    }

    public var isEmpty: Bool {
        plates.isEmpty && objectExtruder.isEmpty && objectParts.isEmpty && filamentColours.isEmpty
    }

    /// Bambu part subtypes that are not physical print geometry and should not appear in preview.
    public static func isPreviewExcludedPartSubtype(_ subtype: String) -> Bool {
        switch subtype {
        case "negative_part", "modifier_part", "support_blocker", "support_enforcer":
            true
        default:
            false
        }
    }

    /// Whether a meshed part referenced by `partId` under `buildItemObjectId` should be emitted.
    /// Unknown or unlisted parts are included (generic fallback).
    public func shouldIncludePart(buildItemObjectId: String, partId: String?) -> Bool {
        guard let parts = objectParts[buildItemObjectId], !parts.isEmpty else { return true }
        guard let partId else {
            // Object-level mesh with no matching part entry — keep when any part is printable.
            return parts.contains { !Self.isPreviewExcludedPartSubtype($0.subtype) }
        }
        guard let part = parts.first(where: { $0.id == partId }) else { return true }
        return !Self.isPreviewExcludedPartSubtype(part.subtype)
    }

    /// Resolves a 0-based material index: painted extruder → valid part extruder → build-item object
    /// extruder → mesh object id extruder. Returns nil when no palette assignment applies.
    public func resolveMaterialIndex(
        buildItemObjectId: String,
        partId: String?,
        meshObjectId: String,
        paintedExtruder: Int
    ) -> Int? {
        guard !filamentColours.isEmpty else { return nil }
        if paintedExtruder >= 1, paintedExtruder <= filamentColours.count {
            return paintedExtruder - 1
        }
        if
            let partId,
            let part = objectParts[buildItemObjectId]?.first(where: { $0.id == partId }),
            let ext = part.extruder,
            ext >= 1, ext <= filamentColours.count
        {
            return ext - 1
        }
        if let ext = objectExtruder[buildItemObjectId], ext >= 1, ext <= filamentColours.count {
            return ext - 1
        }
        if let ext = objectExtruder[meshObjectId], ext >= 1, ext <= filamentColours.count {
            return ext - 1
        }
        return nil
    }

    // MARK: - Resolved lookups for the mesh pipeline

    /// Object id → 0-based index into `plates`. Empty when there are no plates.
    public var objectPlateIndex: [String: Int] {
        var map: [String: Int] = [:]
        for (idx, plate) in plates.enumerated() {
            for oid in plate.objectIds {
                map[oid] = idx
            }
        }
        return map
    }

    /// Materials derived from the filament palette, one per filament, in extruder order.
    /// Index `i` corresponds to extruder `i + 1`. Empty when no palette is present.
    public func materials() -> [BaseMaterial] {
        filamentColours.enumerated().map { idx, colour in
            BaseMaterial(name: "Filament \(idx + 1)", color: colour)
        }
    }

    /// A palette plus at least one object or part assignment.
    public var hasColorAssignment: Bool {
        !filamentColours.isEmpty && (!objectExtruder.isEmpty || objectParts.values.contains { parts in
            parts.contains { part in
                guard let slot = part.extruder else { return false }
                return slot > 0 && slot <= filamentColours.count
            }
        })
    }

    /// Object id → 0-based material index (extruder − 1), clamped to the palette range.
    /// Objects with no extruder, or an out-of-range one, are omitted (caller uses -1/default).
    public var objectMaterialIndex: [String: Int] {
        var map: [String: Int] = [:]
        for (oid, extruder) in objectExtruder {
            guard extruder >= 1, extruder <= filamentColours.count else { continue }
            map[oid] = extruder - 1
        }
        return map
    }

    // MARK: - Parsing

    /// Parses the two Bambu config files. Either may be `nil` (absent from the archive).
    public static func parse(modelSettings: Data?, projectSettings: Data?) -> BambuModelConfig {
        let (plates, extruders, parts) = parseModelSettings(modelSettings)
        let colours = parseFilamentColours(projectSettings)
        return BambuModelConfig(
            plates: plates,
            objectExtruder: extruders,
            objectParts: parts,
            filamentColours: colours
        )
    }

    /// Parses `model_settings.config` (XML) into plates, object→extruder, and per-object parts.
    private static func parseModelSettings(_ data: Data?)
        -> ([ResolvedPlate], [String: Int], [String: [ObjectPart]])
    {
        guard let data, !data.isEmpty,
              ThreeMFMeshParser.isSafeXMLForFoundationParser(data)
        else { return ([], [:], [:]) }
        let delegate = ModelSettingsDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !delegate.aborted else { return ([], [:], [:]) }
        // Plates sorted by id so display order is deterministic and matches plater_id.
        let plates = delegate.plates
            .map { ResolvedPlate(id: $0.id, name: $0.name, objectIds: $0.objectIds) }
            .sorted { $0.id < $1.id }
        return (plates, delegate.objectExtruder, delegate.objectParts)
    }

    /// Parses `filament_colour` from `project_settings.config` (JSON). The value is an array
    /// of hex strings like `"#RRGGBB"` / `"#RRGGBBAA"`.
    private static func parseFilamentColours(_ data: Data?) -> [SIMD4<Float>] {
        guard let data, !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["filament_colour"] as? [String]
        else { return [] }
        return raw.prefix(ThreeMFMeshParser.maxMaterials).map {
            parseHexColor($0) ?? SIMD4<Float>(0.85, 0.85, 0.85, 1)
        }
    }

    /// Maximum `paint_color` hex length accepted per triangle. Real MMU segmentation strings
    /// are a few dozen to a few hundred chars; capping bounds work on crafted attributes.
    private static let maxPaintColorHexBytes = 4096

    /// Decodes a Bambu/PrusaSlicer `paint_color` (a.k.a. `mmu_segmentation`) hex string into
    /// the dominant **extruder index (1-based)** painted on the triangle, or `0` for none/base.
    ///
    /// Bambu Studio TriangleSelector::serialize writes a little-endian bitstream —
    /// process hex chars right-to-left, each nibble LSB-first. Per triangle: 2 bits = number of
    /// split sides (0 = leaf); a leaf then has 2 bits `sc` (`<3` → state, `==3` → 4-bit extended
    /// `3+e`, with each `F` adding 15 and continuing). A split triangle has 2 bits `special_side` then
    /// `nss+1` recursive children; we return the dominant leaf extruder (not an exact sub-triangle map).
    static func decodePaintColor(_ hex: String) -> Int {
        if let result = hex.utf8.withContiguousStorageIfAvailable({ decodePaintColor(utf8: $0) }) {
            return result
        }
        let bytes = Array(hex.utf8)
        return bytes.withUnsafeBufferPointer { decodePaintColor(utf8: $0) }
    }

    static func decodePaintColor(utf8: UnsafeBufferPointer<UInt8>) -> Int {
        guard !utf8.isEmpty, utf8.count <= maxPaintColorHexBytes else { return 0 }
        for b in utf8 where hexNibble(b) == nil {
            return 0
        }
        let totalBits = utf8.count * 4
        var pos = 0
        func read(_ n: Int) -> Int {
            var r = 0
            for i in 0 ..< n {
                guard pos < totalBits else { break }
                let byteIdx = utf8.count - 1 - (pos >> 2)
                let bitOffset = pos & 3
                let nibble = hexNibble(utf8[byteIdx]) ?? 0
                if (nibble & (1 << bitOffset)) != 0 {
                    r |= (1 << i)
                }
                pos += 1
            }
            return r
        }
        var inlineCounts = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var extraSlots: [(state: Int, count: Int)] = []
        func bump(_ state: Int) {
            guard state >= 1 else { return }
            if state < 16 {
                switch state {
                case 1: inlineCounts.0 += 1
                case 2: inlineCounts.1 += 1
                case 3: inlineCounts.2 += 1
                case 4: inlineCounts.3 += 1
                case 5: inlineCounts.4 += 1
                case 6: inlineCounts.5 += 1
                case 7: inlineCounts.6 += 1
                case 8: inlineCounts.7 += 1
                case 9: inlineCounts.8 += 1
                case 10: inlineCounts.9 += 1
                case 11: inlineCounts.10 += 1
                case 12: inlineCounts.11 += 1
                case 13: inlineCounts.12 += 1
                case 14: inlineCounts.13 += 1
                case 15: inlineCounts.14 += 1
                default: break
                }
            } else if let idx = extraSlots.firstIndex(where: { $0.state == state }) {
                extraSlots[idx].count += 1
            } else {
                extraSlots.append((state, 1))
            }
        }
        func dominantState() -> Int {
            let inline: [Int] = [
                inlineCounts.0, inlineCounts.1, inlineCounts.2, inlineCounts.3,
                inlineCounts.4, inlineCounts.5, inlineCounts.6, inlineCounts.7,
                inlineCounts.8, inlineCounts.9, inlineCounts.10, inlineCounts.11,
                inlineCounts.12, inlineCounts.13, inlineCounts.14, inlineCounts.15,
            ]
            var bestState = 0
            var bestCount = 0
            for state in 1 ... 15 {
                let count = inline[state - 1]
                if count > bestCount {
                    bestCount = count
                    bestState = state
                }
            }
            for slot in extraSlots where slot.count > bestCount {
                bestCount = slot.count
                bestState = slot.state
            }
            return bestState
        }
        func readLeafState() -> Int {
            let sc = read(2)
            if sc < 3 {
                return sc
            }
            var state = 3
            while pos + 4 <= totalBits {
                let digit = read(4)
                state += digit
                if digit != 15 { return state }
            }
            return 0
        }
        func decodeSubTree(depth: Int) {
            guard depth < 32, pos < totalBits else { return }
            let nss = read(2)
            if nss == 0 {
                let state = readLeafState()
                if state >= 1 {
                    bump(state)
                }
            } else {
                _ = read(2) // special_side
                for _ in 0 ... nss {
                    decodeSubTree(depth: depth + 1)
                }
            }
        }
        guard pos < totalBits else { return 0 }
        let rootNSS = read(2)
        if rootNSS == 0 {
            let state = readLeafState()
            return state >= 1 ? state : 0
        }
        _ = read(2) // special_side
        for _ in 0 ... rootNSS {
            decodeSubTree(depth: 1)
        }
        return dominantState()
    }

    @inline(__always)
    private static func hexNibble(_ byte: UInt8) -> Int? {
        HexColorParser.hexNibble(byte)
    }

    /// Parses `#RRGGBB` / `#RRGGBBAA` into RGBA 0...1. Returns nil on malformed input.
    static func parseHexColor(_ s: String) -> SIMD4<Float>? {
        HexColorParser.parse(s)
    }
}

/// Collects plates and per-object extruder assignments from `model_settings.config`.
/// Uses the element stack so a `<metadata key="extruder">` is attributed to its immediate
/// parent: an `<object>` (object-level color), not a nested `<part>` or `<model_instance>`.
private final class ModelSettingsDelegate: NSObject, XMLParserDelegate {
    private static let maxElements = 100_000
    private static let maxDepth = 64

    struct PlateAcc {
        let id: Int
        var name: String = ""
        var objectIds: [String] = []
    }

    private(set) var plates: [PlateAcc] = []
    private(set) var objectExtruder: [String: Int] = [:]
    private(set) var objectParts: [String: [BambuModelConfig.ObjectPart]] = [:]
    private(set) var aborted = false

    private var elementCount = 0
    private var stack: [String] = []
    private var currentObjectId: String?
    private var currentPlate: PlateAcc?
    private var currentObjectPartList: [BambuModelConfig.ObjectPart] = []
    private var currentPartId: String?
    private var currentPartSubtype: String = "normal_part"
    private var currentPartExtruder: Int?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String]
    ) {
        elementCount += 1
        if elementCount > Self.maxElements || stack.count >= Self.maxDepth {
            aborted = true
            parser.abortParsing()
            return
        }
        let parent = stack.last
        switch elementName {
        case "object":
            currentObjectId = attributeDict["id"]
            currentObjectPartList = []
        case "part":
            currentPartId = attributeDict["id"]
            currentPartSubtype = attributeDict["subtype"] ?? "normal_part"
            currentPartExtruder = nil
        case "plate":
            currentPlate = PlateAcc(id: 0)
        case "metadata":
            handleMetadata(key: attributeDict["key"], value: attributeDict["value"], parent: parent)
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

    private func handleMetadata(key: String?, value: String?, parent: String?) {
        guard let key, let value else { return }
        switch parent {
        case "object":
            if key == "extruder", let oid = currentObjectId, let n = Int(value) {
                objectExtruder[oid] = n
            }
        case "part":
            if key == "extruder", let n = Int(value) {
                currentPartExtruder = n
            }
        case "plate":
            if key == "plater_id", let id = Int(value), id >= 1, id <= 1024 {
                currentPlate = PlateAcc(
                    id: id,
                    name: currentPlate?.name ?? "",
                    objectIds: currentPlate?.objectIds ?? []
                )
            } else if key == "plater_name" {
                currentPlate?.name = UntrustedTextSanitizer.singleLine(value, maxScalars: 256)
            }
        case "model_instance":
            if key == "object_id" {
                currentPlate?.objectIds.append(value)
            }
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
        switch elementName {
        case "object":
            if let oid = currentObjectId, !currentObjectPartList.isEmpty {
                objectParts[oid] = currentObjectPartList
            }
            currentObjectId = nil
            currentObjectPartList = []
        case "part":
            if let pid = currentPartId {
                currentObjectPartList.append(BambuModelConfig.ObjectPart(
                    id: pid,
                    subtype: currentPartSubtype,
                    extruder: currentPartExtruder
                ))
            }
            currentPartId = nil
            currentPartSubtype = "normal_part"
            currentPartExtruder = nil
        case "plate":
            if let plate = currentPlate, plate.id >= 1, plate.id <= 1024,
               plates.count < 256, !plates.contains(where: { $0.id == plate.id })
            {
                plates.append(plate)
            }
            currentPlate = nil
        default:
            break
        }
    }
}
