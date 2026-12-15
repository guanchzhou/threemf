import CoreServices
import Foundation

/// Shared Spotlight attribute population for `.3mf`, `.stl`, and `.gcode`. Used by the
/// mdimporter bridge and unit tests.
enum SpotlightMetadataExtractor {
    /// Per-file parse deadline inside `mdworker` so pathological inputs cannot stall indexing.
    private static let parseTimeoutSeconds: TimeInterval = 5

    /// Returns `true` when attributes were populated (including lightweight large-file stubs).
    /// Returns `false` when the file type is unsupported or parsing failed irrecoverably.
    static func populate(attributes: NSMutableDictionary, fileURL: URL) -> Bool {
        let ext = fileURL.pathExtension.lowercased()
        let resolvedURL = fileURL.resolvingSymlinksInPath()
        guard let fileSize = (try? resolvedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            // Fail closed: an unreadable size must never select the full-parse path.
            return false
        }
        let large = fileSize > SpotlightIndexing.largeFileFastPathByteCount
        let cancellation = ParseCancellation(timeout: parseTimeoutSeconds)

        if ext == "3mf", large {
            return populateLarge3MF(
                attributes: attributes,
                fileURL: fileURL,
                fileSize: fileSize,
                cancellation: cancellation
            )
        }
        if ext == "gcode", large {
            return populateLargeGCode(attributes: attributes, fileSize: fileSize)
        }
        if ext == "stl", large {
            return populateLargeSTL(attributes: attributes, fileSize: fileSize)
        }

        if ext == "gcode" {
            return populateGCode(
                attributes: attributes,
                fileURL: fileURL,
                cancellation: cancellation
            )
        }

        let mesh: MeshData
        do {
            switch ext {
            case "stl":
                mesh = try STLParser.parseMesh(
                    from: fileURL,
                    limits: .spotlight,
                    cancellation: cancellation,
                    computesNormals: false
                )
            case "3mf":
                let archive = try ThreeMFArchive(url: fileURL, cancellation: cancellation)
                let plate = archive.gcodePlateNumbers.first
                do {
                    mesh = try ThreeMFMeshParser.parseMesh(
                        from: archive, limits: .spotlight, cancellation: cancellation,
                        computesNormals: false, decodesColors: false
                    )
                } catch {
                    guard let plate, !cancellation.isCancelled else { return false }
                    let info = ThreeMFExtractor.extractPlateInfo(
                        plateIndex: plate, from: archive, cancellation: cancellation
                    )
                    guard let suffix = bambuDescriptionSuffix(info) else { return false }
                    attributes[kMDItemDescription as String] = "Sliced 3MF, plate \(plate)" + suffix
                    return true
                }
                let plateInfo = ThreeMFExtractor.extractPlateInfo(
                    plateIndex: plate ?? mesh.plates.first?.id ?? 1, from: archive, cancellation: cancellation
                )
                populateMesh(attributes: attributes, mesh: mesh, bambuPlate: plateInfo)
                return true
            default:
                return false
            }
        } catch {
            return false
        }
        populateMesh(attributes: attributes, mesh: mesh)
        return true
    }

    private static func populateLarge3MF(
        attributes: NSMutableDictionary,
        fileURL: URL,
        fileSize: Int,
        cancellation: ParseCancellation
    ) -> Bool {
        do {
            let md = try ThreeMFMeshParser.parseMetadata(
                from: fileURL,
                limits: .spotlight,
                cancellation: cancellation
            )
            if let app = md?.application {
                attributes["com_andreymaltsev_threemf_slicer"] = UntrustedTextSanitizer.singleLine(
                    app,
                    maxScalars: 512
                )
            }
            if let designer = md?.designer {
                let safe = UntrustedTextSanitizer.singleLine(designer, maxScalars: 512)
                attributes[kMDItemAuthors as String] = [safe]
            }
            if let title = md?.title {
                attributes[kMDItemTitle as String] = UntrustedTextSanitizer.singleLine(title, maxScalars: 512)
            }
            attributes[kMDItemDescription as String] = "Large 3MF (\(fileSize) bytes)"
            return true
        } catch {
            return false
        }
    }

    private static func populateLargeGCode(attributes: NSMutableDictionary, fileSize: Int) -> Bool {
        attributes[kMDItemDescription as String] = "Large G-code (\(fileSize) bytes)"
        return true
    }

    private static func populateLargeSTL(attributes: NSMutableDictionary, fileSize: Int) -> Bool {
        attributes[kMDItemDescription as String] = "Large STL (\(fileSize) bytes)"
        return true
    }

