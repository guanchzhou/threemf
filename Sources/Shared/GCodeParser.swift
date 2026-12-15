import Darwin
import Foundation
import os
import simd

private let log = Logger(subsystem: "com.andreymaltsev.3mf-quicklook", category: "GCode")

public enum GCodeParserError: Error, LocalizedError {
    case cannotReadFile
    case fileTooLarge
    case noSegments

    public var errorDescription: String? {
        switch self {
        case .cannotReadFile: "Cannot read G-code file"
        case .fileTooLarge: "G-code file exceeds maximum size"
        case .noSegments: "No toolpath segments found in G-code file"
        }
    }
}

/// Streaming line-oriented parser for `.gcode` files. Recognizes G0/G1 linear moves and
/// G2/G3 arcs with X/Y/Z/E/F parameters; tracks modal M82/M83 and G90/G91. Layer
/// boundaries detected by Z increase.
public enum GCodeParser {
    /// Hard cap on file size before parsing — bounds memory.
    public static let maxFileSize = ResourceLimits.cli.maxGCodeFileBytes

    /// Hard cap on segment count for the CLI (Quick Look uses ``ResourceLimits/quickLook``).
    public static let maxSegments = ResourceLimits.cli.maxGCodeSegments

    /// Finder thumbnail budget. The parser still walks the whole file (so the silhouette
    /// spans the print) but keeps at most this many segments via online stride doubling.
    public static let thumbnailSegmentBudget = 32768

    /// Target chord length (mm) when subdividing G2/G3 arcs into straight segments.
    private static let arcChordMM: Float = 0.5

    /// Per-arc segment cap so a huge radius cannot exhaust the segment budget alone.
    private static let maxSegmentsPerArc = 16384

    public static func parse(
        from fileURL: URL,
        limits: ResourceLimits = .cli,
        cancellation: ParseCancellation? = nil,
        outputSegmentBudget: Int? = nil,
        computesStatistics: Bool = true
    ) throws -> ToolpathData {
        let data: Data
        do {
            data = try BoundedFileReader.dataContents(
                of: fileURL,
                maxByteCount: limits.maxGCodeFileBytes,
                cancellation: cancellation
            )
        } catch BoundedFileReader.ReadError.fileTooLarge {
            throw GCodeParserError.fileTooLarge
        }
        guard !data.isEmpty else {
            throw GCodeParserError.noSegments
        }
        return try parse(
            data: data,
            limits: limits,
            cancellation: cancellation,
            outputSegmentBudget: outputSegmentBudget,
            computesStatistics: computesStatistics
        )
    }

    public static func parse(
        data: Data,
        limits: ResourceLimits = .cli,
        cancellation: ParseCancellation? = nil,
        outputSegmentBudget: Int? = nil,
        computesStatistics: Bool = true
    ) throws -> ToolpathData {
        var segments: [ToolpathSegment] = []
        var pos = simd_float3(0, 0, 0)
        var lastE: Float = 0
        var feedrate: Float = 0
        var layerIndex = 0
        var lastLayerZ: Float = -.infinity
        var lastExtrudedZ: Float = -.infinity
        var extrudedOnCurrentLayer = false
        var totalExtrudedDouble: Double = 0
        var totalTravelDouble: Double = 0
        var estimatedSeconds: Double = 0
        var absoluteE = true
        var absoluteXYZ = true
        var planeIsXY = true
        let retainsSegments = outputSegmentBudget != 0
        let downsampleBudget: Int? = if let requested = outputSegmentBudget, requested > 0 {
            max(2, min(requested, limits.maxGCodeSegments))
        } else {
            nil
        }
        var keepStride = 1
        var moveIndex = 0
        var totalEmittedSegments = 0
        var boundsMin = simd_float3.zero
        var boundsMax = simd_float3.zero
        var hitSegmentCap = false
        var slicerLayerMarkers = false
        var previousMarkerZ: Float?
        var currentFeature = ToolpathFeatureKind.unknown
        var currentFilament: UInt8 = 0
        var m73Progress: Float?
        var m73Remaining: Float?
        var headerMachine: String?
        var headerSlicer: String?
        var configFilamentColours: [SIMD4<Float>] = []
        var headerBlockActive = false
        var configBlockActive = false

        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw GCodeParserError.cannotReadFile
            }
            let count = raw.count
            var i = 0
            var poller = CancellationPoller(cancellation)

