import XCTest
import AppKit
@testable import LaunchBoard

final class MenuBarIconTests: XCTestCase {
    func testGlyphsAreEighteenPointTemplates() {
        for image in [MenuBarIcon.normal, MenuBarIcon.attention] {
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        }
        XCTAssertTrue(MenuBarIcon.image(attention: true) === MenuBarIcon.attention)
        XCTAssertTrue(MenuBarIcon.image(attention: false) === MenuBarIcon.normal)
    }

    func testAttentionAddsOnlyTheTopRightDot() throws {
        let normal = try alpha(MenuBarIcon.normal), attention = try alpha(MenuBarIcon.attention)
        // @2x pixels, origin top-left. Dot centre (15, 3)pt; the short first bar ends at 11pt.
        XCTAssertEqual(normal[6 * 36 + 30], 0)
        XCTAssertGreaterThan(attention[6 * 36 + 30], 200)
        // Bars are identical in both glyphs; the hollow bar's centre stays empty.
        XCTAssertGreaterThan(normal[8 * 36 + 12], 200)
        XCTAssertGreaterThan(normal[18 * 36 + 28], 200)
        XCTAssertEqual(normal[28 * 36 + 12], 0)
        XCTAssertGreaterThan(normal[28 * 36 + 5], 200)
        let differing = zip(normal, attention).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        XCTAssertTrue(differing.allSatisfy { $0 % 36 >= 25 && $0 / 36 <= 11 }, "attention glyph changed pixels outside the dot")
    }

    /// Renders at 2x into a 36x36 bitmap and returns the alpha channel row by row from the top.
    private func alpha(_ image: NSImage) throws -> [UInt8] {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 36 * 4, bitsPerPixel: 32))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(rep.bitmapData)
        return (0..<36 * 36).map { data[$0 * 4 + 3] }
    }
}
