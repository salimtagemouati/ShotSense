import AppKit
import SwiftUI

enum ScreenshotExportFolder {
    static let key = "shotsense.export.folder"

    static func url(defaults: UserDefaults = .standard, library: URL?) throws -> URL {
        let folder = defaults.string(forKey: key).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        try validate(folder, library: library)
        return folder
    }

    static func validate(_ folder: URL, library: URL?) throws {
        guard folder.isFileURL, (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw BridgeError(message: "Choose an available export folder.")
        }
        if let library {
            let root = library.standardizedFileURL.resolvingSymlinksInPath()
            let destination = folder.standardizedFileURL.resolvingSymlinksInPath()
            var relationship: FileManager.URLRelationship = .other
            try FileManager.default.getRelationship(&relationship, ofDirectoryAt: root, toItemAt: destination)
            guard relationship == .other else {
                throw BridgeError(message: "Choose an export folder outside your organized screenshot library.")
            }
        }
    }

    static func save(_ snapshot: CaptureSnapshot, in folder: URL, library: URL?) throws -> URL {
        try validate(folder, library: library)
        let base = ((snapshot.filename as NSString).lastPathComponent as NSString).deletingPathExtension
        for suffix in 1...1000 {
            let name = suffix == 1 ? base : "\(base) \(suffix)"
            let destination = folder.appendingPathComponent(name + ".png")
            if let original = snapshot.sourceURL,
               destination.standardizedFileURL.resolvingSymlinksInPath() == original.standardizedFileURL.resolvingSymlinksInPath() {
                continue
            }
            do {
                try SnapshotExport.write(snapshot.pngData, to: destination, protecting: snapshot.sourceURL)
                return destination
            } catch SnapshotExport.Failure.exists { continue }
        }
        throw BridgeError(message: "Choose Save As to select a new filename.")
    }
}

struct ExportFolderPreference: View {
    @AppStorage(ScreenshotExportFolder.key) private var path = ""

    var body: some View {
        LabeledContent("Export folder") {
            let folder = path.isEmpty ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                : URL(fileURLWithPath: path)
            Button {
                let chooser = NSOpenPanel()
                chooser.canChooseDirectories = true
                chooser.canChooseFiles = false
                chooser.canCreateDirectories = true
                chooser.prompt = "Choose Folder"
                chooser.directoryURL = folder
                chooser.begin { response in
                    guard response == .OK, let selected = chooser.url else { return }
                    do {
                        try ScreenshotExportFolder.validate(selected, library: CaptureWorkspace.shared.managedFolder)
                        path = selected.path
                    } catch { QuickActions.shared.present(error) }
                }
            } label: { Label(folder.lastPathComponent, systemImage: "folder") }
            .accessibilityLabel("Choose export folder, \(folder.lastPathComponent)")
            .help(folder.path)
        }
    }
}
