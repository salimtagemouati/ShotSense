import Foundation

/// Scans a disposable folder of synthetic files; never touches ~/Movies.
@main struct RecordingLibraryHarness {
    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("shotsense-recordings-\(getpid())", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        func write(_ name: String, bytes: Int, age: TimeInterval) throws {
            let url = folder.appendingPathComponent(name)
            try Data(count: bytes).write(to: url)
            try fm.setAttributes([.creationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        try write("2026-12-01 at 10.00.00.mp4", bytes: 10, age: 300)
        try write("2026-12-02 at 11.00.00.gif", bytes: 20, age: 200)
        try write("Demo take.MOV", bytes: 30, age: 100)
        try write("notes.txt", bytes: 5, age: 50)
        try write(".hidden.mp4", bytes: 5, age: 10)
        try fm.createDirectory(at: folder.appendingPathComponent("Nested.mp4"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.mp4"),
                                  withDestinationURL: folder.appendingPathComponent("Demo take.MOV"))
        let items = RecordingLibrary.scan(folder)
        var failures: [String] = []
        if items.map(\.name) != ["Demo take", "2026-12-02 at 11.00.00", "2026-12-01 at 10.00.00"] {
            failures.append("media only, newest first, no hidden, folders or links: \(items.map(\.name))")
        }
        if items.map(\.kind) != ["MOV", "GIF", "MP4"] || items.map(\.bytes) != [30, 20, 10] { failures.append("kinds and sizes") }
        if RecordingLibrary.filter(items, query: "gif").map(\.name) != ["2026-12-02 at 11.00.00"] { failures.append("filter by kind") }
        if RecordingLibrary.filter(items, query: "demo TAKE").count != 1 { failures.append("filter by words") }
        if RecordingLibrary.filter(items, query: "").count != 3 { failures.append("empty query keeps all") }
        if !RecordingLibrary.scan(folder.appendingPathComponent("missing")).isEmpty { failures.append("missing folder") }
        guard failures.isEmpty else { FileHandle.standardError.write(Data("FAIL: \(failures)\n".utf8)); exit(1) }
        print("PASS: recordings scan (media only, newest first, hidden files, folders and links skipped, missing folder) and search")
    }
}