            func emitSegment(from start: simd_float3, to end: simd_float3, extrudes: Bool) {
                if totalEmittedSegments == 0 {
                    boundsMin = simd_min(start, end)
                    boundsMax = simd_max(start, end)
                } else {
                    boundsMin = simd_min(boundsMin, simd_min(start, end))
                    boundsMax = simd_max(boundsMax, simd_max(start, end))
                }
                totalEmittedSegments += 1

                var keepsSegment = retainsSegments
                if retainsSegments, let budget = downsampleBudget {
                    if segments.count >= budget {
                        compactEvenIndices(&segments)
                        if keepStride < Int.max / 2 {
                            keepStride *= 2
                        }
                    }
                    keepsSegment = moveIndex % keepStride == 0
                    moveIndex += 1
                }

                if computesStatistics || keepsSegment {
                    let segment = ToolpathSegment(
                        start: start,
                        end: end,
                        extrudes: extrudes,
                        feedrate: feedrate,
                        layerIndex: layerIndex,
                        featureKind: currentFeature,
                        filamentIndex: currentFilament
                    )
                    if computesStatistics {
                        let len = Double(segment.length)
                        if len.isFinite, len > 0 {
                            if extrudes {
                                totalExtrudedDouble += len
                            } else {
                                totalTravelDouble += len
                            }
                            if feedrate.isFinite, feedrate > 0 {
                                estimatedSeconds += len / (Double(feedrate) / 60)
                            }
                        }
                    }
                    if keepsSegment {
                        segments.append(segment)
                    }
                }

                if totalEmittedSegments >= limits.maxGCodeSegments {
                    if retainsSegments, downsampleBudget == nil {
                        log.notice("GCodeParser: reached maxSegments cap (\(limits.maxGCodeSegments)); truncating")
                    }
                    hitSegmentCap = true
                }
            }

            func applyChangeLayerMarker() {
                slicerLayerMarkers = true
                if extrudedOnCurrentLayer {
                    layerIndex += 1
                    extrudedOnCurrentLayer = false
                }
            }

            func processCommentLine(_ lineStart: Int, _ lineEnd: Int) {
                var p = lineStart
                while p < lineEnd, base[p] == 0x20 || base[p] == 0x09 {
                    p += 1
                }
                guard p < lineEnd, base[p] == 0x3B else { return }
                p += 1
                while p < lineEnd, base[p] == 0x20 || base[p] == 0x09 {
                    p += 1
                }
                guard p < lineEnd else { return }

                if GCodeCommentScanner.matches(base, p, lineEnd, GCodeCommentScanner.headerBlockStart) {
                    headerBlockActive = true
                    return
                }
                if GCodeCommentScanner.matches(base, p, lineEnd, GCodeCommentScanner.headerBlockEnd) {
                    headerBlockActive = false
                    return
                }
                if GCodeCommentScanner.matches(base, p, lineEnd, GCodeCommentScanner.configBlockStart) {
                    configBlockActive = true
                    return
                }
                if GCodeCommentScanner.matches(base, p, lineEnd, GCodeCommentScanner.configBlockEnd) {
                    configBlockActive = false
                    return
                }

                if GCodeCommentScanner.matches(base, p, lineEnd, GCodeCommentScanner.changeLayer) {
                    applyChangeLayerMarker()
                    return
                }

                if let z = GCodeCommentScanner.parseZHeight(base, p, lineEnd) {
                    if let previousMarkerZ, z > previousMarkerZ + 0.001, extrudedOnCurrentLayer {
                        applyChangeLayerMarker()
                    }
                    previousMarkerZ = z
                    return
                }

                if let feature = GCodeCommentScanner.parseFeatureOrType(base, p, lineEnd) {
                    currentFeature = feature
                    return
                }

                if headerBlockActive || configBlockActive {
                    GCodeCommentScanner.ingestBlockLine(
                        base, p, lineEnd,
                        headerBlock: headerBlockActive,
                        machine: &headerMachine,
                        slicer: &headerSlicer,
                        filamentColours: &configFilamentColours
                    )
                }
            }

