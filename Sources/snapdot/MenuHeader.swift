import AppKit

/// The top of the menu: LED panel, title, subtitle and a two-column table.
/// Plain AppKit drawing; menus lay out custom views by their frame, so the frame is kept up to date.
final class HeaderView: NSView {
    static let width: CGFloat = 300
    private let pad: CGFloat = 14, rowHeight: CGFloat = 17

    var model = Model() { didSet { if model != oldValue { resize(); needsDisplay = true } } }
    var t = 0.0 { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    init() { super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 10)); resize() }
    required init?(coder: NSCoder) { fatalError() }

    private var titleFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    private var smallFont: NSFont { .systemFont(ofSize: 11) }
    private var digitFont: NSFont { .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }

    private func resize() {
        let h = 8 + panelSize.height + 12 + 18 + 16 + (model.rows.isEmpty ? 0 : 8 + CGFloat(model.rows.count) * rowHeight) + 6
        setFrameSize(NSSize(width: Self.width, height: h))
    }

    override func draw(_ dirty: NSRect) {
        var y: CGFloat = 8
        drawPanel(model, t: t, fg: .labelColor, origin: NSPoint(x: pad, y: y))
        y += panelSize.height + 12

        let textWidth = Self.width - 2 * pad
        (model.title as NSString).draw(in: NSRect(x: pad, y: y, width: textWidth, height: 18),
                                       withAttributes: [.font: titleFont, .foregroundColor: NSColor.labelColor])
        y += 18
        let subColor = model.mode == .failed ? ledRed : NSColor.secondaryLabelColor
        draw(model.subtitle, NSRect(x: pad, y: y, width: textWidth, height: 16), [.font: smallFont, .foregroundColor: subColor])
        y += 16

        guard !model.rows.isEmpty else { return }
        y += 8
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: NSColor.secondaryLabelColor]
        let valueAttrs: [NSAttributedString.Key: Any] = [.font: digitFont, .foregroundColor: NSColor.labelColor]
        let labelWidth = model.rows.map { ($0.label as NSString).size(withAttributes: labelAttrs).width }.max() ?? 0
        for row in model.rows {
            draw(row.label, NSRect(x: pad, y: y, width: labelWidth, height: rowHeight), labelAttrs)
            var attrs = valueAttrs; if let tint = row.tint { attrs[.foregroundColor] = tint }
            draw(row.value, NSRect(x: pad + labelWidth + 14, y: y, width: textWidth - labelWidth - 14, height: rowHeight), attrs)
            y += rowHeight
        }
    }

    private func draw(_ s: String, _ rect: NSRect, _ attrs: [NSAttributedString.Key: Any]) {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        var a = attrs; a[.paragraphStyle] = style
        (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }
}
