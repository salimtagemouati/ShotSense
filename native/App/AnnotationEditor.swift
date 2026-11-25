import SwiftUI
import AppKit

@MainActor final class AnnotationEditorModel: ObservableObject, Identifiable {
    let snapshot:CaptureSnapshot
    @Published var document:AnnotationDocument
    @Published var tool:AnnotationTool = .arrow
    @Published var color:AnnotationColor = .red
    @Published var lineWidth:Double
    @Published var fontSize:Double
    @Published var text=""
    @Published var rendering=false
    @Published var error:String?
    init(snapshot:CaptureSnapshot) {
        self.snapshot=snapshot
        document=AnnotationDocument(imageSize:CGSize(width:snapshot.image.width,height:snapshot.image.height))
        lineWidth=max(3,min(12,Double(snapshot.image.width)/350))
        fontSize=max(18,min(72,Double(snapshot.image.width)/45))
    }
    var hint:String {
        switch tool {
        case .text:return "Type your text, then click on the image to place it."
        case .redact:return "Drag over sensitive content. Solid black pixels are applied last in the exported PNG."
        default:return "Drag on the image to add \(tool == .arrow ? "an arrow" : "a \(tool.title.lowercased())")."
        }
    }
    func mark(start:CGPoint,end:CGPoint) -> AnnotationMark {
        AnnotationMark(tool:tool,start:start,end:end,color:color,lineWidth:lineWidth,text:text,fontSize:fontSize)
    }
    func addAtCenter() {
        let s=document.imageSize
        document.add(mark(start:CGPoint(x:s.width*0.3,y:s.height*0.38),end:CGPoint(x:s.width*0.7,y:s.height*0.62)))
    }
    nonisolated static func flattened(_ source: CaptureSnapshot, state: AnnotationState) throws -> CaptureSnapshot {
        let image = try AnnotationRenderer.render(image: source.image, state: state)
        let name = (source.filename as NSString).deletingPathExtension + "-edited.png"
        return CaptureSnapshot(filename: name, image: image, pngData: try AnnotationRenderer.png(image), sourceURL: source.sourceURL)
    }
    func export(copy:Bool) {
        guard !rendering else {return};rendering=true;error=nil
        let source = snapshot, state = document.state
        Task {
            do {
                let output=try await Task.detached(priority:.userInitiated) {
                    try Self.flattened(source, state: state)
                }.value
                rendering=false
                if copy {QuickActions.shared.copyImage(snapshot:output)} else {QuickActions.shared.saveCopy(snapshot:output)}
            } catch {rendering=false;self.error=error.localizedDescription}
        }
    }
}