            func noteLayer(forZ newZ: Float, extrudes: Bool) {
                if slicerLayerMarkers {
                    if extrudes {
                        extrudedOnCurrentLayer = true
                        lastExtrudedZ = newZ
                    }
                    return
                }
                if lastLayerZ == -.infinity {
                    layerIndex = 0
                    lastLayerZ = newZ
                } else if newZ > lastLayerZ + 0.001 {
                    if extrudedOnCurrentLayer {
                        layerIndex += 1
                        extrudedOnCurrentLayer = false
                    }
                    lastLayerZ = newZ
                } else if newZ < lastLayerZ - 0.001, !extrudedOnCurrentLayer {
                    if lastExtrudedZ == -.infinity {
                        // Still in pre-print travel moves (e.g. G0 Z10 homing lift before layer 1);
                        // adopt the lower Z on layer 0 rather than collapsing early print layers.
                        lastLayerZ = newZ
                    } else if newZ <= lastExtrudedZ + 0.001 {
                        // Travel Z-hop returned to the current print layer without extruding.
                        layerIndex = max(0, layerIndex - 1)
                        lastLayerZ = lastExtrudedZ
                        extrudedOnCurrentLayer = true
                    } else {
                        // Travel Z-hop lowered onto the next print layer above lastExtrudedZ.
                        lastLayerZ = newZ
                    }
                }
                if extrudes {
                    extrudedOnCurrentLayer = true
                    lastExtrudedZ = newZ
                }
            }

            func skipWhitespaceAndParens(_ cursor: inout Int, limit: Int) {
                while cursor < limit {
                    let b = base[cursor]
                    if b == 0x20 || b == 0x09 {
                        cursor += 1
                    } else if b == 0x28 { // '('
                        cursor += 1
                        while cursor < limit, base[cursor] != 0x29 { // ')'
                            cursor += 1
                        }
                        if cursor < limit {
                            cursor += 1
                        }
                    } else {
                        break
                    }
                }
            }

