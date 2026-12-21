// Opt-in UI check. Run with a full-screen app frontmost, or pass "desktop"
// with a regular window frontmost. Opens Capture Area and cancels it.
import AppKit
import ApplicationServices

func fail(_ message: String) -> Never {
    print("FAIL: \(message)")
    exit(1)
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value
}

func element(at point: CGPoint) -> AXUIElement? {
    var hit: AXUIElement?
    AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
    return hit
}

func post(_ type: CGEventType, at point: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

func click(_ point: CGPoint) {
    post(.mouseMoved, at: point)
    Thread.sleep(forTimeInterval: 0.1)
    post(.leftMouseDown, at: point)
    Thread.sleep(forTimeInterval: 0.06)
    post(.leftMouseUp, at: point)
}

let expectedBundle = ProcessInfo.processInfo.environment["SHOTSENSE_TEST_BUNDLE"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/ShotSense.app")
guard let targetIdentifier = Bundle(url: expectedBundle)?.bundleIdentifier else { fail("Expected a signed app bundle.") }
let iconLabel = ProcessInfo.processInfo.environment["SHOTSENSE_TEST_STATUS_LABEL"] ?? "ShotSense"
let peers = NSRunningApplication.runningApplications(withBundleIdentifier: targetIdentifier)
guard peers.count == 1, let app = peers.first,
      app.bundleURL?.resolvingSymlinksInPath().path == expectedBundle.resolvingSymlinksInPath().path else {
    fail("Expected \(expectedBundle.path). Running ShotSense copies: \(peers.compactMap { $0.bundleURL?.path }).")
}
guard let front = NSWorkspace.shared.frontmostApplication,
      let window = attribute(AXUIElementCreateApplication(front.processIdentifier), "AXFocusedWindow"),
      let fullScreen = attribute(window as! AXUIElement, "AXFullScreen") as? Bool,
      fullScreen == !CommandLine.arguments.contains("desktop")
else { fail("Select the requested kind of window and ensure Accessibility is available.") }

func visibleWindows() -> [[String: Any]] {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
    return windows.filter { $0["kCGWindowOwnerPID"] as? pid_t == app.processIdentifier }
}

let display = CGDisplayBounds(CGMainDisplayID())
let bar = CGPoint(x: display.maxX - 120, y: display.minY)
post(.mouseMoved, at: bar)
Thread.sleep(forTimeInterval: 1)
let icon = stride(from: display.minX, to: display.maxX, by: 6).map { CGPoint(x: $0, y: bar.y + 14) }.first { point in
    guard let hit = element(at: point) else { return false }
    return attribute(hit, "AXDescription") as? String == iconLabel && attribute(hit, "AXRole") as? String == "AXMenuBarItem"
}
guard let icon else { fail("ShotSense status item is not visible on the main display.") }
click(icon)
Thread.sleep(forTimeInterval: 0.55)
guard let popup = visibleWindows().first(where: { $0["kCGWindowLayer"] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)) }),
      let bounds = popup["kCGWindowBounds"] as? [String: CGFloat], let x = bounds["X"], let y = bounds["Y"]
else { fail("The click did not open an on-screen command window.") }

for delta in stride(from: 8, through: 36, by: 3) {
    let point = CGPoint(x: x + 55, y: y + CGFloat(delta))
    guard let hit = element(at: point) else { continue }
    var pid: pid_t = 0
    AXUIElementGetPid(hit, &pid)
    guard pid == app.processIdentifier,
          ["AXTitle", "AXValue", "AXDescription"].contains(where: { attribute(hit, $0) as? String == "Capture Area" })
    else { continue }
    click(point)
    for _ in 0..<35 {
        Thread.sleep(forTimeInterval: 0.1)
        if visibleWindows().contains(where: { $0["kCGWindowName"] as? String == "Select an area" }) {
            for down in [true, false] {
                CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.3)
            guard !visibleWindows().contains(where: { $0["kCGWindowName"] as? String == "Select an area" }),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == front.processIdentifier
            else { fail("Escape did not restore the original app.") }
            print("PASS: \(expectedBundle.path), \(front.localizedName ?? "App"), full screen=\(fullScreen), status click → Capture Area → Escape.")
            exit(0)
        }
    }
    fail("Capture Area was visible but selecting it did not open the picker.")
}
fail("First command was not hittable as Capture Area.")
