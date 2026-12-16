import AppKit
import Foundation
import SceneKit
import simd
#if canImport(ThreeMFCore)
    import ThreeMFCore
#endif

enum CLIError: Error, LocalizedError {
    case unsupportedFormat(String)
    case fileNotFound(String)
    case invalidSize(String)
    case invalidPlate(String)
    case missingPlateMetadata(Int)
    case invalidBatchAction(String)
    case invalidArguments(String)
    case batchValidationFailed
    case thumbnailEncodingFailed
    case rendererCreationFailed

    var isUsageError: Bool {
        switch self {
        case .invalidSize, .invalidPlate, .invalidBatchAction, .invalidArguments:
            true
        case .unsupportedFormat, .fileNotFound, .batchValidationFailed, .missingPlateMetadata,
             .thumbnailEncodingFailed, .rendererCreationFailed:
            false
        }
    }

    var errorDescription: String? {
        switch self {
        case let .unsupportedFormat(ext):
            let safe = UntrustedTextSanitizer.terminalSafe(ext)
            return "Unsupported file format: \(safe.isEmpty ? "(no extension)" : ".\(safe)") (expected .3mf, .stl, or .gcode)"
        case let .fileNotFound(path):
            return "File not found: \(UntrustedTextSanitizer.terminalSafe(path))"
        case let .invalidSize(detail):
            return "Invalid --size value: \(UntrustedTextSanitizer.terminalSafe(detail))"
        case let .invalidPlate(detail):
            return "Invalid --plate value: \(UntrustedTextSanitizer.terminalSafe(detail))"
        case let .missingPlateMetadata(number):
            return "No Bambu metadata available for plate \(number)"
        case let .invalidBatchAction(action):
            return "Unknown batch action: \(UntrustedTextSanitizer.terminalSafe(action)) (expected 'info' or 'validate')"
        case let .invalidArguments(detail):
            return UntrustedTextSanitizer.terminalSafe(detail)
        case .batchValidationFailed:
            return "One or more files failed validation"
        case .thumbnailEncodingFailed:
            return "Failed to encode thumbnail PNG"
        case .rendererCreationFailed:
            return "Failed to create SceneKit renderer"
        }
    }
}

enum CLI {
    static let version = "1.10.1"

    enum ParsedCommand: Equatable {
        case help
        case version
        case info(URL)
        case plateInfo(URL, Int)
        case validate(URL)
        case thumbnail(input: URL, output: URL, size: Int, useCache: Bool, plate: Int?)
        case batch(action: String, files: [URL])
    }

    static func printUsage() {
        let usage = """
        threemf-cli \(version) — headless thumbnail/info for .3mf, .stl, and .gcode files

        Usage:
          threemf-cli info <file>
          threemf-cli info --bambu [--plate N] <file.3mf>
          threemf-cli validate <file>
          threemf-cli thumbnail <input> <output.png> [--size N] [--cache] [--plate N]
          threemf-cli batch info <files...>
          threemf-cli batch validate <files...>
          threemf-cli --version

        Commands:
          info        Print JSON with format, triangle count, vertex count,
                      bounding box, materials, and 3MF metadata when present.
          validate    Parse the file and print PASS/FAIL. Exit 0 on success.
          thumbnail   Render a 3D thumbnail PNG (default size 512).
          batch       Run 'info' or 'validate' across many files in parallel.
                      Output is JSONL (one JSON object per line) for 'info'
                      and PASS/FAIL lines for 'validate'.

        Flags:
          --size N    For 'thumbnail': output edge length in pixels (1…4096, default 512).
          --bambu     For 'info': print Bambu plate metadata instead of mesh JSON.
          --plate N   For 'thumbnail' or 'info --bambu': select a 1-based plate.
          --cache     For 'thumbnail': read/write the shared ThumbnailCache so
                      repeated invocations reuse a previously rendered PNG.
          --version   Print version and exit.

        Exit codes: 0 success · 1 runtime error (missing/corrupt/unsupported file) · 2 usage.
        """
        FileHandle.standardError.write(Data("\(usage)\n".utf8))
    }

    static func printVersion() {
        FileHandle.standardOutput.write(Data("threemf-cli \(version)\n".utf8))
    }

