import SwiftUI
import UIKit
import XCTest
@testable import CatRobot

/// ウィジェットは場所によって色を落とし、背景も外す。形（不透明な画素）だけで寝顔と分かり、枠で切れないことを確かめる。
@MainActor
final class SleepingCatFaceTests: XCTestCase {
    /// iPhone のスタンバイ・ホーム画面の小枠とロック画面の横長枠から、余白を除いたおよその大きさ。
    private let small = CGSize(width: 126, height: 126)
    private let rectangular = CGSize(width: 160, height: 72)

    func testWakeControlUsesTheAppProfileAsATintableSymbol() throws {
        let plugIns = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let widgets = try XCTUnwrap(Bundle(url: plugIns.appendingPathComponent("CaRotWidgets.appex")))
        for bundle in [Bundle.main, widgets] {
            let symbol = try XCTUnwrap(UIImage(named: "CaRotProfile", in: bundle, compatibleWith: nil))
            XCTAssertTrue(symbol.isSymbolImage)
            for scale in [Image.Scale.small, .medium, .large] {
                XCTAssertNoThrow(try checkProfile(in: bundle, scale: scale), "Missing \(scale) profile")
            }
        }
    }

    private func checkProfile(in bundle: Bundle, scale: Image.Scale) throws {
        let view = Image("CaRotProfile", bundle: bundle)
            .imageScale(scale)
            .font(.system(size: 32)).foregroundStyle(.white)
            .frame(width: 52, height: 52)
        let image = try render(view, name: "CaRotProfile-\(scale)-" + (bundle.bundleIdentifier ?? ""))
        let bounds = try XCTUnwrap(image.drawnBounds, "Empty symbol: \(scale)")
        // AppIcon.png の猫は幅531 × 高さ760。左向きで、塗りの約54%が右半分にある。
        XCTAssertEqual(bounds.width / bounds.height, 0.70, accuracy: 0.04)
        // Check all three scales. A large symbol still needs room for both ear tips and the neck.
        let expectedHeight: CGFloat = scale == .small ? 0.56 : (scale == .large ? 0.91 : 0.72)
        XCTAssertEqual(bounds.height / CGFloat(image.height), expectedHeight, accuracy: 0.05)
        XCTAssertEqual(bounds.midX, CGFloat(image.width) / 2, accuracy: 2)
        XCTAssertGreaterThan(bounds.minY, 0)
        XCTAssertLessThan(bounds.maxY, CGFloat(image.height))
        // A filled profile, with the white square of the app icon removed for system tinting.
        let ink = image.count { pixel, _ in pixel.alpha > 128 }
        let right = image.count { pixel, x in pixel.alpha > 128 && CGFloat(x) + 0.5 >= bounds.midX }
        XCTAssertGreaterThan(right, ink / 2, "The cat should face left")
        XCTAssertEqual(CGFloat(ink) / (bounds.width * bounds.height), 0.56, accuracy: 0.06)
    }

    func testBothSizesShowTheWholeSleepingFaceWithoutABackground() throws {
        for (detail, size) in [(SleepingCatFace.Detail.full, small), (.compact, rectangular)] {
            let image = try render(detail, size)
            let name = "\(detail)"
            XCTAssertGreaterThan(image.count { $0.isGold && $1 < image.width / 2 }, 200, "\(name): left eye")
            XCTAssertGreaterThan(image.count { $0.isGold && $1 >= image.width / 2 }, 200, "\(name): right eye")
            XCTAssertGreaterThan(image.count { pixel, _ in pixel.isBlue }, 200, "\(name): the Zs")
            XCTAssertGreaterThan(image.count { pixel, _ in pixel.isCoral }, 50, "\(name): nose")

            // 目に黒いまぶたなどが残ると、単色の表示では目が塊になる。
            XCTAssertEqual(image.count { pixel, _ in pixel.alpha > 128 && pixel.brightness < 60 }, 0,
                           "\(name): dark shapes turn into blobs in tinted widgets")
            XCTAssertLessThan(image.opaqueFraction, 0.25, "\(name): the background must stay clear")

            let drawn = try XCTUnwrap(image.drawnBounds, name)
            XCTAssertGreaterThan(drawn.minX, 0, "\(name): cut at the left")
            XCTAssertGreaterThan(drawn.minY, 0, "\(name): cut at the top")
            XCTAssertLessThan(drawn.maxX, CGFloat(image.width), "\(name): cut at the right")
            XCTAssertLessThan(drawn.maxY, CGFloat(image.height), "\(name): cut at the bottom")
            // 小さい枠を余らせない。縦か横のどちらかはほぼいっぱいに使う。
            XCTAssertGreaterThan(max(drawn.width / CGFloat(image.width), drawn.height / CGFloat(image.height)), 0.93,
                                 "\(name): too small for the widget")
        }
    }

    func testCompactFaceDropsTheWhiskersToEnlargeTheEyes() throws {
        let full = try XCTUnwrap(render(.full, rectangular).bounds { $0.isGold })
        let compact = try XCTUnwrap(render(.compact, rectangular).bounds { $0.isGold })
        XCTAssertGreaterThan(compact.width, full.width * 1.08)
    }

    private func render(_ detail: SleepingCatFace.Detail, _ size: CGSize) throws -> Bitmap {
        try render(SleepingCatFace(detail: detail).frame(width: size.width, height: size.height),
                   name: "sleeping-widget-\(detail)-\(Int(size.width))x\(Int(size.height))")
    }

    private func render(_ content: some View, name: String) throws -> Bitmap {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 3
        renderer.isOpaque = false
        let image = try XCTUnwrap(renderer.cgImage)
        let attachment = XCTAttachment(image: UIImage(cgImage: image))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return try XCTUnwrap(Bitmap(image))
    }
}

private struct Pixel {
    let red, green, blue, alpha: Int
    var brightness: Int { max(red, green, blue) }
    var isGold: Bool { alpha > 200 && red > 200 && green > 150 && blue < 120 }
    var isBlue: Bool { alpha > 200 && blue > 200 && blue - red > 60 }
    var isCoral: Bool { alpha > 200 && red > 200 && (100...180).contains(green) && (70...150).contains(blue) }
}

private struct Bitmap {
    let width, height: Int
    private let bytes: [UInt8]

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        self.bytes = bytes
    }

    private func pixel(_ index: Int) -> Pixel {
        Pixel(red: Int(bytes[index * 4]), green: Int(bytes[index * 4 + 1]),
              blue: Int(bytes[index * 4 + 2]), alpha: Int(bytes[index * 4 + 3]))
    }

    /// 条件に合う画素の数。2つ目の引数は x。
    func count(_ matches: (Pixel, Int) -> Bool) -> Int {
        (0..<width * height).count { matches(pixel($0), $0 % width) }
    }

    var opaqueFraction: Double { Double(count { pixel, _ in pixel.alpha > 128 }) / Double(width * height) }
    var drawnBounds: CGRect? { bounds { $0.alpha > 0 } }

    func bounds(_ matches: (Pixel) -> Bool) -> CGRect? {
        var result: CGRect?
        for index in 0..<width * height where matches(pixel(index)) {
            let point = CGRect(x: index % width, y: index / width, width: 1, height: 1)
            result = result?.union(point) ?? point
        }
        return result
    }
}
