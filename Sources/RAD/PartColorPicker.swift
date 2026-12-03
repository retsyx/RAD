import AppKit
import SwiftUI

/// Every choice shows in the viewport at once; Apply keeps it.
struct PartColorPicker: View {
    let selection: PartColorSelection
    let recentColors: [PartColor]
    let onPreview: (PartColorChoice) -> Void
    let onApply: (PartColorChoice) -> Void
    let onCancel: () -> Void
    /// The chosen hue at full opacity; nil keeps each target part's own.
    @State private var hue: PartColor?
    @State private var hueChanged = false
    @State private var customColor: Color
    @State private var opacity: Double
    @State private var opacityChanged = false
    @State private var opacityText: String
    @FocusState private var opacityFieldFocused: Bool

    init(selection: PartColorSelection, recentColors: [PartColor], onPreview: @escaping (PartColorChoice) -> Void,
         onApply: @escaping (PartColorChoice) -> Void, onCancel: @escaping () -> Void) {
        self.selection = selection
        self.recentColors = recentColors
        self.onPreview = onPreview
        self.onApply = onApply
        self.onCancel = onCancel
        _hue = State(initialValue: selection.hue)
        _customColor = State(initialValue: (selection.hue ?? PartColorState.defaultFinish).swatchColor)
        _opacity = State(initialValue: selection.opacity ?? 1)
        _opacityText = State(initialValue: selection.opacity.map(Self.percentText) ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Part Color").font(.headline)
            swatches(PartColor.curated)
            if !recentColors.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recent").font(.subheadline).foregroundStyle(.secondary)
                    swatches(recentColors)
                }
            }
            Divider()
            HStack {
                Text("Custom Color").font(.subheadline)
                Spacer()
                AnchoredPartColorWell(color: Binding(get: { customColor }, set: {
                    customColor = $0
                    hue = PartColor.fromPicker($0)
                    hueChanged = true
                }))
                .frame(width: 44, height: 24)
            }
            HStack(spacing: 10) {
                Text("Opacity").font(.subheadline)
                Slider(value: Binding(get: { opacity }, set: {
                    opacity = ($0 * 100).rounded() / 100
                    opacityChanged = true
                    opacityText = Self.percentText(opacity)
                }), in: 0...1)
                .controlSize(.small)
                .accessibilityLabel("Opacity")
                .accessibilityValue(opacityLabel)
                // Typing previews at once, so Return applies what is shown.
                TextField("Mixed", text: $opacityText)
                    .font(.system(size: 11).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 48)
                    .focused($opacityFieldFocused)
                    .accessibilityLabel("Opacity")
                    .onChange(of: opacityText) { _, text in
                        guard let value = Self.opacity(fromPercent: text) else { return }
                        opacity = value
                        opacityChanged = true
                    }
                    .onSubmit(showOpacity)
                    .onChange(of: opacityFieldFocused) { _, focused in if !focused { showOpacity() } }
            }
            HStack(spacing: 8) {
                Button("Default Color") { choose(PartColorState.defaultFinish) }
                    .buttonStyle(.link)
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Apply") { onApply(choice) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 304)
        .preferredColorScheme(.dark)
        .tint(Palette.accent)
        .onChange(of: choice) { _, choice in onPreview(choice) }
    }

    /// An untouched channel keeps each target part's own value.
    private var choice: PartColorChoice {
        PartColorChoice(hue: hueChanged ? hue : nil, opacity: opacityChanged ? opacity : nil)
    }

    private func choose(_ color: PartColor) {
        hue = color.opaque
        hueChanged = true
        customColor = color.swatchColor
    }

    private var opacityLabel: String {
        opacityChanged || selection.opacity != nil ? Self.percentText(opacity) : "Mixed"
    }

    /// Replaces unreadable or out-of-range typing with the current opacity.
    private func showOpacity() {
        opacityText = opacityChanged || selection.opacity != nil ? Self.percentText(opacity) : ""
    }

    static func percentText(_ opacity: Double) -> String { "\(Int((opacity * 100).rounded()))%" }