struct AnnotationEditor: View {
    @ObservedObject var session: AnnotationEditorModel
    @ViewState private var confirmClose=false
    var body:some View {
        VStack(spacing:0) {
            header
            Divider()
            HStack(spacing:4) {
                ForEach(AnnotationTool.allCases) {tool in
                    Button {session.tool=tool} label: {
                        Label(tool.title,systemImage:tool.symbol).padding(.horizontal,7).padding(.vertical,6)
                    }
                    .buttonStyle(.borderless)
                    .background(session.tool==tool ? Color.accentColor.opacity(0.16) : Color.clear,in:RoundedRectangle(cornerRadius:7))
                    .foregroundStyle(session.tool==tool ? Color.accentColor : Color.primary)
                    .accessibilityAddTraits(session.tool==tool ? .isSelected : [])
                    .help(tool == .redact ? "Cover sensitive content with opaque black pixels" : "Add \(tool.title.lowercased())")
                }
                Spacer(minLength:4)
                Button {session.document.undo()} label:{Image(systemName:"arrow.uturn.backward")}.help("Undo (⌘Z)").accessibilityLabel("Undo annotation").keyboardShortcut("z").disabled(!session.document.canUndo)
                Button {session.document.redo()} label:{Image(systemName:"arrow.uturn.forward")}.help("Redo (⇧⌘Z)").accessibilityLabel("Redo annotation").keyboardShortcut("z",modifiers:[.command,.shift]).disabled(!session.document.canRedo)
            }.padding(.horizontal,16).padding(.vertical,10)
            Divider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:0) {
                    AnnotationCanvas(session:session)
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                        .background(Color(nsColor:.underPageBackgroundColor))
                    Text(session.hint).font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading).padding(14)
                }
                Divider()
                inspector.frame(width:210)
            }
            Divider()
            HStack {
                Text("\(Int(session.document.outputSize.width)) × \(Int(session.document.outputSize.height)) px").monospacedDigit()
                Spacer()
                EditorDragHandle(session:session).frame(width:134,height:28)
                Spacer()
                Text("Original preserved")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal,18).padding(.vertical,11)
        }
        .frame(minWidth:920,idealWidth:1040,minHeight:620,idealHeight:760)
        .interactiveDismissDisabled(session.document.hasEdits || session.rendering)
        .confirmationDialog("Close without saving another copy?",isPresented:$confirmClose,titleVisibility:.visible) {
            Button("Close Editor",role:.destructive) {AppLifecycle.shared.close(session)}
            Button("Keep Editing",role:.cancel) {}
        } message:{Text("The original screenshot is unchanged. Any edits you have not exported will be discarded.")}
        .alert("Export unavailable",isPresented:Binding(get:{session.error != nil},set:{if !$0 {session.error=nil}})) {Button("OK") {session.error=nil}} message:{Text(session.error ?? "")}
    }
    private var header:some View {
        HStack(spacing:12) {
            VStack(alignment:.leading,spacing:3) {
                Text("Edit Screenshot").font(.headline)
                Text(session.snapshot.filename).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength:20)
            if session.rendering {ProgressView().controlSize(.small)}
            Button("Copy Image") {session.export(copy:true)}.disabled(session.rendering)
            Button("Save Copy…") {session.export(copy:false)}.buttonStyle(.borderedProminent).keyboardShortcut("s",modifiers:[.command,.shift]).disabled(session.rendering)
            Button("Done") {if session.document.hasEdits {confirmClose=true} else {AppLifecycle.shared.close(session)}}.keyboardShortcut(.cancelAction).disabled(session.rendering)
        }.padding(18)
    }
    private var inspector:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                VStack(alignment:.leading,spacing:10) {
                    Text(session.tool.title).font(.headline)
                    if session.tool == .redact {
                        Text("Solid black · fully opaque").font(.callout)
                        Text("Review the exported image before sharing. Only the area you mark is covered.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Color",selection:$session.color) {ForEach(AnnotationColor.allCases) {Text($0.rawValue.capitalized).tag($0)}}
                        if session.tool == .text {
                            TextField("Annotation text",text:$session.text,axis:.vertical).lineLimit(2...5)
                                .textFieldStyle(.roundedBorder)
                            Stepper("Size: \(Int(session.fontSize)) px",value:$session.fontSize,in:8...180,step:2).font(.callout)
                        } else if session.tool != .highlight {
                            Stepper("Width: \(Int(session.lineWidth)) px",value:$session.lineWidth,in:1...80,step:1).font(.callout)
                        }
                    }
                    Button("Add at Center") {session.addAtCenter()}
                        .disabled(session.tool == .text && session.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .help("Place the selected annotation using the keyboard")
                }
                Divider()
                VStack(alignment:.leading,spacing:10) {
                    Text("Background").font(.headline)
                    Picker("Style",selection:Binding(get:{session.document.state.background},set:{session.document.background($0)})) {ForEach(AnnotationBackground.allCases) {Text($0.title).tag($0)}}
                    if session.document.state.background != .none {
                        Stepper("Padding: \(Int(session.document.state.padding)) px",value:Binding(get:{Double(session.document.state.padding)},set:{session.document.padding($0)}),in:0...240,step:8).font(.callout)
                        Toggle("Shadow",isOn:Binding(get:{session.document.state.shadow},set:{session.document.shadow($0)}))
                    }
                }
                Divider()
                VStack(alignment:.leading,spacing:10) {
                    Text("Annotations · \(session.document.state.marks.count)").font(.headline)
                    if session.document.state.marks.isEmpty {Text("Choose a tool, then draw on the screenshot.").font(.callout).foregroundStyle(.secondary)}
                    ForEach(Array(session.document.state.marks.enumerated()),id:\.element.id) {index,mark in
                        HStack {
                            Label("\(index+1). \(mark.tool.title)",systemImage:mark.tool.symbol).font(.callout)
                            Spacer()
                            Button {session.document.remove(mark.id)} label:{Image(systemName:"xmark")}.buttonStyle(.borderless).accessibilityLabel("Remove annotation \(index+1), \(mark.tool.title)").help("Remove this annotation")
                        }
                    }
                }
            }.padding(16)
        }
    }
}

