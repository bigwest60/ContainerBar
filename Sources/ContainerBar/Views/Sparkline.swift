import SwiftUI

/// A tiny line/area chart for a rolling series of values, Docker-monitor
/// style: scaled to the series maximum so movement is always visible.
struct Sparkline: View {
    let values: [Double]
    var color: Color = .accentColor
    /// If set, the area under the line is filled with this opacity.
    var areaOpacity: Double? = nil
    var lineWidth: CGFloat = 1.25

    private enum Content {
        case baseline
        case chart(line: Path, area: Path?)
    }

    var body: some View {
        GeometryReader { geo in
            switch content(in: geo.size) {
            case .baseline:
                Path { path in
                    path.move(to: CGPoint(x: 0, y: geo.size.height - 0.5))
                    path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height - 0.5))
                }
                .stroke(color.opacity(0.25), lineWidth: 1)
            case .chart(let line, let area):
                ZStack(alignment: .topLeading) {
                    if let area {
                        area.fill(color.opacity(areaOpacity ?? 0))
                    }
                    line.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineJoin: .round))
                }
            }
        }
    }

    private func content(in size: CGSize) -> Content {
        guard values.count >= 2, size.width > 1, size.height > 1 else {
            return .baseline
        }
        let maxV = max(values.max() ?? 1, .ulpOfOne)
        let stepX = size.width / CGFloat(values.count - 1)
        let line = Self.linePath(values: values, size: size, maxV: maxV, stepX: stepX)

        var area: Path?
        if areaOpacity != nil {
            var filled = line
            filled.addLine(to: CGPoint(x: size.width, y: size.height))
            filled.addLine(to: CGPoint(x: 0, y: size.height))
            filled.closeSubpath()
            area = filled
        }
        return .chart(line: line, area: area)
    }

    private static func linePath(values: [Double], size: CGSize, maxV: Double, stepX: CGFloat) -> Path {
        func y(_ value: Double) -> CGFloat {
            size.height * (1 - CGFloat(value / maxV))
        }
        var line = Path()
        line.move(to: CGPoint(x: 0, y: y(values[0])))
        for (index, value) in values.enumerated() where index > 0 {
            line.addLine(to: CGPoint(x: CGFloat(index) * stepX, y: y(value)))
        }
        return line
    }
}

/// A slowly pulsing dot, used to signal live network traffic on a container row.
struct ActivityPulse: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = t.truncatingRemainder(dividingBy: 2) / 2  // 0...1 over 2s
            Circle()
                .fill(Color.blue)
                .frame(width: 5, height: 5)
                .opacity(0.35 + 0.65 * abs(sin(phase * .pi)))
        }
        .help("Active network traffic")
    }
}