    /// A typed whole percentage, with or without its sign, clamped to 0–100%.
    static func opacity(fromPercent text: String) -> Double? {
        var number = text.trimmingCharacters(in: .whitespaces)
        if number.hasSuffix("%") { number.removeLast() }
        guard let percent = Double(number.trimmingCharacters(in: .whitespaces)), percent.isFinite else { return nil }
        return min(100, max(0, percent.rounded())) / 100
    }

    private func swatches(_ colors: [PartColor]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 10), count: 6), alignment: .leading, spacing: 10) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                let isCurrent = color.opaque == hue
                Button { choose(color) } label: {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(color.swatchColor)
                        .frame(width: 32, height: 32)
                        .overlay {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.22), lineWidth: 1)
                        }
                        .overlay {
                            if isCurrent {
                                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(color.isLight ? Color.black.opacity(0.8) : Color.white)
                            }
                        }
                        .padding(2)
                        .overlay {
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(isCurrent ? Palette.accent : .clear, lineWidth: 2)
                        }
                }
                .buttonStyle(.plain)
                .help(color.hexLabel)
                .accessibilityLabel("Use color \(color.hexLabel)")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A popover that stays open while the person works elsewhere in the window,
/// such as turning the model in the viewport. Its owner closes it.
struct PersistentPopoverAnchor<Content: View>: NSViewRepresentable {
    /// The shown presentation; a different one replaces it with new content.
    let presentation: UUID?
    let arrowEdge: NSRectEdge
    /// The popover closed without its owner, such as when its row went away.
    let onClose: (UUID) -> Void
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { AnchorView(frame: .zero) }

    func updateNSView(_ anchor: NSView, context: Context) {
        context.coordinator.onClose = onClose
        context.coordinator.present(presentation, content: presentation == nil ? nil : content(),
                                    from: anchor, edge: arrowEdge)
    }

    static func dismantleNSView(_ anchor: NSView, coordinator: Coordinator) {
        coordinator.close(notifying: true)
    }

    private final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator: NSObject, NSPopoverDelegate {
        var onClose: ((UUID) -> Void)?
        private var popover: NSPopover?
        private var host: NSHostingController<Content>?
        private var presentation: UUID?

        func present(_ presentation: UUID?, content: Content?, from anchor: NSView, edge: NSRectEdge) {
            guard let presentation, let content else { return close(notifying: false) }
            if presentation == self.presentation, let host {
                host.rootView = content
                return
            }
            close(notifying: false)
            let host = NSHostingController(rootView: content)
            host.sizingOptions = .preferredContentSize
            let popover = NSPopover()
            popover.behavior = .applicationDefined
            popover.appearance = NSAppearance(named: .darkAqua)
            popover.contentViewController = host
            popover.delegate = self
            self.popover = popover
            self.host = host
            self.presentation = presentation
            // Show after the anchor's layout settles.
            DispatchQueue.main.async { [weak self, weak anchor] in
                guard let self, self.popover === popover else { return }
                guard let anchor, anchor.window != nil else { return self.close(notifying: true) }
                popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
                // A text field is edited only once clicked, not on opening.
                host.view.window?.makeFirstResponder(nil)
            }
        }

        func close(notifying: Bool) {
            guard let popover else { return }
            let closed = presentation
            self.popover = nil
            host = nil
            presentation = nil
            popover.delegate = nil
            if popover.isShown { popover.close() }
            if notifying, let closed, let onClose {
                DispatchQueue.main.async { onClose(closed) }
            }
        }

        /// AppKit closed it, such as with its window.
        func popoverDidClose(_ notification: Notification) {
            guard notification.object as? NSPopover === popover else { return }
            close(notifying: true)
        }
    }
}

/// Choose a side before clamping so a remembered system-panel position never
/// sends the custom picker away from the part's swatches.
enum PartColorPanelPosition {
    static func frame(for size: NSSize, beside anchor: NSRect, in visibleFrame: NSRect) -> NSRect {
        let inset = visibleFrame.insetBy(dx: 8, dy: 8)
        let available = inset.width > 0 && inset.height > 0 ? inset : visibleFrame
        let size = NSSize(width: min(size.width, available.width), height: min(size.height, available.height))
        let gap: CGFloat = 10
        let right = anchor.maxX + gap
        let left = anchor.minX - gap - size.width
        let preferredX: CGFloat
        if right + size.width <= available.maxX { preferredX = right }
        else if left >= available.minX { preferredX = left }
        else {
            let rightSpace = available.maxX - anchor.maxX
            let leftSpace = anchor.minX - available.minX
            preferredX = rightSpace >= leftSpace ? right : left
        }
        return NSRect(x: min(max(preferredX, available.minX), available.maxX - size.width),
                      y: min(max(anchor.maxY - size.height, available.minY), available.maxY - size.height),
                      width: size.width, height: size.height)
    }
}

