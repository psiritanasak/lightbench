import XCTest

/// Live-found 2026-12-24: after Close Photo the Metal canvas kept the closed photo's last frame behind the "No photo open" hint, because
/// `ImageRenderer.draw` returns early without an image and never clears the drawable. The canvas is hidden while nothing is open.
final class EditorCanvasNoPhotoTests: XCTestCase {
    private func text(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func testTheEditorCanvasIsHiddenWhileNoPhotoIsOpen() throws {
        let view = try text("Sources/UI/ContentView.swift")
        let start = try XCTUnwrap(view.range(of: "MetalImageView(")?.upperBound, "the Editor's MetalImageView call is gone: re-pin")
        let tail = view[start...]
        let end = try XCTUnwrap(tail.range(of: "if document.isLoadingImage")?.lowerBound, "the loading overlay moved: re-pin")
        XCTAssertTrue(tail[..<end].contains(".opacity(document.currentImage == nil ? 0 : 1)"),
                      "the canvas must be hidden when no photo is open (the opacity belongs on the MetalImageView)")
        // The renderer's early return is the reason: if it ever clears the drawable itself this pin can go.
        XCTAssertTrue(try text("Sources/Rendering/ImageRenderer.swift").contains("guard let image,"))
    }
}