private struct AnnotationCanvas:NSViewRepresentable {
    @ObservedObject var session:AnnotationEditorModel
    func makeNSView(context:Context)->AnnotationCanvasView {
        let view=AnnotationCanvasView();view.setAccessibilityElement(true);view.setAccessibilityRole(.image)
        view.setAccessibilityLabel("Screenshot annotation canvas. Draw with the pointer, or use Add at Center to place the selected tool with the keyboard.")
        return view
    }
    func updateNSView(_ view:AnnotationCanvasView,context:Context) {
        view.image=session.snapshot.image;view.state=session.document.state
        view.tool=session.tool;view.color=session.color;view.lineWidth=session.lineWidth;view.fontSize=session.fontSize;view.annotationText=session.text
        view.onCommit={session.document.add($0)};view.needsDisplay=true
    }
}
private final class AnnotationCanvasView:NSView {
    var image:CGImage?
    var state=AnnotationState()
    var tool:AnnotationTool = .arrow
    var color:AnnotationColor = .red
    var lineWidth:CGFloat=4
    var fontSize:CGFloat=28
    var annotationText=""
    var onCommit:((AnnotationMark)->Void)?
    private var draft:AnnotationMark?
    override var isFlipped:Bool {true}
    override var acceptsFirstResponder:Bool {true}
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The editor's own termination guard must receive Quit while its sheet is open.
        window?.preventsApplicationTerminationWhenModal = false
    }
    override func resetCursorRects() {addCursorRect(bounds,cursor:.crosshair)}
    private var imageSize:CGSize {CGSize(width:image?.width ?? 1,height:image?.height ?? 1)}
    private var fit:CGRect {AnnotationGeometry.fit(content:CGSize(width:imageSize.width+state.effectivePadding*2,height:imageSize.height+state.effectivePadding*2),in:bounds.insetBy(dx:24,dy:24))}
    override func draw(_ dirtyRect:NSRect) {
        guard let image,let context=NSGraphicsContext.current?.cgContext,fit.width>0 else {return}
        context.saveGState();defer {context.restoreGState()}
        context.translateBy(x:fit.minX,y:fit.minY)
        let scale=fit.width/(imageSize.width+state.effectivePadding*2);context.scaleBy(x:scale,y:scale)
        var drawing=state;if let draft {drawing.marks.append(draft)}
        AnnotationRenderer.draw(image:image,state:drawing,in:context)
    }
    override func mouseDown(with event:NSEvent) {
        window?.makeFirstResponder(self)
        draft = nil
        let location=convert(event.locationInWindow,from:nil)
        guard let start=AnnotationGeometry.sourcePoint(location,fit:fit,imageSize:imageSize,padding:state.effectivePadding) else {return}
        draft=AnnotationMark(tool:tool,start:start,end:start,color:color,lineWidth:lineWidth,text:annotationText,fontSize:fontSize);needsDisplay=true
    }
    override func mouseDragged(with event:NSEvent) {
        draft = mark(at: event)
        needsDisplay = true
    }
    override func mouseUp(with event:NSEvent) {
        let completed = mark(at: event)
        draft = nil
        needsDisplay = true
        if let completed { onCommit?(completed) }
    }
    private func mark(at event: NSEvent) -> AnnotationMark? {
        guard let draft else { return nil }
        return AnnotationGeometry.markAtPointer(draft, location: convert(event.locationInWindow, from: nil),
                                                fit: fit, imageSize: imageSize, padding: state.effectivePadding)
    }
    override func keyDown(with event:NSEvent) {
        if event.keyCode==53 {draft=nil;needsDisplay=true} else {super.keyDown(with:event)}
    }
}

/// The same immutable, fully composited PNG backs both pasteboard representations.
private struct EditorDragHandle: NSViewRepresentable {
    let session: AnnotationEditorModel
    func makeNSView(context: Context) -> DragHandleView { DragHandleView() }
    func updateNSView(_ view: DragHandleView, context: Context) { view.session = session }
}

private final class DragHandleView: NSView, NSDraggingSource {
    weak var session: AnnotationEditorModel?
    private var origin: NSPoint?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = "Drag the edited PNG into another app or folder"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Drag edited PNG")
        setAccessibilityHelp("Drag to export the edited image, or press to save a copy.")
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx:1,dy:1), xRadius:7,yRadius:7)
        pill.fill()
        NSColor.separatorColor.setStroke()
        pill.stroke()
        let title = NSAttributedString(string:"⠿  Drag edited PNG", attributes:[.font:NSFont.systemFont(ofSize:12, weight:.medium),.foregroundColor:NSColor.labelColor])
        let size = title.size()
        title.draw(at: NSPoint(x:(bounds.width-size.width)/2,y:(bounds.height-size.height)/2))
    }
    override func accessibilityPerformPress() -> Bool {
        guard let session else { return false }
        session.export(copy:false)
        return true
    }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.openHand) }
    override func mouseDown(with event:NSEvent) { origin = event.locationInWindow }
    override func mouseUp(with event:NSEvent) { origin = nil }
    override func mouseDragged(with event:NSEvent) {
        guard let origin, let session, hypot(event.locationInWindow.x-origin.x,event.locationInWindow.y-origin.y) >= 3 else { return }
        self.origin = nil
        do {
            let result = try AnnotationEditorModel.flattened(session.snapshot, state:session.document.state)
            let item = NSDraggingItem(pasteboardWriter:CaptureOverlayDrag.writer(for:result))
            let scale = 100 / CGFloat(max(result.image.width,result.image.height))
            let size = NSSize(width:CGFloat(result.image.width)*scale,height:CGFloat(result.image.height)*scale)
            item.setDraggingFrame(NSRect(origin:.zero,size:size),contents:NSImage(cgImage:result.image,size:size))
            beginDraggingSession(with:[item],event:event,source:self)
        } catch { session.error = error.localizedDescription }
    }
    func draggingSession(_ session:NSDraggingSession, sourceOperationMaskFor context:NSDraggingContext) -> NSDragOperation { .copy }
}
