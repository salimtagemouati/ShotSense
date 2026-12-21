import Foundation

@main struct LibraryBrowserHarness {
    static func capture(_ id: Int, _ time: String, app: String = "Safari", subject: String = "") -> Capture {
        let json = """
        {"id":\(id),"filename":"Screenshot \(id).png","current_path":"/tmp/\(id).png","capture_time":"\(time)","app":"\(app)",
         "category":"Documents","state":"done","message":"","snippet":"","identity":"1:\(id)","signature":"s","analysis_method":"ocr",
         "attempts":0,"available":true,"display_title":"\(subject)"}
        """
        return try! JSONDecoder().decode(Capture.self, from: Data(json.utf8))
    }
    static func check(_ condition: Bool, _ message: String) {
        if !condition { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
    }
    static func main() {
        check(Capture.clean("h s", app: "Ardia") == "Ardia screenshot", "fragment falls back to app")
        check(Capture.clean("ab", app: "") == "Screenshot", "fragment without app")
        check(Capture.clean("projet atlas", app: "Notes") == "Projet atlas", "capitalized subject")
        check(Capture.clean("ésent en personne", app: "") == "Ésent en personne", "accented capitalization")

        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let now = formatter.date(from: "2026-12-15T22:00:00")!
        let items = [capture(1, "2026-12-15T09:00:00"), capture(2, "2026-12-14T09:00:00", app: "Notes"),
                     capture(3, "2026-12-11T09:00:00"), capture(4, "2026-11-02T09:00:00"), capture(5, "2025-06-02T09:00:00"),
                     capture(6, "garbage")]
        let groups = LibraryGrouping.groups(items, now: now, calendar: calendar)
        check(groups.map(\.title) == ["Today", "Yesterday", "This Week", "November", "June 2025", "Undated"], "groups \(groups.map(\.title))")
        check(LibraryGrouping.apps(items) == ["Safari", "Notes"], "apps by frequency")
        check(LibraryDateFilter.today.includes(items[0].captureDate, now: now, calendar: calendar), "today includes today")
        check(!LibraryDateFilter.today.includes(items[1].captureDate, now: now, calendar: calendar), "today excludes yesterday")
        check(LibraryDateFilter.week.includes(items[2].captureDate, now: now, calendar: calendar), "week includes 4 days ago")
        check(!LibraryDateFilter.month.includes(items[4].captureDate, now: now, calendar: calendar), "month excludes last year")
        check(!LibraryDateFilter.week.includes(nil, now: now, calendar: calendar) && LibraryDateFilter.any.includes(nil), "undated")
        print("PASS: Library titles, date groups, app ranking and date filters")
    }
}
