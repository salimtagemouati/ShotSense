import AppKit
import ScreenCaptureKit

// Same minimal model surface as NativeCaptureHarness.
struct Capture {
    let filename, current_path, identity, signature: String
    let available: Bool
    var file_revision: String?
    var root_identity: String?
    var root_path: String?
}
struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

#if SELECTOR_TIMING
@main struct SelectorTiming {
    @MainActor static func main() {
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: CGRect(x: 80,y: 100,width: 620,height: 360),styleMask: [.borderless],
                            backing: .buffered,defer: false)
        let view = CaptureSelectionView(frame: CGRect(origin: .zero,size: panel.frame.size), displayID: 1,
                                        mode: .area, confirmation: nil)
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        var samples = [Double]()
        for i in 0..<100 {
            let start = ProcessInfo.processInfo.systemUptime
            view.updatePointer(CGPoint(x: 150 + i,y: 120 + i))
            view.cacheDisplay(in: view.bounds,to: bitmap)
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            if i >= 4 { samples.append(1000*elapsed) }
        }
        panel.close()
        samples.sort()
        print(String(format: "Pointer update + 620×360 AppKit raster, n=96, median %.4f ms, p95 %.4f ms",
                     (samples[47]+samples[48])/2, samples[90]))
    }
}
#else
@main struct NativeSelectorHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try geometry()
                try minimalSelector()
                try await interaction()
                if CommandLine.arguments.contains("--live") { try await liveFreeze() }
                exit(0)
            } catch {
                print("FAIL", error.localizedDescription)
                exit(1)
            }
        }
        app.run()
    }

    /// With "Show crosshair" off, an idle area selector draws neither guide lines nor the hint label.
    @MainActor static func minimalSelector() throws {
        let key = CapturePreferences.crosshairKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        func render(crosshair: Bool) -> NSBitmapImageRep {
            UserDefaults.standard.set(crosshair, forKey: key)
            let view = CaptureSelectionView(frame: CGRect(x: 0, y: 0, width: 620, height: 360), displayID: 1,
                                            mode: .area, confirmation: nil)
            view.updatePointer(CGPoint(x: 200, y: 180))
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap
        }
        func rgba(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
            // Bitmap rows run top-down; view coordinates run bottom-up.
            let point = bitmap.colorAt(x: x * bitmap.pixelsWide / 620, y: (360 - y) * bitmap.pixelsHigh / 360)!
            return [point.redComponent, point.greenComponent, point.blueComponent, point.alphaComponent].map { Int($0 * 255) }
        }
        let full = render(crosshair: true), minimal = render(crosshair: false)
        let background = rgba(minimal, 600, 20)
        let guide = (200, 20), label = (240, 150)
        guard rgba(full, guide.0, guide.1) != background, rgba(full, label.0, label.1) != background else {
            throw BridgeError(message: "The default selector should draw guide lines and the capture hint.")
        }
        guard rgba(minimal, guide.0, guide.1) == background, rgba(minimal, label.0, label.1) == background,
              rgba(minimal, 20, 180) == background else {
            throw BridgeError(message: "Show crosshair off still drew guide lines or the hint label.")
        }
        print("PASS minimal selector: crosshair off hides guide lines and the idle hint")
    }

    static func geometry() throws {
        for scale: CGFloat in [1,2] {
            let g = SelectionGeometry(size: CGSize(width: 1280,height: 800), scale: scale)
            let anchor = CGPoint(x: 600.5,y: 410.5)
            let moved = g.drag(from: anchor,to: CGPoint(x: -5000,y: 7500),ratio: 16/9)
            precondition(CGRect(origin: .zero,size: g.size).contains(moved))
            precondition(abs(moved.width/moved.height - 16/9) < 0.01)
            let sized = g.resize(moved, width: 333,height: 99,ratio: nil,fromWidth: true)
            precondition(sized.width*scale == 333 && sized.height*scale == 99)
            let edge = g.place(sized.offsetBy(dx: 4000,dy: 4000))
            precondition(edge.maxX == g.size.width && edge.maxY == g.size.height)
            let portrait = g.resize(edge,width: Int.max,height: 7,ratio: 9/16,fromWidth: true)
            precondition(portrait.height == g.size.height && portrait.width == 450)
        }
        print("PASS 1×/2× pixel dimensions, constrained ratio and edge relocation")
    }

    @MainActor static func key(_ code: UInt16, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                         isARepeat: false, keyCode: code)!
    }

    @MainActor static func children<T: NSView>(_ view: NSView, of: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { children($0,of: of) }
    }

    @MainActor static func interaction() async throws {
        let panel = NSPanel(contentRect: CGRect(x: 0,y: 0,width: 620,height: 360),styleMask: [.borderless],
                            backing: .buffered,defer: false)
        panel.isReleasedWhenClosed = false
        let view = CaptureSelectionView(frame: CGRect(origin: .zero,size: panel.frame.size), displayID: 3,
                                        mode: .area, confirmation: "Capture", allInOne: true)
        panel.contentView = view
        panel.displayIfNeeded()
        view.restore(CGRect(x: 80,y: 48,width: 220,height: 130))
        let bar = children(view,of: CaptureReviewBar.self)[0]
        let picker = children(bar,of: NSPopUpButton.self).first { $0.numberOfItems == 6 && $0.itemTitles.contains("Screenshot") }!
        var chosen = CaptureWorkflowAction.screenshot
        var last = CGRect.zero
        view.setAction = { chosen = $0 }
        view.complete = { if case .area(_,let rect) = $0 { last = rect } }
        for (i,action) in CaptureWorkflowAction.allCases.enumerated() {
            picker.selectItem(at: i)
            view.keyDown(with: key(36,in: panel))
            precondition(chosen == action)
        }
        let scale = panel.backingScaleFactor
        let original = last
        view.keyDown(with: key(124,in: panel))
        view.keyDown(with: key(36,in: panel))
        precondition(last.minX == original.minX + 1/scale)
        let width = children(bar,of: NSTextField.self).first { $0.accessibilityLabel() == "Width in pixels" }!
        width.stringValue = "333"
        bar.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification,object: width))
        view.keyDown(with: key(36,in: panel))
        precondition(last.width * scale == 333)
        var cancelled = false
        view.cancel = { cancelled = true }
        view.keyDown(with: key(53,in: panel))
        precondition(cancelled)
        panel.close()
        print("PASS native toolbar, six actions, exact edited width, keyboard nudge, Return and Escape")
    }

    static func rgb(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0,count: image.width*image.height*4)
        pixels.withUnsafeMutableBytes { data in
            let ctx = CGContext(data: data.baseAddress, width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: image.width*4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image,in: CGRect(x: 0,y: 0,width: image.width,height: image.height))
        }
        return pixels
    }

    @MainActor static func liveFreeze() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw BridgeError(message: "Live QA identity lacks Screen Recording access.")
        }
        guard let screen = NSScreen.main, let id = screen.shotDisplayID else { throw BridgeError(message: "Display unavailable") }
        let window = NSWindow(contentRect: screen.frame,styleMask: [.borderless],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue-1)
        window.backgroundColor = NSColor(srgbRed: 0.72,green: 0.25,blue: 0.12,alpha: 1)
        // An asymmetric synthetic marker catches mirrored or shifted crops.
        let marker = NSView(frame: CGRect(x: screen.frame.width/2-115,y: screen.frame.height/2-32,width: 31,height: 48))
        marker.wantsLayer = true
        marker.layer?.backgroundColor = NSColor(srgbRed: 0.2,green: 0.8,blue: 0.6,alpha: 1).cgColor
        window.contentView?.addSubview(marker)
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let defaults = UserDefaults.standard
        // Ephemeral process registration avoids writing any persistent QA preferences.
        defaults.register(defaults: [CapturePreferences.freezeKey:true,CapturePreferences.persistAreaKey:false])
        let engine = NativeCaptureEngine()
        let task = Task { try await engine.chooseWorkflow() }
        defer { task.cancel(); engine.cancel() }
        var view: CaptureSelectionView?
        for _ in 0..<100 {
            view = NSApp.windows.compactMap { $0.contentView as? CaptureSelectionView }.first { $0.displayID == id && $0.window?.isVisible == true }
            if view != nil { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        guard let view, let selector = view.window else { throw BridgeError(message: "Frozen selector did not appear") }
        let area = CGRect(x: view.bounds.midX-140,y: view.bounds.midY-66,width: 280,height: 132)
        view.restore(area)
        view.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        if let index = CommandLine.arguments.firstIndex(of: "--screenshot") {
            let bar = children(view,of: CaptureReviewBar.self)[0]
            let region = bar.frame.union(CGRect(x: area.minX,y: view.bounds.height-area.maxY,width: area.width,height: area.height)).insetBy(dx: -20,dy: -16)
            let bitmap = view.bitmapImageRepForCachingDisplay(in: region)!
            view.cacheDisplay(in: region,to: bitmap)
            try bitmap.representation(using: .png,properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[index+1]))
        }
        let original = try await FrozenDisplayFrame.readScreens()[id]!
        let expected = try original.crop(area)
        let samplePoint = CGPoint(x: area.minX+14,y: view.bounds.height-area.midY)
        let lens = MagnifierRegion(point: samplePoint,displaySize: view.bounds.size,scale: original.scale)
        let lensPixels = rgb(try original.crop(lens.source))
        let x = Int((samplePoint.x-area.minX)*original.scale)
        let y = Int((view.bounds.height-samplePoint.y-area.minY)*original.scale)
        let lensOffset = 4 * (Int(lens.focusPixel.y) * Int(lens.dimensions.width) + Int(lens.focusPixel.x))
        let areaOffset = 4 * (y*expected.width+x)
        precondition(lensPixels[lensOffset..<lensOffset+4].elementsEqual(rgb(expected)[areaOffset..<areaOffset+4]))
        window.backgroundColor = NSColor(srgbRed: 0.12,green: 0.25,blue: 0.72,alpha: 1)
        window.display()
        try await Task.sleep(for: .milliseconds(100))
        let changed = try await FrozenDisplayFrame.readScreens()[id]!.detachedCrop(area)
        guard rgb(expected) != rgb(changed) else { throw BridgeError(message: "Synthetic window did not change pixels") }
        view.setMode(.area)
        view.updatePointer(samplePoint)
        guard let observedLens = view.magnifier, rgb(observedLens.image) == lensPixels,
              observedLens.focusPixel == lens.focusPixel else { throw BridgeError(message: "Lens diverged from the frozen pixels.") }
        view.restore(area)
        view.keyDown(with: key(36,in: selector))
        guard case .screenshot(let frame) = try await task.value else { throw BridgeError(message: "Still image expected") }
        guard rgb(expected) == rgb(frame.image) else { throw BridgeError(message: "Frozen pixels diverged after window changed") }
        precondition(!selector.isVisible)
        print("PASS live changing synthetic window: exact RGB match for all",frame.image.width*frame.image.height,"pixels")
    }
}
#endif