            var lastPollPos = 0
            while i < count {
                if hitSegmentCap {
                    break
                }
                if i - lastPollPos >= 65536 {
                    try poller.tick()
                    lastPollPos = i
                }

                let lineStart = i
                let newlinePtr = Darwin.memchr(base.advanced(by: i), 0x0A, count - i)
                let lineEnd: Int = newlinePtr.map {
                    base.distance(to: UnsafePointer($0.assumingMemoryBound(to: UInt8.self)))
                } ?? count
                defer { i = lineEnd < count ? lineEnd + 1 : count }
                try poller.tick()
                lastPollPos = lineEnd
                guard lineEnd - lineStart <= 1_048_576 else { continue }

                var p = lineStart
                while p < lineEnd, base[p] == 0x20 || base[p] == 0x09 {
                    p += 1
                }
                if p >= lineEnd {
                    continue
                }
                if base[p] == 0x3B {
                    let commentEnd = base[lineEnd - 1] == 0x0D ? lineEnd - 1 : lineEnd
                    processCommentLine(lineStart, commentEnd)
                    continue
                }

                var endOfCode = lineEnd
                for j in p ..< lineEnd where base[j] == 0x3B {
                    endOfCode = j
                    break
                }
                skipWhitespaceAndParens(&p, limit: endOfCode)
                guard p < endOfCode else { continue }

                let letter = base[p]
                let isG = letter == 0x47 || letter == 0x67 // G or g
                let isM = letter == 0x4D || letter == 0x6D // M or m
                let isT = letter == 0x54 || letter == 0x74 // T or t
                if isT {
                    p += 1
                    var toolNum = 0
                    var sawDigit = false
                    while p < endOfCode, base[p] >= 0x30, base[p] <= 0x39 {
                        sawDigit = true
                        if toolNum <= 9999 {
                            toolNum = toolNum * 10 + Int(base[p] - 0x30)
                        }
                        p += 1
                    }
                    if sawDigit, toolNum < 255 {
                        currentFilament = UInt8(toolNum + 1)
                    }
                    continue
                }
                guard isG || isM else { continue }
                p += 1

                // Skip leading zeros, then parse the command number (G00 → 0, G01 → 1, G10 → 10).
                var sawZero = false
                while p < endOfCode, base[p] == 0x30 {
                    sawZero = true
                    p += 1
                }
                var cmdNum = 0
                if p < endOfCode, base[p] >= 0x31, base[p] <= 0x39 {
                    while p < endOfCode, base[p] >= 0x30, base[p] <= 0x39 {
                        if cmdNum <= 9999 {
                            cmdNum = cmdNum * 10 + Int(base[p] - 0x30)
                        }
                        p += 1
                    }
                } else if sawZero {
                    cmdNum = 0
                } else {
                    continue
                }

                // Standalone modal lines (M82/M83/M73/M620, G90/G91, G17/G18/G19).
                if isM {
                    if cmdNum == 82 {
                        absoluteE = true
                        continue
                    }
                    if cmdNum == 83 {
                        absoluteE = false
                        continue
                    }
                    if cmdNum == 73 || cmdNum == 620 || cmdNum == 621 {
                        // M620.1 sets purge parameters, not the active AMS slot.
                        if p < endOfCode, base[p] == 0x2E { continue }
                        var scan = p
                        while scan < endOfCode, base[scan] != 0x3B {
                            skipWhitespaceAndParens(&scan, limit: endOfCode)
                            guard scan < endOfCode, base[scan] != 0x3B else { break }
                            let key = base[scan]
                            scan += 1
                            let valStart = scan
                            while scan < endOfCode, base[scan] != 0x3B {
                                let c = base[scan]
                                if c == 0x20 || c == 0x09 || c == 0x28 { break }
                                let isLetter = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                                if isLetter { break }
                                scan += 1
                            }
                            guard scan > valStart else { continue }
                            let value = parseFloat(base: base, start: valStart, end: scan)
                            if cmdNum == 73 {
                                if key == 0x50 || key == 0x70, value.isFinite {
                                    m73Progress = value
                                } else if key == 0x52 || key == 0x72, value.isFinite {
                                    m73Remaining = value
                                } else if key == 0x51 || key == 0x71, value.isFinite {
                                    m73Progress = value
                                } else if key == 0x53 || key == 0x73, value.isFinite {
                                    m73Remaining = value
                                }
                            } else if key == 0x53 || key == 0x73, let slot = UInt8(exactly: value), slot < 255 {
                                currentFilament = slot + 1
                            }
                        }
                        continue
                    }
                    continue
                }
                if cmdNum == 90 {
                    absoluteXYZ = true
                    continue
                }
                if cmdNum == 91 {
                    absoluteXYZ = false
                    continue
                }
                if cmdNum == 17 {
                    planeIsXY = true
                    continue
                }
                if cmdNum == 18 || cmdNum == 19 {
                    planeIsXY = false
                    continue
                }

                let isLinear = cmdNum == 0 || cmdNum == 1
                let isArcCW = cmdNum == 2
                let isArcCCW = cmdNum == 3
                let isSetPosition = cmdNum == 92
                guard isLinear || isArcCW || isArcCCW || isSetPosition else { continue }

                // Non-XY plane: skip arcs (G17 assumed for arcs we do handle).
                if isArcCW || isArcCCW, !planeIsXY {
                    continue
                }

                // Parse parameters: X/Y/Z/E/F and I/J/R for arcs.
                var newX = pos.x, newY = pos.y, newZ = pos.z
                var newE = lastE
                var sawE = false
                var sawX = false, sawY = false, sawZ = false
                var iOffset: Float = 0, jOffset: Float = 0
                var sawI = false, sawJ = false
                var radius: Float = 0
                var sawR = false

                while p < endOfCode, base[p] != 0x3B {
                    skipWhitespaceAndParens(&p, limit: endOfCode)
                    guard p < endOfCode, base[p] != 0x3B else { break }
                    let key = base[p]
                    p += 1
                    let valStart = p
                    while p < endOfCode, base[p] != 0x3B {
                        let c = base[p]
                        // End of token when we hit whitespace, comment opener, or another letter.
                        // Keep an exponent marker (`1e999`, `1E-3`) inside the number so
                        // it is not parsed as a new E-axis word.
                        if c == 0x20 || c == 0x09 || c == 0x28 {
                            break
                        }
                        let isLetter = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                        if isLetter {
                            let isExponent = c == 0x45 || c == 0x65
                            if isExponent, p > valStart, p + 1 < endOfCode {
                                let prev = base[p - 1]
                                let next = base[p + 1]
                                let prevDigit = prev >= 0x30 && prev <= 0x39
                                let nextOk = (next >= 0x30 && next <= 0x39) || next == 0x2B || next == 0x2D
                                if prevDigit, nextOk {
                                    p += 1
                                    continue
                                }
                            }
                            break
                        }
                        p += 1
                    }
                    let value = parseFloat(base: base, start: valStart, end: p)

                    switch key {
                    case 0x58, 0x78: // X
                        if absoluteXYZ || isSetPosition {
                            newX = value
                        } else {
                            newX = pos.x + value
                        }
                        sawX = true
                    case 0x59, 0x79: // Y
                        if absoluteXYZ || isSetPosition {
                            newY = value
                        } else {
                            newY = pos.y + value
                        }
                        sawY = true
                    case 0x5A, 0x7A: // Z
                        if absoluteXYZ || isSetPosition {
                            newZ = value
                        } else {
                            newZ = pos.z + value
                        }
                        sawZ = true
                    case 0x45, 0x65: // E
                        newE = value
                        sawE = true
                    case 0x46, 0x66: // F (sticky across moves; ignore non-finite / negative)
                        if value.isFinite, value >= 0 {
                            feedrate = value
                        }
                    case 0x49, 0x69: // I
                        iOffset = value
                        sawI = true
                    case 0x4A, 0x6A: // J
                        jOffset = value
                        sawJ = true
                    case 0x52, 0x72: // R
                        radius = value
                        sawR = true
                    default: break
                    }
                }

                if (sawX && !newX.isFinite) || (sawY && !newY.isFinite) || (sawZ && !newZ.isFinite)
                    || (sawE && !newE.isFinite)
                {
                    continue
                }
                if (sawI && !iOffset.isFinite) || (sawJ && !jOffset.isFinite) || (sawR && !radius.isFinite) {
                    continue
                }

                if isSetPosition {
                    // G92 resets logical axis coordinates (most commonly `G92 E0` in M82 mode)
                    // without moving the toolhead or emitting a segment.
                    if sawX {
                        pos.x = newX
                    }
                    if sawY {
                        pos.y = newY
                    }
                    if sawZ {
                        pos.z = newZ
                    }
                    if sawE {
                        lastE = newE
                    }
                    continue
                }

                let extrudes: Bool = if absoluteE {
                    sawE && newE > lastE
                } else {
                    sawE && newE > 0
                }

                if isLinear {
                    noteLayer(forZ: newZ, extrudes: extrudes)
                    let newPos = simd_float3(newX, newY, newZ)
                    emitSegment(from: pos, to: newPos, extrudes: extrudes)
                    pos = newPos
                    if absoluteE, sawE {
                        lastE = newE
                    }
                    if hitSegmentCap {
                        break
                    }
                    continue
                }

                // G2/G3 arc in the XY plane (helical Z allowed).
                let endXY = simd_float2(newX, newY)
                let startXY = simd_float2(pos.x, pos.y)
                var center: simd_float2

                if sawI || sawJ {
                    center = startXY + simd_float2(iOffset, jOffset)
                } else if sawR {
                    let dx = endXY.x - startXY.x
                    let dy = endXY.y - startXY.y
                    let d = hypot(dx, dy)
                    let absR = abs(radius)
                    // Radius must reach the endpoint (chord half-length ≤ |R|).
                    guard d > 1e-8, absR * 2 >= d - 1e-5 else { continue }
                    let halfD = d * 0.5
                    let h = sqrt(max(0, absR * absR - halfD * halfD))
                    // Unit perpendicular to the chord.
                    let invD = 1 / d
                    var hx = -dy * invD
                    var hy = dx * invD
                    // Side selection: CW vs CCW, flipped for negative R (major arc).
                    let clockwise = isArcCW
                    if clockwise != (radius < 0) {
                        hx = -hx
                        hy = -hy
                    }
                    center = simd_float2(
                        (startXY.x + endXY.x) * 0.5 + hx * h,
                        (startXY.y + endXY.y) * 0.5 + hy * h
                    )
                } else {
                    continue
                }

                guard center.x.isFinite, center.y.isFinite else { continue }

                let radiusVec = startXY - center
                let arcRadius = simd_length(radiusVec)
                guard arcRadius > 1e-8, arcRadius.isFinite else { continue }

                let startAngle = atan2(startXY.y - center.y, startXY.x - center.x)
                let endAngle = atan2(endXY.y - center.y, endXY.x - center.x)

                var sweep: Float
                if isArcCW {
                    sweep = startAngle - endAngle
                    if sweep <= 1e-7 {
                        sweep += 2 * Float.pi
                    }
                } else {
                    sweep = endAngle - startAngle
                    if sweep <= 1e-7 {
                        sweep += 2 * Float.pi
                    }
                }

                let rawSegs = ceil(abs(Double(arcRadius) * Double(sweep)) / Double(arcChordMM))
                guard rawSegs.isFinite else { continue }
                var nSeg = max(1, Int(min(rawSegs, Double(maxSegmentsPerArc))))
                nSeg = min(nSeg, max(0, limits.maxGCodeSegments - totalEmittedSegments))

                noteLayer(forZ: newZ, extrudes: extrudes)

                var prev = pos
                for s in 1 ... nSeg {
                    try poller.tick()
                    let t = Float(s) / Float(nSeg)
                    let angle: Float = if isArcCW {
                        startAngle - sweep * t
                    } else {
                        startAngle + sweep * t
                    }
                    let xy = center + simd_float2(cos(angle), sin(angle)) * arcRadius
                    let z = (1.0 - t) * pos.z + t * newZ
                    // Snap the final chord exactly to the commanded endpoint.
                    let end = if s == nSeg {
                        simd_float3(newX, newY, newZ)
                    } else {
                        simd_float3(xy.x, xy.y, z)
                    }
                    guard end.x.isFinite, end.y.isFinite, end.z.isFinite else {
                        break
                    }
                    emitSegment(from: prev, to: end, extrudes: extrudes)
                    prev = end
                    if hitSegmentCap {
                        break
                    }
                }
                pos = prev
                if absoluteE, sawE {
                    lastE = newE
                }
                if hitSegmentCap {
                    break
                }
            }
        }

        guard totalEmittedSegments > 0 else {
            throw GCodeParserError.noSegments
        }
        // Sanitize the ETA and lengths before they leave the parser. Crafted coords (Inf via
        // a `1e999` token, or huge-finite via `1e30`) drive these non-finite or absurdly large;
        // downstream `Int(...)` or `JSONEncoder` would then trap or throw.
        let safeSeconds = estimatedSeconds.isFinite
            ? min(max(estimatedSeconds, 0), 3_153_600_000) // 100 * 365.25 * 24 * 3600
            : 0
        let maxFloatAsDouble = Double(Float.greatestFiniteMagnitude)
        let safeExtruded = totalExtrudedDouble.isFinite
            ? Float(min(max(totalExtrudedDouble, 0), maxFloatAsDouble))
            : 0
        let safeTravel = totalTravelDouble.isFinite
            ? Float(min(max(totalTravelDouble, 0), maxFloatAsDouble))
            : 0
        let gcodeMetadata: GCodePrintMetadata? = if headerMachine != nil || headerSlicer != nil
            || m73Progress != nil || m73Remaining != nil || !configFilamentColours.isEmpty
        {
            GCodePrintMetadata(
                machine: headerMachine,
                slicer: headerSlicer,
                m73ProgressPercent: m73Progress,
                m73RemainingMinutes: m73Remaining,
                filamentColours: configFilamentColours
            )
        } else {
            nil
        }
        return ToolpathData(
            segments: segments,
            totalSegmentCount: totalEmittedSegments,
            layerCount: layerIndex + 1,
            totalExtrudedMM: safeExtruded,
            totalTravelMM: safeTravel,
            estimatedSeconds: safeSeconds,
            gcodeMetadata: gcodeMetadata,
            precomputedBoundingBox: BoundingBox(min: boundsMin, max: boundsMax)
        )
    }

    /// Drops odd indices so a full buffer of `budget` samples becomes ~`budget/2`.
    /// Combined with doubling `keepStride`, later moves still land in the kept set.
    private static func compactEvenIndices(_ segments: inout [ToolpathSegment]) {
        var write = 0
        for read in stride(from: 0, to: segments.count, by: 2) {
            if write != read {
                segments[write] = segments[read]
            }
            write += 1
        }
        segments.removeSubrange(write...)
    }

    /// Inline float parser over a byte range. Handles sign, fraction, exponent.
    @inline(__always)
    private static func parseFloat(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Float {
        FastFloatParser.parse(base: base, start: start, end: end)
    }
}

