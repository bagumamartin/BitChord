import SwiftUI

// MARK: - Mood tile artwork

/// A mood's still artwork for a Find Your Mood tile: a flat colour field with
/// the mood's pale outline emblem, drawn at its rest phase.
///
/// Port of upstream `MoodArt` (TopPicksShelf.kt) with `square = true` and
/// `still = true` — the variant the Find Your Mood shelf and the Show All grid
/// draw. The emblem sits in a square frame at 70% of the tile's width, centred;
/// the stroke is upstream's 2dp on its 150dp tile, scaled to this tile's width.
/// Each emblem is drawn at its `stillPhase`: the start of its loop, where
/// nearly every one is whole and at rest.
///
/// The view fills the proposed size and draws no logo and applies no clipping;
/// the tile that hosts it clips and overlays the logo.
struct MoodTileArtwork: View {
    let mood: FindYourMood

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height

            // Flat background across the whole tile.
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(mood.backgroundColor)
            )

            // The emblem's square: 70% of the width, centred both ways.
            let side = w * 0.70
            let frame = MoodFrame(
                left: (w - side) / 2,
                top: (h - side) / 2,
                side: side
            )

            // Upstream's 2dp stroke on its 150dp shelf card, as a share of
            // the tile's width so the line weight holds at any tile size.
            let strokeWidth = w * (2.0 / 150.0)
            let strokeStyle = StrokeStyle(
                lineWidth: strokeWidth,
                lineCap: .round,
                lineJoin: .round
            )

            drawEmblem(
                mood,
                in: &context,
                frame: frame,
                phase: mood.stillPhase,
                color: mood.strokeColor,
                strokeStyle: strokeStyle,
                strokeWidth: strokeWidth
            )
        }
    }
}

// MARK: - Still phase

extension FindYourMood {
    /// Where in its loop the emblem is drawn when it holds still: its start,
    /// where nearly every one is whole and at rest, but for the two that are
    /// only part-way drawn there. Port of upstream `TopPickMood.stillPhase`.
    var stillPhase: CGFloat {
        switch self {
        case .fitness: return 0.55 // The pulse partway along the trace.
        case .work:    return 0.6  // A line half typed, with the cursor showing.
        default:       return 0
        }
    }
}

// MARK: - Frame geometry

/// The emblem's square, in tile points; `x` and `y` take shares of its side.
/// Port of upstream `Frame` (TopPicksShelf.kt).
struct MoodFrame {
    let left: CGFloat
    let top: CGFloat
    let side: CGFloat

    func x(_ f: CGFloat) -> CGFloat { left + side * f }
    func y(_ f: CGFloat) -> CGFloat { top + side * f }
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: self.x(x), y: self.y(y)) }
    var center: CGPoint { at(0.5, 0.5) }
}

// MARK: - Emblem drawing

