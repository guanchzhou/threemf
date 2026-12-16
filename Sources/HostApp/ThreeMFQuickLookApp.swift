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

private struct PlateSelection: Sendable {
    enum Source: Sendable {
        case project(MeshData)
        case sliced(URL)
    }

    let source: Source
    let fileName: String
    let indices: [Int]
    var index: Int

    func label(for index: Int) -> String {
        guard case let .project(mesh) = source else {
            return String(format: String(localized: "Plate %d"), index)
        }
        let number = String(format: String(localized: "Plate %d / %d"), index + 1, mesh.plates.count)
        let name = UntrustedTextSanitizer.singleLine(mesh.plates[index].name, maxScalars: 120)
        return name.isEmpty ? number : "\(number) · \(name)"
    }

    func buildPreview(archive: ThreeMFArchive? = nil) throws -> HostPreview {
        let title = indices.count == 1 ? "\(fileName) · \(label(for: index))" : fileName
        let selection = indices.count > 1 ? self : nil
        switch source {
        case let .project(mesh):
            return try HostPreview.render(mesh.submesh(plateIndex: index), title: title, selection: selection)
        case let .sliced(url):
            let accessed = archive == nil && url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let cancellation = ParseCancellation(timeout: 15)
            let sourceArchive = try archive ?? ThreeMFArchive(url: url, cancellation: cancellation)
            let toolpath = try sourceArchive.parsePlateToolpath(
                index, limits: .quickLook, cancellation: cancellation,
                outputSegmentBudget: ResourceLimits.quickLook.previewGCodeSegments, computesStatistics: true
            )
            return HostPreview(
                scene: ToolpathSceneBuilder.buildScene(from: toolpath),
                summary: "\(title) · \(toolpath.layerCount.formatted()) layers",
                selection: selection
            )
        }
    }
}

private struct HostPreview: @unchecked Sendable {
    let scene: SCNScene
    let summary: String
    var selection: PlateSelection?

    static func render(_ mesh: MeshData, title: String, selection: PlateSelection? = nil) throws -> HostPreview {
        var displayMesh = mesh
        try displayMesh.computeNormals()
        return HostPreview(
            scene: SceneBuilder.buildScene(from: displayMesh),
            summary: "\(title) · \((displayMesh.indices.count / 3).formatted()) tris",
            selection: selection
        )
    }
}

@MainActor
private final class HostPreviewModel: ObservableObject {
    @Published private(set) var preview: HostPreview?
    @Published var previewError: String?
    @Published var isLoading = false

    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0

    func closePreview() {
        loadTask?.cancel()
        loadTask = nil
        preview = nil
        previewError = nil
        isLoading = false
    }

    func loadPreview(from url: URL) {
        closePreview()
        load { try Self.buildSceneOffMain(from: url) }
    }

    var selectedPlate: Int {
        get { preview?.selection?.index ?? 0 }
        set {
            guard !isLoading, var selection = preview?.selection,
                  selection.indices.contains(newValue), newValue != selection.index else { return }
            selection.index = newValue
            load { [selection] in try selection.buildPreview() }
        }
    }

    private func load(_ build: @escaping @Sendable () throws -> HostPreview) {
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        previewError = nil
        loadTask = Task {
            do {
                let built = try await Task.detached(priority: .userInitiated, operation: build).value
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoading = false
                preview = built
            } catch {
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoading = false
                previewError = UntrustedTextSanitizer.singleLine(
                    error.localizedDescription,
                    maxScalars: 160
                )
            }
        }
    }

    private nonisolated static func buildSceneOffMain(from url: URL) throws -> HostPreview {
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
            let fileName = UntrustedTextSanitizer.singleLine(url.lastPathComponent, maxScalars: 120)
            let archive = try ThreeMFArchive(url: url)
            if let first = archive.gcodePlateNumbers.first {
                let selection = PlateSelection(
                    source: .sliced(url), fileName: fileName, indices: archive.gcodePlateNumbers, index: first
                )
                return try selection.buildPreview(archive: archive)
            }
            let fullMesh = try ThreeMFMeshParser.parseMesh(
                from: archive,
                limits: .quickLook,
                computesNormals: false
            )
            let indices = fullMesh.previewPlateIndices
            guard let first = indices.first else {
                return try HostPreview.render(fullMesh, title: fileName)
            }
            return try PlateSelection(
                source: .project(fullMesh), fileName: fileName, indices: indices, index: first
            ).buildPreview()
        case "stl":
            let mesh = try STLParser.parseMesh(from: url, limits: .quickLook)
            scene = SceneBuilder.buildScene(from: mesh)
            let fileName = UntrustedTextSanitizer.singleLine(url.lastPathComponent, maxScalars: 120)
            summary = UntrustedTextSanitizer.singleLine(
                "\(fileName) · \((mesh.indices.count / 3).formatted()) tris",
                maxScalars: 120
            )
        case "gcode":
            let toolpath = try GCodeParser.parse(
                from: url,
                limits: .quickLook,
                outputSegmentBudget: ResourceLimits.quickLook.previewGCodeSegments
            )
            scene = ToolpathSceneBuilder.buildScene(from: toolpath)
            let fileName = UntrustedTextSanitizer.singleLine(url.lastPathComponent, maxScalars: 120)
            summary = UntrustedTextSanitizer.singleLine(
                "\(fileName) · \(toolpath.layerCount.formatted()) layers",
                maxScalars: 120
            )
        default:
            throw PreviewLoadError.unsupported
        }
        return HostPreview(scene: scene, summary: summary)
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
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.10.2"
        return "v\(shortVersion) · Build \(BuildInfo.gitHash)"
    }

    var body: some View {
        let modelRef = model
        VStack(spacing: 16) {
            if let preview = model.preview {
                ZStack(alignment: .topLeading) {
                    SceneView(
                        scene: preview.scene,
                        pointOfView: preview.scene.rootNode.childNode(withName: "camera", recursively: true),
                        options: [.allowsCameraControl]
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    HStack(spacing: 8) {
                        Text(preview.summary)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                        Button("Close Preview") {
                            model.closePreview()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                }
                .overlay(alignment: .bottom) {
                    if let selection = preview.selection {
                        VStack {
                            if let error = model.previewError {
                                Text(error).font(.caption).foregroundStyle(.red)
                            }
                            HStack {
                                Picker("Plate", selection: $model.selectedPlate) {
                                    ForEach(selection.indices, id: \.self) { index in
                                        Text(selection.label(for: index)).tag(index)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .disabled(model.isLoading)
                                .frame(maxWidth: 260)
                                if model.isLoading { ProgressView().controlSize(.small) }
                            }
                        }
                        .padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(10)
                    }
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
