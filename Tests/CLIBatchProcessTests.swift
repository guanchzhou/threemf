#if SWIFT_PACKAGE
    import Foundation
    import XCTest

    /// The Xcode unit-test bundle compiles CLI.swift without the executable entry point.
    final class CLIBatchProcessTests: XCTestCase {
        func testBatchCommandsFinishInInputOrder() throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let first = directory.appendingPathComponent("z.gcode")
            let second = directory.appendingPathComponent("a.gcode")
            try Data("G1 X1 E1\n".utf8).write(to: first)
            try Data("G1 X1 E1\nG1 X2 E2\n".utf8).write(to: second)

            let files = [first.path, second.path]
            let validation = try batch(["validate"] + files, status: 0)
            XCTAssertEqual(validation, ["PASS z.gcode", "PASS a.gcode"])
            let info = try batch(["info"] + files, status: 0)
            let counts = try info.map { line in
                let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                return try XCTUnwrap(json?["segmentCount"] as? Int)
            }
            XCTAssertEqual(counts, [1, 2])
            let missing = directory.appendingPathComponent("missing.gcode")
            let mixed = try batch(["validate", first.path, missing.path], status: 1)
            XCTAssertEqual(mixed.count, 2)
            XCTAssertEqual(mixed.first, "PASS z.gcode")
            XCTAssertTrue(mixed.last?.hasPrefix("FAIL missing.gcode:") == true)
            XCTAssertEqual(try batch(["validate"], status: 2), [])
        }

        private func batch(_ arguments: [String], status: Int32) throws -> [String] {
            let process = Process()
            process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
                .appendingPathComponent("threemf-cli")
            process.arguments = ["batch"] + arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            try process.run()
            guard finished.wait(timeout: .now() + 5) == .success else {
                process.terminate()
                XCTFail("Batch command did not finish within 5 seconds: \(arguments)")
                return []
            }
            XCTAssertEqual(process.terminationStatus, status)
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
        }
    }
#endif
