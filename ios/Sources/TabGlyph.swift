import Foundation
import SwiftUI
import UIKit

/// 底栏三枚图标（b90 起：旧自绘路径渲染成 UIImage，塞进原生 TabView 的 tabItem）。
///
/// 图形沿用旧自绘底栏那一套：24×24 设计框、1.7 的线宽、圆头圆角，
/// 未选中画空心、选中换实心（实心不是把空心加粗，而是另一套闭合路径）。
/// 实心版都留了「洞」：齿轮的中心孔、盾牌里的对勾、球上的两条经纬圈，
/// 避免选中后只剩一团纯色。
///
/// 为什么画成 UIImage：原生 tabItem 的 icon 只认 Image，自绘 View 会被丢掉；
/// 而 SF Symbol 的 fill 变体（b89 试过）是另一套形状，比例对不上旧图形，
/// 用户明确否掉。用 .alwaysTemplate 输出，未选中灰 / 选中着色由系统底栏自己上，
/// 这里只负责「空心 ↔ 实心」的形状变化。
enum TabGlyphKind {
    case overview
    case proxy
    case network
    case settings
}

enum TabGlyphImage {
    /// 取某页的图标。selected 换实心版本。
    static func image(_ kind: TabGlyphKind, selected: Bool) -> UIImage {
        switch (kind, selected) {
        case (.overview, false): return overviewIdle
        case (.overview, true): return overviewFilled
        case (.proxy, false): return proxyIdle
        case (.proxy, true): return proxyFilled
        case (.network, false): return networkIdle
        case (.network, true): return networkFilled
        case (.settings, false): return settingsIdle
        case (.settings, true): return settingsFilled
        }
    }

    // 八张图全部预生成（每次都是同一像素，没必要重复画）。
    private static let overviewIdle = render(.overview, filled: false)
    private static let overviewFilled = render(.overview, filled: true)
    private static let proxyIdle = render(.proxy, filled: false)
    private static let proxyFilled = render(.proxy, filled: true)
    private static let networkIdle = render(.network, filled: false)
    private static let networkFilled = render(.network, filled: true)
    private static let settingsIdle = render(.settings, filled: false)
    private static let settingsFilled = render(.settings, filled: true)

