import SwiftUI
import AppKit

enum AnnotationMode: Equatable {
    case select, crop, draw(AnnotationTool)
}

@MainActor final class AnnotationEditorModel: ObservableObject, Identifiable {
    let snapshot:CaptureSnapshot
    @Published var document:AnnotationDocument
    @Published private(set) var mode: AnnotationMode = .draw(.arrow)
    @Published private(set) var selectedID: UUID?
    @Published var arrowStyle: ArrowStyle = .open
    @Published var bend: CGFloat = 0
    @Published var filled = false
    @Published var cropRatio: AnnotationCropRatio = .free
    @Published var color:AnnotationColor = .red
    @Published var lineWidth:Double
    @Published var fontSize:Double
    @Published var stepSize: Double
    @Published var text=""
    @Published var rendering=false
    @Published var error:String?
    init(snapshot:CaptureSnapshot) {
        self.snapshot=snapshot
        document=AnnotationDocument(imageSize:CGSize(width:snapshot.image.width,height:snapshot.image.height))
        lineWidth=max(3,min(12,Double(snapshot.image.width)/350))
        let defaultTextSize = max(18, min(72, Double(snapshot.image.width) / 45))
        fontSize = defaultTextSize
        stepSize = max(24, defaultTextSize)
    }
    var selectedMark: AnnotationMark? {
        document.state.marks.first { $0.id == selectedID }
    }

    var hint: String {
        switch mode {
        case .select:
            return selectedMark == nil ? "Click an annotation to select it." : "Drag to move · Handles resize · Arrow keys nudge · Delete removes"
        case .crop: return "Drag to keep a region. Use Undo or Reset Crop to bring back the rest."
        case .draw(.text): return "Enter text in the inspector, then click to place it."
        case .draw(.step): return "Click to place step \(document.nextStep)."
        case .draw(.pen): return "Draw a freehand stroke."
        case .draw(.blur), .draw(.pixelate): return "Drag to obscure an area visually. Use Redact for sensitive content."
        case .draw(.spotlight): return "Drag around the area to keep bright."
        case .draw(.redact): return "Drag over sensitive content to cover it with solid black pixels."
        case .draw(let tool): return "Drag on the image to add \(tool == .arrow ? "an arrow" : "a \(tool.title.lowercased())")."
        }
    }

    func use(_ mode: AnnotationMode) {
        self.mode = mode
        if mode != .select { selectedID = nil }
    }

    func select(_ id: UUID?) {
        mode = .select
        selectedID = id
    }

    func mark(_ tool: AnnotationTool, start: CGPoint, end: CGPoint) -> AnnotationMark {
        var mark = AnnotationMark(tool: tool, start: start, end: end, color: color, lineWidth: lineWidth,
                       text: text, fontSize: tool == .step ? stepSize : fontSize, stepNumber: document.nextStep)
        mark.arrowStyle = arrowStyle
        mark.bend = bend
        mark.filled = tool.isShape && filled
        return mark
    }

    func addAtCenter(_ tool: AnnotationTool) {
        let box = document.imageBounds
        let start = CGPoint(x: box.minX + box.width * 0.3, y: box.minY + box.height * 0.38)
        let end = CGPoint(x: box.minX + box.width * 0.7, y: box.minY + box.height * 0.62)
        let center = CGPoint(x: box.midX, y: box.midY)
        document.add(mark(tool, start: tool.isPlaced ? center : start, end: tool.isPlaced ? center : end))
    }

    func deleteSelection() {
        guard let selectedMark else { return }
        document.remove(selectedMark.id)
        selectedID = nil
    }

    func editSelection(_ edit: (inout AnnotationMark) -> Void) {
        guard var mark = selectedMark else { return }
        edit(&mark)
        document.replace(mark)
    }

    func moveSelection(dx: CGFloat, dy: CGFloat) {
        guard let mark = selectedMark else { return }
        let inverse = document.state.orientation.transform(for: document.state.canvasSize(for: document.imageSize)).inverted()
        let delta = CGSize(width: dx * inverse.a + dy * inverse.c, height: dx * inverse.b + dy * inverse.d)
        document.replace(AnnotationGeometry.move(mark, by: delta, in: document.imageSize))
    }

    func undo() { document.undo() }
    func redo() { document.redo() }

    func exportRevision() -> AnnotationRevision { AnnotationRevision(snapshot, state: document.state) }

