import Foundation

/// Parses synthetic URLs only; never dispatches a capture.
@main struct AutomationURLHarness {
    static func main() async {
        func parse(_ text: String) -> AutomationURL.Command? { URL(string: text).flatMap(AutomationURL.command(for:)) }
        var failures: [String] = []
        for entry in AutomationURL.commands where parse("shotsense://\(entry.path)") != entry.command {
            failures.append("accepts \(entry.path)")
        }
        if parse("SHOTSENSE://Capture-Area") != .capture(.area) { failures.append("case-insensitive scheme and command") }
        if parse("shotsense://capture-area/") != .capture(.area) { failures.append("trailing slash") }
        let rejected = ["shotsense://", "shotsense://delete", "shotsense://capture-area?path=/tmp", "shotsense://capture-area#x",
                        "shotsense://capture-area/extra", "shotsense://user:pw@capture-area", "shotsense://capture-area:80",
                        "http://capture-area", "file:///capture-area", "cleanshot://capture-area"]
        for text in rejected where parse(text) != nil { failures.append("rejects \(text)") }
        if AutomationURL.enabled { failures.append("URL commands default to off") }
        // Login item: the harness is not an installed copy, so it must refuse to change login.
        if LoginItem.isInstalledCopy { failures.append("harness counted as installed copy") }
        do { try await LoginItem.set(true); failures.append("login change allowed outside Applications") } catch {}
        let agent = LoginItem.contents(appPath: "/Applications/ShotSense.app")
        if agent["Label"] as? String != "local.shotsense.capture-login" || agent["RunAtLoad"] as? Bool != true
            || agent["ProgramArguments"] as? [String] != ["/usr/bin/open", "-g", "-j", "-a", "/Applications/ShotSense.app"] {
            failures.append("login agent contents")
        }
        guard failures.isEmpty else {
            FileHandle.standardError.write(Data("FAIL: \(failures.joined(separator: ", "))\n".utf8)); exit(1)
        }
        print("PASS: \(AutomationURL.commands.count) shotsense:// commands, \(rejected.count) malformed or foreign URLs rejected, off by default; login agent refuses non-installed copies")
    }
}