// MARK: - Bambu/Orca comment scanner (byte-oriented, no per-move heap allocs)

private enum GCodeCommentScanner {
    static let changeLayer: [UInt8] = Array("CHANGE_LAYER".utf8)
    static let headerBlockStart: [UInt8] = Array("HEADER_BLOCK_START".utf8)
    static let headerBlockEnd: [UInt8] = Array("HEADER_BLOCK_END".utf8)
    static let configBlockStart: [UInt8] = Array("CONFIG_BLOCK_START".utf8)
    static let configBlockEnd: [UInt8] = Array("CONFIG_BLOCK_END".utf8)
    static let zHeight: [UInt8] = Array("Z_HEIGHT".utf8)
    static let featureTag: [UInt8] = Array("FEATURE:".utf8)
    static let typeTag: [UInt8] = Array("TYPE:".utf8)

    static let maxHeaderStringLen = 128
    static let maxFilamentColours = 16

    @inline(__always)
    static func asciiLower(_ b: UInt8) -> UInt8 {
        if b >= 0x41, b <= 0x5A { return b + 0x20 }
        return b
    }

    static func matches(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int, _ token: [UInt8]) -> Bool {
        guard start + token.count <= end else { return false }
        for i in 0 ..< token.count where asciiLower(base[start + i]) != asciiLower(token[i]) {
            return false
        }
        return true
    }