/// Draws one mood's emblem at `phase` into `context`. Port of upstream
/// `DrawScope.drawEmblem` (TopPicksShelf.kt), restricted to the phases the
/// still artwork uses.
private func drawEmblem(
    _ mood: FindYourMood,
    in context: inout GraphicsContext,
    frame f: MoodFrame,
    phase: CGFloat,
    color: Color,
    strokeStyle: StrokeStyle,
    strokeWidth: CGFloat
) {
    let side = f.side
    let tau = 2 * CGFloat.pi

    switch mood {
    case .energy:
        // Apple's slanted bolt. At rest there is no strobe echo.
        let path = boltPath(f)
        context.stroke(path, with: .color(color), style: strokeStyle)

    case .relax:
        // Three stones, balanced and swaying a little out of step.
        let stones: [(cy: CGFloat, width: CGFloat, height: CGFloat)] = [
            (0.17, 0.44, 0.18),
            (0.38, 0.68, 0.28),
            (0.66, 0.84, 0.36),
        ]
        for (index, stone) in stones.enumerated() {
            let sway = wave(phase, CGFloat(index) * 0.22)
            let center = CGPoint(x: f.x(0.5 + 0.015 * sway), y: f.y(stone.cy))
            let rect = CGRect(
                x: center.x - side * stone.width / 2,
                y: center.y - side * stone.height / 2,
                width: side * stone.width,
                height: side * stone.height
            )
            let oval = Path(ellipseIn: rect)
            let transform = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: 4 * sway * .pi / 180)
                .translatedBy(x: -center.x, y: -center.y)
            context.stroke(oval.applying(transform), with: .color(color), style: strokeStyle)
        }

    case .feelingBlue:
        // The spiral, whole at rest.
        context.stroke(spiralPath(f), with: .color(color), style: strokeStyle)

    case .feelGood:
        // The four-pointed star; at rest the pulse is 1 and the twist is 0.
        context.stroke(starPath(f), with: .color(color), style: strokeStyle)

    case .focus:
        // Rings drawn in toward the centre; at rest, three visible rings and
        // a fourth faded out at the edge.
        for i in 0..<4 {
            let share = (CGFloat(i) + 1 - phase) / 4
            let alpha = edgeFade(share)
            guard alpha > 0 else { continue }
            let radius = side * 0.5 * share
            let circle = Path(ellipseIn: CGRect(
                x: f.center.x - radius, y: f.center.y - radius,
                width: radius * 2, height: radius * 2
            ))
            context.stroke(circle, with: .color(color.opacity(alpha)), style: strokeStyle)
        }

    case .heartbreak:
        // The heart, its dashes marching; at rest the dash phase is zero.
        let dash = side * 0.075
        let gap = side * 0.055
        let dashed = StrokeStyle(
            lineWidth: strokeWidth,
            lineCap: .round,
            lineJoin: .round,
            dash: [dash, gap],
            dashPhase: -phase * (dash + gap) * 2
        )
        context.stroke(heartPath(f), with: .color(color), style: dashed)

    case .love:
        // The heart; at rest the beat is 1.
        context.stroke(heartPath(f), with: .color(color), style: strokeStyle)

    case .afterHours:
        // A crescent and three twinkling sparkles.
        drawCrescent(
            in: &context,
            discCenter: f.at(0.42, 0.52),
            discRadius: side * 0.34,
            biteCenter: f.at(0.42 + 0.34 * 0.5, 0.52 - 0.34 * 0.3),
            biteRadius: side * 0.34 * 0.88,
            color: color,
            strokeStyle: strokeStyle
        )
        let sparkles: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [
            (0.80, 0.22, 0.07),
            (0.86, 0.58, 0.05),
            (0.68, 0.82, 0.04),
        ]
        for (index, sparkle) in sparkles.enumerated() {
            let twinkle = 0.25 + 0.75 * (0.5 + 0.5 * wave(phase, CGFloat(index) / 3))
            let path = sparklePath(center: f.at(sparkle.x, sparkle.y), r: side * sparkle.r)
            context.stroke(path, with: .color(color.opacity(twinkle)), style: strokeStyle)
        }

    case .aloneTime:
        // A drop's ripples spreading out across still water.
        let center = f.at(0.5, 0.55)
        for i in 0..<4 {
            let share = (CGFloat(i) + phase) / 4
            let rx = side * 0.5 * share
            let alpha = edgeFade(share)
            guard alpha > 0, rx > 0 else { continue }
            let oval = Path(ellipseIn: CGRect(
                x: center.x - rx,
                y: center.y - rx * 0.42,
                width: rx * 2,
                height: rx * 0.84
            ))
            context.stroke(oval, with: .color(color.opacity(alpha)), style: strokeStyle)
        }

    case .chill:
        // Three waves rolling slowly sideways, clipped to the frame.
        context.clip(to: Path(CGRect(x: f.left, y: f.top, width: side, height: side)))
        for (row, y) in [0.32, 0.5, 0.68].enumerated() {
            var path = Path()
            for k in 0...80 {
                let u = CGFloat(k) / 80
                let py = y + 0.05 * sin(tau * (u / 0.33 - phase - CGFloat(row) * 0.15))
                let point = CGPoint(x: f.x(u), y: f.y(py))
                if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(color), style: strokeStyle)
        }

    case .commuting:
        // A road to the horizon, its centre line rushing toward you.
        strokeLine(&context, from: f.at(0.06, 0.95), to: f.at(0.44, 0.14), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.94, 0.95), to: f.at(0.56, 0.14), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.15, 0.14), to: f.at(0.85, 0.14), color: color, style: strokeStyle)
        for k in 0..<5 {
            let u = (CGFloat(k) / 5 + phase).truncatingRemainder(dividingBy: 1)
            let y0 = 0.18 + 0.77 * u * u
            let y1 = min(y0 + 0.02 + 0.08 * u, 0.95)
            strokeLine(
                &context,
                from: f.at(0.5, y0),
                to: f.at(0.5, y1),
                color: color.opacity(edgeFade(u)),
                style: strokeStyle
            )
        }

    case .eatingCooking:
        // A bowl with steam curling up off it.
        let bowlRect = CGRect(
            x: f.x(0.12), y: f.y(0.25),
            width: f.x(0.88) - f.x(0.12),
            height: f.y(0.95) - f.y(0.25)
        )
        context.stroke(
            ellipticalArc(in: bowlRect, startDegrees: 0, sweepDegrees: 180),
            with: .color(color),
            style: strokeStyle
        )
        strokeLine(&context, from: f.at(0.05, 0.6), to: f.at(0.95, 0.6), color: color, style: strokeStyle)
        for (index, x) in [0.36, 0.5, 0.64].enumerated() {
            let rise = (phase + CGFloat(index) / 3).truncatingRemainder(dividingBy: 1)
            var path = Path()
            for k in 0...30 {
                let u = CGFloat(k) / 30
                let px = x + 0.035 * sin(tau * (u * 1.2 + rise))
                let py = 0.5 - 0.3 * u - 0.1 * rise
                let point = CGPoint(x: f.x(px), y: f.y(py))
                if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(
                path,
                with: .color(color.opacity(sin(.pi * rise))),
                style: strokeStyle
            )
        }

    case .evening:
        // The sun sinking behind the horizon; at rest it sits on the line.
        let horizon = 0.62
        let sink = 0.1 * (0.5 - 0.5 * cos(tau * phase))
        // Horizon lines first, so the clipped sun goes behind them.
        strokeLine(&context, from: f.at(0.04, horizon), to: f.at(0.96, horizon), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.2, horizon + 0.11), to: f.at(0.8, horizon + 0.11), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.36, horizon + 0.22), to: f.at(0.64, horizon + 0.22), color: color, style: strokeStyle)
        context.clip(to: Path(CGRect(
            x: f.left - side, y: f.top - side,
            width: side * 3, height: f.y(horizon) - (f.top - side)
        )))
        let sunRadius = side * 0.26
        let sunCenter = f.at(0.5, horizon - 0.02 + sink)
        context.stroke(
            Path(ellipseIn: CGRect(
                x: sunCenter.x - sunRadius, y: sunCenter.y - sunRadius,
                width: sunRadius * 2, height: sunRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )

    case .fitness:
        // A heartbeat trace, a bright pulse running along it. At rest the
        // pulse sits partway along the trace.
        let points: [(CGFloat, CGFloat)] = [
            (0, 0.55), (0.28, 0.55), (0.36, 0.42), (0.44, 0.76),
            (0.52, 0.18), (0.6, 0.84), (0.67, 0.55), (1, 0.55),
        ]
        let tracePoints = points.map { f.at($0.0, $0.1) }
        var trace = Path()
        for (index, point) in tracePoints.enumerated() {
            if index == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
        }
        context.stroke(trace, with: .color(color.opacity(0.3)), style: strokeStyle)

        let totalLength = polylineLength(tracePoints)
        let head = phase * 1.4 * totalLength
        let from = max(head - 0.45 * totalLength, 0)
        let to = min(head, totalLength)
        guard to > from else { return }
        let segment = polylineSegment(points: tracePoints, from: from, to: to)
        context.stroke(segment, with: .color(color), style: strokeStyle)

    case .gaming:
        // Squares inside squares; at rest they sit axis-aligned.
        for (index, size) in [0.9, 0.62, 0.34].enumerated() {
            let turn = (index % 2 == 0 ? 1 : -1) * phase * 90 * .pi / 180
            let rect = CGRect(
                x: f.x(0.5 - size / 2), y: f.y(0.5 - size / 2),
                width: side * size, height: side * size
            )
            let square = Path(rect)
            if turn != 0 {
                let transform = CGAffineTransform(translationX: f.center.x, y: f.center.y)
                    .rotated(by: turn)
                    .translatedBy(x: -f.center.x, y: -f.center.y)
                context.stroke(square.applying(transform), with: .color(color), style: strokeStyle)
            } else {
                context.stroke(square, with: .color(color), style: strokeStyle)
            }
        }

    case .home:
        // A house with a door and a lamp in the window.
        let housePoints: [(CGFloat, CGFloat)] = [
            (0.5, 0.1), (0.94, 0.5), (0.82, 0.5), (0.82, 0.92),
            (0.18, 0.92), (0.18, 0.5), (0.06, 0.5),
        ]
        var house = Path()
        for (index, point) in housePoints.enumerated() {
            let p = f.at(point.0, point.1)
            if index == 0 { house.move(to: p) } else { house.addLine(to: p) }
        }
        house.closeSubpath()
        context.stroke(house, with: .color(color), style: strokeStyle)

        let door = Path(CGRect(
            x: f.x(0.41), y: f.y(0.66),
            width: side * 0.18, height: side * 0.26
        ))
        context.stroke(door, with: .color(color), style: strokeStyle)

        // The lamp: a soft fill under the window's outline.
        let glow = 0.5 + 0.5 * wave(phase, 0)
        let windowRect = CGRect(
            x: f.x(0.27), y: f.y(0.56),
            width: side * 0.1, height: side * 0.1
        )
        context.fill(Path(windowRect), with: .color(color.opacity(0.15 + 0.45 * glow)))
        context.stroke(Path(windowRect), with: .color(color), style: strokeStyle)

    case .morning:
        // The sun coming up, its rays turning; at rest they sit at their start.
        let horizon = 0.72
        let sunY = horizon - 0.03 - 0.05 * (0.5 + 0.5 * wave(phase, 0))
        let sun = f.at(0.5, sunY)
        // Horizon line first, so the clipped sun and rays go behind it.
        strokeLine(&context, from: f.at(0.04, horizon), to: f.at(0.96, horizon), color: color, style: strokeStyle)
        context.clip(to: Path(CGRect(
            x: f.left - side, y: f.top - side,
            width: side * 3, height: f.y(horizon) - (f.top - side)
        )))
        let sunRadius = side * 0.2
        context.stroke(
            Path(ellipseIn: CGRect(
                x: sun.x - sunRadius, y: sun.y - sunRadius,
                width: sunRadius * 2, height: sunRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )
        for k in 0..<9 {
            let angle = CGFloat.pi + (CGFloat(k) + 0.5) * .pi / 9 + phase * 0.35
            let a = CGPoint(
                x: sun.x + side * 0.28 * cos(angle),
                y: sun.y + side * 0.28 * sin(angle)
            )
            let b = CGPoint(
                x: sun.x + side * 0.38 * cos(angle),
                y: sun.y + side * 0.38 * sin(angle)
            )
            strokeLine(&context, from: a, to: b, color: color, style: strokeStyle)
        }

    case .motivation:
        // Chevrons climbing up and out of the frame.
        for k in 0..<3 {
            let u = (CGFloat(k) / 3 + phase).truncatingRemainder(dividingBy: 1)
            let y = 0.82 - 0.66 * u
            var path = Path()
            path.move(to: f.at(0.22, y + 0.17))
            path.addLine(to: f.at(0.5, y))
            path.addLine(to: f.at(0.78, y + 0.17))
            context.stroke(
                path,
                with: .color(color.opacity(sin(.pi * u))),
                style: strokeStyle
            )
        }

    case .outdoors:
        // A mountain ridge, its baseline, and the sun.
        let ridgePoints: [(CGFloat, CGFloat)] = [
            (0.02, 0.86), (0.36, 0.36), (0.55, 0.62), (0.7, 0.44), (0.98, 0.86),
        ]
        var ridge = Path()
        for (index, point) in ridgePoints.enumerated() {
            let p = f.at(point.0, point.1)
            if index == 0 { ridge.move(to: p) } else { ridge.addLine(to: p) }
        }
        context.stroke(ridge, with: .color(color), style: strokeStyle)
        strokeLine(&context, from: f.at(0.02, 0.86), to: f.at(0.98, 0.86), color: color, style: strokeStyle)
        let sunX = 0.78 + 0.02 * wave(phase, 0.25)
        let sunY = 0.2 + 0.02 * wave(phase, 0)
        let sunRadius = side * 0.09
        let sunCenter = f.at(sunX, sunY)
        context.stroke(
            Path(ellipseIn: CGRect(
                x: sunCenter.x - sunRadius, y: sunCenter.y - sunRadius,
                width: sunRadius * 2, height: sunRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )

    case .party:
        // Confetti stars, spinning and popping; at rest they hold their pop.
        let stars: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [
            (0.24, 0.24, 0.14), (0.72, 0.18, 0.11), (0.52, 0.5, 0.17),
            (0.2, 0.72, 0.1), (0.8, 0.66, 0.13), (0.56, 0.88, 0.08),
        ]
        for (index, star) in stars.enumerated() {
            let pop = 0.85 + 0.15 * wave(phase, CGFloat(index) / 6)
            let spin = (index % 2 == 0 ? 1 : -1) * phase * 360 * .pi / 180
            let center = f.at(star.x, star.y)
            let path = fivePointStarPath(center: center, r: side * star.r)
            let transform = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: spin)
                .scaledBy(x: pop, y: pop)
                .translatedBy(x: -center.x, y: -center.y)
            context.stroke(path.applying(transform), with: .color(color), style: strokeStyle)
        }

    case .sleep:
        // A closed eye, breathing; at rest the breath is 1.
        let breath = 1 + 0.04 * wave(phase, 0)
        let transform = CGAffineTransform(translationX: f.center.x, y: f.center.y)
            .scaledBy(x: breath, y: breath)
            .translatedBy(x: -f.center.x, y: -f.center.y)

        let eyeRect = CGRect(
            x: f.x(0.12), y: f.y(0.2),
            width: f.x(0.88) - f.x(0.12),
            height: f.y(0.66) - f.y(0.2)
        )
        let eye = ellipticalArc(in: eyeRect, startDegrees: 10, sweepDegrees: 160)
        context.stroke(eye.applying(transform), with: .color(color), style: strokeStyle)

        for k in 0..<5 {
            let angle = (30 + CGFloat(k) * 30) * .pi / 180
            let base = CGPoint(
                x: f.x(0.5 + 0.38 * cos(angle)),
                y: f.y(0.43 + 0.23 * sin(angle))
            )
            let tip = CGPoint(
                x: base.x + side * 0.08 * cos(angle),
                y: base.y + side * 0.1 * sin(angle)
            )
            var lash = Path()
            lash.move(to: base)
            lash.addLine(to: tip)
            context.stroke(lash.applying(transform), with: .color(color), style: strokeStyle)
        }

    case .social:
        // Two circles drifting together and apart.
        let gap = 0.12 + 0.07 * wave(phase, 0)
        let radius = side * 0.27
        for sign in [-1 as CGFloat, 1] {
            let center = f.at(0.5 + sign * gap, 0.5)
            context.stroke(
                Path(ellipseIn: CGRect(
                    x: center.x - radius, y: center.y - radius,
                    width: radius * 2, height: radius * 2
                )),
                with: .color(color),
                style: strokeStyle
            )
        }

    case .sports:
        // A ball, spinning; at rest the seam circles sit at their start.
        let r = side * 0.44
        let ballRect = CGRect(
            x: f.center.x - r, y: f.center.y - r,
            width: r * 2, height: r * 2
        )
        context.stroke(Path(ellipseIn: ballRect), with: .color(color), style: strokeStyle)

        // The two seam arcs, clipped to the ball. Drawn in a layer so the
        // clip does not affect the rest of the emblem.
        context.drawLayer { subcontext in
            subcontext.clip(to: Path(ellipseIn: ballRect))
            let transform = CGAffineTransform(translationX: f.center.x, y: f.center.y)
                .rotated(by: phase * 360 * .pi / 180)
                .translatedBy(x: -f.center.x, y: -f.center.y)
            for sign in [-1 as CGFloat, 1] {
                let seamCenter = CGPoint(
                    x: f.center.x + sign * r * 1.25,
                    y: f.center.y
                )
                let seamRadius = r * 0.95
                let seam = Path(ellipseIn: CGRect(
                    x: seamCenter.x - seamRadius, y: seamCenter.y - seamRadius,
                    width: seamRadius * 2, height: seamRadius * 2
                ))
                subcontext.stroke(seam.applying(transform), with: .color(color), style: strokeStyle)
            }
        }

    case .summertime:
        // The sun and its twelve rays; at rest the rays sit at their start.
        let sunRadius = side * 0.22
        context.stroke(
            Path(ellipseIn: CGRect(
                x: f.center.x - sunRadius, y: f.center.y - sunRadius,
                width: sunRadius * 2, height: sunRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )
        let rotation = phase * 30 * .pi / 180
        for k in 0..<12 {
            let angle = CGFloat(k) * tau / 12 + rotation
            let a = CGPoint(
                x: f.center.x + side * 0.31 * cos(angle),
                y: f.center.y + side * 0.31 * sin(angle)
            )
            let b = CGPoint(
                x: f.center.x + side * 0.46 * cos(angle),
                y: f.center.y + side * 0.46 * sin(angle)
            )
            strokeLine(&context, from: a, to: b, color: color, style: strokeStyle)
        }

    case .holiday:
        // A snowflake, turning; at rest it sits at its start.
        let rotation = phase * 60 * .pi / 180
        for k in 0..<6 {
            let angle = CGFloat(k) * tau / 6 + rotation
            let dir = CGPoint(x: cos(angle), y: sin(angle))
            func point(_ d: CGFloat) -> CGPoint {
                CGPoint(x: f.center.x + side * d * dir.x, y: f.center.y + side * d * dir.y)
            }
            strokeLine(&context, from: f.center, to: point(0.46), color: color, style: strokeStyle)
            for d in [0.22, 0.34] {
                let base = point(d)
                for turn in [-0.785, 0.785] {
                    let a = angle + turn
                    let tip = CGPoint(
                        x: base.x + side * 0.1 * cos(a),
                        y: base.y + side * 0.1 * sin(a)
                    )
                    strokeLine(&context, from: base, to: tip, color: color, style: strokeStyle)
                }
            }
        }

    case .weekend:
        // A record spinning; at rest the grooves sit at their start.
        let outerRadius = side * 0.46
        context.stroke(
            Path(ellipseIn: CGRect(
                x: f.center.x - outerRadius, y: f.center.y - outerRadius,
                width: outerRadius * 2, height: outerRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )
        let innerRadius = side * 0.16
        context.stroke(
            Path(ellipseIn: CGRect(
                x: f.center.x - innerRadius, y: f.center.y - innerRadius,
                width: innerRadius * 2, height: innerRadius * 2
            )),
            with: .color(color),
            style: strokeStyle
        )
        let dotRadius = side * 0.025
        context.fill(
            Path(ellipseIn: CGRect(
                x: f.center.x - dotRadius, y: f.center.y - dotRadius,
                width: dotRadius * 2, height: dotRadius * 2
            )),
            with: .color(color)
        )
        let rotation = phase * 360 * .pi / 180
        for r in [0.36, 0.27] {
            let radius = side * r
            for start in [200 as CGFloat, 20] {
                var arc = Path()
                addComposeArc(
                    to: &arc,
                    center: f.center,
                    radius: radius,
                    startDegrees: start,
                    sweepDegrees: 70
                )
                if rotation != 0 {
                    let transform = CGAffineTransform(translationX: f.center.x, y: f.center.y)
                        .rotated(by: rotation)
                        .translatedBy(x: -f.center.x, y: -f.center.y)
                    context.stroke(arc.applying(transform), with: .color(color), style: strokeStyle)
                } else {
                    context.stroke(arc, with: .color(color), style: strokeStyle)
                }
            }
        }

    case .wellbeing:
        // A lotus, its petals opening with each breath.
        let open = 0.85 + 0.15 * wave(phase, 0)
        let base = f.at(0.5, 0.84)
        for angle in [-62 as CGFloat, -31, 0, 31, 62] {
            let rotation = angle * open * .pi / 180
            var petal = Path()
            petal.move(to: base)
            petal.addQuadCurve(
                to: f.at(0.5, 0.14 + (1 - open) * 0.3),
                control: f.at(0.66, 0.52)
            )
            petal.addQuadCurve(
                to: base,
                control: f.at(0.34, 0.52)
            )
            let transform = CGAffineTransform(translationX: base.x, y: base.y)
                .rotated(by: rotation)
                .translatedBy(x: -base.x, y: -base.y)
            context.stroke(petal.applying(transform), with: .color(color), style: strokeStyle)
        }

    case .work:
        // A laptop, a line of text being typed and the cursor blinking.
        let screenRect = CGRect(
            x: f.x(0.16), y: f.y(0.18),
            width: side * 0.68, height: side * 0.48
        )
        context.stroke(
            Path(roundedRect: screenRect, cornerRadius: side * 0.03),
            with: .color(color),
            style: strokeStyle
        )
        strokeLine(&context, from: f.at(0.04, 0.78), to: f.at(0.96, 0.78), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.16, 0.66), to: f.at(0.04, 0.78), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.84, 0.66), to: f.at(0.96, 0.78), color: color, style: strokeStyle)

        let typed = 0.28 + 0.36 * min(phase * 1.25, 1)
        strokeLine(&context, from: f.at(0.28, 0.36), to: f.at(0.64, 0.36), color: color, style: strokeStyle)
        strokeLine(&context, from: f.at(0.28, 0.48), to: f.at(typed, 0.48), color: color, style: strokeStyle)
        if Int(phase * 4) % 2 == 0 {
            strokeLine(
                &context,
                from: f.at(typed + 0.04, 0.43),
                to: f.at(typed + 0.04, 0.53),
                color: color,
                style: strokeStyle
            )
        }
    }
}

// MARK: - Shape helpers

/// `sin(2π * (phase + offset))` — upstream's `wave` (TopPicksShelf.kt).
private func wave(_ phase: CGFloat, _ offset: CGFloat) -> CGFloat {
    sin(2 * .pi * (phase + offset))
}

/// Fades a ring in at the outer edge and out at the centre. Port of upstream
/// `edgeFade` (TopPicksShelf.kt).
private func edgeFade(_ share: CGFloat) -> CGFloat {
    let result: CGFloat
    if share > 0.85 { result = (1 - share) / 0.15 }
    else if share < 0.15 { result = share / 0.15 }
    else { result = 1 }
    return min(max(result, 0), 1)
}

/// Strokes a straight line between two points.
private func strokeLine(
    _ context: inout GraphicsContext,
    from: CGPoint,
    to: CGPoint,
    color: Color,
    style: StrokeStyle
) {
    var path = Path()
    path.move(to: from)
    path.addLine(to: to)
    context.stroke(path, with: .color(color), style: style)
}

/// Adds a circular arc matching Compose's `drawArc` semantics: angles in
/// degrees, 0° at 3 o'clock, positive sweep clockwise (screen y-down).
private func addComposeArc(
    to path: inout Path,
    center: CGPoint,
    radius: CGFloat,
    startDegrees: CGFloat,
    sweepDegrees: CGFloat
) {
    // Both drawing surfaces use downward-positive screen coordinates.
    path.addRelativeArc(center: center, radius: radius,
                        startAngle: .degrees(Double(startDegrees)),
                        delta: .degrees(Double(sweepDegrees)))
}

/// An elliptical arc bounded by `rect`, from `startDegrees` sweeping
/// `sweepDegrees` clockwise (Compose `arcTo` semantics), approximated with
/// line segments.
private func ellipticalArc(
    in rect: CGRect,
    startDegrees: CGFloat,
    sweepDegrees: CGFloat
) -> Path {
    var path = Path()
    let cx = rect.midX
    let cy = rect.midY
    let rx = rect.width / 2
    let ry = rect.height / 2
    let start = startDegrees * .pi / 180
    let sweep = sweepDegrees * .pi / 180
    let steps = 64
    for i in 0...steps {
        let t = start + sweep * CGFloat(i) / CGFloat(steps)
        let point = CGPoint(x: cx + rx * cos(t), y: cy + ry * sin(t))
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    return path
}

/// The total length of a polyline through `points`.
private func polylineLength(_ points: [CGPoint]) -> CGFloat {
    guard points.count > 1 else { return 0 }
    var total: CGFloat = 0
    for i in 0..<(points.count - 1) {
        total += hypot(points[i + 1].x - points[i].x, points[i + 1].y - points[i].y)
    }
    return total
}

/// The portion of a polyline between two distances along its length, as a
/// new path. Used for Fitness's pulse segment in place of Compose's
/// `PathMeasure.getSegment`.
private func polylineSegment(
    points: [CGPoint],
    from startDist: CGFloat,
    to endDist: CGFloat
) -> Path {
    var path = Path()
    var cumulative: CGFloat = 0
    var started = false

    for i in 0..<(points.count - 1) {
        let p1 = points[i]
        let p2 = points[i + 1]
        let segmentLength = hypot(p2.x - p1.x, p2.y - p1.y)
        guard segmentLength > 0 else { continue }
        let segStart = cumulative
        let segEnd = cumulative + segmentLength

        if segEnd >= startDist && segStart <= endDist {
            let localStart = max(startDist - segStart, 0)
            let localEnd = min(endDist - segStart, segmentLength)
            let t1 = localStart / segmentLength
            let t2 = localEnd / segmentLength
            let startPoint = CGPoint(
                x: p1.x + (p2.x - p1.x) * t1,
                y: p1.y + (p2.y - p1.y) * t1
            )
            let endPoint = CGPoint(
                x: p1.x + (p2.x - p1.x) * t2,
                y: p1.y + (p2.y - p1.y) * t2
            )
            if !started {
                path.move(to: startPoint)
                started = true
            } else {
                path.addLine(to: startPoint)
            }
            path.addLine(to: endPoint)
        }

        cumulative = segEnd
        if cumulative > endDist { break }
    }

    return path
}

// MARK: - Emblem paths

/// Apple's slanted bolt, corner by corner off their artwork. Port of upstream
/// `bolt` (TopPicksShelf.kt).
private func boltPath(_ f: MoodFrame) -> Path {
    let points: [(CGFloat, CGFloat)] = [
        (0.486, 0.123), (0.886, 0.123), (0.532, 0.509), (0.877, 0.509),
        (0.114, 0.895), (0.409, 0.614), (0.105, 0.614),
    ]
    var path = Path()
    for (index, point) in points.enumerated() {
        let p = f.at(point.0, point.1)
        if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    path.closeSubpath()
    return path
}

/// Four points joined by inward curves. Port of upstream `star`.
private func starPath(_ f: MoodFrame) -> Path {
    var path = Path()
    path.move(to: f.at(0.5, 0.06))
    path.addQuadCurve(to: f.at(0.94, 0.5), control: f.at(0.56, 0.44))
    path.addQuadCurve(to: f.at(0.5, 0.94), control: f.at(0.56, 0.56))
    path.addQuadCurve(to: f.at(0.06, 0.5), control: f.at(0.44, 0.56))
    path.addQuadCurve(to: f.at(0.5, 0.06), control: f.at(0.44, 0.44))
    path.closeSubpath()
    return path
}

/// The same four-pointed star, small, around `center`. Port of upstream
/// `sparkle`.
private func sparklePath(center: CGPoint, r: CGFloat) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: center.x, y: center.y - r))
    path.addQuadCurve(
        to: CGPoint(x: center.x + r, y: center.y),
        control: CGPoint(x: center.x + r * 0.12, y: center.y - r * 0.12)
    )
    path.addQuadCurve(
        to: CGPoint(x: center.x, y: center.y + r),
        control: CGPoint(x: center.x + r * 0.12, y: center.y + r * 0.12)
    )
    path.addQuadCurve(
        to: CGPoint(x: center.x - r, y: center.y),
        control: CGPoint(x: center.x - r * 0.12, y: center.y + r * 0.12)
    )
    path.addQuadCurve(
        to: CGPoint(x: center.x, y: center.y - r),
        control: CGPoint(x: center.x - r * 0.12, y: center.y - r * 0.12)
    )
    path.closeSubpath()
    return path
}

/// A five-pointed star around `center`. Port of upstream `fivePointStar`.
private func fivePointStarPath(center: CGPoint, r: CGFloat) -> Path {
    var path = Path()
    for i in 0..<10 {
        let radius = i % 2 == 0 ? r : r * 0.45
        let angle = CGFloat(i) * .pi / 5 - .pi / 2
        let point = CGPoint(
            x: center.x + radius * cos(angle),
            y: center.y + radius * sin(angle)
        )
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
}

/// Two round lobes and straight sides down to a point. Port of upstream
/// `heart` (TopPicksShelf.kt).
private func heartPath(_ f: MoodFrame) -> Path {
    let r = 0.24 as CGFloat
    var path = Path()
    path.move(to: f.at(0.5, 0.92))
    path.addLine(to: f.at(0.28 - r * 0.707, 0.30 + r * 0.707))

    // Left lobe: circular arc from 135° sweeping 195° clockwise (Compose).
    do {
        let lobeCenter = f.at(0.28, 0.30)
        let lobeRadius = f.side * r
        addComposeArc(
            to: &path,
            center: lobeCenter,
            radius: lobeRadius,
            startDegrees: 135,
            sweepDegrees: 195
        )
    }
    // Right lobe: from 210° sweeping 195° clockwise.
    do {
        let lobeCenter = f.at(0.72, 0.30)
        let lobeRadius = f.side * r
        addComposeArc(
            to: &path,
            center: lobeCenter,
            radius: lobeRadius,
            startDegrees: 210,
            sweepDegrees: 195
        )
    }
    path.closeSubpath()
    return path
}

/// A coil that narrows as it falls, like Apple's Feeling Blue twister. Port of
/// upstream `spiral` (TopPicksShelf.kt).
private func spiralPath(_ f: MoodFrame) -> Path {
    let turns = 5.5 as CGFloat
    let steps = 320
    let tau = 2 * CGFloat.pi
    var path = Path()
    for k in 0...steps {
        let t = CGFloat(k) / CGFloat(steps)
        let angle = CGFloat.pi + t * turns * tau
        let rx = 0.38 * (1 - 0.72 * t)
        let ry = 0.075 * (1 - 0.55 * t)
        let x = f.x(0.5 + rx * cos(angle))
        let y = f.y(0.10 + 0.78 * t + ry * sin(angle))
        let point = CGPoint(x: x, y: y)
        if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    return path
}

/// Strokes the outline of a crescent — `disc` minus `bite` — as two arcs in
/// separate layers: the bite's arc inside the disc, and the disc's arc outside
/// the bite. This stands in for Compose's `Path.op(..., PathOperation.Difference)`
/// followed by a stroked draw, which SwiftUI `Path` cannot express directly.
private func drawCrescent(
    in context: inout GraphicsContext,
    discCenter: CGPoint,
    discRadius: CGFloat,
    biteCenter: CGPoint,
    biteRadius: CGFloat,
    color: Color,
    strokeStyle: StrokeStyle
) {
    let discRect = CGRect(
        x: discCenter.x - discRadius, y: discCenter.y - discRadius,
        width: discRadius * 2, height: discRadius * 2
    )
    let biteRect = CGRect(
        x: biteCenter.x - biteRadius, y: biteCenter.y - biteRadius,
        width: biteRadius * 2, height: biteRadius * 2
    )

    // The part of the bite's outline that falls inside the disc.
    context.drawLayer { subcontext in
        subcontext.clip(to: Path(ellipseIn: discRect))
        subcontext.stroke(Path(ellipseIn: biteRect), with: .color(color), style: strokeStyle)
    }
    // The part of the disc's outline that falls outside the bite.
    context.drawLayer { subcontext in
        subcontext.clip(to: Path(ellipseIn: biteRect), options: .inverse)
        subcontext.stroke(Path(ellipseIn: discRect), with: .color(color), style: strokeStyle)
    }
}
