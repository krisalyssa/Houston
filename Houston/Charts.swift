import Cocoa

/// A simple line chart drawn with Core Graphics.
final class LineChartView: NSView {
    private var dataPoints: [Double] = []
    private let lineWidth: CGFloat = 2.0
    private let pointSize: CGFloat = 4.0
    private let inset: CGFloat = 10.0

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(bounds)

        drawGrid(context: context)
        if !dataPoints.isEmpty {
            drawDataLine(context: context)
        }
    }

    func updateData(_ newData: [Double]) {
        dataPoints = newData
        needsDisplay = true
    }

    // Plot area: left margin reserved for value labels.
    private var plotArea: CGRect {
        CGRect(x: 34, y: inset,
               width: max(bounds.width - 42, 1),
               height: max(bounds.height - 2 * inset, 1))
    }

    private func drawGrid(context: CGContext) {
        let area = plotArea
        context.setStrokeColor(NSColor.separatorColor.cgColor)
        context.setLineWidth(0.5)

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        let minValue = dataPoints.min() ?? 0
        let maxValue = dataPoints.max() ?? 1
        let flat = abs(maxValue - minValue) < 0.000001

        // Horizontal grid lines with value labels (max at top).
        let hLines = 5
        for i in 0...hLines {
            let t = CGFloat(i) / CGFloat(hLines)
            let y = area.minY + area.height * (1 - t)
            context.move(to: CGPoint(x: area.minX, y: y))
            context.addLine(to: CGPoint(x: area.maxX, y: y))
            context.strokePath()

            let value = flat ? maxValue : minValue + (maxValue - minValue) * Double(1 - t)
            drawLabel(String(format: "%.1f", value),
                      at: CGPoint(x: area.minX - 6, y: y),
                      attributes: attributes, rightAligned: true)
        }

        // Vertical grid lines.
        let vLines = 5
        for i in 0...vLines {
            let x = area.minX + area.width * CGFloat(i) / CGFloat(vLines)
            context.move(to: CGPoint(x: x, y: area.minY))
            context.addLine(to: CGPoint(x: x, y: area.maxY))
            context.strokePath()
        }

        // Sample-index labels along the bottom.
        if !dataPoints.isEmpty {
            let count = dataPoints.count
            for i in 0...vLines {
                let x = area.minX + area.width * CGFloat(i) / CGFloat(vLines)
                let sample = Int((Double(count) - 1) * Double(i) / Double(vLines))
                drawLabel("\(sample)",
                          at: CGPoint(x: x, y: area.minY - 5),
                          attributes: attributes, rightAligned: false)
            }
        }
    }

    private func drawLabel(_ text: String, at point: CGPoint,
                           attributes: [NSAttributedString.Key: Any],
                           rightAligned: Bool) {
        let nsText = text as NSString
        let size = nsText.size(withAttributes: attributes)
        var origin = point
        origin.x -= rightAligned ? size.width : size.width / 2
        origin.y -= size.height / 2
        nsText.draw(at: origin, withAttributes: attributes)
    }

    private func drawDataLine(context: CGContext) {
        let area = plotArea
        let count = dataPoints.count
        guard count > 0 else { return }

        let minValue = dataPoints.min() ?? 0
        let maxValue = dataPoints.max() ?? 1
        let flat = abs(maxValue - minValue) < 0.000001

        func point(at i: Int) -> CGPoint {
            let x = count == 1
                ? area.midX
                : area.minX + area.width * CGFloat(i) / CGFloat(count - 1)
            let y: CGFloat
            if flat {
                y = area.midY
            } else {
                let t = CGFloat((dataPoints[i] - minValue) / (maxValue - minValue))
                y = area.minY + area.height * t
            }
            return CGPoint(x: x, y: y)
        }

        context.setStrokeColor(NSColor.systemBlue.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineJoin(.round)

        context.move(to: point(at: 0))
        if count > 1 {
            for i in 1..<count {
                context.addLine(to: point(at: i))
            }
        }
        context.strokePath()

        // Point markers only when sparse enough to stay legible.
        if count <= 200 {
            context.setFillColor(NSColor.systemBlue.cgColor)
            for i in 0..<count {
                let p = point(at: i)
                context.fillEllipse(in: CGRect(x: p.x - pointSize / 2,
                                               y: p.y - pointSize / 2,
                                               width: pointSize, height: pointSize))
            }
        }
    }
}