    nonisolated static func flattened(_ source: CaptureSnapshot, state: AnnotationState) throws -> CaptureSnapshot {
        try AnnotationRevision(source, state: state).render()
    }

    func export(copy: Bool) {
        guard !rendering else { return }
        rendering = true
        error = nil
        let job = AnnotationExportJob(exportRevision())
        Task {
            defer { rendering = false }
            do {
                let output = try await job.value()
                if copy { QuickActions.shared.copyImage(snapshot: output) }
                else { QuickActions.shared.saveCopy(snapshot: output) }
            } catch is CancellationError {
                // A cancelled render never reaches the pasteboard or a save panel.
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct AnnotationEditor: View {
    @ObservedObject var session: AnnotationEditorModel
    @ViewState private var confirmClose=false
    @ViewState private var sampler = NSColorSampler()
    var body:some View {
        VStack(spacing:0) {
            header
            Divider()
            toolbar
            Divider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:0) {
                    AnnotationCanvas(session:session)
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                        .background(Color(nsColor:.underPageBackgroundColor))
                    Text(session.hint).font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal, 16).padding(.vertical, 9)
                }
                Divider()
                inspector.frame(width:218)
            }
            Divider()
            HStack {
                let size = session.document.outputSize
                Text("\(Int(size.width).formatted(.number.grouping(.never))) × \(Int(size.height).formatted(.number.grouping(.never))) px")
                    .monospacedDigit()
                    .accessibilityIdentifier("editor.outputSize")
                Spacer()
                EditorDragHandle(session:session).frame(width:134,height:28)
                Spacer()
                Text(session.document.state.crop == nil ? "Original preserved" : "Crop active")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal,18).padding(.vertical,11)
        }
        .frame(minWidth:840,idealWidth:1040,minHeight:580,idealHeight:740)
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
            Button("Done") {if session.document.hasEdits {confirmClose=true} else {AppLifecycle.shared.close(session)}}.disabled(session.rendering)
        }.padding(18)
    }
    private var toolbar: some View {
        HStack(spacing: 5) {
            toolButton("Select", symbol: "cursorarrow", mode: .select, key: "V", showTitle: true)
            toolButton("Crop", symbol: "crop", mode: .crop, key: "C", showTitle: true)
            Divider().frame(height: 19).padding(.horizontal, 3)
            ForEach(AnnotationTool.allCases) { tool in
                toolButton(tool.title, symbol: tool.symbol, mode: .draw(tool), key: tool.shortcut)
            }
            Spacer(minLength: 8)
            Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("Undo (⌘Z)").accessibilityLabel("Undo edit")
                .keyboardShortcut("z").disabled(!session.document.canUndo)
            Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .help("Redo (⇧⌘Z)").accessibilityLabel("Redo edit")
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!session.document.canRedo)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func toolButton(_ title: String, symbol: String, mode: AnnotationMode, key: String,
                            showTitle: Bool = false) -> some View {
        let selected = session.mode == mode
        return Button { session.use(mode) } label: {
            Label(title, systemImage: symbol)
                .labelStyle(showTitle ? EditorToolLabel.withText : EditorToolLabel.icon)
                .font(.system(size: 13, weight: .medium))
                .frame(minWidth: 30, minHeight: 28)
                .padding(.horizontal, showTitle ? 7 : 2)
                .contentShape(Rectangle())
                .background(selected ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    if selected { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor.opacity(0.55)) }
                }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(title) (\(key) when the canvas is focused)")
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                toolInspector
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Background").font(.headline)
                    Picker("Style", selection: Binding(get: { session.document.state.background },
                                                       set: { session.document.background($0) })) {
                        ForEach(AnnotationBackground.allCases) { Text($0.title).tag($0) }
                    }
                    if session.document.state.background != .none {
                        Stepper("Padding: \(Int(session.document.state.padding)) px",
                                value: Binding(get: { session.document.state.padding }, set: { session.document.padding($0) }),
                                in: 0...240, step: 8)
                        Toggle("Shadow", isOn: Binding(get: { session.document.state.shadow }, set: { session.document.shadow($0) }))
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Transform").font(.headline)
                    HStack {
                        Button { session.document.update { $0.orientation.rotateRight() } } label: { Image(systemName: "rotate.right") }
                            .help("Rotate clockwise").accessibilityLabel("Rotate clockwise")
                        Button { session.document.update { $0.orientation.flipHorizontal() } } label: { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                            .help("Flip horizontally").accessibilityLabel("Flip horizontally")
                        Button { session.document.update { $0.orientation.flipVertical() } } label: { Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down") }
                            .help("Flip vertically").accessibilityLabel("Flip vertically")
                    }
                    Picker("Export size", selection: Binding(get: { session.document.state.exportScale },
                        set: { value in session.document.update { $0.exportScale = value } })) {
                        ForEach([CGFloat(0.25), 0.5, 0.75, 1, 1.5, 2], id: \.self) { scale in
                            Text("\(Int(scale * 100))%").tag(scale)
                        }
                    }
                }
                Divider()
                Text("Annotations").font(.headline)
                if session.document.state.marks.isEmpty {
                    Text("New marks appear here.").foregroundStyle(.secondary)
                } else {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(session.document.state.marks.enumerated()), id: \.element.id) { index, mark in
                            let selected = session.selectedID == mark.id
                            Button { session.select(mark.id) } label: {
                                Label(mark.tool == .step ? "Step \(mark.stepNumber)" : "\(index + 1). \(mark.tool.title)",
                                      systemImage: mark.tool.symbol)
                                    .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                                    .padding(.horizontal, 5)
                                    .background(selected ? Color.accentColor.opacity(0.18) : .clear,
                                                in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("editor.annotation.\(index + 1)")
                        }
                    }
                }
            }
            .font(.callout)
            .padding(15)
        }
        .background(.background)
    }

    @ViewBuilder private var toolInspector: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch session.mode {
            case .select:
                if let mark = session.selectedMark {
                    Text(mark.tool == .step ? "Step \(mark.stepNumber)" : mark.tool.title).font(.headline)
                    selectedProperties(mark)
                    Button("Delete Annotation", role: .destructive) { session.deleteSelection() }
                } else {
                    Text("Selection").font(.headline)
                    Text("Select a mark on the image or in the list.").foregroundStyle(.secondary)
                }
            case .crop:
                Text("Crop").font(.headline)
                Text("Keeps a region of the image and its annotations.").foregroundStyle(.secondary)
                Picker("Aspect ratio", selection: $session.cropRatio) {
                    ForEach(AnnotationCropRatio.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Button("Reset Crop") { session.document.resetCrop() }.disabled(session.document.state.crop == nil)
            case .draw(let tool):
                Text(tool == .step ? "Step \(session.document.nextStep)" : tool.title).font(.headline)
                if tool.isEffect {
                    Stepper("Strength: \(Int(session.lineWidth)) px", value: $session.lineWidth, in: 1...80)
                } else if tool == .spotlight {
                    Text("Dims the image outside the selected regions.")
                } else if tool == .redact {
                    Text("Solid black · fully opaque")
                } else {
                    colorPicker($session.color)
                    if tool.isShape { Toggle("Filled shape", isOn: $session.filled) }
                    if tool == .arrow { arrowOptions($session.arrowStyle, bend: $session.bend) }
                    if tool == .text { TextField("Text to place", text: $session.text) }
                    if tool == .step {
                        Stepper("Size: \(Int(session.stepSize)) px", value: $session.stepSize, in: 24...180, step: 2)
                    } else if tool == .text {
                        Stepper("Size: \(Int(session.fontSize)) px", value: $session.fontSize, in: 8...180, step: 2)
                    } else if tool.usesStroke && !(tool.isShape && session.filled) {
                        Stepper("Width: \(Int(session.lineWidth)) px", value: $session.lineWidth, in: 1...80)
                    }
                }
                Button("Add at Center") { session.addAtCenter(tool) }
                    .disabled(tool == .text && session.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Place the selected annotation using the keyboard")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func selectedProperties(_ mark: AnnotationMark) -> some View {
        if mark.tool.isEffect {
            Stepper("Strength: \(Int(mark.lineWidth)) px", value: Binding(get: { mark.lineWidth },
                set: { width in session.editSelection { $0.lineWidth = width } }), in: 1...80)
        } else if mark.tool == .spotlight {
            Text("Dims the image outside the selected regions.")
        } else if mark.tool == .redact {
            Text("Solid black · fully opaque")
        } else {
            colorPicker(Binding(get: { session.selectedMark?.color ?? mark.color },
                                set: { color in session.editSelection { $0.color = color } }))
            if mark.tool.isShape {
                Toggle("Filled shape", isOn: Binding(get: { mark.filled }, set: { filled in session.editSelection { $0.filled = filled } }))
            }
            if mark.tool == .arrow {
                arrowOptions(Binding(get: { mark.arrowStyle }, set: { value in session.editSelection { $0.arrowStyle = value } }),
                             bend: Binding(get: { mark.bend }, set: { value in session.editSelection { $0.bend = value } }))
            }
            if mark.tool == .text {
                AnnotationTextEdit(original: mark.text) { text in session.editSelection { $0.text = text } }
                    .id(mark.id)
            }
            if mark.tool == .step {
                Stepper("Number: \(mark.stepNumber)", value: Binding(get: { session.selectedMark?.stepNumber ?? mark.stepNumber },
                    set: { number in session.editSelection { $0.stepNumber = number } }), in: 1...9999)
            }
            if mark.tool.isPlaced {
                Stepper("Size: \(Int(mark.fontSize)) px", value: Binding(get: { session.selectedMark?.fontSize ?? mark.fontSize },
                    set: { size in session.editSelection { $0.fontSize = size } }), in: mark.tool == .step ? 18...180 : 8...180, step: 2)
            } else if mark.tool.usesStroke && !mark.filled {
                Stepper("Width: \(Int(mark.lineWidth)) px", value: Binding(get: { session.selectedMark?.lineWidth ?? mark.lineWidth },
                    set: { width in session.editSelection { $0.lineWidth = width } }), in: 1...80)
            }
        }
    }

    @ViewBuilder private func arrowOptions(_ style: Binding<ArrowStyle>, bend: Binding<CGFloat>) -> some View {
        Picker("Arrowhead", selection: style) {
            ForEach(ArrowStyle.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }
        Picker("Curve", selection: bend) {
            Text("Straight").tag(CGFloat.zero)
            Text("Left").tag(CGFloat(-0.5))
            Text("Right").tag(CGFloat(0.5))
        }
    }

    private func colorPicker(_ selection: Binding<AnnotationColor>) -> some View {
        HStack {
            ColorPicker("Color", selection: Binding(get: { Color(cgColor: selection.wrappedValue.cgColor()) },
                set: { if let value = AnnotationColor(NSColor($0)) { selection.wrappedValue = value } }),
                supportsOpacity: false)
            Button {
                sampler.show { color in
                    guard let color, let value = AnnotationColor(color) else { return }
                    selection.wrappedValue = value
                }
            } label: { Image(systemName: "eyedropper") }
            .accessibilityLabel("Sample screen color")
            .help("Sample a color from the screen")
        }
    }
}

private enum EditorToolLabel: LabelStyle {
    case withText, icon

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if self == .withText {
            HStack(spacing: 5) { configuration.icon; configuration.title }
        } else {
            configuration.icon
        }
    }
}

private struct AnnotationTextEdit: View {
    let original: String
    let apply: (String) -> Void
    @ViewState private var draft = ""
    private var canApply: Bool { draft != original && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        TextField("Annotation text", text: $draft, axis: .vertical)
            .lineLimit(1...4)
            .onSubmit { if canApply { apply(draft) } }
            .onChange(of: original, initial: true) { draft = original }
        Button("Apply Text") { apply(draft) }.disabled(!canApply)
    }
}

extension AnnotationTool {
    var shortcut: String {
        switch self {
        case .arrow: return "A"
        case .pen: return "P"
        case .line: return "L"
        case .spotlight: return "S"
        case .blur: return "B"
        case .pixelate: return "I"
        case .rectangle: return "R"
        case .ellipse: return "E"
        case .text: return "T"
        case .step: return "N"
        case .highlight: return "H"
        case .redact: return "X"
        }
    }
}

private struct AnnotationCanvas: NSViewRepresentable {
    @ObservedObject var session: AnnotationEditorModel

    func makeNSView(context: Context) -> AnnotationCanvasView { AnnotationCanvasView() }

    func updateNSView(_ view: AnnotationCanvasView, context: Context) {
        view.update(session)
    }
}

@MainActor final class AnnotationCanvasView: NSView {
    private weak var session: AnnotationEditorModel?
    private var mode: AnnotationMode?
    private var tracking: NSTrackingArea?
    private var gesture: Gesture?
    private var pointer: CGPoint?
    private static let effectQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "local.shotsense.annotation-effects"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var requestedEffects: AnnotationEffects?
    private var effectWork: BlockOperation?
    private var tiles: [UUID: CGImage] = [:]

    private func updateEffects(_ session: AnnotationEditorModel) {
        let request = AnnotationEffects(session.document.state.marks, imageSize: session.document.imageSize)
        guard request != requestedEffects else { return }
        effectWork?.cancel()
        tiles = [:]
        requestedEffects = request
        guard !request.regions.isEmpty else { return }
        let image = session.snapshot.image
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let result = Result { try request.render(image, cancelled: { operation.isCancelled }) }
            Task { @MainActor [weak self] in
                guard let self, !operation.isCancelled, self.requestedEffects == request else { return }
                switch result {
                case .success(let tiles): self.tiles = tiles
                case .failure(let error): self.session?.error = error.localizedDescription
                }
                self.updateAccessibilityValue()
                self.needsDisplay = true
            }
        }
        effectWork = operation
        Self.effectQueue.addOperation(operation)
    }

    private var drawnMark: AnnotationMark?
    private var movedMark: AnnotationMark?
    private var cropRegion: CGRect?
    private let handleRadius: CGFloat = 4

    private enum Gesture {
        case draw(AnnotationMark, CGPoint)
        case move(AnnotationMark, CGPoint)
        case resize(AnnotationMark, AnnotationHandle, CGPoint, CGPoint)
        case crop(CGPoint)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Screenshot canvas")
        setAccessibilityHelp("Use the toolbar or press V to select and C to crop. Arrow keys move the selected annotation. Delete removes it.")
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { effectWork?.cancel(); requestedEffects = nil; tiles = [:] }
        window?.preventsApplicationTerminationWhenModal = false
    }

    func update(_ session: AnnotationEditorModel) {
        self.session = session
        updateEffects(session)
        if mode != session.mode {
            mode = session.mode
            clearGesture()
        }
        if let viewport {
            updateAccessibilityValue()
            if let pointer { updateCursor(at: pointer, viewport: viewport) }
        }
        needsDisplay = true
    }

    private func updateAccessibilityValue() {
        guard let session else { return }
        let size = session.document.outputSize
        let total = requestedEffects?.regions.count ?? 0
        let status = total == 0 ? "" : (tiles.count == total ? ", image effects ready" : ", preparing image effects")
        setAccessibilityValue("\(Int(size.width)) by \(Int(size.height)) image pixels\(status)")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private var viewport: AnnotationViewport? {
        guard let session else { return nil }
        let document = session.document
        let fit = AnnotationGeometry.fit(content: document.outputSize, in: bounds.insetBy(dx: 24, dy: 20))
        guard fit.width > 0 else { return nil }
        return AnnotationViewport(fit: fit, region: document.imageBounds, padding: document.state.effectivePadding, orientation: document.state.orientation)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let viewport, let context = NSGraphicsContext.current?.cgContext else { return }
        var state = session.document.state
        if let drawnMark { state.marks.append(drawnMark) }
        if let movedMark, let index = state.marks.firstIndex(where: { $0.id == movedMark.id }) {
            state.marks[index] = movedMark
        }

        context.saveGState()
        context.concatenate(viewport.canvasToView)
        let effects = AnnotationEffects(state.marks, imageSize: session.document.imageSize)
        AnnotationRenderer.draw(image: session.snapshot.image, state: state, in: context,
                                tiles: effects == requestedEffects ? tiles : [:])
        context.restoreGState()

        if let cropRegion {
            drawCrop(cropRegion, viewport: viewport, in: context)
        } else if session.mode == .select, let selected = movedMark ?? session.selectedMark {
            drawSelection(selected, viewport: viewport, in: context)
        }
    }

    private func drawCrop(_ region: CGRect, viewport: AnnotationViewport, in context: CGContext) {
        let selection = viewport.viewRect(region)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: viewport.imageFrame)
        let mask = CGMutablePath()
        mask.addRect(viewport.imageFrame)
        mask.addRect(selection)
        context.addPath(mask)
        context.setFillColor(CGColor(gray: 0, alpha: 0.50))
        context.fillPath(using: .evenOdd)
        context.setLineWidth(3)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.90))
        context.stroke(selection)
        context.setLineWidth(1.5)
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.stroke(selection)
    }

    private func drawSelection(_ mark: AnnotationMark, viewport: AnnotationViewport, in context: CGContext) {
        let pixels = AnnotationGeometry.bounds(of: mark)
        guard viewport.region.insetBy(dx: -1, dy: -1).intersects(pixels.insetBy(dx: -1, dy: -1)) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: viewport.imageFrame.insetBy(dx: -6, dy: -6))
        let border = CGMutablePath()
        if mark.tool == .arrow || mark.tool == .line {
            border.addPath(mark.path, transform: viewport.sourceToView)
        } else {
            border.addRect(viewport.viewRect(pixels))
        }
        context.setLineWidth(3)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.94))
        context.addPath(border)
        context.strokePath()
        context.setLineWidth(1.5)
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.addPath(border)
        context.strokePath()

        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for (_, point) in visibleHandles(mark, viewport: viewport) {
            let box = CGRect(x: point.x - handleRadius, y: point.y - handleRadius,
                             width: handleRadius * 2, height: handleRadius * 2)
            context.fill(box)
            context.stroke(box)
        }
    }

    private func visibleHandles(_ mark: AnnotationMark, viewport: AnnotationViewport) -> [(AnnotationHandle, CGPoint)] {
        let visible = viewport.region.insetBy(dx: -0.01, dy: -0.01)
        return AnnotationGeometry.handles(for: mark).filter { visible.contains($0.1) }
            .map { ($0.0, viewport.viewPoint($0.1)) }
    }

    private func handle(at location: CGPoint, mark: AnnotationMark, viewport: AnnotationViewport) -> (AnnotationHandle, CGPoint)? {
        let nearby = visibleHandles(mark, viewport: viewport)
            .map { ($0.0, $0.1, hypot(location.x - $0.1.x, location.y - $0.1.y)) }
            .filter { $0.2 <= 8 }
        guard let nearest = nearby.min(by: { $0.2 < $1.2 }),
              let anchor = viewport.sourcePoint(nearest.1, clamped: true) else { return nil }
        return (nearest.0, anchor)
    }

    private func mark(at point: CGPoint, in session: AnnotationEditorModel, viewport: AnnotationViewport) -> AnnotationMark? {
        let marks = session.document.state.marks.reversed()
        let tolerance = 6 / viewport.scale
        return marks.first { $0.tool == .redact && AnnotationGeometry.hitTest(point, mark: $0, tolerance: tolerance) }
            ?? marks.first { $0.tool != .redact && AnnotationGeometry.hitTest(point, mark: $0, tolerance: tolerance) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let session, let viewport else { return }
        window?.makeFirstResponder(self)
        clearGesture()
        let location = convert(event.locationInWindow, from: nil)
        if session.mode == .select, let selected = session.selectedMark,
           let (handle, anchor) = handle(at: location, mark: selected, viewport: viewport),
           let pixel = viewport.sourcePoint(location, clamped: true) {
            gesture = .resize(selected, handle, anchor, pixel)
            updateCursor(at: location, viewport: viewport)
            return
        }

        guard let pixel = viewport.sourcePoint(location) else {
            if session.mode == .select { session.select(nil) }
            return
        }
        switch session.mode {
        case .draw(let tool):
            gesture = .draw(session.mark(tool, start: pixel, end: pixel), pixel)
        case .crop:
            gesture = .crop(pixel)
        case .select:
            let hit = mark(at: pixel, in: session, viewport: viewport)
            let selected = session.selectedMark
            let insideSelection = selected.map { AnnotationGeometry.bounds(of: $0).contains(pixel) } ?? false
            if let target = hit ?? (insideSelection ? selected : nil) {
                session.select(target.id)
                gesture = .move(target, pixel)
            } else {
                session.select(nil)
            }
        }
        updateCursor(at: location, viewport: viewport)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) { updateGesture(at: convert(event.locationInWindow, from: nil)) }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        updateGesture(at: location)
        if let session {
            if let drawnMark { session.document.add(drawnMark) }
            if let movedMark { session.document.replace(movedMark) }
            if let cropRegion { session.document.crop(to: cropRegion) }
        }
        clearGesture()
        if let viewport { updateCursor(at: location, viewport: viewport) }
    }

    private func updateGesture(at location: CGPoint) {
        guard let gesture, let session, let viewport,
              let pixel = viewport.sourcePoint(location, clamped: true) else { return }
        switch gesture {
        case .draw(var mark, let anchor):
            if mark.tool == .pen {
                mark = drawnMark ?? mark
                let last = mark.samples.last ?? anchor
                if hypot(pixel.x - last.x, pixel.y - last.y) >= 1 {
                    if mark.samples.count >= 4096 {
                        mark.samples = stride(from: 0, to: mark.samples.count, by: 2).map { mark.samples[$0] }
                    }
                    mark.samples.append(pixel)
                }
            }
            mark.end = mark.tool.isPlaced ? anchor : pixel
            drawnMark = mark
        case .move(let mark, let anchor):
            movedMark = AnnotationGeometry.move(mark, by: CGSize(width: pixel.x - anchor.x, height: pixel.y - anchor.y),
                                                in: session.document.imageSize)
        case .resize(let mark, let handle, let anchor, let pressed):
            let delta = CGSize(width: pixel.x - pressed.x, height: pixel.y - pressed.y)
            movedMark = hypot(delta.width, delta.height) * viewport.scale < 1 ? nil :
                AnnotationGeometry.resize(mark, handle: handle, to: CGPoint(x: anchor.x + delta.width, y: anchor.y + delta.height),
                                          in: session.document.imageSize)
        case .crop(let anchor):
            let requested = session.cropRatio.region(from: anchor, to: pixel, within: viewport.region,
                                                      exchangeAxes: viewport.orientation.swapsAxes)
            cropRegion = requested.flatMap { $0.width * viewport.scale >= 3 && $0.height * viewport.scale >= 3 ? $0 : nil }
        }
        needsDisplay = true
    }

    private func clearGesture() {
        gesture = nil
        drawnMark = nil
        movedMark = nil
        cropRegion = nil
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        if let viewport { updateCursor(at: convert(event.locationInWindow, from: nil), viewport: viewport) }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        pointer = nil
        if gesture == nil { NSCursor.arrow.set() }
    }

    private func updateCursor(at location: CGPoint, viewport: AnnotationViewport) {
        pointer = location
        guard let session else { return }
        if case .move? = gesture { NSCursor.closedHand.set(); return }
        if session.mode == .select {
            if let selected = session.selectedMark, handle(at: location, mark: selected, viewport: viewport) != nil {
                NSCursor.crosshair.set()
            } else if let pixel = viewport.sourcePoint(location),
                      mark(at: pixel, in: session, viewport: viewport) != nil ||
                      session.selectedMark.map({ AnnotationGeometry.bounds(of: $0).contains(pixel) }) == true {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        } else if viewport.imageFrame.contains(location) {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if gesture != nil { clearGesture() } else { session?.select(nil) }
    }

    override func keyDown(with event: NSEvent) {
        guard let session, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 53: cancelOperation(nil)
        case 51, 117: session.deleteSelection()
        case 123: session.moveSelection(dx: -step, dy: 0)
        case 124: session.moveSelection(dx: step, dy: 0)
        case 125: session.moveSelection(dx: 0, dy: step)
        case 126: session.moveSelection(dx: 0, dy: -step)
        default:
            switch event.charactersIgnoringModifiers?.uppercased() {
            case "V": session.use(.select)
            case "C": session.use(.crop)
            case let key?:
                if let tool = AnnotationTool.allCases.first(where: { $0.shortcut == key }) {
                    session.use(.draw(tool))
                } else {
                    super.keyDown(with: event)
                }
            case nil: super.keyDown(with: event)
            }
        }
    }
}

/// Promises the frozen editor revision using a lightweight icon at drag initiation.
private struct EditorDragHandle: NSViewRepresentable {
    let session: AnnotationEditorModel
    func makeNSView(context: Context) -> DragHandleView { DragHandleView() }
    func updateNSView(_ view: DragHandleView, context: Context) { view.session = session }
}

private final class DragHandleView: NSView, NSDraggingSource {
    weak var session: AnnotationEditorModel?
    private var origin: NSPoint?
    private var activeJob: AnnotationExportJob?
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
        guard activeJob == nil else { return }
        let revision = session.exportRevision()
        let job = AnnotationExportJob(revision)
        let item = NSDraggingItem(pasteboardWriter: AnnotationExportDrag.writer(for: revision, job: job))
        let image = NSImage(systemSymbolName: "photo", accessibilityDescription: "Edited screenshot")
        item.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 32), contents: image)
        activeJob = job
        beginDraggingSession(with: [item], event: event, source: self)
        job.start()
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        if !operation.contains(.copy) { activeJob?.cancel() }
        activeJob = nil
    }

    func draggingSession(_ session:NSDraggingSession, sourceOperationMaskFor context:NSDraggingContext) -> NSDragOperation { .copy }
}