    static func parseZHeight(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int) -> Float? {
        guard matches(base, start, end, zHeight) else { return nil }
        var p = start + zHeight.count
        while p < end, base[p] == 0x20 || base[p] == 0x09 || base[p] == 0x3A {
            p += 1
        }
        guard p < end else { return nil }
        let value = GCodeParser.parseFloatForComments(base: base, start: p, end: end)
        return value.isFinite ? value : nil
    }

    static func parseFeatureOrType(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int) -> ToolpathFeatureKind? {
        var labelStart: Int?
        if matches(base, start, end, featureTag) {
            labelStart = start + featureTag.count
        } else if matches(base, start, end, typeTag) {
            labelStart = start + typeTag.count
        }
        guard var p = labelStart else { return nil }
        while p < end, base[p] == 0x20 || base[p] == 0x09 {
            p += 1
        }
        return classifyFeature(base, p, end)
    }

    static func classifyFeature(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int) -> ToolpathFeatureKind {
        if matchesPhrase(base, start, end, "outer wall")
            || matchesPhrase(base, start, end, "external perimeter")
        {
            return .outerWall
        }
        if matchesPhrase(base, start, end, "inner wall")
            || matchesPhrase(base, start, end, "internal perimeter")
        {
            return .innerWall
        }
        if matchesPhrase(base, start, end, "perimeter") {
            return .innerWall
        }
        if matchesPhrase(base, start, end, "sparse infill") {
            return .sparseInfill
        }
        if matchesPhrase(base, start, end, "internal infill") || matchesPhrase(base, start, end, "infill") {
            return .internalInfill
        }
        if matchesPhrase(base, start, end, "top surface") || matchesPhrase(base, start, end, "top solid infill") {
            return .topSurface
        }
        if matchesPhrase(base, start, end, "bottom surface") || matchesPhrase(base, start, end, "bottom solid infill") {
            return .bottomSurface
        }
        if matchesPhrase(base, start, end, "bridge") {
            return .bridge
        }
        if matchesPhrase(base, start, end, "support") || matchesPhrase(base, start, end, "support material") {
            return .support
        }
        if matchesPhrase(base, start, end, "skirt") {
            return .skirt
        }
        if matchesPhrase(base, start, end, "brim") {
            return .brim
        }
        if matchesPhrase(base, start, end, "gap fill") {
            return .gapFill
        }
        if matchesPhrase(base, start, end, "overhang") {
            return .overhang
        }
        return .unknown
    }

