import AppKit
import SwiftUI
import XCTest
@testable import DualDock

@MainActor
final class LocalCardAppearanceTests: XCTestCase {
    private func render<Content: View>(_ content: Content, dark: Bool = false) async throws -> NSBitmapImageRep {
        let view = NSHostingController(rootView: content
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = view.sizeThatFits(in: CGSize(width: 400, height: 500))
        let rect = NSRect(origin: .zero, size: CGSize(width: ceil(size.width), height: ceil(size.height)))
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view.view
        defer { window.close() }
        view.view.frame = rect
        view.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        view.view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.view.bitmapImageRepForCachingDisplay(in: rect))
        view.view.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    private func keep(_ bitmap: NSBitmapImageRep, name: String) throws {
        if let location = ProcessInfo.processInfo.environment["DUALDOCK_LOCAL_CARD_RENDER_DIR"] {
            let folder = URL(fileURLWithPath: location, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent(name + ".png"))
        }
    }

    func testBatteryGaugeRepresentsTheMeasuredFraction() async throws {
        var greenPixels: [Int] = []
        for level in [0.0, 26.0, 86.0, 100.0] {
            let state = ToolBatteryState.reading(.init(percent: level, powerSource: .battery,
                                                       charging: false, fullyCharged: level == 100))
            let image = try await render(ToolBatteryGauge(state: state, compact: false).frame(width: 70, height: 32))
            let count = (0..<image.pixelsWide).filter { x in
                guard let color = image.colorAt(x: x, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB) else { return false }
                return color.greenComponent > color.redComponent + 0.12 && color.greenComponent > color.blueComponent + 0.12
            }.count
            greenPixels.append(count)
        }
        XCTAssertEqual(greenPixels[0], 0)
        XCTAssertGreaterThan(greenPixels[3], 35)
        XCTAssertEqual(Double(greenPixels[1]) / Double(greenPixels[3]), 0.26, accuracy: 0.03)
        XCTAssertEqual(Double(greenPixels[2]) / Double(greenPixels[3]), 0.86, accuracy: 0.03)
    }

    func testDetailLayoutFitsBatteryStatesInLightAndDark() async throws {
        let battery = ToolBatteryState.reading(.init(percent: 26, powerSource: .battery, charging: false, fullyCharged: false))
        let charging = ToolBatteryState.reading(.init(percent: 82, powerSource: .external, charging: true, fullyCharged: false))
        for (state, name) in [(battery, "battery"), (charging, "charging"), (.notInstalled, "absent"), (.unavailable, "unavailable"), (.loading, "loading")] {
            for language in [AppLanguage.simplifiedChinese, .english] {
                let bitmap = try await render(BatteryStatusDetail(state: state)
                    .environment(\.dualDockLanguage, language)
                    .environment(\.locale, Locale(identifier: language.rawValue)),
                    dark: language == .simplifiedChinese)
                XCTAssertEqual(bitmap.size.width, ToolCardStyle.panelWidth, accuracy: 0.5)
                XCTAssertLessThan(bitmap.size.height, 170)
                XCTAssertGreaterThan(bitmap.size.height, 75)
                try keep(bitmap, name: name + "-" + language.rawValue)
            }
        }
        let disk = try await render(StorageStatusDetail(free: 107_000_000_000, total: 512_000_000_000)
            .environment(\.dualDockLanguage, .simplifiedChinese), dark: true)
        XCTAssertEqual(disk.size.width, ToolCardStyle.panelWidth, accuracy: 0.5)
        try keep(disk, name: "storage-zh-Hans")
    }
}
