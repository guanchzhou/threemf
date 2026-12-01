import AppKit
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ThreeMFQuickLookApp: App {
    var body: some Scene {
        WindowGroup {
            HostStatusView()
        }
        .windowResizability(.contentMinSize)
    }
}

private struct SendableSceneBox: @unchecked Sendable {
    let scene: SCNScene
}

@MainActor
private final class HostPreviewModel: ObservableObject {
    @Published var previewScene: SCNScene?
    @Published var previewSummary: String?
    @Published var previewError: String?
    @Published var isLoading = false

    func closePreview() {
        previewScene = nil
        previewSummary = nil
    }

    func loadPreview(from url: URL) {
        isLoading = true
        previewError = nil
        Task {
            do {
                let built = try await Task.detached(priority: .userInitiated) {
                    try Self.buildSceneOffMain(from: url)
                }.value
                isLoading = false
                previewScene = built.box.scene
                previewSummary = built.summary
            } catch {
                isLoading = false
                previewError = error.localizedDescription
            }
        }
    }

    private nonisolated static func buildSceneOffMain(
        from url: URL
    ) throws -> (box: SendableSceneBox, summary: String) {
        let ext = url.pathExtension.lowercased()
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let scene: SCNScene
        let summary: String
        switch ext {
        case "3mf":
            let fullMesh = try ThreeMFMeshParser.parseMesh(
                from: url,
                limits: .quickLook,
                computesNormals: false
            )
            var displayMesh = fullMesh.plates.count > 1 ? fullMesh.submesh(plateIndex: 0) : fullMesh
            try displayMesh.computeNormals()
            scene = SceneBuilder.buildScene(from: displayMesh)
            let plateNote = fullMesh.plates.count > 1 ? " · Plate 1/\(fullMesh.plates.count)" : ""
            summary = "\(url.lastPathComponent)\(plateNote) · \((displayMesh.indices.count / 3).formatted()) tris"
        case "stl":
            let mesh = try STLParser.parseMesh(from: url, limits: .quickLook)
            scene = SceneBuilder.buildScene(from: mesh)
            summary = "\(url.lastPathComponent) · \((mesh.indices.count / 3).formatted()) tris"
        case "gcode":
            let toolpath = try GCodeParser.parse(
                from: url,
                limits: .quickLook,
                outputSegmentBudget: ResourceLimits.quickLook.previewGCodeSegments
            )
            scene = ToolpathSceneBuilder.buildScene(from: toolpath)
            summary = "\(url.lastPathComponent) · \(toolpath.layerCount.formatted()) layers"
        default:
            throw PreviewLoadError.unsupported
        }
        return (SendableSceneBox(scene: scene), summary)
    }

    private enum PreviewLoadError: LocalizedError {
        case unsupported
        var errorDescription: String? {
            "Unsupported file format (expected .3mf, .stl, or .gcode)"
        }
    }
}

@MainActor
private struct HostStatusView: View {
    @StateObject private var model = HostPreviewModel()

    private var versionString: String {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.7.1"
        return "v\(shortVersion) · Build \(BuildInfo.gitHash)"
    }

    var body: some View {
        let modelRef = model
        VStack(spacing: 16) {
            if let previewScene = model.previewScene {
                ZStack(alignment: .topLeading) {
                    SceneView(
                        scene: previewScene,
                        pointOfView: previewScene.rootNode.childNode(withName: "camera", recursively: true),
                        options: [.allowsCameraControl]
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    HStack(spacing: 8) {
                        if let previewSummary = model.previewSummary {
                            Text(previewSummary)
                                .font(.system(.caption, design: .monospaced))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                        Button("Close Preview") {
                            model.closePreview()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                }
                .frame(minWidth: 520, minHeight: 380)
            } else {
                Spacer(minLength: 4)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 56))
                    .foregroundStyle(Color.accentColor)

                Text("threemf")
                    .font(.title.weight(.semibold))

                Text(
                    "Interactive Quick Look previews, Finder thumbnails, Spotlight indexing, and slicer actions for .3mf, .stl, and .gcode files."
                )
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)

                HStack(spacing: 10) {
                    FormatBadge(ext: ".3mf", detail: "Mesh + Plates + MMU")
                    FormatBadge(ext: ".stl", detail: "Binary & ASCII")
                    FormatBadge(ext: ".gcode", detail: "Layers + Arcs")
                }

                if model.isLoading {
                    ProgressView("Loading model…")
                        .controlSize(.small)
                } else if let previewError = model.previewError {
                    Text(previewError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 12) {
                    Button("Preview File…") {
                        openFilePanel()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Extensions Settings…") {
                        openExtensionsSettings()
                    }
                }
                .padding(.top, 4)

                Text("Press Space on any file in Finder, or drop a file into this window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(versionString)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
            }
        }
        .padding(28)
        .frame(minWidth: 480, minHeight: 340)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    modelRef.loadPreview(from: url)
                }
            }
            return true
        }
        .onOpenURL { url in
            model.loadPreview(from: url)
        }
    }

    private func openFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["3mf", "stl", "gcode"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            model.loadPreview(from: url)
        }
    }

    private func openExtensionsSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.ExtensionsPreferences",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}

private struct FormatBadge: View {
    let ext: String
    let detail: String

    var body: some View {
        VStack(spacing: 2) {
            Text(ext)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