    static func matchesPhrase(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int, _ phrase: String) -> Bool {
        let token = Array(phrase.utf8)
        return matches(base, start, end, token)
    }

    static func ingestBlockLine(
        _ base: UnsafePointer<UInt8>,
        _ start: Int,
        _ end: Int,
        headerBlock: Bool,
        machine: inout String?,
        slicer: inout String?,
        filamentColours: inout [SIMD4<Float>]
    ) {
        var p = start
        while p < end, base[p] == 0x20 || base[p] == 0x09 {
            p += 1
        }
        let keyStart = p
        while p < end {
            let c = base[p]
            if c == 0x3A || c == 0x3D || c == 0x20 || c == 0x09 {
                break
            }
            p += 1
        }
        guard p > keyStart, p - keyStart <= 64 else { return }
        let keyLower = String(bytes: (keyStart ..< p).map { asciiLower(base[$0]) }, encoding: .ascii)
        while p < end, base[p] == 0x3A || base[p] == 0x3D || base[p] == 0x20 || base[p] == 0x09 {
            p += 1
        }
        guard p < end else { return }
        let valStart = p
        while p < end, base[p] != 0x3B {
            p += 1
        }
        guard headerBlock else {
            if keyLower == "filament_colour", filamentColours.count < maxFilamentColours {
                appendFilamentColours(from: base, valStart: valStart, valEnd: end, into: &filamentColours)
            }
            return
        }
        let value = boundedAsciiString(base, valStart, p, maxLen: maxHeaderStringLen)
        switch keyLower {
        case "machine", "printer_model":
            if machine == nil { machine = value }
        case "slicer", "generator":
            if slicer == nil { slicer = value }
        default:
            break
        }
    }

