import SwiftUI

/// ウィジェットの寝顔。会話画面の寝顔と同じ形と色を、背景なしの図形だけで枠いっぱいに描く。
/// 会話画面の描画は目に黒いまぶたを重ねるので、単色で表示されるウィジェットでは目が塊になる。
struct SleepingCatFace: View {
    static let widgetKind = "CaRotSleepingWidget"
    enum Detail: CaseIterable, Sendable {
        /// スタンバイの小枠。
        case full
        /// ロック画面の横長枠。細いひげを省き、目と Z を大きくする。
        case compact
    }

    private struct Part {
        let path: NormalizedPath
        let color: Color
        /// キャンバスの高さに対する線の太さ。nil は塗り。
        var lineWidth: CGFloat?
    }

    /// 形と塗りの範囲は枠のサイズに依存しない。各表示形式で最初の一度だけ計算する。
    @MainActor private struct Artwork {
        let parts: [Part]
        let bounds: CGRect

        init(_ detail: Detail) {
            parts = SleepingCatFace.parts(detail)
            let aspect = CGFloat(CatFaceGeometry.aspectRatio)
            bounds = parts.reduce(CGRect.null) { result, part in
                let box = part.path.bounds, line = (part.lineWidth ?? 0) / 2
                return result.union(CGRect(x: box.minX * aspect, y: box.minY,
                                           width: box.width * aspect, height: box.height).insetBy(dx: -line, dy: -line))
            }
        }

        func canvas(in size: CGSize) -> CGRect {
            let height = 0.97 * min(size.width / bounds.width, size.height / bounds.height)
            return CGRect(x: size.width / 2 - bounds.midX * height, y: size.height / 2 - bounds.midY * height,
                          width: CGFloat(CatFaceGeometry.aspectRatio) * height, height: height)
        }
    }

    private static let full = Artwork(.full)
    private static let compact = Artwork(.compact)
    let detail: Detail

    var body: some View {
        let artwork = detail == .full ? Self.full : Self.compact
        GeometryReader { proxy in
            let canvas = artwork.canvas(in: proxy.size)
            ZStack {
                ForEach(artwork.parts.indices, id: \.self) { index in
                    let part = artwork.parts[index], path = part.path.path(in: canvas)
                    if let lineWidth = part.lineWidth {
                        path.stroke(part.color, style: StrokeStyle(lineWidth: lineWidth * canvas.height,
                                                                   lineCap: .round, lineJoin: .round))
                    } else {
                        path.fill(part.color)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("CaRotを起こす")
    }

    private static func parts(_ detail: Detail) -> [Part] {
        let appearance = CatFaceAppearance.preset(.sleeping)
        let lineScale: CGFloat = 1.35  // 小さい枠でも口とひげが見える太さ。コントラスト強調の会話画面と同じ。
        let mouth = CatFaceGeometry.mouth(appearance: appearance, opening: 0, lineScale: lineScale)
        var parts = CatFaceSide.allCases.map {
            Part(path: CatFaceGeometry.eye(side: $0, appearance: appearance).closedLid, color: Palette.closedLid)
        }
        parts.append(Part(path: mouth.neck, color: Palette.cream))
        parts += mouth.lines.map {
            Part(path: $0, color: Palette.cream, lineWidth: CatFaceGeometry.mouthLineWidth * lineScale)
        }
        parts.append(Part(path: CatFaceGeometry.nose(yawn: 0), color: Palette.nose))
        if detail == .full {
            parts += CatFaceSide.allCases.flatMap {
                CatFaceGeometry.whiskers(side: $0, appearance: appearance, lineScale: lineScale)
            }.map { Part(path: $0, color: Palette.cream) }
        }
        return parts + CatFaceGeometry.sleepMarks().map { Part(path: $0, color: Palette.sleepMark) }
    }
}
