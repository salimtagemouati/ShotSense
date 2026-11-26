import AppKit
import ScreenCaptureKit

// A local WindowServer integration test. Events go directly to our own selector view.
@MainActor final class Evidence {
    let out: URL
    let screen: NSScreen
    let board: NSWindow
    let engine = NativeCaptureEngine()
    var samples: [[String:Any]] = []
    init() throws {
        out = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        guard let display = NSScreen.screens.first, display.frame.contains(NSEvent.mouseLocation) else {
            throw BridgeError(message:"Place the pointer on the primary display for this fixture.")
        }
        screen = display
        board = NSWindow(contentRect:display.frame,styleMask:.borderless,backing:.buffered,defer:false)
        board.isReleasedWhenClosed = false
        board.animationBehavior = .none
        board.title = "ShotSense Capture Fixture"
        board.isOpaque = true
        board.backgroundColor = NSColor(srgbRed:0.08,green:0.25,blue:0.46,alpha:1)
        board.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        board.setFrame(display.frame,display:true)
        let fixture = NSImageView(frame:board.contentView!.bounds.insetBy(dx:100,dy:70))
        fixture.image = NSImage(contentsOfFile:CommandLine.arguments[2])
        fixture.autoresizingMask = [.width,.height]
        fixture.imageScaling = .scaleProportionallyUpOrDown
        board.contentView!.addSubview(fixture)
    }
    func sleep(_ ms:Int) async throws { try await Task.sleep(for:.milliseconds(ms)) }
    func saveView(_ view:NSView, _ name:String) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { throw BridgeError(message:"View bitmap unavailable") }
        view.cacheDisplay(in:view.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(name+".png"))
    }
    func frontFixture(at p:CGPoint? = nil) throws {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as! [[String:Any]]
        for w in list {
            if w["kCGWindowNumber"] as? Int == board.windowNumber { return }
            let rect = CGRect(dictionaryRepresentation:w["kCGWindowBounds"] as! CFDictionary)!
            guard rect.intersects(CGDisplayBounds(screen.shotDisplayID!)), (w["kCGWindowAlpha"] as? Double ?? 1)>0,
                  p.map({rect.contains($0)}) ?? true else { continue }
            if p != nil && w["kCGWindowLayer"] as? Int != 0 { continue } // Window selection considers only layer-zero candidates.
            if w["kCGWindowOwnerPID"] as? Int32 == getpid() { continue }
            // macOS places its privacy indicator above even the maximum application window level.
            let owner = w["kCGWindowOwnerName"] as? String ?? ""
            if owner == "Window Server", (w["kCGWindowLayer"] as? Int ?? 0)>1_000_000, rect.width<=64, rect.height<=64 { continue } // Hardware cursor, omitted by capture.
            if ["Window Server","Control Center","SystemUIServer"].contains(owner),
               (w["kCGWindowLayer"] as? Int ?? 0) > 1_000_000, rect.width <= 36, rect.height <= 36,
               rect.maxX >= screen.frame.maxX-5, rect.minY < 8 { continue }
            throw BridgeError(message:"The synthetic capture surface is occluded by layer \(w["kCGWindowLayer"] ?? "?") at \(rect). Capture skipped.")
        }
        throw BridgeError(message:"Could not locate synthetic window.")
    }
    func ensureFixture(at point:CGPoint?) async throws {
        for _ in 0..<20 {
            if (try? frontFixture(at:point)) != nil { return }
            board.orderFrontRegardless()
            try await sleep(80)
        }
        try frontFixture(at:point)
    }
    func localMouse(_ view:NSView,_ type:NSEvent.EventType,_ point:CGPoint) {
        let e = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
            windowNumber:view.window!.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        switch type { case .leftMouseDown:view.mouseDown(with:e)
        case .leftMouseDragged:view.mouseDragged(with:e)
        default:view.mouseUp(with:e) }
    }
    func runCapture(_ mode:NativeCaptureMode, delay:Int=0, savePicker:Bool=false) async throws -> NativeCaptureFrame {
        board.level = mode == .window ? .normal : mode == .fullscreen ? NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.maximumWindow))) : NSWindow.Level(rawValue:NSWindow.Level.screenSaver.rawValue-1)
        board.setFrame(mode == .window ? screen.frame.insetBy(dx:120,dy:80) : screen.frame,display:true)
        board.orderFrontRegardless()
        board.display()
        try await sleep(100)
        let q = CGPoint(x:screen.frame.midX,y:screen.frame.midY)
        try await ensureFixture(at:mode == .window ? q : nil)
        CaptureOverlay.shared.suspendForCapture()
        let job = Task { try await engine.capture(mode,delay:delay) }
        if mode != .fullscreen {
            var picker:NSWindow?
            for _ in 0..<(40+delay*20) {
                picker = NSApp.windows.first{$0.isVisible && $0.title == (mode == .window ? "Select a window" : "Select an area")}
                if picker != nil { break }
                try await sleep(50)
            }
            guard let view = picker?.contentView else { engine.cancel(); return try await job.value }
            let a = mode == .window ? q : CGPoint(x:220,y:180)
            let b = mode == .window ? q : CGPoint(x:620,y:420)
            if mode == .window { board.orderFrontRegardless(); try await sleep(100) }
            try await ensureFixture(at:mode == .window ? q : nil)
            localMouse(view,.leftMouseDown,a)
            localMouse(view,.leftMouseDragged,b)
            if savePicker {
                view.display()
                try saveView(view,"area-picker-layer")
            }
            localMouse(view,.leftMouseUp,b)
        }
        let frame = try await job.value
        if mode == .window && frame.sourceApp != ProcessInfo.processInfo.processName && frame.sourceApp != Bundle.main.object(forInfoDictionaryKey:"CFBundleName") as? String {
            throw BridgeError(message:"Unexpected ownership of test window: \(frame.sourceApp ?? "unknown")")
        }
        return frame
    }
    func workflow() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw BridgeError(message:"Capture permission unavailable") }
        let model = LibraryModel()
        let workspace = CaptureWorkspace.shared
        workspace.startCaptureServices(model: model)
        defer {workspace.stop();board.orderOut(nil)}
        board.setFrame(screen.frame.insetBy(dx:140,dy:100),display:true)
        board.level = .normal
        board.orderFrontRegardless()
        let center = CGPoint(x:screen.frame.midX,y:screen.frame.midY)
        try await ensureFixture(at:center)
        workspace.capture(.window)
        var view:NSView?
        for _ in 0..<50 {
            view = NSApp.windows.first{$0.title=="Select a window" && $0.isVisible}?.contentView
            if view != nil {break}
            try await sleep(60)
        }
        guard let view else {throw BridgeError(message:"Workspace window picker missing")}
        try await ensureFixture(at:center)
        localMouse(view,.leftMouseDown,center)
        localMouse(view,.leftMouseUp,center)
        for _ in 0..<50 {
            if NSApp.windows.contains(where:{$0.isVisible && $0.title=="Quick Access Preview"}) {break}
            try await sleep(40)
        }
        guard CaptureOverlay.shared.canRestore else {throw BridgeError(message:"Workspace preview missing")}
        board.orderOut(nil)
        for _ in 0..<75 {
            await model.refresh()
            if model.total == 1, let item=model.items.first,item.state=="done" {
                model.query = "Screenshot retrieval study"
                await model.refresh()
                guard model.items.first?.id == item.id else {throw BridgeError(message:"OCR search missed captured fixture")}
                print("PASS capture command → visible preview → watcher → single organized, OCR-searchable library row")
                return
            }
            try await sleep(500)
        }
        throw BridgeError(message:"Timed out waiting for the organized workspace row")
    }
    func run() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw BridgeError(message:"Screen capture permission unavailable to test executable") }
        defer {board.orderOut(nil)}
        let overlay = CaptureOverlay.shared
        for i in 0..<12 {
            let mode:NativeCaptureMode = [.area,.fullscreen,.window][i%3]
            let delay = [8:3,9:5,10:10][i] ?? 0
            let frame = try await runCapture(mode,delay:delay,savePicker:i==0)
            let snapshot = try await frame.snapshot()
            overlay.show(snapshot:snapshot,on:screen,capturedAtUptime:frame.selectionCompletedAt) { _ in }
            let ms = overlay.lastPresentationMilliseconds!
            samples.append(["mode":mode.rawValue,"timer":delay,"width":frame.image.width,"height":frame.image.height,
                            "selectionToDisplayMS":ms,"frameToDisplayMS":ms-(frame.completedAt-frame.selectionCompletedAt)*1000])
            try JSONSerialization.data(withJSONObject:samples,options:[.prettyPrinted,.sortedKeys]).write(to:out.appendingPathComponent("latency.json"))
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow,CGWindowID(board.windowNumber)) as! [[String:Any]]
            let serverFrame = CGRect(dictionaryRepresentation:info[0]["kCGWindowBounds"] as! CFDictionary)!
            if mode == .window {print("AppKit frame",board.frame,"WindowServer",serverFrame,"output",frame.image.width,frame.image.height)}
            var expected = mode == .area ? CGSize(width:400,height:240) : screen.frame.size
            if mode == .window {
                let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                guard let window = content.windows.first(where: { $0.windowID == CGWindowID(board.windowNumber) }),
                      abs(window.frame.width-board.frame.width) <= 2, abs(window.frame.height-board.frame.height) <= 2
                  else { throw BridgeError(message:"ScreenCaptureKit selected the wrong fixture window") }
                expected = window.frame.size
            }
            // AppKit's key-window outline animates as the nonactivating picker dismisses.
            // WindowServer can include one extra point at each edge during that transition.
            let tolerance = mode == .window ? Int(2 * screen.backingScaleFactor) : 0
            guard abs(frame.image.width - Int(expected.width * screen.backingScaleFactor)) <= tolerance,
                  abs(frame.image.height - Int(expected.height * screen.backingScaleFactor)) <= tolerance else {
                throw BridgeError(message:"Expected \(expected) at \(screen.backingScaleFactor)x; received \(frame.image.width)×\(frame.image.height)")
            }
            let rep = NSBitmapImageRep(cgImage:frame.image)
            let center = rep.colorAt(x:frame.image.width/2,y:frame.image.height/2)!.usingColorSpace(.sRGB)!
            guard center.redComponent > 0.85 && center.greenComponent > 0.85 && center.blueComponent > 0.85 else {
                throw BridgeError(message:"Missing white test image at capture center")
            }
            if mode != .area {
                let edge = rep.colorAt(x:frame.image.width/20,y:frame.image.height/2)!.usingColorSpace(.sRGB)!
                guard edge.blueComponent > edge.redComponent+0.20 else { throw BridgeError(message:"Missing blue fixture background") }
            }
            if i == 1 {
                board.orderOut(nil)
                let panel = NSApp.windows.first{$0.title=="Quick Access Preview"}!
                try saveView(panel.contentView!,"preview-idle")
                for appearance in ["light","dark"] {
                    UserDefaults.standard.set(appearance,forKey:AppAppearance.key)
                    overlay.restore()
                    try await sleep(80)
                    try saveView(panel.contentView!,"preview-"+appearance)
                }
                QuickActions.shared.pin(snapshot:snapshot)
                guard let pin = NSApp.windows.first(where:{$0.isVisible && $0.title==snapshot.filename}) else {throw BridgeError(message:"Pin unavailable")}
                let newSize = NSSize(width:540,height:330)
                pin.setContentSize(newSize)
                guard pin.contentView?.bounds.size == newSize else {throw BridgeError(message:"Pin did not resize")}
                pin.close()
            }
        }
        let task = Task { try await engine.capture(.area,delay:10) }
        try await sleep(300)
        guard let view = NSApp.windows.first(where:{$0.isVisible && $0.title=="Capture countdown"})?.contentView else { throw BridgeError(message:"Countdown unavailable") }
        try saveView(view,"countdown")
        view.cancelOperation(nil)
        do { _ = try await task.value;throw BridgeError(message:"Countdown ignored Escape command") } catch is CancellationError {}
        print("PASS real ScreenCaptureKit area, window, fullscreen, 3/5/10-second timers, countdown cancellation, native preview presentation and pin resizing")
    }
}

@main struct CapturePresentationHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { let evidence = try Evidence(); if CommandLine.arguments.contains("--workflow") {try await evidence.workflow()} else {try await evidence.run()}; exit(0)}
            catch {fputs("BLOCKED: "+error.localizedDescription+"\n",stderr);exit(1)}
        }
        app.run()
    }
}