    /// Position-independent CLI argument parser. Rejects unknown `--flags` instead of
    /// misinterpreting them as input/output filenames.
    static func parseCommand(arguments: [String]) throws -> ParsedCommand {
        let args = Array(arguments.dropFirst())
        guard let subcommand = args.first else {
            throw CLIError.invalidArguments("Missing command (run 'threemf-cli --help' for usage)")
        }

        switch subcommand {
        case "-h", "--help", "help":
            return .help

        case "-V", "--version", "version":
            return .version

        case "info", "validate":
            var positionals: [String] = []
            var endOfOptions = false
            var bambu = false
            var plate: Int?
            var tokens = args.dropFirst().makeIterator()
            while let token = tokens.next() {
                if !endOfOptions, token == "--" {
                    endOfOptions = true
                    continue
                }
                if !endOfOptions, token == "-h" || token == "--help" {
                    return .help
                }
                if !endOfOptions, subcommand == "info", token == "--bambu", !bambu {
                    bambu = true
                    continue
                }
                if !endOfOptions, subcommand == "info", token == "--plate", plate == nil {
                    guard let value = tokens.next() else { throw CLIError.invalidPlate("missing") }
                    plate = try parsePlateValue(value)
                    continue
                }
                if !endOfOptions, token.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for '\(subcommand)': \(token)")
                }
                positionals.append(token)
            }
            guard positionals.count == 1 else {
                throw CLIError.invalidArguments(
                    "Expected exactly 1 <file> argument for '\(subcommand)', got \(positionals.count)"
                )
            }
            let url = URL(fileURLWithPath: positionals[0])
            if bambu {
                guard url.pathExtension.lowercased() == "3mf" else {
                    throw CLIError.invalidArguments("--bambu requires a 3MF file")
                }
                return .plateInfo(url, plate ?? 1)
            }
            if plate != nil { throw CLIError.invalidArguments("info --plate requires --bambu") }
            return subcommand == "info" ? .info(url) : .validate(url)

        case "thumbnail":
            var positionals: [String] = []
            var size = 512
            var plate: Int?
            var useCache = false
            var endOfOptions = false
            let rest = Array(args.dropFirst())
            var i = 0
            while i < rest.count {
                let token = rest[i]
                if !endOfOptions, token == "--" {
                    endOfOptions = true
                    i += 1
                    continue
                }
                if !endOfOptions, token == "-h" || token == "--help" {
                    return .help
                }
                if !endOfOptions, token == "--cache" {
                    useCache = true
                    i += 1
                    continue
                }
                if !endOfOptions, token == "--size" {
                    guard i + 1 < rest.count else {
                        throw CLIError.invalidSize("(missing value)")
                    }
                    size = try parseSizeValue(rest[i + 1])
                    i += 2
                    continue
                }
                if !endOfOptions, token == "--plate" {
                    guard i + 1 < rest.count else {
                        throw CLIError.invalidPlate("(missing value)")
                    }
                    plate = try parsePlateValue(rest[i + 1])
                    i += 2
                    continue
                }
                if !endOfOptions, token.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for 'thumbnail': \(token)")
                }
                positionals.append(token)
                i += 1
            }
            guard positionals.count == 2 else {
                throw CLIError.invalidArguments(
                    "Expected <input> and <output.png> for 'thumbnail', got \(positionals.count) positional argument(s)"
                )
            }
            return .thumbnail(
                input: URL(fileURLWithPath: positionals[0]),
                output: URL(fileURLWithPath: positionals[1]),
                size: size,
                useCache: useCache,
                plate: plate
            )

