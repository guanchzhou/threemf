import Darwin
import Foundation
import XCTest
import ZIPFoundation

/// Covers the CLI's error-UX surface: format resolution, --size validation, and the
/// missing/unsupported-file paths. CLI.swift is compiled into this test bundle (see
/// project.yml) so these pure helpers are unit-testable without spawning the binary.
final class CLITests: XCTestCase {
    // MARK: - resolveFormat

    func testResolveFormat_knownExtensions() throws {
        XCTAssertEqual(try CLI.resolveFormat(URL(fileURLWithPath: "m.stl")), .stl)
        XCTAssertEqual(try CLI.resolveFormat(URL(fileURLWithPath: "m.STL")), .stl) // case-insensitive
        XCTAssertEqual(try CLI.resolveFormat(URL(fileURLWithPath: "m.gcode")), .gcode)
        XCTAssertEqual(try CLI.resolveFormat(URL(fileURLWithPath: "m.3mf")), .threemf)
    }

    func testResolveFormat_extensionlessDefaultsTo3MF() throws {
        // Archives are sometimes exported without a suffix — keep the lenient default.
        XCTAssertEqual(try CLI.resolveFormat(URL(fileURLWithPath: "model")), .threemf)
    }

    func testResolveFormat_unknownExtension_throwsClearError() {
        XCTAssertThrowsError(try CLI.resolveFormat(URL(fileURLWithPath: "report.txt"))) { error in
            // The message must name the bad extension and the supported set — not a
            // misleading downstream "cannot open .3mf archive".
            let msg = (error as? CLIError)?.errorDescription ?? ""
            XCTAssertTrue(msg.contains(".txt"), msg)
            XCTAssertTrue(msg.contains(".stl") && msg.contains(".gcode"), msg)
        }
    }

    // MARK: - resolveSize

    func testResolveSize_absent_defaults512() throws {
        XCTAssertEqual(try CLI.resolveSize(from: ["thumbnail", "a", "b"]), 512)
    }

    func testResolveSize_valid() throws {
        XCTAssertEqual(try CLI.resolveSize(from: ["thumbnail", "a", "b", "--size", "1024"]), 1024)
    }

    func testResolveSize_zeroOrNegative_throws() {
        // The bug this guards: --size 0 → CGSize(0,0) snapshot → broken/blank image.
        XCTAssertThrowsError(try CLI.resolveSize(from: ["--size", "0"]))
        XCTAssertThrowsError(try CLI.resolveSize(from: ["--size", "-5"]))
    }

    func testResolveSize_nonNumeric_throwsInsteadOfSilentDefault() {
        // Old behavior silently rendered 512 on a typo; now it fails loudly.
        XCTAssertThrowsError(try CLI.resolveSize(from: ["--size", "huge"]))
    }

    func testResolveSize_aboveCap_throws() {
        XCTAssertThrowsError(try CLI.resolveSize(from: ["--size", "\(CLI.maxThumbnailSize + 1)"]))
    }

    func testResolveSize_missingValue_throws() {
        XCTAssertThrowsError(try CLI.resolveSize(from: ["thumbnail", "a", "b", "--size"]))
    }

    // MARK: - missing / unsupported file paths (end-to-end through a command)