    /// 24×24pt 设计框、3x 位图。颜色无所谓——template 模式只取 alpha 当蒙版。
    private static func render(_ kind: TabGlyphKind, filled: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        // clear 混合模式要往 alpha 通道里擦，必须是透明底。
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24), format: format)
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            let glyph = designPath(kind, filled: filled)
            cg.addPath(glyph.outline.cgPath)
            if filled {
                // even-odd：外轮廓填充底色，具体内部镂空按图层决定是否额外描外边或用 clear 挖空。
                cg.setFillColor(UIColor.black.cgColor)
                cg.fillPath(using: .evenOdd)

                // 实心态外轮廓默认再描一遍 1.7pt（v3.3.6），仅补偿对外尺寸（+0.85pt），
                // 使选中态与空心态外接尺寸完全对齐。概览等由多块各自留隙的图标可跳过外描边，
                // 改用增大单块尺寸把空隙让出来（v3.8.15）。
                if glyph.strokeOutlineInFilled {
                    cg.addPath(glyph.outline.cgPath)
                    cg.setStrokeColor(UIColor.black.cgColor)
                    cg.setLineWidth(1.7)
                    cg.setLineCap(.round)
                    cg.setLineJoin(.round)
                    cg.strokePath()
                }

                // 实心挖孔（如齿轮中心孔）：直接用 clear 填孔，不走描边吃掉孔径。
                if let hole = glyph.holeCut {
                    cg.setBlendMode(.clear)
                    cg.addPath(hole.cgPath)
                    cg.fillPath()
                    cg.setBlendMode(.normal)
                }

                if let cut = glyph.cut {
                    // 对勾/地球经纬线擦除（v3.8.15）：支持在实心外边界内裁剪，
                    // 既让内部线条通达边缘，又绝不啃出外部缺口。
                    if let clipPath = glyph.clipCutToFilledBounds {
                        cg.saveGState()
                        cg.addPath(clipPath.cgPath)
                        cg.clip()
                    }
                    cg.setBlendMode(.clear)
                    cg.setLineWidth(glyph.cutLineWidth)
                    cg.setLineCap(.round)
                    cg.setLineJoin(.round)
                    cg.addPath(cut.cgPath)
                    cg.strokePath()
                    cg.setBlendMode(.normal)
                    if glyph.clipCutToFilledBounds != nil {
                        cg.restoreGState()
                    }
                }
            } else {
                cg.setStrokeColor(UIColor.black.cgColor)
                cg.setLineWidth(1.7)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.strokePath()
                // 未选中态的「实心笔画」：盾牌里那枚对勾。
                // v2.8.2 之前空心态只描一个空盾，24pt 下看着像个空壳（用户：
                // 「代理图标没选时太空了，没选时里面有个黑色实心勾，跟选中时反着的」）。
                // 现在未选中 = 空盾 + 实心勾，选中 = 实心盾 + 挖空的勾，正好反过来。
                if let ink = glyph.ink {
                    cg.addPath(ink.cgPath)
                    cg.setLineWidth(2.1)
                    cg.strokePath()
                }
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    // MARK: - 路径（与 backup-tabbar-b87 的 TabGlyph 同一套，只是去掉了缩放变换）

    /// 一张图的三层：外形、实心态要挖掉的笔画/孔洞、空心态额外描的笔画。
    private struct GlyphPaths {
        let outline: Path
        var cut: Path? = nil
        var ink: Path? = nil
        var strokeOutlineInFilled: Bool = true
        var holeCut: Path? = nil
        var cutLineWidth: CGFloat = 2.1
        var clipCutToFilledBounds: Path? = nil
    }

    /// 24 单位设计框下的原始路径。旧 View 里按显示尺寸缩放，这里固定 24pt 一次画死。
    private static func designPath(_ kind: TabGlyphKind, filled: Bool) -> GlyphPaths {
        switch kind {
        case .overview:
            // 空心态外接 (9.3 + 2.4 + 9.3 + 1.7) = 22.7；实心态用 10.1 块 + 2.5 缝隙 + 不外描，
            // 总包络同为 22.7，但中间白色十字缝从 0.7pt 扩宽到 2.5pt（v3.8.15）。
            return filled
                ? GlyphPaths(outline: overviewFilledPath(), strokeOutlineInFilled: false)
                : GlyphPaths(outline: overviewPath())
        case .proxy:
            // 选中：实心盾 + 舒展加粗的挖空对勾；未选中：空盾 + 实心对勾。
            return filled
                ? GlyphPaths(outline: proxyPath(), cut: proxyFilledCheckStroke(), cutLineWidth: 2.35)
                : GlyphPaths(outline: proxyPath(), ink: proxyCheckStroke())
        case .network:
            // 实心球：外圆填+描达 20.9pt，经纬线在球内裁剪擦除，通达球缘且内部镂空更清晰（v3.8.15）。
            return filled
                ? GlyphPaths(
                    outline: globeDisc(),
                    cut: globeFilledWire(),
                    cutLineWidth: 2.15,
                    clipCutToFilledBounds: globeFilledClip()
                )
                : GlyphPaths(outline: networkPath())
        case .settings:
            if filled {
                // 只对外齿轮填+描，中心孔用 clear 实心挖空，直径扩展到 8.7pt（v3.8.15）。
                return GlyphPaths(outline: settingsOuterPath(), holeCut: settingsHolePath(radius: 4.35))
            }
            var p = settingsOuterPath()
            p.addPath(settingsHolePath(radius: 3.9))
            return GlyphPaths(outline: p)
        }
    }

    /// 概览（空心）：2×2 圆角方块。
    private static func overviewPath() -> Path {
        var p = Path()
        let side: CGFloat = 9.3
        let gap: CGFloat = 2.4
        let pitch = side + gap
        let corner: CGFloat = 2.7
        for sx in [-1, 1] {
            for sy in [-1, 1] {
                let cx = 12 + CGFloat(sx) * pitch / 2
                let cy = 12 + CGFloat(sy) * pitch / 2
                p.addRoundedRect(
                    in: CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side),
                    cornerSize: CGSize(width: corner, height: corner),
                    style: .continuous
                )
            }
        }
        return p
    }

    /// 概览（实心）：总外接与空心态同为 22.7×22.7，但中间十字空隙扩至 2.5pt。
    private static func overviewFilledPath() -> Path {
        var p = Path()
        let side: CGFloat = 10.1
        let gap: CGFloat = 2.5
        let pitch = side + gap
        let corner: CGFloat = 2.9
        for sx in [-1, 1] {
            for sy in [-1, 1] {
                let cx = 12 + CGFloat(sx) * pitch / 2
                let cy = 12 + CGFloat(sy) * pitch / 2
                p.addRoundedRect(
                    in: CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side),
                    cornerSize: CGSize(width: corner, height: corner),
                    style: .continuous
                )
            }
        }
        return p
    }

    /// 代理：盾牌。上边两角圆角、两侧直下、底部收成一个圆头的尖。
    ///
    /// 选中态不是简单填满：纯色盾缩到 23pt 就只剩一团黑，分不清是盾还是水滴。
    /// 所以实心版在中间擦一枚对勾（安全/通过的含义也正好对得上「代理」），
    /// 对勾单独由 `proxyCheckStroke()` 给出，见 `render` 里的擦除逻辑。
    private static func proxyPath() -> Path {
        var p = Path()
        let half: CGFloat = 9.15      // 半宽
        let top: CGFloat = 2.0
        let tip: CGFloat = 22.2
        let shoulder: CGFloat = 13.2  // 直边结束、开始收尖的位置
        let r: CGFloat = 4.1          // 上圆角

        p.move(to: CGPoint(x: 12 - half, y: top + r))
        // 左上圆角：180° → 270°（注意 Path.addArc 在翻转坐标系里方向是反的，
        // 所以这里一律用折线自己描，不再用 addArc）
        addArc(&p, center: CGPoint(x: 12 - half + r, y: top + r), radius: r, from: 180, to: 270, moveFirst: false)
        p.addLine(to: CGPoint(x: 12 + half - r, y: top))
        addArc(&p, center: CGPoint(x: 12 + half - r, y: top + r), radius: r, from: 270, to: 360, moveFirst: false)
        p.addLine(to: CGPoint(x: 12 + half, y: shoulder))
        p.addCurve(to: CGPoint(x: 12, y: tip),
                   control1: CGPoint(x: 12 + half, y: shoulder + 4.3),
                   control2: CGPoint(x: 12 + half * 0.52, y: tip - 1.5))
        p.addCurve(to: CGPoint(x: 12 - half, y: shoulder),
                   control1: CGPoint(x: 12 - half * 0.52, y: tip - 1.5),
                   control2: CGPoint(x: 12 - half, y: shoulder + 4.3))
        p.closeSubpath()
        return p
    }

    /// 空心盾里的对勾（2.1 宽）。
    private static func proxyCheckStroke() -> Path {
        var check = Path()
        check.move(to: CGPoint(x: 8.80, y: 11.25))
        check.addLine(to: CGPoint(x: 11.10, y: 13.60))
        check.addLine(to: CGPoint(x: 15.50, y: 8.90))
        return check
    }

    /// 实心盾里舒展扩大的挖空对勾（2.35 宽），避免选中后中心镂空缩成一团。
    private static func proxyFilledCheckStroke() -> Path {
        var check = Path()
        check.move(to: CGPoint(x: 7.70, y: 11.65))
        check.addLine(to: CGPoint(x: 10.75, y: 14.70))
        check.addLine(to: CGPoint(x: 16.55, y: 8.65))
        return check
    }

    /// 设置：8 齿齿轮外轮廓。
    private static func settingsOuterPath() -> Path {
        var p = Path()
        let teeth = 8
        let step: CGFloat = 360 / 8
        let rOut: CGFloat = 10.4
        let rRoot: CGFloat = 7.9
        let head: CGFloat = 11.5   // 齿顶半角
        let base: CGFloat = 17.5   // 齿根半角

        for i in 0..<teeth {
            let a = CGFloat(i) * step - 90
            let pts = [
                point(rRoot, a - base), point(rOut, a - head),
                point(rOut, a + head), point(rRoot, a + base)
            ]
            if i == 0 {
                p.move(to: pts[0])
            } else {
                p.addLine(to: pts[0])
            }
            for q in pts.dropFirst() { p.addLine(to: q) }
            // 谷底：沿齿根圆走到下一个齿
            addArc(&p, center: CGPoint(x: 12, y: 12), radius: rRoot,
                   from: a + base, to: a + step - base, moveFirst: false, steps: 8)
        }
        p.closeSubpath()
        return p
    }

    /// 设置齿轮中心圆孔路径。
    private static func settingsHolePath(radius: CGFloat) -> Path {
        var p = Path()
        p.addEllipse(in: CGRect(x: 12 - radius, y: 12 - radius, width: radius * 2, height: radius * 2))
        return p
    }

    /// 网络（v2.8.0）：球形网络——一个球，正面两条经纬圈。
    ///
    /// 之前画的是「带两根天线的路由器」，24pt 下那两根天线只有 1.6 宽、6.4 长，
    /// 用户看着就是一坨（2026-11-15：「太丑了换球形网络那个图标」）。
    /// 现在改成球：外圆 + 一条经圈（竖椭圆）+ 一条纬圈（横椭圆），三笔就够，
    /// 空心只剩线条、实心是一整片球上擦出两条圈，两种状态都认得出是球。
    private static func networkPath() -> Path {
        var p = Path()
        p.addEllipse(in: CGRect(x: 2.4, y: 2.4, width: 19.2, height: 19.2))
        p.addEllipse(in: meridianRect())
        p.addEllipse(in: latitudeRect())
        return p
    }

    /// 实心球：只有外圆，靠 even-odd 填成一整片（三条子路径一起填会被挖成条带）。
    private static func globeDisc() -> Path {
        var p = Path()
        p.addEllipse(in: CGRect(x: 2.4, y: 2.4, width: 19.2, height: 19.2))
        return p
    }

    /// 实心球裁剪外边界：外圆 `2.4..21.6` 加 `1.7pt` 描边后外缘落在 `1.55..22.45`。
    private static func globeFilledClip() -> Path {
        var p = Path()
        p.addEllipse(in: CGRect(x: 1.55, y: 1.55, width: 20.9, height: 20.9))
        return p
    }

    /// 实心球上宽阔的经纬线（在 `globeFilledClip` 内裁剪擦除，通达球边且内部镂空宽阔清晰）。
    private static func globeFilledWire() -> Path {
        var p = Path()
        p.addEllipse(in: CGRect(x: 12 - 4.9, y: 2.2, width: 9.8, height: 19.6))
        p.addEllipse(in: CGRect(x: 2.2, y: 12 - 4.6, width: 19.6, height: 9.2))
        return p
    }

    /// 经圈：竖椭圆，宽 8.6、高 19.2，正好贴在外圆上。
    private static func meridianRect() -> CGRect {
        CGRect(x: 12 - 4.3, y: 2.4, width: 8.6, height: 19.2)
    }

    /// 纬圈：横椭圆，宽 19.2、高 8.2。比经圈扁一点，看着才像赤道而不是第二个经圈。
    private static func latitudeRect() -> CGRect {
        CGRect(x: 2.4, y: 12 - 4.1, width: 19.2, height: 8.2)
    }

    // MARK: - 小工具

    private static func point(_ r: CGFloat, _ deg: CGFloat) -> CGPoint {
        let rad = deg * .pi / 180
        return CGPoint(x: 12 + r * cos(rad), y: 12 + r * sin(rad))
    }

    /// 用折线描圆弧。SwiftUI 里 `Path.addArc` 的顺/逆时针在翻转坐标系下会反着走，
    /// 1.28.4 已经被它画成过「一只眼睛」，所以这里坚持自己采样。
    private static func addArc(_ p: inout Path,
                               center: CGPoint,
                               radius: CGFloat,
                               from a0: CGFloat,
                               to a1: CGFloat,
                               moveFirst: Bool,
                               steps: Int = 16) {
        for i in 0...steps {
            let deg = a0 + (a1 - a0) * CGFloat(i) / CGFloat(steps)
            let rad = deg * .pi / 180
            let q = CGPoint(x: center.x + radius * cos(rad), y: center.y + radius * sin(rad))
            if i == 0 && moveFirst {
                p.move(to: q)
            } else {
                p.addLine(to: q)
            }
        }
    }
}
