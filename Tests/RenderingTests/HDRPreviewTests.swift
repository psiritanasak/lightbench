import AppKit
import CoreImage
import Metal
import MetalKit
import QuartzCore
import XCTest
@testable import PhotoApp

/// Phase 13 slice 3: the opt-in on-screen HDR (EDR) preview. Everything here is headless: nothing reads a real HDR display, so what the
/// screen shows with the switch on is NOT covered (see IMPROVEMENTS.md D121's checklist).
@MainActor
final class HDRPreviewTests: XCTestCase {
    private let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private func text(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: policy

    func testModeTable() {
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: 2.0), .edr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: false, potentialEDR: 2.0), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: 1.0), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: 0.5), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: .nan), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: .infinity), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: false, potentialEDR: 1.0), .sdr)
        XCTAssertEqual(HDRPreviewPolicy.mode(userEnabled: true, potentialEDR: 1.0001), .edr)
    }

    // MARK: layer config

    func testLayerConfigIsAppliedTogetherInBothModes() {
        let layer = CAMetalLayer()
        layer.pixelFormat = .rgba16Float
        HDRPreviewPolicy.configure(layer, for: .edr)
        XCTAssertTrue(layer.wantsExtendedDynamicRangeContent)
        XCTAssertEqual(layer.colorspace?.name as String?, CGColorSpace.extendedLinearDisplayP3 as String)
        XCTAssertEqual(layer.pixelFormat, .rgba16Float, "the helper leaves the pixel format alone")
        HDRPreviewPolicy.configure(layer, for: .sdr)
        XCTAssertFalse(layer.wantsExtendedDynamicRangeContent)
        XCTAssertEqual(layer.colorspace?.name as String?, CGColorSpace.sRGB as String)
        XCTAssertEqual(layer.pixelFormat, .rgba16Float)
    }

    func testRendererOutputSpaceFollowsItsModeAndDefaultsToSDR() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device")
        let renderer = ImageRenderer(device: device)
        XCTAssertEqual(renderer.previewMode, .sdr)
        XCTAssertEqual(renderer.outputColorSpace.name as String?, CGColorSpace.sRGB as String)
        renderer.previewMode = .edr
        XCTAssertEqual(renderer.outputColorSpace.name as String?, CGColorSpace.extendedLinearDisplayP3 as String)
        XCTAssertEqual(renderer.outputColorSpace.name, HDRPreviewMode.edr.outputColorSpace.name)
    }

    // MARK: refresh (renderer and layer move together)

    private func assertAgree(_ renderer: ImageRenderer, _ layer: CAMetalLayer, edr: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(renderer.previewMode, edr ? .edr : .sdr, file: file, line: line)
        XCTAssertEqual(layer.wantsExtendedDynamicRangeContent, edr, file: file, line: line)
        XCTAssertEqual(layer.colorspace?.name as String?, renderer.outputColorSpace.name as String?, "layer tag == final render space", file: file, line: line)
    }

    func testRefreshKeepsRendererAndLayerInAgreementAcrossToggles() throws {
        let renderer = ImageRenderer(device: try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device"))
        let layer = CAMetalLayer()
        HDRPreviewPolicy.apply(.sdr, renderer: renderer, layer: layer)
        assertAgree(renderer, layer, edr: false)
        XCTAssertFalse(HDRPreviewPolicy.refresh(userEnabled: true, potentialEDR: { 1.0 }, renderer: renderer, layer: layer), "no headroom: stays SDR")
        assertAgree(renderer, layer, edr: false)
        XCTAssertTrue(HDRPreviewPolicy.refresh(userEnabled: true, potentialEDR: { 2.0 }, renderer: renderer, layer: layer))
        assertAgree(renderer, layer, edr: true)
        XCTAssertFalse(HDRPreviewPolicy.refresh(userEnabled: true, potentialEDR: { 2.0 }, renderer: renderer, layer: layer))
        XCTAssertTrue(HDRPreviewPolicy.refresh(userEnabled: false, potentialEDR: { 2.0 }, renderer: renderer, layer: layer))
        assertAgree(renderer, layer, edr: false)
        XCTAssertTrue(HDRPreviewPolicy.refresh(userEnabled: true, potentialEDR: { 4.0 }, renderer: renderer, layer: layer))
        // The screen changes to one without headroom.
        XCTAssertTrue(HDRPreviewPolicy.refresh(userEnabled: true, potentialEDR: { 1.0 }, renderer: renderer, layer: layer))
        assertAgree(renderer, layer, edr: false)
    }

    // MARK: synchronous draw after a flip (D121 nit c)

    /// `ResizingMTKView` (the real view) is private to MetalImageView.swift, so this builds a plain `MTKView` configured exactly as
    /// `makeNSView` does and runs the same sequence `refreshHDRMode()` runs on a flip: `HDRPreviewPolicy.refresh`, then `draw()`.
    /// LIMIT: the view's own `window != nil` guard and the watchdog call are not exercised (source-pinned elsewhere in this file), and a
    /// headless view may or may not hand out a drawable, so the tests assert the counted attempt, the tags and no crash, not pixels.
    private func makeView(_ renderer: ImageRenderer) -> MTKView {
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 64, height: 32), device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .rgba16Float
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer
        view.drawableSize = CGSize(width: 64, height: 32)
        return view
    }

    private func flipAndDraw(_ view: MTKView, _ renderer: ImageRenderer, edr: Bool) throws -> Bool {
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        let changed = HDRPreviewPolicy.refresh(userEnabled: edr, potentialEDR: { 2.0 }, renderer: renderer, layer: layer)
        if changed { view.setNeedsDisplay(view.bounds); view.draw() }
        return changed
    }

    func testSynchronousDrawAfterAModeFlipWithAnImageKeepsLayerAndRendererInAgreement() throws {
        let (device, _) = try makeContext()
        let renderer = ImageRenderer(device: device)
        let view = makeView(renderer)
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        HDRPreviewPolicy.apply(.sdr, renderer: renderer, layer: layer)
        renderer.image = gradientWithPatches()
        let before = renderer.drawCount
        XCTAssertTrue(try flipAndDraw(view, renderer, edr: true))
        XCTAssertEqual(renderer.drawCount, before + 1, "the synchronous draw ran once")
        assertAgree(renderer, layer, edr: true)
        XCTAssertTrue(try flipAndDraw(view, renderer, edr: false))
        XCTAssertEqual(renderer.drawCount, before + 2)
        assertAgree(renderer, layer, edr: false)
    }

    func testAFlipWithNoImageLeavesTheLayerTaggedAndALaterImageDrawsInTheNewMode() throws {
        let (device, _) = try makeContext()
        let renderer = ImageRenderer(device: device)
        let view = makeView(renderer)
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        HDRPreviewPolicy.apply(.sdr, renderer: renderer, layer: layer)
        XCTAssertNil(renderer.image)
        XCTAssertTrue(try flipAndDraw(view, renderer, edr: true))
        XCTAssertEqual(renderer.drawCount, 1, "the attempt is counted even though draw returns early with no image")
        assertAgree(renderer, layer, edr: true)
        // A photo arrives later: it draws under the already-flipped mode, which still agrees with the layer.
        renderer.image = gradientWithPatches()
        view.draw()
        XCTAssertEqual(renderer.drawCount, 2)
        XCTAssertEqual(renderer.previewMode, .edr)
        assertAgree(renderer, layer, edr: true)
    }

    // MARK: render

    private func makeContext() throws -> (MTLDevice, CIContext) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device")
        // The renderer's own factory, so this is the context the real draw path uses.
        return (device, ImageRenderer.makeContext(device: device))
    }

    private func half(_ h: UInt16) -> Float {
        let s: Float = (h & 0x8000) != 0 ? -1 : 1
        let e = Int((h >> 10) & 0x1F), m = Float(h & 0x3FF)
        if e == 0 { return s * m / 1024 * powf(2, -14) }
        if e == 31 { return m == 0 ? s * .infinity : .nan }
        return s * (1 + m / 1024) * powf(2, Float(e - 15))
    }

    private func renderRaw(_ image: CIImage, device: MTLDevice, ctx: CIContext, width: Int, height: Int, colorSpace: CGColorSpace) throws -> [UInt16] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .shared
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let cb = try XCTUnwrap(try XCTUnwrap(device.makeCommandQueue()).makeCommandBuffer())
        ctx.render(image, to: tex, commandBuffer: cb, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        cb.commit()
        cb.waitUntilCompleted()
        var raw = [UInt16](repeating: 0, count: width * height * 4)
        tex.getBytes(&raw, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return raw
    }

    private func gradientWithPatches(width w: Int = 128, height h: Int = 32) -> CIImage {
        var px = [Float](repeating: 1, count: w * h * 4)
        let patches: [(Float, Float, Float)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (0.2, 0.5, 0.8), (0.9, 0.3, 0.1), (3, 3, 3), (0.5, 0.5, 0.5)]
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            if y >= h / 2, x >= w - 64 {
                let p = patches[(x - (w - 64)) / 8]
                px[i] = p.0; px[i + 1] = p.1; px[i + 2] = p.2
            } else {
                let v = Float(x) / Float(w - 1)
                px[i] = v; px[i + 1] = v; px[i + 2] = v
            }
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linearSRGB)
    }

    func testEDRModeKeepsAThreeTimesWhitePatchInTheTarget() throws {
        // Uses the renderer's own `outputColorSpace` through the renderer's own context factory. It does not go through `draw(in:)` (needs a
        // drawable from a real MTKView), so it proves the colour-space half, not the presenting half.
        let (device, ctx) = try makeContext()
        let renderer = ImageRenderer(device: device)
        renderer.previewMode = .edr
        let patch = CIImage(color: CIColor(red: 3, green: 3, blue: 3, colorSpace: linearSRGB)!).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let raw = try renderRaw(patch, device: device, ctx: ctx, width: 8, height: 8, colorSpace: renderer.outputColorSpace)
        let r = half(raw[0])
        print("RECORDED HDRPreview 3.0 patch through .edr outputColorSpace reads back R = \(r)")
        XCTAssertEqual(r, 3.0, accuracy: 0.05)
    }

    func testRendererOutputSpaceInSDRModeRendersLikeAPlainSRGBSpace() throws {
        let (device, ctx) = try makeContext()
        let renderer = ImageRenderer(device: device)
        let image = gradientWithPatches()
        let viaRenderer = try renderRaw(image, device: device, ctx: ctx, width: 128, height: 32, colorSpace: renderer.outputColorSpace)
        let oldConstant = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let baseline = try renderRaw(image, device: device, ctx: ctx, width: 128, height: 32, colorSpace: oldConstant)
        XCTAssertEqual(viaRenderer, baseline, "with the preview off the render must match the pre-feature sRGB render bit for bit")
    }

    func testSDROutputSpaceIsStillTheSRGBConstantInSource() throws {
        let policy = try text("Sources/Rendering/HDRPreviewPolicy.swift")
        XCTAssertTrue(policy.contains("case .sdr: return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()"))
        let renderer = try text("Sources/Rendering/ImageRenderer.swift")
        XCTAssertTrue(renderer.contains("var previewMode: HDRPreviewMode = .sdr"))
        XCTAssertTrue(renderer.contains("var outputColorSpace: CGColorSpace { previewMode.outputColorSpace }"))
        let squashed = renderer.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertTrue(squashed.contains("colorSpace:outputColorSpace)"), "the final render reads the SAME property the layer tag does")
    }

    func testUpdateNSViewRefreshesTheModeAfterTheRendererAssignments() throws {
        let view = try text("Sources/Rendering/MetalImageView.swift")
        let body = try XCTUnwrap(view.components(separatedBy: "func updateNSView").last?.components(separatedBy: "func makeCoordinator").first)
        let refreshes = body.components(separatedBy: "refreshHDRMode()").count - 1
        XCTAssertEqual(refreshes, 2, "one per branch (unchanged early return, and the changed path)")
        let assign = try XCTUnwrap(body.range(of: "renderer.panOffset = panOffset"))
        let lastRefresh = try XCTUnwrap(body.range(of: "refreshHDRMode()", options: .backwards))
        XCTAssertLessThan(assign.lowerBound, lastRefresh.lowerBound, "the changed path refreshes after copying the new image/edit state")
        let refresh = try XCTUnwrap(view.components(separatedBy: "func refreshHDRMode").last?.components(separatedBy: "var potentialEDR").first)
        XCTAssertTrue(refresh.contains("setNeedsDisplay(bounds)") && refresh.contains("draw()"), "a flip queues a display AND draws (deliberately twice)")
        XCTAssertTrue(body.contains("if !flipped { nsView.setNeedsDisplay"), "a flip queues its own display, so updateNSView does not add another")
    }

    func testMetalImageViewWiresTheSwitchAndTheScreenNotifications() throws {
        let view = try text("Sources/Rendering/MetalImageView.swift")
        XCTAssertTrue(view.contains("var hdrPreview: Bool = false"))
        XCTAssertTrue(view.contains("(nsView as? ResizingMTKView)?.userWantsHDR = hdrPreview"), "updateNSView passes the input before its guard")
        XCTAssertTrue(view.contains("HDRPreviewPolicy.refresh(userEnabled: userWantsHDR"))
        XCTAssertTrue(view.contains("HDRPreviewPolicy.apply(.sdr, renderer: renderer, layer: metalLayer)"))
        XCTAssertTrue(view.contains("(nsView as? ResizingMTKView)?.refreshHDRMode()"), "updateNSView calls refreshHDRMode()")
        XCTAssertFalse(view.contains("HDRPreviewPolicy.configure("), "the view never sets the layer without the renderer")
        XCTAssertTrue(view.contains("NSApplication.didChangeScreenParametersNotification"))
        XCTAssertTrue(view.contains("NSWindow.didChangeScreenNotification"))
        XCTAssertFalse(view.contains("metalLayer?.colorspace ="), "the layer tag is set only through HDRPreviewPolicy.configure")
        XCTAssertTrue(try text("Sources/UI/ContentView.swift").contains("hdrPreview: hdrPreviewOn"))
    }

    // MARK: preference

    func testPreferenceDefaultsOffAndToleratesWrongTypes() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "HDRPreviewTests-\(UUID().uuidString)"))
        let prefs = AppPreferences(defaults: suite)
        XCTAssertFalse(prefs.hdrPreview)
        suite.set("yes", forKey: AppPreferences.Key.hdrPreview)
        XCTAssertFalse(prefs.hdrPreview, "a value of the wrong type reads as the default")
        prefs.hdrPreview = true
        XCTAssertTrue(AppPreferences(defaults: suite).hdrPreview)
    }
}