private struct AnchoredPartColorWell: NSViewRepresentable {
    @Binding var color: Color

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PartColorWell {
        let well = PartColorWell(frame: .zero)
        well.colorWellStyle = .default
        well.supportsAlpha = false
        well.color = NSColor(color)
        well.target = context.coordinator
        well.action = #selector(Coordinator.colorChanged(_:))
        well.setAccessibilityLabel("Custom part color")
        return well
    }

    func updateNSView(_ well: PartColorWell, context: Context) {
        context.coordinator.parent = self
        let resolved = NSColor(color)
        if !well.color.isEqual(resolved) { well.color = resolved }
    }

    static func dismantleNSView(_ well: PartColorWell, coordinator: Coordinator) {
        well.deactivate()
        well.target = nil
        well.action = nil
    }

    final class Coordinator: NSObject {
        var parent: AnchoredPartColorWell
        init(_ parent: AnchoredPartColorWell) { self.parent = parent }

        @objc func colorChanged(_ sender: NSColorWell) {
            parent.color = Color(nsColor: sender.color)
        }
    }
}

private final class PartColorWell: NSColorWell {
    private static weak var panelOwner: PartColorWell?
    private var panelObservers: [NSObjectProtocol] = []

    override func activate(_ exclusive: Bool) {
        Self.panelOwner?.releasePanel(hide: false)
        Self.panelOwner = self
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        positionPanel()
        super.activate(exclusive)
        attachPanel()
        positionPanel()
        // AppKit can restore the palette's saved frame while ordering it in.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, Self.panelOwner === self else { return }
            self.attachPanel()
            self.positionPanel()
        }
    }

    override func deactivate() {
        super.deactivate()
        releasePanel(hide: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { deactivate() }
    }

    private func attachPanel() {
        guard Self.panelOwner === self, let host = window else { return }
        let panel = NSColorPanel.shared
        if panel.parent !== host {
            panel.parent?.removeChildWindow(panel)
            host.addChildWindow(panel, ordered: .above)
        }
        removePanelObservers()
        for (name, object) in [(NSWindow.didMoveNotification, host), (NSWindow.didResizeNotification, host),
                               (NSWindow.didResizeNotification, panel)] {
            panelObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, Self.panelOwner === self else { return }
                    self.positionPanel()
                }
            })
        }
    }

    private func removePanelObservers() {
        for observer in panelObservers { NotificationCenter.default.removeObserver(observer) }
        panelObservers.removeAll()
    }

    private func positionPanel() {
        guard Self.panelOwner === self, let host = window, let screen = host.screen ?? NSScreen.main else { return }
        let panel = NSColorPanel.shared
        let frame = PartColorPanelPosition.frame(for: panel.frame.size, beside: host.frame, in: screen.visibleFrame)
        if panel.frame != frame { panel.setFrame(frame, display: panel.isVisible) }
    }

    private func releasePanel(hide: Bool) {
        removePanelObservers()
        guard Self.panelOwner === self else { return }
        let panel = NSColorPanel.shared
        panel.parent?.removeChildWindow(panel)
        if hide { panel.orderOut(nil) }
        Self.panelOwner = nil
    }
}

private extension PartColor {
    var swatchColor: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    var isLight: Bool { red * 0.2126 + green * 0.7152 + blue * 0.0722 > 0.62 }
    var hexLabel: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }

    static func fromPicker(_ color: Color) -> PartColor? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return PartColor(red: min(1, max(0, Double(rgb.redComponent))), green: min(1, max(0, Double(rgb.greenComponent))),
                         blue: min(1, max(0, Double(rgb.blueComponent))))
    }
}
