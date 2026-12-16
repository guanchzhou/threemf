import AppKit
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class PreviewExtensionTests: XCTestCase {
    @MainActor
    private struct Harness {
        let userDefaults: UserDefaults
        let hostWindow: NSWindow

        func host(vc: PreviewViewController) {
            hostWindow.contentView = vc.view
            vc.view.frame = hostWindow.contentView!.bounds
            vc.view.autoresizingMask = [.width, .height]
            vc.view.layoutSubtreeIfNeeded()
        }

        func resize(to size: NSSize) {
            hostWindow.setContentSize(size)
            hostWindow.contentView?.layoutSubtreeIfNeeded()
        }

        func keyEvent(characters: String, keyCode: UInt16) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hostWindow.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )!
        }
    }

    private func withHarness(_ body: (Harness) async throws -> Void) async throws {
        let suiteName = "PreviewExtensionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.orderOut(nil)
            defaults.removePersistentDomain(forName: suiteName)
        }
        try await body(Harness(userDefaults: defaults, hostWindow: window))
    }

    // MARK: - Issue #36 default HUD invariants

    func testDefaultHiddenHUD_acrossAllPreviewModes() async throws {
        try await withHarness { h in
            let small3MF = try makeSmall3MF()
            let large3MF = try makeLargePlate3MF()
            let stl = try makeTinySTL()
            let gcode = try makeTinyGCode()
            defer {
                try? FileManager.default.removeItem(at: small3MF)
                try? FileManager.default.removeItem(at: large3MF)
                try? FileManager.default.removeItem(at: stl)
                try? FileManager.default.removeItem(at: gcode)
            }

            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)

            try await loadPreview(vc: vc, url: large3MF)
            assertFreshHUDHidden(vc: vc)
            XCTAssertNotNil(vc.currentPlateImageView)
            XCTAssertNotNil(vc.currentShow3DButton)

            try await loadPreview(vc: vc, url: small3MF)
            assertFreshHUDHidden(vc: vc)
            XCTAssertNotNil(vc.currentSceneView)

            try await loadPreview(vc: vc, url: stl)
            assertFreshHUDHidden(vc: vc)
            XCTAssertNotNil(vc.currentSceneView)

            try await loadPreview(vc: vc, url: gcode)
            assertFreshHUDHidden(vc: vc)
            XCTAssertNotNil(vc.currentSceneView)
        }
    }

    func testSlicedProjectFromDisk() async throws {
        guard let path = ProcessInfo.processInfo.environment["THREEMF_SLICED_FIXTURE"], !path.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_THREEMF_SLICED_FIXTURE to a sliced .gcode.3mf for xcodebuild.")
        }
        try await withHarness { h in
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: URL(fileURLWithPath: path))
            let toolpath = try XCTUnwrap(vc.currentToolpath)
            XCTAssertGreaterThan(toolpath.totalSegmentCount, 0)
            let root = try XCTUnwrap(vc.currentSceneView?.scene?.rootNode)
            XCTAssertNotNil(root.childNode(withName: "toolpath", recursively: false))
            XCTAssertNil(vc.currentPlateImageView)
        }
    }

    func testSlicedArchivePrefersToolpathAndSwitchesSparsePlates() async throws {
        try await withHarness { h in
            let url = try makeArchive(entries: [
                ("Metadata/plate_7.gcode", Data("G1 X7 E1\nG1 X8 E2\n".utf8)),
                ("Metadata/plate_1.png", TestPNG.tiny1x1),
                ("Metadata/plate_1.gcode", Data("G1 X1 E1\n".utf8)),
            ])
            defer { try? FileManager.default.removeItem(at: url) }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: url)
            XCTAssertEqual(vc.currentToolpath?.totalSegmentCount, 1)
            XCTAssertNotNil(vc.currentSceneView?.scene?.rootNode.childNode(withName: "toolpath", recursively: false))
            XCTAssertNil(vc.currentPlateImageView)
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "", keyCode: 124)))
            await waitUntil { vc.currentToolpath?.totalSegmentCount == 2 }
            XCTAssertEqual(vc.currentToolpath?.totalSegmentCount, 2)
            XCTAssertTrue(vc.currentPlateLabel?.stringValue.contains("7") == true)
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "", keyCode: 123)))
            await waitUntil { vc.currentToolpath?.totalSegmentCount == 1 }
            XCTAssertEqual(vc.currentToolpath?.totalSegmentCount, 1)
            let project = try makeSmall3MF()
            defer { try? FileManager.default.removeItem(at: project) }
            try await loadPreview(vc: vc, url: project)
            XCTAssertNil(vc.currentToolpath)
            XCTAssertNil(vc.currentPlateLabel)
        }
    }

    func testSingleLayerModeSurvivesPlateSwitch() async throws {
        try await withHarness { h in
            let layers = "; Z_HEIGHT: 0.2\nG1 X1 E1\n; Z_HEIGHT: 0.4\nG1 X2 E2\n"
            let url = try makeArchive(entries: [
                ("Metadata/plate_1.gcode", Data(layers.utf8)),
                ("Metadata/plate_7.gcode", Data((layers + "; Z_HEIGHT: 0.6\nG1 X3 E3\n").utf8)),
            ])
            defer { try? FileManager.default.removeItem(at: url) }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: url)
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "l", keyCode: 37)))
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "", keyCode: 124)))
            await waitUntil { vc.currentToolpath?.layerCount == 3 }
            XCTAssertEqual(vc.currentToolpath?.layerCount, 3)
            let node = try XCTUnwrap(vc.currentSceneView?.scene?.rootNode.childNode(
                withName: "toolpath",
                recursively: false
            ))
            let buckets = node.childNodes.filter { $0.geometry != nil }
            XCTAssertEqual(buckets.map(\.isHidden), [true, true, false])
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "l", keyCode: 37)))
            XCTAssertEqual(buckets.map(\.isHidden), [false, false, false])
        }
    }

    func testSlicedFallbackAndRapidPlateChanges() async throws {
        try await withHarness { h in
            let fallback = try makeArchive(entries: [
                ("Metadata/plate_1.gcode", Data("; blank plate\n".utf8)),
                ("Metadata/plate_1.png", TestPNG.tiny1x1),
            ])
            let multi = try makeArchive(entries: [1, 3, 7].map {
                ("Metadata/plate_\($0).gcode", Data("G1 X\($0) E1\n".utf8))
            })
            defer {
                try? FileManager.default.removeItem(at: fallback)
                try? FileManager.default.removeItem(at: multi)
            }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: fallback)
            XCTAssertNotNil(vc.currentPlateImageView)
            try await loadPreview(vc: vc, url: multi)
            for _ in 0 ..< 2 {
                XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "", keyCode: 124)))
            }
            await waitUntil { vc.currentToolpath?.segments.last?.end.x == 7 }
            XCTAssertEqual(vc.currentToolpath?.segments.last?.end.x, 7)
        }
    }

    func testHUD_togglePersistenceKeyboardHelpAndShow3D() async throws {
        try await withHarness { h in
            let large3MF = try makeLargePlate3MF()
            let stl = try makeTinySTL()
            defer {
                try? FileManager.default.removeItem(at: large3MF)
                try? FileManager.default.removeItem(at: stl)
            }

            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: large3MF)

            vc.infoBadgeButton?.performClick(nil)
            XCTAssertTrue(vc.isHUDVisible)
            XCTAssertEqual(vc.currentHUDView?.isHidden, false)
            XCTAssertEqual(vc.infoBadgeButton?.isHidden, true)
            XCTAssertTrue(h.userDefaults.bool(forKey: PreviewViewController.showsInfoHUDDefaultsKey))

            let vc2 = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc2)
            try await loadPreview(vc: vc2, url: stl)
            XCTAssertTrue(vc2.isHUDVisible)
            XCTAssertEqual(vc2.currentHUDView?.isHidden, false)

            vc2.currentHUDView?.closeButtonForTesting.performClick(nil)
            await waitUntil { !vc2.isHUDVisible && vc2.currentHUDView?.isHidden == true }
            XCTAssertFalse(h.userDefaults.bool(forKey: PreviewViewController.showsInfoHUDDefaultsKey))
            XCTAssertEqual(vc2.infoBadgeButton?.isHidden, false)

            let iDown = h.keyEvent(characters: "i", keyCode: 34)
            XCTAssertTrue(vc2.handleRootKeyDown(event: iDown))
            XCTAssertTrue(vc2.isHUDVisible)
            XCTAssertTrue(vc2.handleSceneKeyDown(event: iDown))
            await waitUntil { !vc2.isHUDVisible && vc2.currentHUDView?.isHidden == true }

            h.userDefaults.set(true, forKey: PreviewViewController.showsInfoHUDDefaultsKey)
            let vc3 = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc3)
            try await loadPreview(vc: vc3, url: large3MF)
            XCTAssertTrue(vc3.isHUDVisible)

            let enter = h.keyEvent(characters: "\r", keyCode: 36)
            XCTAssertTrue(vc3.handleRootKeyDown(event: enter))
            await waitUntil(timeout: 20) { vc3.currentSceneView != nil }
            XCTAssertTrue(vc3.isHUDVisible)

            let question = h.keyEvent(characters: "?", keyCode: 12)
            XCTAssertTrue(vc3.handleRootKeyDown(event: question))
            XCTAssertNotNil(vc3.currentHelpView)
            let escape = h.keyEvent(characters: "\u{1B}", keyCode: 53)
            XCTAssertTrue(vc3.handleRootKeyDown(event: escape))
            XCTAssertNil(vc3.currentHelpView)
        }
    }

    func testMakerWorldListingRequiresAnUnambiguousPublicModel() {
        func listing(_ fields: [String: String]) -> String? {
            MakerWorldListing(metadata: ThreeMFMetadata(other: fields))?.url.absoluteString
        }

        let expected = "https://makerworld.com/en/models/12345"
        XCTAssertEqual(listing(["Origin": "MakerWorld", "DesignId": "12345"]), expected)
        XCTAssertEqual(listing(["Description": "https://makerworld.com/models/12345/"]), expected)
        XCTAssertEqual(
            listing(["SourceURL": "https://makerworld.com/de/models/12345-case?from=share#profileId-99"]),
            expected
        )
        XCTAssertNil(listing(["DesignModelId": "USabc123", "DesignProfileId": "12345"]))
        XCTAssertNil(listing(["DesignId": "12345"]))
        XCTAssertNil(listing(["Origin": "MakerWorld", "DesignId": "0"]))
        XCTAssertNil(listing(["Origin": "MakerWorld", "DesignId": "9" + String(repeating: "0", count: 50)]))
        XCTAssertNil(listing(["Description": "Also see \(expected)"]))
        XCTAssertNil(listing(["Source": expected, "ModelURL": "https://makerworld.com/en/models/789"]))
        for invalid in [
            "http://makerworld.com/en/models/12345", "https://makerworld.com.example.org/en/models/12345",
            "https://example.org@makerworld.com/en/models/12345", "https://makerworld.com:8443/en/models/12345",
            "https://makerworld.com/en/models/12345/other", "https://makerworld.com/en/models/12345abc",
            "https://makerworld.com/en/models/12345%2Fother", "https://makerworld.com/en/models/0",
            "https://makerworld.com/en/users/12345", "file:///en/models/12345",
        ] {
            XCTAssertNil(listing(["SourceURL": invalid]), invalid)
        }
    }

    func testMakerWorldButtonOpensOnlyOnClickAndResetsAcrossFiles() async throws {
        try await withHarness { h in
            let small = try makeSmall3MF(metadata: """
            <metadata name="SourceURL">https://makerworld.com/fr/models/12345-case?x=1&amp;y=2</metadata>
            """)
            let unrelated = try makeSmall3MF()
            defer {
                try? FileManager.default.removeItem(at: small)
                try? FileManager.default.removeItem(at: unrelated)
            }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.resize(to: NSSize(width: 240, height: 240))
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: small)
            let hud = try XCTUnwrap(vc.currentHUDView)
            var opened: [URL] = []
            hud.openListing = { opened.append($0) }
            vc.infoBadgeButton?.performClick(nil)
            await waitUntil { hud.alphaValue >= 0.95 && !hud.makerWorldButton.isHidden }
            vc.view.layoutSubtreeIfNeeded()
            let button = hud.makerWorldButton
            XCTAssertFalse(button.isHidden)
            XCTAssertFalse(button.bounds.isEmpty)
            XCTAssertTrue(hud.bounds.contains(button.convert(button.bounds, to: hud)))
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            XCTAssertTrue(hud.hitTest(button.convert(center, to: hud.superview)) === button)
            XCTAssertTrue(opened.isEmpty)
            button.performClick(nil)
            XCTAssertEqual(opened.map(\.absoluteString), ["https://makerworld.com/en/models/12345"])
            hud.closeButtonForTesting.performClick(nil)
            button.performClick(nil)
            XCTAssertEqual(opened.count, 1)
            vc.infoBadgeButton?.performClick(nil)
            try await loadPreview(vc: vc, url: unrelated)
            XCTAssertEqual(vc.currentHUDView?.makerWorldButton.isHidden, true)
        }
    }

    func testMakerWorldKeepsRootListingAfterShow3D() async throws {
        try await withHarness { h in
            let url = try makeLargePlate3MF(
                metadata: #"<metadata name="SourceURL">https://makerworld.com/en/models/123</metadata>"#,
                objectMetadata: #"<metadata name="SourceURL">https://makerworld.com/en/models/456</metadata>"#
            )
            defer { try? FileManager.default.removeItem(at: url) }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: url)
            vc.infoBadgeButton?.performClick(nil)
            let expected = "https://makerworld.com/en/models/123"
            await waitUntil { vc.currentHUDView?.makerWorldButton.toolTip == expected }
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "\r", keyCode: 36)))
            await waitUntil { vc.currentSceneView != nil }
            XCTAssertEqual(vc.currentHUDView?.makerWorldButton.toolTip, expected)
        }
    }

    func testMakerWorldRequiresCompleteRootMetadata() throws {
        func listing(_ xml: String) throws -> String? {
            let url = try makeArchive(entries: [("3D/3dmodel.model", Data(xml.utf8))])
            defer { try? FileManager.default.removeItem(at: url) }
            let archive = try ThreeMFArchive(url: url)
            return MakerWorldListing.read(from: archive, cancellation: nil)?.url.absoluteString
        }

        let start = #"<model><metadata name="Origin">MakerWorld</metadata>"#
        let field = #"<metadata name="DesignId">123"#
        let end = "45</metadata><resources/></model>"
        let expected = "https://makerworld.com/en/models/12345"
        XCTAssertEqual(try listing(start + field + "<!--comment-->" + end), expected)
        XCTAssertEqual(try listing(start + field + "<![CDATA[45]]></metadata><resources/></model>"), expected)
        let longText = String(repeating: "x", count: ThreeMFMeshParser.maxMetadataStringLength + 1)
        let description = "<metadata name=\"Description\">\(longText)</metadata>"
        XCTAssertEqual(try listing(start + description + field + end), expected)
        XCTAssertNil(try listing(start + field + longText + end))
        let padding = ThreeMFMeshParser.metadataPrefixBytes - start.utf8.count - field.utf8.count
        XCTAssertNil(try listing(start + String(repeating: " ", count: padding) + field + end))
        XCTAssertNil(try listing(start + field + "</metadata>"))
        XCTAssertNil(try listing(start + field + "<part/>" + end))
        XCTAssertNil(try listing(start + field + "</metadata>" + field + end))
        XCTAssertNil(try listing("<!DOCTYPE model>" + start + field + end))
        let object = "<object id=\"1\">\(field)45</metadata></object>"
        XCTAssertNil(try listing(start + "<resources>\(object)</resources></model>"))
    }

    func testMakerWorldLinkLoadsOnDemandForPlateAndSlicedPreviews() async throws {
        try await withHarness { h in
            let metadata = """
            <metadata name="Origin">MakerWorld</metadata>
            <metadata name="DesignId">23456</metadata>
            """
            let large = try makeLargePlate3MF(metadata: metadata)
            let slicedModel = """
            <model><metadata name="ModelURL">https://makerworld.com/en/models/6789</metadata><resources/></model>
            """
            let sliced = try makeArchive(entries: [
                ("3D/3dmodel.model", Data(slicedModel.utf8)),
                ("Metadata/plate_1.gcode", Data("G1 X1 E1\n".utf8)),
                ("Metadata/plate_2.gcode", Data("G1 X2 E1\nG1 X3 E2\n".utf8)),
            ])
            defer {
                try? FileManager.default.removeItem(at: large)
                try? FileManager.default.removeItem(at: sliced)
            }
            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: large)
            XCTAssertEqual(vc.currentHUDView?.makerWorldButton.isHidden, true)
            vc.infoBadgeButton?.performClick(nil)
            let expected = "https://makerworld.com/en/models/23456"
            await waitUntil { vc.currentHUDView?.makerWorldButton.toolTip == expected }
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "\r", keyCode: 36)))
            await waitUntil { vc.currentSceneView != nil }
            XCTAssertEqual(vc.currentHUDView?.makerWorldButton.toolTip, expected)
            try await loadPreview(vc: vc, url: sliced)
            let slicedURL = "https://makerworld.com/en/models/6789"
            await waitUntil { vc.currentHUDView?.makerWorldButton.toolTip == slicedURL }
            XCTAssertTrue(vc.handleRootKeyDown(event: h.keyEvent(characters: "", keyCode: 124)))
            await waitUntil { vc.currentToolpath?.totalSegmentCount == 2 }
            XCTAssertEqual(vc.currentHUDView?.makerWorldButton.toolTip, slicedURL)
        }
    }

    func testHiddenHUD_hitTestPassThroughInTopLeft() async throws {
        try await withHarness { h in
            let small3MF = try makeSmall3MF()
            defer { try? FileManager.default.removeItem(at: small3MF) }

            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: small3MF)
            XCTAssertFalse(vc.isHUDVisible)

            guard let hud = vc.currentHUDView else {
                XCTFail("missing HUD")
                return
            }
            let topLeftInHUD = NSPoint(x: 8, y: hud.bounds.height - 8)
            let hit = hud.hitTest(topLeftInHUD)
            XCTAssertNil(hit)
        }
    }

    func testDeferredBambuPlateInfo_fetchesPlate2WhenSwitchedHiddenThenHUDToggledOn() async throws {
        try await withHarness { h in
            let plate2WeightGrams = 42.5
            let plate2PredictionSeconds = 3661
            let plate2JSON = Data(
                """
                {"title":"Plate 2","weight":42.5,"prediction":3661,"printer_model_id":"Bambu Lab P1S"}
                """.utf8
            )
            let parsedPlate2 = try XCTUnwrap(BambuPlateInfo.parse(plate2JSON))
            XCTAssertEqual(parsedPlate2.totalFilamentGrams, plate2WeightGrams)
            XCTAssertEqual(parsedPlate2.predictionSeconds, plate2PredictionSeconds)

            let archiveURL = try makeTwoPlateLargeBambu3MF(plate2JSON: plate2JSON)
            defer { try? FileManager.default.removeItem(at: archiveURL) }
            let fileSize = try archiveURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            XCTAssertGreaterThanOrEqual(fileSize, 2 * 1024 * 1024)

            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: archiveURL)

            XCTAssertFalse(vc.isHUDVisible)
            XCTAssertEqual(vc.currentPlateLabel?.stringValue, "Plate 1 / 2")

            let right = h.keyEvent(characters: "", keyCode: 124)
            XCTAssertTrue(vc.handleRootKeyDown(event: right))
            await waitUntil { vc.currentPlateLabel?.stringValue == "Plate 2 / 2" }

            vc.infoBadgeButton?.performClick(nil)
            XCTAssertTrue(vc.isHUDVisible)
            let expectedFilament = String(format: "%.1f g", plate2WeightGrams)
            let expectedPrintTime = "\(plate2PredictionSeconds / 3600)h \((plate2PredictionSeconds % 3600) / 60)m"

            await waitUntil(timeout: 10) {
                guard let hud = vc.currentHUDView else { return false }
                let text = self.recursiveTextFieldStrings(in: hud).joined(separator: "\n")
                return text.contains(expectedFilament) && text.contains(expectedPrintTime)
            }

            guard let hud = vc.currentHUDView else {
                XCTFail("missing HUD")
                return
            }
            let hudText = recursiveTextFieldStrings(in: hud).joined(separator: "\n")
            XCTAssertTrue(hudText.contains(expectedFilament))
            XCTAssertTrue(hudText.contains(expectedPrintTime))

            hud.closeButtonForTesting.performClick(nil)
            XCTAssertNil(hud.hitTest(NSPoint(x: 8, y: 8)))
        }
    }

    func testHUD_fitsNarrow240PreviewPane() async throws {
        try await withHarness { h in
            let stl = try makeTinySTL()
            defer { try? FileManager.default.removeItem(at: stl) }

            let vc = PreviewViewController(userDefaults: h.userDefaults)
            h.resize(to: NSSize(width: 240, height: 240))
            h.host(vc: vc)
            try await loadPreview(vc: vc, url: stl)

            vc.infoBadgeButton?.performClick(nil)
            vc.view.layoutSubtreeIfNeeded()

            guard let hud = vc.currentHUDView else {
                XCTFail("missing HUD")
                return
            }
            let frameInView = hud.convert(hud.bounds, to: vc.view)
            XCTAssertLessThanOrEqual(frameInView.width, 240.5)
            XCTAssertGreaterThanOrEqual(frameInView.minX, 0)
            XCTAssertLessThanOrEqual(frameInView.maxX, 240.5)
        }
    }

    func testLocalizableXCStrings_containsHUDAccessibilityKeys() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let extensionDir = repoRoot.appendingPathComponent("Sources/PreviewExtension", isDirectory: true)
        let catalogURL = extensionDir.appendingPathComponent("Localizable.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let strings = try XCTUnwrap(root?["strings"] as? [String: Any])

        for key in [
            "Show info",
            "Hide info",
            "Model info",
            "Toggle info HUD",
            "Keyboard shortcuts",
        ] {
            XCTAssertNotNil(strings[key], "missing localization key: \(key)")
        }

        let swiftSources = try FileManager.default.contentsOfDirectory(
            at: extensionDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }

        let pattern = #"String\(localized:\s*"([^"]+)"\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        var localizedLiterals: Set<String> = []
        for source in swiftSources {
            let text = try String(contentsOf: source, encoding: .utf8)
            let range = NSRange(text.startIndex ..< text.endIndex, in: text)
            regex.enumerateMatches(in: text, range: range) { match, _, _ in
                guard let match, match.numberOfRanges > 1,
                      let literalRange = Range(match.range(at: 1), in: text) else { return }
                localizedLiterals.insert(String(text[literalRange]))
            }
        }

        XCTAssertFalse(localizedLiterals.isEmpty, "expected String(localized:) literals in PreviewExtension")
        for literal in localizedLiterals.sorted() {
            XCTAssertNotNil(strings[literal], "PreviewExtension uses uncatalogued literal: \(literal)")
        }
    }

    // MARK: - Host / load helpers

    private func loadPreview(vc: PreviewViewController, url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vc.preparePreviewOfFile(at: url) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        vc.view.layoutSubtreeIfNeeded()
        await Task.yield()
    }

    private func assertFreshHUDHidden(vc: PreviewViewController) {
        XCTAssertFalse(vc.isHUDVisible)
        XCTAssertEqual(vc.currentHUDView?.isHidden, true)
        XCTAssertEqual(vc.infoBadgeButton?.isHidden, false)
        XCTAssertEqual(vc.currentHelpBadgeButton?.isHidden, false)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met within \(timeout)s")
    }

    private func recursiveTextFieldStrings(in view: NSView) -> [String] {
        var strings: [String] = []
        if let field = view as? NSTextField {
            strings.append(field.stringValue)
        }
        for subview in view.subviews {
            strings.append(contentsOf: recursiveTextFieldStrings(in: subview))
        }
        return strings
    }

    // MARK: - Fixtures

    private func makeSmall3MF(metadata: String = "") throws -> URL {
        let modelXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          \(metadata)
          <resources>
            <object id="1">
              <mesh>
                <vertices>
                  <vertex x="0" y="0" z="0" />
                  <vertex x="10" y="0" z="0" />
                  <vertex x="0" y="10" z="0" />
                </vertices>
                <triangles><triangle v1="0" v2="1" v3="2" /></triangles>
              </mesh>
            </object>
          </resources>
          <build><item objectid="1" /></build>
        </model>
        """
        return try makeArchive(entries: [("3D/3dmodel.model", Data(modelXML.utf8))])
    }

    private func makeLargePlate3MF(metadata: String = "", objectMetadata: String = "") throws -> URL {
        let modelXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          \(metadata)
          <resources>
            <object id="1">
              \(objectMetadata)
              <mesh>
                <vertices>
                  <vertex x="0" y="0" z="0" />
                  <vertex x="10" y="0" z="0" />
                  <vertex x="0" y="10" z="0" />
                </vertices>
                <triangles><triangle v1="0" v2="1" v3="2" /></triangles>
              </mesh>
            </object>
          </resources>
          <build><item objectid="1" /></build>
        </model>
        """
        var padding = Data(count: 2 * 1024 * 1024 + 8192)
        for index in padding.indices {
            padding[index] = UInt8((index * 17 + 31) % 256)
        }
        let url = try makeArchive(entries: [
            ("3D/3dmodel.model", Data(modelXML.utf8)),
            ("Metadata/plate_1.png", TestPNG.tiny1x1),
            ("Metadata/padding.bin", padding),
        ])
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        XCTAssertGreaterThanOrEqual(fileSize, 2 * 1024 * 1024)
        return url
    }

    private func makeTwoPlateLargeBambu3MF(plate2JSON: Data) throws -> URL {
        let modelXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <resources>
            <object id="1">
              <mesh>
                <vertices>
                  <vertex x="0" y="0" z="0" />
                  <vertex x="10" y="0" z="0" />
                  <vertex x="0" y="10" z="0" />
                </vertices>
                <triangles><triangle v1="0" v2="1" v3="2" /></triangles>
              </mesh>
            </object>
          </resources>
          <build><item objectid="1" /></build>
        </model>
        """
        var padding = Data(count: 2 * 1024 * 1024 + 8192)
        for index in padding.indices {
            padding[index] = UInt8((index * 17 + 31) % 256)
        }
        return try makeArchive(entries: [
            ("3D/3dmodel.model", Data(modelXML.utf8)),
            ("Metadata/plate_1.png", TestPNG.tiny1x1),
            ("Metadata/plate_2.png", TestPNG.tiny1x1),
            ("Metadata/plate_2.json", plate2JSON),
            ("Metadata/padding.bin", padding),
        ])
    }

    private func makeTinySTL() throws -> URL {
        let ascii = """
        solid tri
          facet normal 0 0 1
            outer loop
              vertex 0 0 0
              vertex 1 0 0
              vertex 0 1 0
            endloop
          endfacet
        endsolid tri
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-\(UUID().uuidString).stl")
        try Data(ascii.utf8).write(to: url)
        return url
    }

    private func makeTinyGCode() throws -> URL {
        let gcode = """
        G0 X0 Y0 Z0.2 F600
        G1 X10 Y10 E1
        G0 X0 Y0 Z0.4
        G1 X10 Y10 E2
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-\(UUID().uuidString).gcode")
        try Data(gcode.utf8).write(to: url)
        return url
    }

    private func makeArchive(entries: [(String, Data)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-\(UUID().uuidString).3mf")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .none
            ) { pos, size in
                data.subdata(in: Int(pos) ..< Int(pos) + size)
            }
        }
        return url
    }
}