    private static func populateGCode(
        attributes: NSMutableDictionary,
        fileURL: URL,
        cancellation: ParseCancellation
    ) -> Bool {
        do {
            // `outputSegmentBudget: 0` avoids retaining up to 80 MB of `ToolpathSegment`
            // arrays inside `mdworker` while still computing exact layer/segment counts and bounds.
            let toolpath = try GCodeParser.parse(
                from: fileURL,
                limits: .spotlight,
                cancellation: cancellation,
                outputSegmentBudget: 0,
                computesStatistics: false
            )
            let dims = toolpath.boundingBox.dimensions
            let wx = dims.x.isFinite ? Double(dims.x) : 0
            let wy = dims.y.isFinite ? Double(dims.y) : 0
            let wz = dims.z.isFinite ? Double(dims.z) : 0
            attributes[kMDItemDescription as String] = String(
                format: "%d layers, %d segments, %.1f × %.1f × %.1f mm",
                toolpath.layerCount, toolpath.totalSegmentCount, wx, wy, wz
            )
            attributes["com_andreymaltsev_threemf_layerCount"] = NSNumber(value: toolpath.layerCount)
            attributes["com_andreymaltsev_threemf_segmentCount"] = NSNumber(value: toolpath.totalSegmentCount)
            attributes["com_andreymaltsev_threemf_widthMM"] = NSNumber(value: wx)
            attributes["com_andreymaltsev_threemf_depthMM"] = NSNumber(value: wy)
            attributes["com_andreymaltsev_threemf_heightMM"] = NSNumber(value: wz)
            return true
        } catch {
            return false
        }
    }

    private static func populateMesh(
        attributes: NSMutableDictionary,
        mesh: MeshData,
        bambuPlate: BambuPlateInfo? = nil
    ) {
        let triangleCount = mesh.indices.count / 3
        let vertexCount = mesh.vertices.count
        let dims = mesh.boundingBox.dimensions
        let wx = dims.x.isFinite ? Double(dims.x) : 0
        let wy = dims.y.isFinite ? Double(dims.y) : 0
        let wz = dims.z.isFinite ? Double(dims.z) : 0

        var description = String(
            format: "%d triangles, %d vertices, %.1f × %.1f × %.1f mm",
            triangleCount, vertexCount, wx, wy, wz
        )
        if let suffix = bambuDescriptionSuffix(bambuPlate) {
            description += suffix
        }
        attributes[kMDItemDescription as String] = description
        attributes["com_andreymaltsev_threemf_triangleCount"] = NSNumber(value: triangleCount)
        attributes["com_andreymaltsev_threemf_vertexCount"] = NSNumber(value: vertexCount)
        attributes["com_andreymaltsev_threemf_widthMM"] = NSNumber(value: wx)
        attributes["com_andreymaltsev_threemf_depthMM"] = NSNumber(value: wy)
        attributes["com_andreymaltsev_threemf_heightMM"] = NSNumber(value: wz)

        if let md = mesh.metadata {
            if let app = md.application {
                attributes["com_andreymaltsev_threemf_slicer"] = UntrustedTextSanitizer.singleLine(
                    app,
                    maxScalars: 512
                )
            }
            if let designer = md.designer {
                let safe = UntrustedTextSanitizer.singleLine(designer, maxScalars: 512)
                attributes[kMDItemAuthors as String] = [safe]
            }
            if let title = md.title {
                attributes[kMDItemTitle as String] = UntrustedTextSanitizer.singleLine(title, maxScalars: 512)
            }
        }
        if attributes[kMDItemTitle as String] == nil,
           let plateTitle = bambuPlate?.title
        {
            attributes[kMDItemTitle as String] = UntrustedTextSanitizer.singleLine(plateTitle, maxScalars: 512)
        }
    }

    private static func bambuDescriptionSuffix(_ plate: BambuPlateInfo?) -> String? {
        guard let plate else { return nil }
        var parts: [String] = []
        if let machine = plate.machineId {
            parts.append(UntrustedTextSanitizer.singleLine(machine, maxScalars: 128))
        }
        if let g = plate.totalFilamentGrams, g.isFinite {
            parts.append(String(format: "%.1f g", g))
        }
        if let seconds = plate.predictionSeconds, seconds > 0 {
            let h = seconds / 3600
            let m = (seconds % 3600) / 60
            parts.append(h > 0 ? "\(h)h \(m)m" : "\(m)m")
        }
        guard !parts.isEmpty else { return nil }
        return ", " + parts.joined(separator: ", ")
    }
}
