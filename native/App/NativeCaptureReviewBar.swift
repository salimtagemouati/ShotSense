import AppKit

/// Reviewed areas use display-local, top-left points. All resizing is quantized in native pixels.
struct SelectionGeometry {
    let size: CGSize
    let scale: CGFloat

    func resize(_ rect: CGRect, width: Int, height: Int, ratio: CGFloat?, fromWidth: Bool) -> CGRect {
        let limit = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        var w = min(limit.width, max(1, CGFloat(width)))
        var h = min(limit.height, max(1, CGFloat(height)))
        if let ratio, ratio.isFinite, ratio > 0 {
            if fromWidth { h = max(1, (w / ratio).rounded()) } else { w = max(1, (h * ratio).rounded()) }
            if w > limit.width { w = limit.width; h = max(1, (w / ratio).rounded()) }
            if h > limit.height { h = limit.height; w = max(1, (h * ratio).rounded()) }
        }
        return place(CGRect(x: rect.minX, y: rect.minY, width: w / scale, height: h / scale))
    }

    func place(_ rect: CGRect) -> CGRect {
        let x = min(max(0, (rect.minX * scale).rounded() / scale), size.width - rect.width)
        let y = min(max(0, (rect.minY * scale).rounded() / scale), size.height - rect.height)
        return CGRect(x: x, y: y, width: rect.width, height: rect.height)
    }

    func drag(from a: CGPoint, to b: CGPoint, ratio: CGFloat?) -> CGRect {
        let clamp: (CGPoint) -> CGPoint = { p in
            CGPoint(x: min(size.width, max(0,(p.x * scale).rounded()/scale)),
                    y: min(size.height, max(0,(p.y * scale).rounded()/scale)))
        }
        let start = clamp(a), end = clamp(b)
        var w = abs(end.x-start.x), h = abs(end.y-start.y)
        if let ratio, ratio.isFinite, ratio > 0 {
            let maxW = end.x < start.x ? start.x : size.width-start.x
            let maxH = end.y < start.y ? start.y : size.height-start.y
            w = min(maxW, maxH * ratio, max(w, h * ratio))
            h = (w / ratio * scale).rounded() / scale
            w = (w * scale).rounded() / scale
        }
        return CGRect(x: end.x < start.x ? start.x-w : start.x,
                      y: size.height - (end.y < start.y ? start.y : start.y+h), width: w, height: h)
    }
}

@MainActor
final class CaptureReviewBar: NSVisualEffectView, NSTextFieldDelegate {
    private let widthField = NSTextField()
    private let heightField = NSTextField()
    private let ratios = NSPopUpButton()
    private let actions = NSPopUpButton()
    private let lock = NSButton()
    private let confirm = NSButton()
    var resizeArea: ((_ width: Int, _ height: Int, _ ratio: CGFloat?, _ fromWidth: Bool) -> Void)?
    var accept: ((CaptureWorkflowAction) -> Void)?
    var cancel: (() -> Void)?
    private(set) var ratio: CGFloat?
    private var lastWidth = 1, lastHeight = 1

    init(title: String, allInOne: Bool) {
        super.init(frame: .zero)
        material = .popover
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        for (field,label) in [(widthField, "Width in pixels"), (heightField, "Height in pixels")] {
            field.delegate = self
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.alignment = .right
            field.controlSize = .small
            field.widthAnchor.constraint(equalToConstant: 56).isActive = true
            field.setAccessibilityLabel(label)
            field.toolTip = label
        }
        lock.bezelStyle = .inline
        lock.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: "Lock aspect ratio")
        lock.setAccessibilityLabel("Lock aspect ratio")
        lock.toolTip = "Lock aspect ratio"
        lock.target = self
        lock.action = #selector(toggleLock)
        ratios.addItems(withTitles: ["Free", "1:1", "4:3", "3:2", "16:9", "9:16"])
        ratios.controlSize = .small
        ratios.target = self
        ratios.action = #selector(changeRatio)
        ratios.setAccessibilityLabel("Aspect ratio")
        let sizeRow = NSStackView(views: [widthField, NSTextField(labelWithString: "×"), heightField,
                                          NSTextField(labelWithString: "px"), lock, ratios])
        sizeRow.spacing = 5
        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(dismiss))
        cancelButton.controlSize = .small
        confirm.title = allInOne ? "Capture" : title
        confirm.bezelStyle = .rounded
        confirm.controlSize = .small
        confirm.bezelColor = .controlAccentColor
        confirm.target = self
        confirm.action = #selector(commit)
        actions.addItems(withTitles: CaptureWorkflowAction.allCases.map(\.rawValue))
        actions.setAccessibilityLabel("Capture action")
        actions.controlSize = .small
        actions.target = self
        actions.action = #selector(changeAction)
        let actionRow = NSStackView(views: (allInOne ? [actions] : []) + [cancelButton, confirm])
        let rows = NSStackView(views: [sizeRow, actionRow])
        rows.orientation = .vertical
        rows.alignment = .centerX
        rows.spacing = 5
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([rows.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     rows.centerYAnchor.constraint(equalTo: centerYAnchor)])
        setAccessibilityElement(false)
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func show(width: Int, height: Int) {
        lastWidth = width
        lastHeight = height
        widthField.integerValue = width
        heightField.integerValue = height
        isHidden = false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        guard let width = Int(widthField.stringValue), width > 0,
              let height = Int(heightField.stringValue), height > 0 else {
            NSSound.beep()
            show(width: lastWidth, height: lastHeight)
            return
        }
        resizeArea?(width, height, ratio, field === widthField)
    }
    private func updateLock() {
        lock.image = NSImage(systemSymbolName: ratio == nil ? "lock.open" : "lock.fill", accessibilityDescription: nil)
        lock.setAccessibilityValue(ratio == nil ? "Unlocked" : "Locked")
    }
    @objc private func toggleLock() {
        ratio = ratio == nil ? CGFloat(lastWidth) / CGFloat(lastHeight) : nil
        ratios.selectItem(at: 0)
        updateLock()
    }
    @objc private func changeRatio() {
        let presets: [CGFloat?] = [nil, 1, 4/3, 3/2, 16/9, 9/16]
        ratio = presets[ratios.indexOfSelectedItem]
        updateLock()
        if ratio != nil { resizeArea?(lastWidth,lastHeight,ratio,true) }
    }
    @objc private func changeAction() {
        switch CaptureWorkflowAction.allCases[actions.indexOfSelectedItem] {
        case .screenshot: confirm.title = "Capture"
        case .copy: confirm.title = "Copy"
        case .scroll: confirm.title = "Start"
        case .record, .gif: confirm.title = "Record"
        case .text: confirm.title = "Read"
        }
    }
    func finish() { commit() }
    @objc private func commit() {
        window?.makeFirstResponder(superview)
        accept?(CaptureWorkflowAction.allCases[actions.indexOfSelectedItem])
    }
    @objc private func dismiss() { cancel?() }
}
