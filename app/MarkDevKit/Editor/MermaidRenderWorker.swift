//
//  MermaidRenderWorker.swift
//  MarkDevKit
//
//  Background-safe Mermaid pipeline. Performs HTML label sanitization, Gantt
//  or BeautifulMermaid layout, subgraph packing, Core Graphics rasterisation,
//  and canvas cropping completely off `@MainActor`, returning a `Sendable`
//  Core Graphics bitmap and logical size.
//

@preconcurrency import BeautifulMermaid
import CoreGraphics
import Foundation

/// A concurrency-safe rasterised diagram ready to be wrapped in
/// ``RenderedContent`` on `@MainActor`.
struct RenderedDiagramBitmap: Sendable {
    let cgImage: CGImage
    let size: CGSize
}

/// Pure Core Graphics Mermaid worker that never touches AppKit `NSImage` or
/// `NSColor` APIs off `@MainActor`.
enum MermaidRenderWorker {
    /// Default bitmap pixels per point for reading-size renders.
    static let rasterScale: CGFloat = 2

    /// Upper bound on a single diagram bitmap, in pixels (16 megapixels).
    static let maxRasterPixels: CGFloat = 16_000_000

    /// Highest useful caller-selected density.
    static let maximumRasterScale: CGFloat = 8

    /// Longest logical edge allowed for a drawn diagram.
    static let maxDrawnLength: CGFloat = 20_000

    static func canonicalRasterScale(_ requested: CGFloat) -> CGFloat {
        guard requested.isFinite, requested >= 1 else { return rasterScale }
        return min(requested, maximumRasterScale)
    }

    static func fittedScale(_ requested: CGFloat, for size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite,
            size.width > 0, size.height > 0
        else { return 0 }

        let requested = canonicalRasterScale(requested)
        let areaLimit = ((maxRasterPixels / size.width) / size.height).squareRoot()
        let dimensionLimit = maxRasterPixels / max(size.width, size.height)
        let fitted = min(requested, min(areaLimit, dimensionLimit))
        return fitted.isFinite && fitted > 0 ? fitted : 0
    }

    static func fittedPixelDimensions(
        for size: CGSize,
        scale requested: CGFloat
    ) -> (width: Int, height: Int)? {
        let scale = fittedScale(requested, for: size)
        let rawWidth = (size.width * scale).rounded()
        let rawHeight = (size.height * scale).rounded()
        guard rawWidth.isFinite, rawHeight.isFinite,
            rawWidth >= 0, rawHeight >= 0,
            rawWidth <= maxRasterPixels + 1,
            rawHeight <= maxRasterPixels + 1
        else { return nil }

        var width = max(1, Int(max(0, rawWidth)))
        var height = max(1, Int(max(0, rawHeight)))
        let limit = Int(maxRasterPixels)
        let (area, overflow) = width.multipliedReportingOverflow(by: height)
        if overflow || area > limit {
            if width >= height {
                width = max(1, limit / height)
            } else {
                height = max(1, limit / width)
            }
        }
        return (width, height)
    }

    /// Runs the full Mermaid render pipeline on a detached background task with
    /// cooperative cancellation.
    static func renderAsync(
        source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat,
        background: CGColor,
        transparent: Bool
    ) async throws -> Result<RenderedDiagramBitmap, RenderFailure> {
        try Task.checkCancellation()
        let workerTask = Task.detached(priority: .userInitiated) {
            render(
                source: source,
                maxWidth: maxWidth,
                dark: dark,
                scale: scale,
                background: background,
                transparent: transparent)
        }
        return try await withTaskCancellationHandler {
            let result = await workerTask.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            workerTask.cancel()
        }
    }

    /// Synchronous core of the Mermaid pipeline, safe to invoke from any
    /// nonisolated executor.
    static func render(
        source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat,
        background: CGColor,
        transparent: Bool
    ) -> Result<RenderedDiagramBitmap, RenderFailure> {
        do {
            try Task.checkCancellation()

            if MermaidGanttParser.isGanttDiagram(source) {
                let bitmap = try MermaidGanttRenderer.render(
                    source: source,
                    maxWidth: maxWidth,
                    dark: dark,
                    scale: scale,
                    background: background,
                    transparent: transparent)
                return .success(bitmap)
            }

            let theme: DiagramTheme = dark ? .zincDark : .zincLight
            let mermaid = MermaidHTML.sanitized(source)
            try Task.checkCancellation()

            let positioned = MermaidSubgraphPack.applied(
                to: try MermaidRenderer.layout(mermaid))
            try Task.checkCancellation()

            guard let bitmap = try rasterise(
                positioned,
                theme: theme,
                maxWidth: maxWidth,
                scale: scale,
                background: background,
                transparent: transparent)
            else {
                return .failure(RenderFailure(reason: "Could not rasterise diagram"))
            }
            return .success(bitmap)
        } catch is CancellationError {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        } catch {
            return .failure(RenderFailure(reason: describe(error)))
        }
    }

