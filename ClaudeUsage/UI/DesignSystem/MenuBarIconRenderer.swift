import AppKit

@MainActor
enum MenuBarIconRenderer {
    private static var isDarkAppearance: Bool {
        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func batteryIcon(
        percentage: Double?, color: NSColor, showPercent: Bool = true, design: MenuBarDesign = .modern,
        monochrome: Bool = false, textColor: NSColor? = nil
    ) -> NSImage {
        batteryImage(
            [.init(percentage: percentage, color: color, monochrome: monochrome, textColor: textColor)],
            layout: .single, showPercent: showPercent, design: design)
    }

    static func dualBatteryIcon(
        topPercent: Double?, bottomPercent: Double?, topColor: NSColor, bottomColor: NSColor,
        design: MenuBarDesign = .modern
    )
        -> NSImage
    {
        batteryImage(
            [.init(percentage: bottomPercent, color: bottomColor), .init(percentage: topPercent, color: topColor)],
            layout: .stacked, showPercent: false, design: design)
    }

    static func sideBySideBatteryIcon(
        leftPercent: Double?, rightPercent: Double?, leftColor: NSColor, rightColor: NSColor, showPercent: Bool = true,
        design: MenuBarDesign = .modern, monochrome: Bool = false, rightMonochrome: Bool? = nil,
        leftTextColor: NSColor? = nil, rightTextColor: NSColor? = nil
    ) -> NSImage {
        batteryImage(
            [
                .init(percentage: leftPercent, color: leftColor, monochrome: monochrome, textColor: leftTextColor),
                .init(
                    percentage: rightPercent, color: rightColor, monochrome: rightMonochrome ?? monochrome,
                    textColor: rightTextColor),
            ],
            layout: .sideBySide, showPercent: showPercent, design: design)
    }

    struct Gauge {
        let value: MenuBarGaugeValue
        let color: NSColor
        var monochrome = false
        var textColor: NSColor? = nil
        var colorMode: MenuBarColorMode = .always
    }

    private struct GaugeDrawing {
        let percentage: Double?
        let color: NSColor
        var monochrome = false
        var textColor: NSColor? = nil
        var indicator: QuotaIndicator? = nil
        var colorMode: MenuBarColorMode = .always

        var numberColor: NSColor? {
            indicator == .exhausted && colorMode == .statusNumber
                ? ColorProvider.menuBarLimitColor(text: true) : textColor
        }

        func numberContrast(isDark: Bool) -> (track: NSColor, fill: NSColor)? {
            guard indicator == .exhausted, colorMode == .statusNumber else { return nil }
            if isDark {
                return (
                    NSColor(srgbRed: 21.0 / 255, green: 34.0 / 255, blue: 42.0 / 255, alpha: 1),
                    NSColor(srgbRed: 39.0 / 255, green: 56.0 / 255, blue: 66.0 / 255, alpha: 1)
                )
            }
            return (NSColor(white: 0.96, alpha: 1), NSColor(white: 0.87, alpha: 1))
        }

        func limitOutline(foreground: NSColor) -> NSColor? {
            guard indicator == .exhausted else { return nil }
            switch colorMode {
            case .always, .warningOnly: return ColorProvider.menuBarLimitColor()
            case .statusNumber, .monochrome: return foreground
            }
        }
    }

    static func gaugeListIcon(
        _ gauges: [Gauge], shape: MenuBarStyle, layout: MenuBarGaugeLayout,
        showPercent: Bool, design: MenuBarDesign, showLabels: Bool = false
    ) -> NSImage? {
        guard !gauges.isEmpty, shape != .none else { return nil }
        let drawings = gauges.map {
            GaugeDrawing(
                percentage: $0.value.percentage, color: $0.color, monochrome: $0.monochrome,
                textColor: $0.textColor, indicator: $0.value.indicator, colorMode: $0.colorMode)
        }
        if gauges.count == 2, layout == .stacked, shape.isBatteryStyle {
            let image = batteryImage(
                Array(drawings.reversed()), layout: .stacked, showPercent: false, design: design)
            return markingMissing(
                image,
                slots: gauges.indices.compactMap {
                    gauges[$0].value.percentage == nil && gauges[$0].value.indicator == nil
                        ? BatteryGeometry.Layout.stacked.body(at: 1 - $0, design: design) : nil
                })
        }
        if gauges.count == 2, layout == .concentric, shape.gaugeShape == .circular {
            let image = ringImage(drawings, design: design)
            let bounds = NSRect(origin: .zero, size: image.size)
            return markingMissing(
                image,
                slots: gauges.indices.compactMap {
                    guard gauges[$0].value.percentage == nil && gauges[$0].value.indicator == nil else { return nil }
                    return $0 == 0 ? bounds : bounds.insetBy(dx: bounds.width / 4, dy: bounds.height / 4)
                })
        }
        if gauges.count == 2, shape.isBatteryStyle {
            let image = batteryImage(drawings, layout: .sideBySide, showPercent: showPercent, design: design)
            return markingMissing(
                image,
                slots: gauges.indices.compactMap {
                    gauges[$0].value.percentage == nil && gauges[$0].value.indicator == nil
                        ? BatteryGeometry.Layout.sideBySide.body(at: $0, design: design) : nil
                })
        }
        let images = drawings.map { gauge -> NSImage in
            let child =
                shape.gaugeShape == .circular
                ? ringImage([gauge], design: design)
                : batteryImage([gauge], layout: .single, showPercent: showPercent, design: design)
            return markingMissing(
                child,
                slots: gauge.percentage == nil && gauge.indicator == nil
                    ? [NSRect(origin: .zero, size: child.size)] : [])
        }
        guard images.count > 1 else { return images[0] }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: NSColor.labelColor,
        ]
        let labels = gauges.map { $0.value.title as NSString }
        let labelSizes = labels.map { $0.size(withAttributes: attributes) }
        let showsLabels = showLabels && gauges.count >= 3
        let widths = images.indices.map {
            images[$0].size.width + (showsLabels ? labelSizes[$0].width + BatteryGeometry.gap : 0)
        }
        let height = images.map { $0.size.height }.max() ?? 0
        let width = widths.reduce(0, +) + BatteryGeometry.gap * CGFloat(images.count - 1)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for index in images.indices {
                if showsLabels {
                    labels[index].draw(
                        at: NSPoint(x: x, y: (height - labelSizes[index].height) / 2),
                        withAttributes: attributes)
                    x += labelSizes[index].width + BatteryGeometry.gap
                }
                let child = images[index]
                child.draw(
                    in: NSRect(
                        x: x, y: (height - child.size.height) / 2,
                        width: child.size.width, height: child.size.height))
                x += child.size.width + BatteryGeometry.gap
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func markingMissing(_ image: NSImage, slots: [NSRect]) -> NSImage {
        guard !slots.isEmpty else { return image }
        return NSImage(size: image.size, flipped: false) { bounds in
            image.draw(in: bounds)
            NSColor.secondaryLabelColor.setStroke()
            for slot in slots {
                let inset = min(2, slot.height / 3)
                let line = NSBezierPath()
                line.move(to: NSPoint(x: slot.minX + inset, y: slot.minY + inset))
                line.line(to: NSPoint(x: slot.maxX - inset, y: slot.maxY - inset))
                line.lineWidth = 1
                line.stroke()
            }
            return true
        }
    }

    private static func batteryImage(
        _ gauges: [GaugeDrawing], layout: BatteryGeometry.Layout, showPercent: Bool, design: MenuBarDesign
    ) -> NSImage {
        let isDark = isDarkAppearance
        let foreground: NSColor = isDark ? .white : .black
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let colors = gauges.map { $0.color.usingColorSpace(.sRGB) ?? $0.color }
        let outlines = gauges.map { $0.limitOutline(foreground: foreground)?.usingColorSpace(.sRGB) }
        let numberColors = gauges.map { $0.numberColor?.usingColorSpace(.sRGB) ?? $0.numberColor }
        let numberBackgrounds = gauges.map { showPercent ? $0.numberContrast(isDark: isDark) : nil }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let size = layout.size(for: design)
        let image = NSImage(size: size, flipped: false) { _ in
            for (index, gauge) in gauges.enumerated() {
                let body = layout.body(at: index, design: design)
                let isChecking = gauge.indicator == .checking
                let value = isChecking ? nil : gauge.percentage
                let drawsNumber = showPercent && !isChecking
                let outline = outlines[index]
                let numberColor = numberColors[index]
                let numberBackground = numberBackgrounds[index]
                let fillColor = numberBackground?.fill ?? colors[index]
                if design == .classic {
                    drawClassicBattery(
                        body: body, percentage: value, color: fillColor, background: numberBackground?.track,
                        textColor: numberColor, showPercent: drawsNumber,
                        isDark: isDark, small: layout == .stacked, limitOutline: outline)
                } else {
                    drawBattery(
                        body: body, percentage: value, color: fillColor, background: numberBackground?.track,
                        textColor: numberColor, showPercent: drawsNumber,
                        isDark: isDark, highContrast: highContrast,
                        cutoutText: numberColor == nil && gauge.monochrome && !highContrast && !reduceTransparency,
                        limitOutline: outline)
                }
                if isChecking {
                    drawCheckingIndicator(
                        at: CGPoint(x: body.midX, y: body.midY),
                        fontSize: layout == .stacked ? 6 : BatteryGeometry.fontSize)
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private nonisolated static func drawBattery(
        body: NSRect, percentage: Double?, color: NSColor, background: NSColor?, textColor: NSColor?,
        showPercent: Bool, isDark: Bool, highContrast: Bool, cutoutText: Bool, limitOutline: NSColor?
    ) {
        let foreground: NSColor = isDark ? .white : .black
        let shape = NSBezierPath(
            roundedRect: body, xRadius: min(BatteryGeometry.cornerRadius, body.height / 2),
            yRadius: min(BatteryGeometry.cornerRadius, body.height / 2))
        let validValue = percentage.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil }
        let fill = NSRect(x: body.minX, y: body.minY, width: body.width * (validValue ?? 0) / 100, height: body.height)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        (background ?? foreground.withAlphaComponent(highContrast ? 0.3 : 0.2)).setFill()
        body.fill()
        color.setFill()
        fill.fill()
        if showPercent {
            let text = validValue.flatMap(PercentageText.wholeNumber).map(String.init) ?? "—"
            let font = NSFont.systemFont(ofSize: BatteryGeometry.fontSize, weight: .regular)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor ?? foreground,
            ]
            let textSize = (text as NSString).size(withAttributes: attributes)
            var origin = NSPoint(x: body.midX - textSize.width / 2, y: body.midY - textSize.height / 2)
            if let context = NSGraphicsContext.current?.cgContext {
                let devicePoint = context.convertToDeviceSpace(origin)
                origin = context.convertToUserSpace(CGPoint(x: devicePoint.x.rounded(), y: devicePoint.y.rounded()))
            }
            // Draw the glyph exactly once across the whole battery. The fill
            // boundary must never split one character into different colors.
            NSGraphicsContext.saveGraphicsState()
            if cutoutText {
                NSGraphicsContext.current?.cgContext.setBlendMode(.destinationOut)
            }
            (text as NSString).draw(at: origin, withAttributes: attributes)
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.restoreGraphicsState()
        if let limitOutline {
            let lineWidth = min(1.2, body.height / 5)
            let inset = body.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
            let radius = min(BatteryGeometry.cornerRadius, inset.height / 2)
            let outline = NSBezierPath(roundedRect: inset, xRadius: radius, yRadius: radius)
            limitOutline.setStroke()
            outline.lineWidth = lineWidth
            outline.stroke()
        } else if highContrast {
            foreground.setStroke()
            shape.lineWidth = BatteryGeometry.contrastStrokeWidth
            shape.stroke()
        }
        let cap = NSRect(
            x: body.maxX + BatteryGeometry.capGap, y: body.minY + body.height / 3,
            width: BatteryGeometry.capWidth, height: body.height / 3)
        foreground.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: cap, xRadius: 1, yRadius: 1).fill()
    }

    private nonisolated static func classicShadow(isDark: Bool, radius: CGFloat, opacity: CGFloat) -> NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = (isDark ? NSColor.black : .white).withAlphaComponent(opacity)
        shadow.shadowOffset = .zero
        shadow.shadowBlurRadius = radius
        return shadow
    }

    private nonisolated static func drawClassicBattery(
        body: CGRect, percentage: Double?, color: NSColor, background: NSColor?, textColor: NSColor?,
        showPercent: Bool, isDark: Bool, small: Bool, limitOutline: NSColor?
    ) {
        let corner: CGFloat = small ? 2 : 3
        let inset: CGFloat = small ? 1 : 1.5
        let stroke = (isDark ? NSColor.white : .black).withAlphaComponent(isDark ? 0.7 : 0.5)
        let lineWidth: CGFloat = limitOutline == nil ? (small ? 0.8 : 1) : (small ? 1.05 : 1.3)
        let outlineInset = limitOutline == nil ? 0.5 : lineWidth / 2
        let outline = NSBezierPath(
            roundedRect: body.insetBy(dx: outlineInset, dy: outlineInset), xRadius: corner, yRadius: corner)
        outline.lineWidth = lineWidth
        if let background {
            background.setFill()
            outline.fill()
        }
        (limitOutline ?? stroke).setStroke()
        outline.stroke()
        let cap = NSRect(
            x: body.maxX, y: body.minY + body.height * (small ? 0.2 : 0.25),
            width: small ? 2.1 : 3, height: body.height * (small ? 0.6 : 0.5))
        stroke.withAlphaComponent(small ? 0.4 : 0.5).setFill()
        NSBezierPath(roundedRect: cap, xRadius: small ? 1 : 1.5, yRadius: small ? 1 : 1.5).fill()
        let value = percentage.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil }
        let fill = CGRect(
            x: body.minX + inset, y: body.minY + inset,
            width: (body.width - inset * 2) * (value ?? 0) / 100, height: body.height - inset * 2)
        color.setFill()
        NSBezierPath(roundedRect: fill, xRadius: max(corner - inset, 0.5), yRadius: max(corner - inset, 0.5)).fill()
        guard showPercent else { return }
        let text = value.flatMap(PercentageText.wholeNumber).map(String.init) ?? "—"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold),
            .foregroundColor: textColor ?? (isDark ? NSColor.white : .black),
            .shadow: classicShadow(isDark: isDark, radius: 3, opacity: 0.95),
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(
            at: NSPoint(x: body.midX - size.width / 2, y: body.midY - size.height / 2), withAttributes: attrs)
    }

    static func circularRingIcon(percentage: Double?, color: NSColor, design: MenuBarDesign = .modern) -> NSImage {
        ringImage([.init(percentage: percentage, color: color)], design: design)
    }

    static func concentricRingsIcon(
        outerPercent: Double?, innerPercent: Double?, outerColor: NSColor, innerColor: NSColor,
        design: MenuBarDesign = .modern
    ) -> NSImage {
        ringImage(
            [.init(percentage: outerPercent, color: outerColor), .init(percentage: innerPercent, color: innerColor)],
            design: design)
    }

    private static func ringImage(
        _ gauges: [GaugeDrawing], design: MenuBarDesign
    ) -> NSImage {
        let foreground: NSColor = isDarkAppearance ? .white : .black
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let isDark = isDarkAppearance
        let classic = design == .classic
        let concentric = gauges.count > 1
        let size = classic && concentric ? CGSize(width: 22, height: 22) : RingGeometry.size
        let trackAlpha = classic ? (concentric ? (isDark ? 0.15 : 0.08) : (isDark ? 0.2 : 0.12)) : 0.2
        let track = foreground.withAlphaComponent(contrast ? 0.4 : trackAlpha)
        let colors = gauges.map { $0.color.usingColorSpace(.sRGB) ?? $0.color }
        let outlines = gauges.map { $0.limitOutline(foreground: foreground)?.usingColorSpace(.sRGB) }
        let image = NSImage(size: size, flipped: false) { _ in
            NSGraphicsContext.saveGraphicsState()
            if classic { classicShadow(isDark: isDark, radius: 1.5, opacity: 0.8).set() }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for (index, gauge) in gauges.enumerated() {
                let isChecking = gauge.indicator == .checking
                let radius =
                    classic
                    ? (index == 0 ? (concentric ? 7.75 : 6.75) : 4.5)
                    : (index == 0 ? RingGeometry.outerRadius : RingGeometry.innerRadius)
                let stroke =
                    classic
                    ? (index == 0 ? 2.5 : 2) : (index == 0 ? RingGeometry.outerStroke : RingGeometry.innerStroke)
                drawRing(
                    percentage: isChecking ? nil : gauge.percentage, color: colors[index], track: track,
                    radius: radius, stroke: stroke, center: center)
                if let outline = outlines[index] {
                    drawRing(
                        percentage: nil, color: outline, track: outline,
                        radius: radius + (stroke - 0.85) / 2, stroke: 0.85, center: center)
                } else if isChecking {
                    let marker = concentric ? CGPoint(x: center.x + radius, y: center.y) : center
                    drawCheckingIndicator(at: marker, fontSize: concentric ? 6 : 10)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        image.isTemplate = false
        return image
    }

    private nonisolated static func drawCheckingIndicator(at center: CGPoint, fontSize: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let glyph = "?" as NSString
        let size = glyph.size(withAttributes: attributes)
        glyph.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attributes)
    }

    private nonisolated static func drawRing(
        percentage: Double?, color: NSColor, track: NSColor, radius: CGFloat, stroke: CGFloat, center: NSPoint
    ) {
        let background = NSBezierPath()
        background.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        background.lineWidth = stroke
        track.setStroke()
        background.stroke()
        guard let percentage, percentage.isFinite, percentage > 0 else { return }
        let foreground = NSBezierPath()
        foreground.appendArc(
            withCenter: center, radius: radius, startAngle: 90,
            endAngle: 90 - min(100, percentage) * 3.6, clockwise: true)
        foreground.lineWidth = stroke
        foreground.lineCapStyle = .round
        color.setStroke()
        foreground.stroke()
    }
}
