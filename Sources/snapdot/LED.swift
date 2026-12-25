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
                let pos = scanPosition(t * 3, barCols)
                if c == pos { color = ledRed; alpha = 1 }
            }
        case .failed:
            color = ledRed
            alpha = Int(t) % 2 == 0 ? 1 : 0.15
        case .idle:
            if Double(c) < floor(lit) { alpha = 0.9 } else if Double(c) < lit { alpha = 0.35 + 0.55 * (lit - floor(lit)) }
            if (m.fill ?? 0) < 1.0 / 3 && Double(c) < lit { color = ledRed }
            if m.fill == 0 && c == 0 { color = ledRed; alpha = 1 }
        }
        for r in 0..<barRows {
            // backing up over the internet or Tailscale: the top-right LED stays orange (mobile data, slower);
            // the red scanner still passes through that column in the rows below
            if c == barCols - 1, r == barRows - 1, let route = remoteRoute(m) { routeColor(route).setFill() }
            // a mirror is down: the bottom-right LED turns red (the whole bar blinks red only for the main server)
            else if c == barCols - 1, r == 0, m.mirrorDown, m.mode != .failed { ledRed.setFill() }
            else { color.withAlphaComponent(alpha).setFill() }
            NSBezierPath(ovalIn: NSRect(x: CGFloat(c) * (barDot + barGap), y: CGFloat(r) * (barDot + barGap), width: barDot, height: barDot)).fill()
        }
    }
}

/// The handler runs at draw time, so labelColor follows the light/dark appearance.
func barImage(_ m: Model, t: Double) -> NSImage {
    NSImage(size: barSize, flipped: false) { _ in drawBar(m, t: t, fg: .labelColor); return true }
}

/// The route of a running backup when it is not the home network, else nil.
func remoteRoute(_ m: Model) -> String? {
    guard m.mode == .running, let r = m.route, routeLabel(r) != "LAN" else { return nil }
    return r
}

/// Scanner LED that moves 0, 1, … n-1, n-2, … 1, 0 – one column per step, reaching both ends.
func scanPosition(_ step: Double, _ n: Int) -> Int {
    let i = Int(step) % (2 * (n - 1))
    return i < n ? i : 2 * (n - 1) - i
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
    let warn = m.mode == .failed || (m.mode == .idle && (m.fill.map { $0 < 1.0 / 3 } ?? false))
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
                    let pos = scanPosition(t * 9, pCols)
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