    /// Draws a laid-out BeautifulMermaid graph into a top-left Core Graphics
    /// bitmap and crops away excess layout canvas.
    static func rasterise(
        _ positioned: PositionedGraph,
        theme: DiagramTheme,
        maxWidth: CGFloat,
        scale requested: CGFloat,
        background: CGColor,
        transparent: Bool
    ) throws -> RenderedDiagramBitmap? {
        try Task.checkCancellation()
        let bounds = CGRect(
            x: 0, y: 0,
            width: max(1, positioned.width),
            height: max(1, positioned.height))
        guard bounds.width.isFinite, bounds.height.isFinite,
            bounds.minX.isFinite, bounds.minY.isFinite,
            bounds.width >= 1, bounds.height >= 1,
            maxWidth.isFinite, maxWidth >= 1
        else { return nil }

        let columnFit = min(
            1,
            min(
                maxWidth / bounds.width,
                maxDrawnLength / max(bounds.width, bounds.height)))
        let size = CGSize(width: bounds.width * columnFit, height: bounds.height * columnFit)

        guard let pixels = fittedPixelDimensions(for: size, scale: requested)
        else { return nil }
        let pixelWidth = pixels.width
        let pixelHeight = pixels.height

        guard let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }

        if !transparent {
            context.setFillColor(background)
            context.fill(
                CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)))
        }

        // Flip to top-left coordinate space for DiagramRenderer.
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: 1, y: -1)
        context.scaleBy(
            x: CGFloat(pixelWidth) / bounds.width, y: CGFloat(pixelHeight) / bounds.height)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)

        DiagramRenderer(theme: theme).render(positioned, in: context, bounds: bounds)
        try Task.checkCancellation()

        guard let image = context.makeImage() else { return nil }
        return try cropDiagramCanvas(
            image, context: context, background: background,
            originalSize: size, originalFit: columnFit, maxWidth: maxWidth)
    }

    /// Removes the layout engine's excess canvas while retaining a 2pt
    /// antialiasing guard around the rendered ink.
    static func cropDiagramCanvas(
        _ image: CGImage,
        context: CGContext,
        background: CGColor,
        originalSize: CGSize,
        originalFit: CGFloat,
        maxWidth: CGFloat
    ) throws -> RenderedDiagramBitmap? {
        guard let data = context.data else { return nil }
        let width = image.width
        let height = image.height
        let bytesPerRow = context.bytesPerRow
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        let colourSpace = CGColorSpaceCreateDeviceRGB()
        let converted = background.converted(
            to: colourSpace, intent: .defaultIntent, options: nil)
        let components = converted?.components ?? background.components ?? []
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
        if components.count >= 4 {
            red = components[0]
            green = components[1]
            blue = components[2]
            alpha = components[3]
        } else if components.count >= 2 {
            red = components[0]
            green = components[0]
            blue = components[0]
            alpha = components[1]
        } else {
            red = 0
            green = 0
            blue = 0
            alpha = 0
        }
        // The bitmap is premultiplied RGBA.
        let backgroundBytes = (
            Int((red * alpha * 255).rounded()),
            Int((green * alpha * 255).rounded()),
            Int((blue * alpha * 255).rounded()),
            Int((alpha * 255).rounded()))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        for y in 0..<height {
            if y & 63 == 0 {
                try Task.checkCancellation()
            }
            let row = y * bytesPerRow
            for x in 0..<width {
                let offset = row + x * 4
                let difference =
                    abs(Int(pixels[offset]) - backgroundBytes.0)
                    + abs(Int(pixels[offset + 1]) - backgroundBytes.1)
                    + abs(Int(pixels[offset + 2]) - backgroundBytes.2)
                    + abs(Int(pixels[offset + 3]) - backgroundBytes.3)
                guard difference > 16 else { continue }
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        let pointsPerPixelX = originalSize.width / CGFloat(width)
        let pointsPerPixelY = originalSize.height / CGFloat(height)
        let paddingX = max(1, Int((2 / pointsPerPixelX).rounded(.up)))
        let paddingY = max(1, Int((2 / pointsPerPixelY).rounded(.up)))
        let left = max(0, minX - paddingX)
        let top = max(0, minY - paddingY)
        let right = min(width - 1, maxX + paddingX)
        let bottom = min(height - 1, maxY + paddingY)
        let crop = CGRect(
            x: left, y: top,
            width: right - left + 1, height: bottom - top + 1)
        guard let cropped = image.cropping(to: crop) else { return nil }

        let safeFit = max(originalFit, .leastNonzeroMagnitude)
        let naturalWidth = CGFloat(cropped.width) * pointsPerPixelX / safeFit
        let naturalHeight = CGFloat(cropped.height) * pointsPerPixelY / safeFit
        let inkFit = min(1, maxWidth / naturalWidth)
        let fittedWidth = naturalWidth * inkFit
        let fittedHeight = naturalHeight * inkFit
        let croppedSize = CGSize(
            width: inkFit < 1 ? maxWidth : ceil(fittedWidth),
            height: ceil(fittedHeight))
        return RenderedDiagramBitmap(cgImage: cropped, size: croppedSize)
    }

    /// A readable explanation for a diagram error.
    static func describe(_ error: Error) -> String {
        if let ganttError = error as? GanttRenderError, let message = ganttError.errorDescription {
            return message
        }
        let text = "\(error)"
        if text.lowercased().contains("unsupported") {
            return "Unsupported diagram type"
        }
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }
}