        case "batch":
            let rest = Array(args.dropFirst())
            if rest.first == "-h" || rest.first == "--help" {
                return .help
            }
            guard let action = rest.first else {
                throw CLIError.invalidArguments("Missing batch action (expected 'info' or 'validate')")
            }
            guard action == "info" || action == "validate" else {
                throw CLIError.invalidBatchAction(action)
            }
            var files: [URL] = []
            var endOfOptions = false
            for token in rest.dropFirst() {
                if !endOfOptions, token == "--" {
                    endOfOptions = true
                    continue
                }
                if !endOfOptions, token.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for 'batch': \(token)")
                }
                files.append(URL(fileURLWithPath: token))
            }
            guard !files.isEmpty else {
                throw CLIError.invalidArguments("Expected one or more <files...> for 'batch \(action)'")
            }
            return .batch(action: action, files: files)

        default:
            throw CLIError.invalidArguments("Unknown command: \(subcommand) (run 'threemf-cli --help' for usage)")
        }
    }

    /// Runs `info` or `validate` across many files concurrently. Output is JSONL for info
    /// and PASS/FAIL lines for validate, emitted in deterministic input order.
    static func batch(action: String, files: [URL]) async throws {
        guard action == "info" || action == "validate" else {
            throw CLIError.invalidBatchAction(action)
        }
        var anyFailed = false
        let concurrency = max(1, ProcessInfo.processInfo.activeProcessorCount)
        await withTaskGroup(of: (Int, String, Bool).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < files.count else { return }
                let idx = nextIndex
                let file = files[idx]
                nextIndex += 1
                group.addTask {
                    if action == "info" {
                        let (line, failed) = await Self.infoLine(for: file)
                        return (idx, line, failed)
                    } else {
                        let (line, failed) = await Self.validateLine(for: file)
                        return (idx, line, failed)
                    }
                }
            }

            for _ in 0 ..< min(concurrency, files.count) {
                enqueueNext()
            }

            var nextToWrite = 0
            var pending: [Int: (line: String, failed: Bool)] = [:]
            for await (idx, line, failed) in group {
                pending[idx] = (line, failed)
                while let ready = pending.removeValue(forKey: nextToWrite) {
                    if ready.failed {
                        anyFailed = true
                    }
                    FileHandle.standardOutput.write(Data("\(ready.line)\n".utf8))
                    nextToWrite += 1
                }
                enqueueNext()
            }
        }
        if anyFailed {
            throw CLIError.batchValidationFailed
        }
    }

    private static func infoLine(for file: URL) async -> (line: String, failed: Bool) {
        do {
            try ensureExists(file)
            let format = try resolveFormat(file)
            let payload = try buildInfoPayload(file: file, format: format)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(payload)
            if let text = String(data: data, encoding: .utf8) {
                return (text, false)
            }
            return (encodeInfoErrorLine(fileName: file.lastPathComponent, message: "UTF-8 encode failed"), true)
        } catch {
            return (
                encodeInfoErrorLine(
                    fileName: file.lastPathComponent,
                    message: UntrustedTextSanitizer.terminalSafe(error.localizedDescription)
                ),
                true
            )
        }
    }

    static func encodeInfoErrorLine(fileName: String, message: String) -> String {
        struct ErrorPayload: Encodable {
            let file: String
            let error: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ErrorPayload(file: fileName, error: message)),
              let line = String(data: data, encoding: .utf8)
        else {
            return #"{"error":"encode failed","file":""}"#
        }
        return line
    }

    private enum FileContents {
        case mesh(MeshData)
        case toolpath(ToolpathData)
    }

    /// Keep the original mesh report for projects that also contain sliced data.
    private static func inspect(_ file: URL, format: FileFormat, detailed: Bool) throws -> FileContents {
        if format == .gcode {
            return try .toolpath(GCodeParser.parse(from: file, outputSegmentBudget: 0, computesStatistics: detailed))
        }
        do {
            return try .mesh(loadMesh(from: file, format: format, computesNormals: false, decodesColors: detailed))
        } catch let error as ThreeMFMeshParserError {
            switch error {
            case .modelNotFound, .noMeshData:
                guard let path = try ThreeMFExtractor.slicedToolpath(
                    from: file, plate: nil, outputSegmentBudget: 0, computesStatistics: detailed
                ) else { throw error }
                return .toolpath(path)
            default:
                throw error
            }
        }
    }

    private static func validateLine(for file: URL) async -> (line: String, failed: Bool) {
        do {
            try ensureExists(file)
            let format = try resolveFormat(file)
            _ = try inspect(file, format: format, detailed: false)
            let name = UntrustedTextSanitizer.terminalSafe(file.lastPathComponent)
            return ("PASS \(name)", false)
        } catch {
            let name = UntrustedTextSanitizer.terminalSafe(file.lastPathComponent)
            let msg = UntrustedTextSanitizer.terminalSafe(error.localizedDescription)
            return ("FAIL \(name): \(msg)", true)
        }
    }

    static func validate(file: URL) throws {
        try ensureExists(file)
        let format = try resolveFormat(file)
        do {
            let payload: String
            let name = UntrustedTextSanitizer.terminalSafe(file.lastPathComponent)
            switch try inspect(file, format: format, detailed: false) {
            case let .toolpath(toolpath):
                payload = """
                PASS \(name)
                  format: \(format.rawValue)
                  layers: \(toolpath.layerCount)
                  segments: \(toolpath.totalSegmentCount)
                """
            case let .mesh(mesh):
                payload = """
                PASS \(name)
                  format: \(format.rawValue)
                  triangles: \(mesh.indices.count / 3)
                  vertices: \(mesh.vertices.count)
                """
            }
            FileHandle.standardOutput.write(Data("\(payload)\n".utf8))
        } catch {
            let name = UntrustedTextSanitizer.terminalSafe(file.lastPathComponent)
            let msg = UntrustedTextSanitizer.terminalSafe(error.localizedDescription)
            FileHandle.standardError.write(
                Data("FAIL \(name): \(msg)\n".utf8)
            )
            throw error
        }
    }

    private static func parseSizeValue(_ raw: String) throws -> Int {
        guard let n = Int(raw) else {
            throw CLIError.invalidSize("\(raw) (expected an integer 1...\(maxThumbnailSize))")
        }
        guard n > 0, n <= maxThumbnailSize else {
            throw CLIError.invalidSize("\(n) (expected 1...\(maxThumbnailSize))")
        }
        return n
    }

    private static func parsePlateValue(_ raw: String) throws -> Int {
        guard let n = Int(raw), n >= 1 else {
            throw CLIError.invalidPlate("\(raw) (expected an integer >= 1)")
        }
        return n
    }

    static func resolveSize(from args: [String]) throws -> Int {
        guard let idx = args.firstIndex(of: "--size") else { return 512 }
        guard idx + 1 < args.count else { throw CLIError.invalidSize("(missing value)") }
        return try parseSizeValue(args[idx + 1])
    }

    static func resolvePlate(from args: [String]) throws -> Int? {
        guard let idx = args.firstIndex(of: "--plate") else { return nil }
        guard idx + 1 < args.count else { throw CLIError.invalidPlate("(missing value)") }
        return try parsePlateValue(args[idx + 1])
    }

    static func parsePlate(from args: [String]) -> Int? {
        try? resolvePlate(from: args)
    }

    // MARK: - Commands

    static func plateInfo(file: URL, number: Int) throws {
        try ensureExists(file)
        guard let info = ThreeMFExtractor.extractPlateInfo(plateIndex: number, from: file) else {
            throw CLIError.missingPlateMetadata(number)
        }
        try printJSON(info)
    }

    static func info(file: URL) throws {
        try ensureExists(file)
        let format = try resolveFormat(file)
        let payload = try buildInfoPayload(file: file, format: format)
        try printJSON(payload)
    }

    private static func printJSON(_ payload: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    fileprivate static func buildInfoPayload(file: URL, format: FileFormat) throws -> InfoPayload {
        switch try inspect(file, format: format, detailed: true) {
        case let .toolpath(toolpath):
            let bbox = toolpath.boundingBox
            return InfoPayload(
                format: format.rawValue,
                triangleCount: nil,
                vertexCount: nil,
                segmentCount: toolpath.totalSegmentCount,
                layerCount: toolpath.layerCount,
                totalExtrudedMM: toolpath.totalExtrudedMM,
                totalTravelMM: toolpath.totalTravelMM,
                estimatedSeconds: toolpath.estimatedSeconds,
                boundingBox: BoundingBoxPayload(
                    min: [bbox.min.x, bbox.min.y, bbox.min.z],
                    max: [bbox.max.x, bbox.max.y, bbox.max.z]
                ),
                materials: nil,
                metadata: nil
            )
        case let .mesh(mesh):
            let bbox = mesh.boundingBox
            return InfoPayload(
                format: format.rawValue,
                triangleCount: mesh.indices.count / 3,
                vertexCount: mesh.vertices.count,
                segmentCount: nil,
                layerCount: nil,
                totalExtrudedMM: nil,
                totalTravelMM: nil,
                estimatedSeconds: nil,
                boundingBox: BoundingBoxPayload(
                    min: [bbox.min.x, bbox.min.y, bbox.min.z],
                    max: [bbox.max.x, bbox.max.y, bbox.max.z]
                ),
                materials: mesh.materials.map { mat in
                    MaterialPayload(
                        name: mat.name,
                        color: mat.color.map { [$0.x, $0.y, $0.z, $0.w] }
                    )
                },
                metadata: mesh.metadata.map { md in
                    MetadataPayload(
                        application: md.application,
                        creationDate: md.creationDate,
                        modificationDate: md.modificationDate,
                        title: md.title,
                        designer: md.designer,
                        other: md.other.isEmpty ? nil : md.other
                    )
                }
            )
        }
    }

    static func thumbnail(input: URL, output: URL, size: Int, useCache: Bool = false, plate: Int? = nil) throws {
        try ensureExists(input)

        let cacheExtraKey = "size=\(size):plate=\(plate ?? 0)"
        if useCache,
           let cached = ThumbnailCache.cachedValidatedPNG(for: input, extraKey: cacheExtraKey)
        {
            try cached.write(to: output, options: .atomic)
            return
        }

        let format = try resolveFormat(input)
        let scene: SCNScene
        switch format {
        case .gcode:
            if let plate, plate != 1 {
                throw CLIError.invalidPlate("\(plate) (--plate is only supported for multi-plate .3mf files)")
            }
            let toolpath = try GCodeParser.parse(
                from: input,
                outputSegmentBudget: GCodeParser.thumbnailSegmentBudget,
                computesStatistics: false
            )
            scene = ToolpathSceneBuilder.buildTopDownScene(from: toolpath)
        case .threemf, .stl:
            if format == .threemf, input.lastPathComponent.lowercased().hasSuffix(".gcode.3mf") {
                do {
                    if let path = try ThreeMFExtractor.slicedToolpath(
                        from: input, plate: plate, outputSegmentBudget: GCodeParser.thumbnailSegmentBudget
                    ) {
                        scene = ToolpathSceneBuilder.buildTopDownScene(from: path)
                        break
                    }
                } catch let ThreeMFArchiveError.gcodePlateNotFound(number) {
                    throw CLIError.invalidPlate("\(number) (no sliced toolpath for this plate)")
                }
            }
            var mesh = try loadMesh(
                from: input,
                format: format,
                computesNormals: plate == nil
            )
            if let plate {
                let plateCount = max(1, mesh.plates.count)
                guard plate >= 1, plate <= plateCount else {
                    throw CLIError.invalidPlate("\(plate) (file has \(plateCount) plate(s))")
                }
                if !mesh.plates.isEmpty {
                    mesh = mesh.submesh(plateIndex: plate - 1)
                }
                try mesh.computeNormals()
            }
            scene = SceneBuilder.buildScene(from: mesh)
        }

        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        if let cam = scene.rootNode.childNode(withName: "camera", recursively: true) {
            renderer.pointOfView = cam
        }

        let pixelSize = CGSize(width: size, height: size)
        let image = renderer.snapshot(atTime: 0, with: pixelSize, antialiasingMode: .multisampling2X)

        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = PNGDataEncoder.encode(cg)
        else {
            throw CLIError.thumbnailEncodingFailed
        }

        try png.write(to: output, options: .atomic)
        if useCache {
            ThumbnailCache.store(png, for: input, extraKey: cacheExtraKey)
        }
    }

    // MARK: - Helpers

    enum FileFormat: String {
        case threemf = "3mf"
        case stl
        case gcode
    }

    static let maxThumbnailSize = 4096

    static func resolveFormat(_ url: URL) throws -> FileFormat {
        switch url.pathExtension.lowercased() {
        case "stl": .stl
        case "gcode": .gcode
        case "3mf", "": .threemf
        case let other: throw CLIError.unsupportedFormat(other)
        }
    }

    static func loadMesh(
        from url: URL,
        format: FileFormat,
        computesNormals: Bool = true,
        decodesColors: Bool = true
    ) throws -> MeshData {
        switch format {
        case .threemf:
            try ThreeMFMeshParser.parseMesh(
                from: url,
                computesNormals: computesNormals,
                decodesColors: decodesColors
            )
        case .stl:
            try STLParser.parseMesh(from: url, computesNormals: computesNormals)
        case .gcode:
            throw CLIError.unsupportedFormat("G-code files are not mesh-based; use the gcode info path")
        }
    }

    static func ensureExists(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            throw CLIError.fileNotFound(url.path)
        }
    }
}

// MARK: - JSON payloads

private struct InfoPayload: Encodable {
    let format: String
    let triangleCount: Int?
    let vertexCount: Int?
    let segmentCount: Int?
    let layerCount: Int?
    let totalExtrudedMM: Float?
    let totalTravelMM: Float?
    let estimatedSeconds: Double?
    let boundingBox: BoundingBoxPayload
    let materials: [MaterialPayload]?
    let metadata: MetadataPayload?
}

private struct BoundingBoxPayload: Encodable {
    let min: [Float]
    let max: [Float]
}

private struct MaterialPayload: Encodable {
    let name: String
    let color: [Float]?
}

private struct MetadataPayload: Encodable {
    let application: String?
    let creationDate: String?
    let modificationDate: String?
    let title: String?
    let designer: String?
    let other: [String: String]?
}