    static func appendFilamentColours(
        from base: UnsafePointer<UInt8>,
        valStart: Int,
        valEnd: Int,
        into colours: inout [SIMD4<Float>]
    ) {
        var i = valStart
        while i < valEnd, colours.count < maxFilamentColours {
            while i < valEnd, base[i] == 0x20 || base[i] == 0x09 || base[i] == 0x3B {
                i += 1
            }
            guard i < valEnd, base[i] == 0x23 else { break }
            let start = i
            while i < valEnd, base[i] != 0x3B, base[i] != 0x20, base[i] != 0x09 { i += 1 }
            guard let colour = parseHexColor(base, start: start, end: i) else { break }
            colours.append(colour)
        }
    }

    static func parseHexColor(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> SIMD4<Float>? {
        guard start < end, base[start] == 0x23 else { return nil }
        let len = end - start
        guard len == 7 || len == 9 else { return nil }
        var value: UInt64 = 0
        for k in (start + 1) ..< end {
            guard let nibble = hexNibble(base[k]) else { return nil }
            value = (value << 4) | UInt64(nibble)
        }
        if len == 7 {
            let r = Float((value >> 16) & 0xFF) / 255
            let g = Float((value >> 8) & 0xFF) / 255
            let b = Float(value & 0xFF) / 255
            return SIMD4<Float>(r, g, b, 1)
        }
        let r = Float((value >> 24) & 0xFF) / 255
        let g = Float((value >> 16) & 0xFF) / 255
        let b = Float((value >> 8) & 0xFF) / 255
        let a = Float(value & 0xFF) / 255
        return SIMD4<Float>(r, g, b, a)
    }

    static func hexNibble(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x30 ... 0x39: Int(byte - 0x30)
        case 0x41 ... 0x46: Int(byte - 0x41 + 10)
        case 0x61 ... 0x66: Int(byte - 0x61 + 10)
        default: nil
        }
    }

    static func boundedAsciiString(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int, maxLen: Int) -> String? {
        var p = start
        while p < end, base[p] == 0x20 || base[p] == 0x09 {
            p += 1
        }
        var q = end
        while q > p, base[q - 1] == 0x20 || base[q - 1] == 0x09 {
            q -= 1
        }
        guard q > p else { return nil }
        let capped = min(q - p, maxLen)
        return String(bytes: UnsafeBufferPointer(start: base + p, count: capped), encoding: .utf8)
    }
}

private extension GCodeParser {
    static func parseFloatForComments(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Float {
        FastFloatParser.parse(base: base, start: start, end: end)
    }
}