    func testValidate_missingFile_throwsFileNotFound() {
        let url = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).stl")
        XCTAssertThrowsError(try CLI.validate(file: url)) { error in
            XCTAssertTrue((error as? CLIError)?.errorDescription?.contains("File not found") ?? false)
        }
    }

    func testValidate_unsupportedExtension_throwsUnsupported() throws {
        // A real file with an unsupported extension must fail at format resolution,
        // not with a confusing parse error.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
        try Data("not a model".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try CLI.validate(file: url)) { error in
            XCTAssertTrue((error as? CLIError)?.errorDescription?.contains("Unsupported file format") ?? false)
        }
    }

    // MARK: - batch info error JSONL

    func testEncodeInfoErrorLine_escapesQuoteInFilename() throws {
        let line = CLI.encodeInfoErrorLine(fileName: #"bad"name.3mf"#, message: "boom")
        let data = try XCTUnwrap(line.data(using: .utf8))
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["file"] as? String, #"bad"name.3mf"#)
        XCTAssertEqual(obj?["error"] as? String, "boom")
        // Sorted keys: "error" before "file"
        XCTAssertTrue(line.hasPrefix(#"{"error":"#), line)
    }

    // MARK: - resolvePlate / batch / gcode thumbnail

    func testResolvePlate_validAndInvalid() throws {
        XCTAssertNil(try CLI.resolvePlate(from: ["thumbnail", "in.3mf", "out.png"]))
        XCTAssertEqual(try CLI.resolvePlate(from: ["thumbnail", "in.3mf", "out.png", "--plate", "2"]), 2)
        XCTAssertThrowsError(try CLI.resolvePlate(from: ["thumbnail", "in.3mf", "out.png", "--plate"])) { error in
            XCTAssertTrue((error as? CLIError)?.isUsageError ?? false)
        }
        XCTAssertThrowsError(try CLI.resolvePlate(from: ["thumbnail", "in.3mf", "out.png", "--plate", "0"])) { error in
            XCTAssertTrue((error as? CLIError)?.isUsageError ?? false)
        }
        XCTAssertThrowsError(try CLI.resolvePlate(from: [
            "thumbnail",
            "in.3mf",
            "out.png",
            "--plate",
            "abc"
        ])) { error in
            XCTAssertTrue((error as? CLIError)?.isUsageError ?? false)
        }
    }

    func testBatch_unknownAction_throwsUsageError() async {
        do {
            try await CLI.batch(action: "bogus", files: [])
            XCTFail("Expected invalidBatchAction error")
        } catch let error as CLIError {
            XCTAssertTrue(error.isUsageError)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testBatchInfo_missingFile_throwsValidationFailed() async {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).stl")
        do {
            try await CLI.batch(action: "info", files: [missing])
            XCTFail("Expected batchValidationFailed when a file in batch info fails")
        } catch CLIError.batchValidationFailed {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testThumbnail_gcode_rendersPNG() throws {
        let gcodeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-\(UUID().uuidString)").appendingPathExtension("gcode")
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-\(UUID().uuidString)").appendingPathExtension("png")
        defer {
            try? FileManager.default.removeItem(at: gcodeURL)
            try? FileManager.default.removeItem(at: outURL)
        }
        try Data("G0 X0 Y0 Z0.2 F600\nG1 X10 Y10 E1\n".utf8).write(to: gcodeURL)

        try CLI.thumbnail(input: gcodeURL, output: outURL, size: 64)
        let pngData = try Data(contentsOf: outURL)
        XCTAssertNoThrow(try SafePNGValidator.validatePNGData(pngData))
    }

    // MARK: - Position-independent parseCommand & --version

    func testParseCommand_versionFlags() throws {
        XCTAssertEqual(try CLI.parseCommand(arguments: ["threemf-cli", "--version"]), .version)
        XCTAssertEqual(try CLI.parseCommand(arguments: ["threemf-cli", "-V"]), .version)
        XCTAssertEqual(try CLI.parseCommand(arguments: ["threemf-cli", "--help"]), .help)
    }

    func testParseCommand_thumbnailFlagsBeforePositionals() throws {
        let parsed = try CLI.parseCommand(arguments: [
            "threemf-cli", "thumbnail", "--cache", "--size", "256", "--plate", "2", "in.3mf", "out.png",
        ])
        XCTAssertEqual(
            parsed,
            .thumbnail(
                input: URL(fileURLWithPath: "in.3mf"),
                output: URL(fileURLWithPath: "out.png"),
                size: 256,
                useCache: true,
                plate: 2
            )
        )
    }

    func testSlicedThumbnailUsesRealPlateID() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gcode.3mf")
        let output = url.appendingPathExtension("png")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: output)
        }
        let archive = try Archive(url: url, accessMode: .create, pathEncoding: nil)
        let data = Data("G1 X10 Y10 E1\nG1 X5 Y20 E2\n".utf8)
        try archive.addEntry(with: "Metadata/plate_7.gcode", type: .file, uncompressedSize: Int64(data.count)) {
            offset, count in data.subdata(in: Int(offset) ..< Int(offset) + count)
        }
        try CLI.thumbnail(input: url, output: output, size: 64, plate: 7)
        XCTAssertNoThrow(try SafePNGValidator.validatePNGData(Data(contentsOf: output)))
        XCTAssertThrowsError(try CLI.thumbnail(input: url, output: output, size: 64, plate: 1)) {
            XCTAssertEqual(($0 as? CLIError)?.isUsageError, true)
        }
    }

    func testPlateInfoIsOptInAndUsesOneBasedNumbers() throws {
        let url = URL(fileURLWithPath: "/private/tmp/model.gcode.3mf")
        XCTAssertEqual(try CLI.parseCommand(arguments: ["cli", "info", url.path]), .info(url))
        XCTAssertEqual(
            try CLI.parseCommand(arguments: ["cli", "info", url.path, "--bambu"]),
            .plateInfo(url, 1)
        )
        XCTAssertEqual(
            try CLI.parseCommand(arguments: ["cli", "info", "--plate", "7", "--bambu", url.path]),
            .plateInfo(url, 7)
        )
        for flags in [["--plate", "7"], ["--bambu", "--plate", "0"], ["--bambu", "--bambu"]] {
            XCTAssertThrowsError(try CLI.parseCommand(arguments: ["cli", "info", url.path] + flags))
        }
        XCTAssertThrowsError(try CLI.parseCommand(arguments: ["cli", "validate", "--bambu", url.path]))
    }

    func testParseCommand_unknownFlagThrowsUsageError() {
        XCTAssertThrowsError(try CLI.parseCommand(arguments: [
            "threemf-cli", "thumbnail", "in.3mf", "out.png", "--bogus",
        ])) { error in
            XCTAssertTrue((error as? CLIError)?.isUsageError ?? false)
        }
    }

    func testInfo_stripsAnsiAndBiDiFromMetadataJSON() throws {
        let poisonedTitle = "\u{1B}[31mPWNED\u{1B}[0m\u{202E}evil"
        let modelXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <metadata name="Title">\(poisonedTitle)</metadata>
          <resources>
            <object id="1">
              <mesh>
                <vertices>
                  <vertex x="0" y="0" z="0" />
                  <vertex x="1" y="0" z="0" />
                  <vertex x="0" y="1" z="0" />
                </vertices>
                <triangles><triangle v1="0" v2="1" v3="2" /></triangles>
              </mesh>
            </object>
          </resources>
          <build><item objectid="1" /></build>
        </model>
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-meta-\(UUID().uuidString).3mf")
        let archive = try Archive(url: url, accessMode: .create)
        let modelData = Data(modelXML.utf8)
        try archive.addEntry(
            with: "3D/3dmodel.model",
            type: .file,
            uncompressedSize: Int64(modelData.count)
        ) { pos, size in
            modelData.subdata(in: Int(pos) ..< Int(pos) + size)
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let pipe = Pipe()
        let originalFD = dup(STDOUT_FILENO)
        var stdoutRestored = false
        defer {
            if !stdoutRestored {
                fflush(stdout)
                dup2(originalFD, STDOUT_FILENO)
                close(originalFD)
                stdoutRestored = true
            }
        }

        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        fflush(stdout)

        try CLI.info(file: url)
        fflush(stdout)

        dup2(originalFD, STDOUT_FILENO)
        close(originalFD)
        stdoutRestored = true
        pipe.fileHandleForWriting.closeFile()

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertFalse(output.unicodeScalars.contains(where: { $0.value == 0x1B }))
        XCTAssertFalse(output.unicodeScalars.contains(where: { $0.value == 0x202E }))

        let json = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        let metadata = json?["metadata"] as? [String: Any]
        let title = metadata?["title"] as? String
        XCTAssertNotNil(title)
        XCTAssertFalse(try XCTUnwrap(title?.unicodeScalars.contains(where: { $0.value == 0x1B })))
        XCTAssertFalse(try XCTUnwrap(title?.unicodeScalars.contains(where: { $0.value == 0x202E })))
    }

    func testThumbnail_outOfRangePlateThrowsUsageError() throws {
        let gcodeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-plate-\(UUID().uuidString)").appendingPathExtension("gcode")
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-plate-\(UUID().uuidString)").appendingPathExtension("png")
        defer {
            try? FileManager.default.removeItem(at: gcodeURL)
            try? FileManager.default.removeItem(at: outURL)
        }
        try Data("G0 X0 Y0 Z0.2 F600\nG1 X10 Y10 E1\n".utf8).write(to: gcodeURL)

        XCTAssertThrowsError(try CLI.thumbnail(input: gcodeURL, output: outURL, size: 64, plate: 3)) { error in
            XCTAssertTrue((error as? CLIError)?.isUsageError ?? false)
        }
    }
}
