import Cocoa
import FinderSync
import os

private let log = Logger(subsystem: "com.andreymaltsev.3mf-quicklook", category: "FinderSync")

/// Right-click menu provider for `.3mf` / `.stl` / `.gcode` files. Discovers installed
/// slicers dynamically via LaunchServices bundle IDs with `/Applications` + `~/Applications` fallbacks.
final class FinderSyncExtension: FIFinderSync {
    private struct Slicer {
        let name: String
        let url: URL
    }

    private struct SlicerCandidate {
        let name: String
        let bundleIdentifiers: [String]
        let appNames: [String]
    }

    /// Candidate slicer apps in display order.
    private static let candidates: [SlicerCandidate] = [
        SlicerCandidate(
            name: "Bambu Studio",
            bundleIdentifiers: ["com.bambulab.bambu-studio"],
            appNames: ["BambuStudio.app", "Bambu Studio.app"]
        ),
        SlicerCandidate(
            name: "OrcaSlicer",
            bundleIdentifiers: ["com.softfever.orca-slicer", "org.orca-slicer.OrcaSlicer"],
            appNames: ["OrcaSlicer.app"]
        ),
        SlicerCandidate(
            name: "PrusaSlicer",
            bundleIdentifiers: ["com.prusa3d.slic3r"],
            appNames: ["PrusaSlicer.app", "Original Prusa Drivers/PrusaSlicer.app"]
        ),
        SlicerCandidate(
            name: "SuperSlicer",
            bundleIdentifiers: ["com.supermerill.superslicer"],
            appNames: ["SuperSlicer.app"]
        ),
        SlicerCandidate(
            name: "UltiMaker Cura",
            bundleIdentifiers: ["nl.ultimaker.cura"],
            appNames: ["UltiMaker-Cura.app", "UltiMaker Cura.app", "Ultimaker Cura.app"]
        ),
        SlicerCandidate(
            name: "Creality Print",
            bundleIdentifiers: ["com.creality.crealityprint"],
            appNames: ["Creality Print.app", "CrealityPrint.app"]
        ),
    ]

    /// Snapshotted at init so `menu(for:)` does not query LaunchServices on every click.
    private let slicers: [Slicer]

    override init() {
        slicers = Self.discoverInstalledSlicers()
        super.init()
        FIFinderSyncController.default().directoryURLs = Self.watchedDirectories()
        log.debug("FinderSync extension initialized with \(self.slicers.count) slicer(s)")
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems, let selected = FIFinderSyncController.default().selectedItemURLs(),
              !selected.isEmpty,
              selected.allSatisfy({ url in
                  let ext = url.pathExtension.lowercased()
                  return ext == "3mf" || ext == "stl" || ext == "gcode"
              }), !slicers.isEmpty else { return nil }

        let menu = NSMenu(title: "")
        for slicer in slicers {
            let title = String(format: NSLocalizedString("Open in %@", comment: ""), slicer.name)
            let item = NSMenuItem(
                title: title,
                action: #selector(openInSlicer(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = slicer.url
            menu.addItem(item)
        }
        return menu
    }

    @objc private func openInSlicer(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL,
              let urls = FIFinderSyncController.default().selectedItemURLs(),
              !urls.isEmpty
        else { return }
        let filtered = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "3mf" || ext == "stl" || ext == "gcode"
        }
        let capped = Array(filtered.prefix(20))
        guard !capped.isEmpty else { return }
        log.debug("Opening \(capped.count) item(s) in \(appURL.lastPathComponent, privacy: .public)")
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(capped, withApplicationAt: appURL, configuration: config) { app, error in
            if let error {
                log.error("openInSlicer failed: \(error.localizedDescription, privacy: .public)")
            } else if let app {
                log.debug("Opened in \(app.bundleIdentifier ?? "unknown", privacy: .public)")
            }
        }
    }

    private static var realUserHomeDirectory: URL {
        if let dir = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private static func isTrustedApplicationLocation(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let homeApps = realUserHomeDirectory
            .appendingPathComponent("Applications", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let allowedRoots = [
            "/Applications",
            "/System/Applications",
            homeApps,
        ]
        return allowedRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
    }

    private static func discoverInstalledSlicers() -> [Slicer] {
        let userApps = realUserHomeDirectory.appendingPathComponent("Applications", isDirectory: true)
        let searchRoots = [URL(fileURLWithPath: "/Applications", isDirectory: true), userApps]

        return candidates.compactMap { candidate in
            for bundleID in candidate.bundleIdentifiers {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
                   isTrustedApplicationLocation(url)
                {
                    return Slicer(name: candidate.name, url: url)
                }
            }
            for root in searchRoots {
                for appName in candidate.appNames {
                    let candidateURL = root.appendingPathComponent(appName)
                    if FileManager.default.fileExists(atPath: candidateURL.path) {
                        return Slicer(name: candidate.name, url: candidateURL)
                    }
                }
            }
            return nil
        }
    }

    /// Home directory plus locally attached volumes (USB, external SSDs). Network
    /// mounts are excluded via `volumeIsLocalKey`.
    private static func watchedDirectories() -> Set<URL> {
        var urls: Set<URL> = [realUserHomeDirectory]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsLocalKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        for volume in volumes {
            let isLocal = (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
            guard isLocal else { continue }
            urls.insert(volume)
        }
        return urls
    }
}
