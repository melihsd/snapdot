import AppKit

let ledRed = NSColor(srgbRed: 0.84, green: 0.10, blue: 0.13, alpha: 1)

// MARK: Menu bar bar: 6 x 3 LEDs
//   running: lit LEDs = progress, a light sweeps across, the head LED pulses red
//   idle:    full after a backup, drains over 3 days, red below a third
//   failed:  blinks red

let barCols = 6, barRows = 3
let barDot: CGFloat = 2.4, barGap: CGFloat = 1.1
let barSize = NSSize(width: CGFloat(barCols) * (barDot + barGap) - barGap,
                     height: CGFloat(barRows) * (barDot + barGap) - barGap)

func drawBar(_ m: Model, t: Double, fg: NSColor) {
    let lit = (m.fill ?? 0) * Double(barCols)
    for c in 0..<barCols {
        var alpha = 0.18, color = fg
        switch m.mode {
        case .running:
            if m.fill != nil {
                if c < Int(lit) {
                    let sweep = (t * 3).truncatingRemainder(dividingBy: Double(Int(lit) + 6))
                    alpha = abs(Double(c) - sweep) < 1 ? 1 : 0.7
                } else if c == Int(lit) {
                    color = ledRed
                    alpha = 0.3 + 0.7 * (0.5 + 0.5 * sin(t * 2 * .pi * 0.5))
                }
            } else {
                let pos = Int(abs((t * 3).truncatingRemainder(dividingBy: Double(2 * (barCols - 1))) - Double(barCols - 1)))
                if c == pos { color = ledRed; alpha = 1 }
            }
        case .failed:
            color = ledRed
            alpha = Int(t) % 2 == 0 ? 1 : 0.15
        case .idle:
            if Double(c) < floor(lit) { alpha = 0.9 } else if Double(c) < lit { alpha = 0.35 + 0.55 * (lit - floor(lit)) }
            if (m.fill ?? 0) < 1.0 / 3 && Double(c) < lit { color = ledRed }
            if (m.fill ?? 0) == 0 && c == 0 { color = ledRed; alpha = 1 }
        }
        for r in 0..<barRows {
            color.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(c) * (barDot + barGap), y: CGFloat(r) * (barDot + barGap), width: barDot, height: barDot)).fill()
        }
    }
}

/// The handler runs at draw time, so labelColor follows the light/dark appearance.
func barImage(_ m: Model, t: Double) -> NSImage {
    // while a backup runs over the internet or Tailscale, an orange dot right of the bar says so (mobile data,
    // slower); at home the icon stays as it is. The dot has its own place, so no LED of the bar is covered.
    let route = m.mode == .running ? m.route.flatMap { routeLabel($0) == "LAN" ? nil : $0 } : nil
    let width = barSize.width + (route == nil ? 0 : 2 * barGap + barDot)
    return NSImage(size: NSSize(width: width, height: barSize.height), flipped: false) { _ in
        drawBar(m, t: t, fg: .labelColor)
        if let route {
            routeColor(route).setFill()
            NSBezierPath(ovalIn: NSRect(x: barSize.width + 2 * barGap, y: CGFloat(barRows - 1) * (barDot + barGap), width: barDot, height: barDot)).fill()
        }
        return true
    }
}

// MARK: Menu panel: full 40 x 9 dot grid, 5x7 dot-matrix text, LED progress row

private let font: [Character: [String]] = [
    "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
    "3": ["11111", "00010", "00100", "00010", "00001", "10001", "01110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
    "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
    "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
    "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
    "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
    "%": ["11000", "11001", "00010", "00100", "01000", "10011", "00011"],
    "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
    "K": ["10001", "10010", "10100", "11000", "10100", "10010", "10001"],
    "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
    "D": ["11100", "10010", "10001", "10001", "10001", "10010", "11100"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
    "-": ["00000", "00000", "00000", "11111", "00000", "00000", "00000"],
]
private let pCols = 40, pRows = 9
private let pDot: CGFloat = 4.4, pGap: CGFloat = 2.1
let panelSize = NSSize(width: CGFloat(pCols) * (pDot + pGap) - pGap, height: CGFloat(pRows) * (pDot + pGap) - pGap)

/// Draws into a flipped (top-left origin) context.
func drawPanel(_ m: Model, t: Double, fg: NSColor, origin: NSPoint) {
    var on = Array(repeating: Array(repeating: false, count: pCols), count: 7)
    var x = 0
    for ch in m.badge {
        if let g = font[ch] {
            for (r, line) in g.enumerated() { for (c, bit) in line.enumerated() where bit == "1" && x + c < pCols { on[r][x + c] = true } }
        }
        x += 6
    }
    let warn = m.mode == .failed || (m.mode == .idle && (m.fill ?? 0) < 1.0 / 3)
    let blinkOff = m.mode == .failed && Int(t) % 2 == 1
    let lit = (m.fill ?? 0) * Double(pCols)

    for r in 0..<pRows {
        for c in 0..<pCols {
            var color = fg, alpha = 0.08
            if r < 7, on[r][c] { color = warn ? ledRed : fg; alpha = blinkOff ? 0.25 : 0.95 }
            if r == pRows - 1 {
                switch m.mode {
                case .running where m.fill != nil:
                    if c < Int(lit) {
                        let sweep = (t * 9).truncatingRemainder(dividingBy: Double(Int(lit) + 12))
                        alpha = abs(Double(c) - sweep) < 2 ? 1 : 0.6
                    } else if c == Int(lit) { color = ledRed; alpha = 0.3 + 0.7 * (0.5 + 0.5 * sin(t * 2 * .pi * 0.5)) }
                case .running:
                    let pos = Int(abs((t * 9).truncatingRemainder(dividingBy: Double(2 * (pCols - 1))) - Double(pCols - 1)))
                    if abs(c - pos) < 2 { color = ledRed; alpha = 1 }
                case .failed:
                    color = ledRed; alpha = blinkOff ? 0.15 : 0.9
                case .idle:
                    if Double(c) < lit { color = warn ? ledRed : fg; alpha = 0.9 }
                }
            }
            // the top-right dot of the panel shows the route while a backup runs
            if m.mode == .running, let route = m.route, r == 0, c == pCols - 1 { color = routeColor(route); alpha = 1 }
            color.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: NSRect(x: origin.x + CGFloat(c) * (pDot + pGap), y: origin.y + CGFloat(r) * (pDot + pGap), width: pDot, height: pDot)).fill()
        }
    }
}

/// The panel as an image for SwiftUI; drawn at display time so labelColor follows light/dark.
func panelImage(_ m: Model, t: Double) -> NSImage {
    NSImage(size: panelSize, flipped: true) { _ in drawPanel(m, t: t, fg: .labelColor, origin: .zero); return true }
}

/// Blue for the home network, orange for anything remote (internet, Tailscale).
func routeColor(_ repo: String) -> NSColor { routeLabel(repo) == "LAN" ? .systemBlue : .systemOrange }
