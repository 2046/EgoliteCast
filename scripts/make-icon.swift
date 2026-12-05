// 生成 EgoliteCast 的 app 图标（1024×1024 PNG）。
//
// 用法:
//   swift scripts/make-icon.swift /tmp/icon-14.png            # 常规版（128 及以上切片都用它缩）
//   swift scripts/make-icon.swift /tmp/icon-14-16.png --size 16   # 小尺寸版（icns 的 16px 切片）
//   swift scripts/make-icon.swift /tmp/icon-14-32.png --size 32   # 小尺寸版（icns 的 32px 切片）
//
// 小尺寸版是同一套几何，只把右下两扇窗口放大 ~30%、间隙拉开、描边加粗，缩到 16/32px 才分得出两扇；
// 128 及以上的切片一律用常规版（不带 --size）缩出来。
//
// 设计（定稿 candidate-14）：冰蓝玻璃底 + 三枚由宽到窄的磨砂玻璃圆片 + 底部斜向波光 + 右下两扇叠放窗口。
// 整图无文字，圆角块以外完全透明（alpha 0）。
// 只用 CoreGraphics / AppKit，不读任何位图资源：改这里的数字就能重渲。

import AppKit
import CoreGraphics

// MARK: - 参数

var outPath = "/tmp/icon-1024.png"
var smallVariant: Int? = nil
do {
    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--size":
            i += 1
            if i < args.count { smallVariant = Int(args[i]) }
        default:
            outPath = args[i]
        }
        i += 1
    }
}
let isSmall = smallVariant != nil

// MARK: - 基础设施

let size: CGFloat = 1024
guard let ctx = CGContext(
    data: nil, width: Int(size), height: Int(size),
    bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    FileHandle.standardError.write(Data("无法创建画布\n".utf8))
    exit(1)
}
// 圆角块以外必须完全透明：先清空，全程不做任何整画布填充。
ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: CGColorSpaceCreateDeviceRGB(),
        components: [
            CGFloat((hex >> 16) & 0xff) / 255,
            CGFloat((hex >> 8) & 0xff) / 255,
            CGFloat(hex & 0xff) / 255,
            alpha,
        ]
    )!
}

/// CG 画布 y 轴朝上，参考图 y 轴朝下。几何全部按「图坐标」（左上角为原点）写，靠这两个函数换算。
func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: size - y) }
func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: size - y - h, width: w, height: h)
}

func linearGradient(_ stops: [(UInt32, CGFloat)], at locations: [CGFloat]) -> CGGradient {
    CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: stops.map { rgb($0.0, $0.1) } as CFArray,
        locations: locations
    )!
}

// MARK: - superellipse

/// Apple 图标用的圆角块（superellipse，n≈5），比普通圆角矩形更接近系统形状。
/// 参数式 x = R|cos t|^(2/n)，隐式 |x/R|^n + |y/R|^n = 1。
func squirclePointAtParameter(center: CGPoint, radius: CGFloat, n: CGFloat = 5, t: CGFloat) -> CGPoint {
    let ct = cos(t), st = sin(t)
    let x = center.x + radius * pow(abs(ct), 2 / n) * (ct < 0 ? -1 : 1)
    let y = center.y + radius * pow(abs(st), 2 / n) * (st < 0 ? -1 : 1)
    return CGPoint(x: x, y: y)
}

func squircle(center: CGPoint, radius: CGFloat, n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let steps = 900
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let p = squirclePointAtParameter(center: center, radius: radius, n: n, t: t)
        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    path.closeSubpath()
    return path
}

/// 只取 superellipse 上极角落在 [startDeg, endDeg] 的一段（用于内侧高光弧）。
/// 按极角均匀取样、每个极角二分反解参数 t —— 直接按 t 均匀取样会在 90°/180° 处跳十几个像素。
func squircleDir(firstQuadrantPolar phi: CGFloat, n: CGFloat = 5) -> CGPoint {
    func polarOf(_ t: CGFloat) -> CGFloat {
        atan2(pow(abs(sin(t)), 2 / n), pow(abs(cos(t)), 2 / n))
    }
    var lo: CGFloat = 0, hi: CGFloat = .pi / 2
    for _ in 0..<60 {
        let mid = (lo + hi) / 2
        if polarOf(mid) < phi { lo = mid } else { hi = mid }
    }
    let t = (lo + hi) / 2
    return CGPoint(x: pow(abs(cos(t)), 2 / n), y: pow(abs(sin(t)), 2 / n))
}

func squirclePoint(center: CGPoint, radius: CGFloat, deg: CGFloat, n: CGFloat = 5) -> CGPoint {
    var d = deg.truncatingRemainder(dividingBy: 360)
    if d < 0 { d += 360 }
    var sx: CGFloat = 1, sy: CGFloat = 1
    if d > 180 { d = 360 - d; sy = -1 }
    if d > 90 { d = 180 - d; sx = -1 }
    let u = squircleDir(firstQuadrantPolar: d * .pi / 180, n: n)
    return CGPoint(x: center.x + radius * u.x * sx, y: center.y + radius * u.y * sy)
}

func squircleArc(center: CGPoint, radius: CGFloat, startDeg: CGFloat, endDeg: CGFloat,
                 n: CGFloat = 5, step: CGFloat = 0.5) -> CGPath {
    let path = CGMutablePath()
    var deg = startDeg
    var first = true
    while deg <= endDeg + 0.0001 {
        let p = squirclePoint(center: center, radius: radius, deg: deg, n: n)
        if first { path.move(to: p); first = false } else { path.addLine(to: p) }
        deg += step
    }
    return path
}

// MARK: - 几何常量（按参考图量出，图坐标）

let center = CGPoint(x: 512, y: 512)
let bodyRadius: CGFloat = 412
let body = squircle(center: center, radius: bodyRadius)

// 三枚由宽到窄的玻璃圆片：中心、半轴
let discBig = (c: P(346, 487), rx: 160.0, ry: 196.0)
let discMid = (c: P(558, 484), rx: 92.0, ry: 180.0)
let discRight = (c: P(742, 484), rx: 60.0, ry: 188.0)

// 右下两扇窗口：后窗偏左上、前窗偏右下（图坐标）
let baseBack = (x: 706.0, y: 792.0, w: 79.0, h: 55.0)
let baseFront = (x: 741.0, y: 821.0, w: 94.0, h: 59.0)

/// 小尺寸版：同一套几何，窗口整体放大 ~30%、间隙拉开到 ~50、描边加粗，缩到 16/32px 还能分出两扇。
/// 放大后如果顶到圆角块边缘，整体往左上收，保证不出界。
func windowLayout(small: Bool) -> (back: CGRect, front: CGRect, stroke: CGFloat) {
    var back = R(baseBack.x, baseBack.y, baseBack.w, baseBack.h)
    var front = R(baseFront.x, baseFront.y, baseFront.w, baseFront.h)
    var stroke: CGFloat = 9
    if small {
        // 图坐标下按组中心放大 1.3，并把两扇各向外推 5px（间隙 36 → ~50）
        let groupCX = (baseBack.x + baseFront.x + baseFront.w) / 2
        let groupCY = (baseBack.y + baseFront.y + baseFront.h) / 2
        func scaled(_ r: CGRect, pushX: CGFloat, pushY: CGFloat) -> CGRect {
            // CGRect 是 CG 坐标（y 朝上），先换回图坐标算中心
            let cx = r.midX
            let cyImg = size - r.midY
            let ncx = groupCX + (cx - groupCX) * 1.3 + pushX
            let ncyImg = groupCY + (cyImg - groupCY) * 1.3 + pushY
            let nw = r.width * 1.3, nh = r.height * 1.3
            return R(ncx - nw / 2, ncyImg - nh / 2, nw, nh)
        }
        back = scaled(back, pushX: -5, pushY: -5)
        front = scaled(front, pushX: 5, pushY: 5)
        // 不出界：整体往左上收
        let maxX = max(back.maxX, front.maxX)
        let minYImg = min(size - back.maxY - back.height, size - front.maxY - front.height)
        let maxBottomImg = max(size - back.minY, size - front.minY)
        var dx: CGFloat = 0, dyImg: CGFloat = 0
        if maxX > 838 { dx = 838 - maxX }
        if maxBottomImg > 872 { dyImg = 872 - maxBottomImg }
        _ = minYImg
        back = back.offsetBy(dx: dx, dy: -dyImg)
        front = front.offsetBy(dx: dx, dy: -dyImg)
        stroke = 13
    }
    return (back, front, stroke)
}

let windows = windowLayout(small: isSmall)

// MARK: - 沿内缘的弧形高光遮罩

/// 生成一张灰度遮罩：贴着 superellipse 内缘的一条弧形高光带，宽度按像素给，两端角度软收口，
/// 亮度沿弧线从「顶部偏左」向「左侧偏下」衰减。
///
/// 用逐像素遮罩而不是「环带 + 渐变 + 扇形裁剪」，是因为扇形裁剪会在两端留下直口，
/// 而分段描边又会在夹角处叠出亮点。
func edgeBandMask(peakAlpha: CGFloat, bandWidth: CGFloat,
                  degFrom: CGFloat, degTo: CGFloat,
                  fadeDeg: CGFloat = 20, lineAlpha: CGFloat = 0.22) -> CGImage {
    let w = Int(size), h = Int(size)
    var buf = [UInt8](repeating: 0, count: w * h)
    let n: CGFloat = 5   // 隐式 |x/R|^n + |y/R|^n = 1
    for row in 0..<h {
        let y = (CGFloat(h - 1 - row) + 0.5 - center.y) / bodyRadius
        for col in 0..<w {
            let x = (CGFloat(col) + 0.5 - center.x) / bodyRadius
            let rho = pow(pow(abs(x), n) + pow(abs(y), n), 1 / n)
            guard rho <= 1 else { continue }
            let distPx = (1 - rho) * bodyRadius
            guard distPx <= bandWidth else { continue }

            var deg = atan2(y, x) * 180 / .pi
            if deg < 0 { deg += 360 }

            // 角度窗口：两端各 fadeDeg 度软过渡
            var win: CGFloat = 0
            if deg >= degFrom && deg <= degTo {
                let a = min(deg - degFrom, degTo - deg) / fadeDeg
                win = min(1, max(0, a))
                win = win * win * (3 - 2 * win)
            }
            if win <= 0 { continue }

            // 带内轮廓：贴边一侧满，向内渐隐到 0
            let t = min(1, max(0, distPx / bandWidth))
            let band = 1 - t * t * (3 - 2 * t)
            // 细亮边：离边缘 6–14px
            let lineCore = max(0, 1 - abs(distPx - 10) / 5)
            // 沿弧线衰减：顶部偏左最亮，到左下淡下去
            let along = max(0, min(1, (deg - degTo) / (degFrom - degTo)))
            let along2 = 0.35 + 0.65 * (1 - along)
            let a = peakAlpha * band * along2 + lineAlpha * lineCore * along2
            buf[row * w + col] = UInt8(max(0, min(255, (a * win) * 255)))
        }
    }
    let provider = CGDataProvider(data: Data(buf) as CFData)!
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8,
                   bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent)!
}

// MARK: - 底：冰蓝玻璃

ctx.saveGState()
ctx.addPath(body)
ctx.clip()

// 主渐变：#5D7697（左上，蓝灰）→ #364A67（右下，深海军蓝）；冰蓝 #C0D6F5 留给高光带
let baseGrad = linearGradient(
    [(0x5D7697, 1), (0x48607E, 1), (0x384C68, 1), (0x364A67, 1)],
    at: [0, 0.36, 0.72, 1]
)
ctx.drawLinearGradient(baseGrad, start: P(120, 110), end: P(920, 950), options: [])

// 左下略亮
ctx.drawRadialGradient(
    linearGradient([(0xDCE9FF, 0.07), (0xDCE9FF, 0)], at: [0, 1]),
    startCenter: P(170, 900), startRadius: 0,
    endCenter: P(170, 900), endRadius: 520,
    options: []
)

// 中间压一点暗，边缘亮才有玻璃感
ctx.drawRadialGradient(
    linearGradient([(0x16243A, 0.16), (0x16243A, 0)], at: [0, 1]),
    startCenter: P(500, 430), startRadius: 0,
    endCenter: P(500, 430), endRadius: 430,
    options: []
)

// 右上压暗
ctx.drawRadialGradient(
    linearGradient([(0x121F33, 0.28), (0x121F33, 0)], at: [0, 1]),
    startCenter: P(880, 190), startRadius: 0,
    endCenter: P(880, 190), endRadius: 430,
    options: []
)

// 右下角回光
ctx.drawRadialGradient(
    linearGradient([(0xDCE9FF, 0.08), (0xDCE9FF, 0)], at: [0, 1]),
    startCenter: P(930, 880), startRadius: 0,
    endCenter: P(930, 880), endRadius: 420,
    options: []
)

// MARK: - 底部斜向玻璃波光

func waveCrest() -> CGPath {
    let p = CGMutablePath()
    p.move(to: P(-40, 918))
    p.addCurve(to: P(1020, 560), control1: P(300, 918), control2: P(700, 800))
    return p
}

ctx.saveGState()
let under = CGMutablePath()
under.move(to: P(-40, 1080))
under.addLine(to: P(-40, 918))
under.addCurve(to: P(1020, 560), control1: P(300, 918), control2: P(700, 800))
under.addLine(to: P(1080, 1080))
under.closeSubpath()
ctx.addPath(under)
ctx.setFillColor(rgb(0xFCFDFE, 0.12))
ctx.fillPath()
ctx.addPath(waveCrest())
ctx.setLineCap(.round)
for (w, a) in [(380.0, 0.035), (270.0, 0.045), (200.0, 0.07), (120.0, 0.09), (52.0, 0.12), (13.0, 0.22)] {
    ctx.setLineWidth(CGFloat(w))
    ctx.setStrokeColor(rgb(0xFCFDFE, CGFloat(a)))
    ctx.strokePath()
}
ctx.restoreGState()

// 右缘一道向上扫的光带
ctx.saveGState()
let rightBand: CGPath = {
    let p = CGMutablePath()
    p.move(to: P(560, 1060))
    p.addCurve(to: P(1010, 470), control1: P(880, 900), control2: P(930, 690))
    return p
}()
ctx.addPath(rightBand)
ctx.setLineCap(.round)
for (w, a) in [(340.0, 0.03), (240.0, 0.04), (150.0, 0.055), (86.0, 0.06), (28.0, 0.08)] {
    ctx.setLineWidth(CGFloat(w))
    ctx.setStrokeColor(rgb(0xFCFDFE, CGFloat(a)))
    ctx.strokePath()
}
ctx.restoreGState()

// MARK: - 磨砂玻璃圆片

/// 环宽随角度变化：上缘 8px、左缘 5px、右下 3px（中间平滑过渡）。
func rimWidth(atDeg deg: CGFloat) -> CGFloat {
    let controls: [(CGFloat, CGFloat)] = [
        (0, 4.0), (45, 4.5), (90, 8.0), (135, 6.0), (180, 5.0),
        (225, 4.0), (270, 3.0), (315, 3.0), (360, 4.0),
    ]
    var d = deg.truncatingRemainder(dividingBy: 360)
    if d < 0 { d += 360 }
    for i in 0..<(controls.count - 1) {
        let (d0, w0) = controls[i]
        let (d1, w1) = controls[i + 1]
        if d >= d0 && d <= d1 {
            var t = (d - d0) / (d1 - d0)
            t = t * t * (3 - 2 * t)   // 平滑过渡，避免宽度突变出现折角
            return w0 + (w1 - w0) * t
        }
    }
    return controls[0].1
}

/// 上缘 + 左缘的亮边（角度渐变）。
///
/// CG 没有 conic gradient API，这里用「宽度随角度变化的环带 + 线性渐变」实现：
/// 环带一次填充完成，沿圆周就是角度渐变的观感，也不会像分段描边那样在夹角处叠出亮点。
func drawDiscRim(center: CGPoint, rx: CGFloat, ry: CGFloat, peakAlpha: CGFloat) {
    let band = CGMutablePath()
    var deg: CGFloat = 0
    var first = true
    while deg <= 360.0001 {   // 外缘正向
        let rad = deg * .pi / 180
        let p = CGPoint(x: center.x + rx * cos(rad), y: center.y + ry * sin(rad))
        if first { band.move(to: p); first = false } else { band.addLine(to: p) }
        deg += 1
    }
    deg = 360
    while deg >= -0.0001 {    // 内缘反向，宽度按角度收放
        let rad = deg * .pi / 180
        let w = rimWidth(atDeg: deg)
        band.addLine(to: CGPoint(x: center.x + (rx - w) * cos(rad),
                                 y: center.y + (ry - w) * sin(rad)))
        deg -= 1
    }
    band.closeSubpath()

    ctx.saveGState()
    ctx.addPath(band)
    ctx.clip()
    ctx.drawLinearGradient(
        linearGradient([(0xFCFDFE, peakAlpha),
                        (0xFCFDFE, peakAlpha * 0.40),
                        (0xFCFDFE, 0.0)],
                       at: [0, 0.42, 1]),
        start: CGPoint(x: center.x - rx * 0.32, y: center.y + ry * 1.0),
        end: CGPoint(x: center.x + rx * 0.85, y: center.y - ry * 0.9),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
}

/// 一枚磨砂玻璃圆片：左上传光、往下沉，上缘与左缘一道角度渐变亮边，下缘一道浅暗边。
func drawGlassDisc(center: CGPoint, rx: CGFloat, ry: CGFloat) {
    let outer = CGPath(ellipseIn: CGRect(x: center.x - rx, y: center.y - ry,
                                         width: rx * 2, height: ry * 2), transform: nil)

    // 0) 弥散柔光底：半径很大、透明度很低，三片周围连成一片亮晕
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: rx, y: ry)
    ctx.drawRadialGradient(
        linearGradient([(0xEAF3FF, 0.045), (0xEAF3FF, 0.028), (0xEAF3FF, 0)], at: [0, 0.55, 1]),
        startCenter: .zero, startRadius: 0,
        endCenter: .zero, endRadius: 1.95,
        options: [.drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 1) 近距 bloom（半径 1.10）
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: rx, y: ry)
    ctx.drawRadialGradient(
        linearGradient([(0xFCFDFE, 0.06), (0xFCFDFE, 0.22), (0xFCFDFE, 0)], at: [0.78, 0.90, 1]),
        startCenter: .zero, startRadius: 0,
        endCenter: .zero, endRadius: 1.10,
        options: [.drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 2) 磨砂玻璃填充：亮部集中在左上，往下沉；能透出背景渐变
    ctx.saveGState()
    ctx.addPath(outer)
    ctx.clip()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: rx, y: ry)
    ctx.drawLinearGradient(
        linearGradient([(0xFBFDFF, 0.44), (0xE2EDFB, 0.24), (0xA6BFDD, 0.06), (0x2A3B52, 0.14)],
                       at: [0, 0.28, 0.62, 1]),
        start: CGPoint(x: -0.88, y: 0.88), end: CGPoint(x: 0.88, y: -0.88),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // 顶部内侧柔光
    ctx.drawRadialGradient(
        linearGradient([(0xFCFDFE, 0.20), (0xFCFDFE, 0)], at: [0, 1]),
        startCenter: CGPoint(x: -0.05, y: 0.72), startRadius: 0,
        endCenter: CGPoint(x: -0.05, y: 0.72), endRadius: 0.85,
        options: []
    )
    ctx.restoreGState()

    // 3) 上缘 + 左缘亮边（右下衰减到 0）
    drawDiscRim(center: center, rx: rx, ry: ry, peakAlpha: 1.0)

    // 4) 下缘浅暗边：比底色深一点点，给圆片厚度
    ctx.saveGState()
    let lower = CGMutablePath()
    var d: CGFloat = 196
    var firstSeg = true
    while d <= 344 {
        let rad = d * .pi / 180
        let p = CGPoint(x: center.x + (rx - 5) * cos(rad), y: center.y + (ry - 5) * sin(rad))
        if firstSeg { lower.move(to: p); firstSeg = false } else { lower.addLine(to: p) }
        d += 1
    }
    ctx.addPath(lower)
    ctx.setLineCap(.round)
    for (w, a) in [(20.0, 0.035), (11.0, 0.05)] {
        ctx.setLineWidth(CGFloat(w))
        ctx.setStrokeColor(rgb(0x16233A, CGFloat(a)))
        ctx.strokePath()
    }
    ctx.restoreGState()
}

// 叠放：大圆 → 中椭圆压住它 → 最右窄片独立
drawGlassDisc(center: discBig.c, rx: discBig.rx, ry: discBig.ry)
drawGlassDisc(center: discMid.c, rx: discMid.rx, ry: discMid.ry)
drawGlassDisc(center: discRight.c, rx: discRight.rx, ry: discRight.ry)

// MARK: - 右下角两扇叠放的窗口

func drawWindow(_ rect: CGRect, stroke: CGFloat, radius: CGFloat = 11, emphasis: CGFloat = 1) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    // 内侧压暗一点，小尺寸下轮廓更清楚
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setFillColor(rgb(0x0A121E, 0.26 * emphasis))
    ctx.fillPath()
    ctx.restoreGState()
    // 描边 + 外发光
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 18, color: rgb(0xFCFDFE, 0.55 * emphasis))
    ctx.addPath(path)
    ctx.setLineWidth(stroke)
    ctx.setStrokeColor(rgb(0xFCFDFE, 0.95))
    ctx.strokePath()
    ctx.restoreGState()
    // 描边内侧补一道细亮线
    ctx.saveGState()
    let inset = stroke * 0.23
    let inner = CGPath(roundedRect: rect.insetBy(dx: inset, dy: inset),
                       cornerWidth: max(radius - inset, 2), cornerHeight: max(radius - inset, 2),
                       transform: nil)
    ctx.addPath(inner)
    ctx.setLineWidth(2.5)
    ctx.setStrokeColor(rgb(0xFCFDFE, 0.85))
    ctx.strokePath()
    ctx.restoreGState()
}

drawWindow(windows.back, stroke: windows.stroke, radius: 11, emphasis: 0.9)
drawWindow(windows.front, stroke: windows.stroke, radius: 12, emphasis: 1.0)

// MARK: - 圆角块内缘：左上一条银白高光带

ctx.saveGState()
ctx.addPath(body)
ctx.clip()
ctx.clip(to: CGRect(x: 0, y: 0, width: size, height: size),
         mask: edgeBandMask(peakAlpha: 0.47, bandWidth: 78,
                            degFrom: 92, degTo: 190, fadeDeg: 24, lineAlpha: 0.47))
ctx.setFillColor(rgb(0xFCFDFE, 1))
ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
ctx.restoreGState()

// 整圈一道很细的边光（玻璃边缘）
ctx.saveGState()
ctx.addPath(squircle(center: center, radius: bodyRadius * 0.995))
ctx.setLineWidth(2.5)
ctx.setStrokeColor(rgb(0xFCFDFE, 0.22))
ctx.strokePath()
ctx.restoreGState()

// 右下外缘压一点暗边，让左上更亮
ctx.saveGState()
ctx.addPath(squircleArc(center: center, radius: bodyRadius * 0.99, startDeg: 280, endDeg: 366))
ctx.setLineCap(.round)
ctx.setLineWidth(8)
ctx.setStrokeColor(rgb(0x0B1420, 0.14))
ctx.strokePath()
ctx.restoreGState()

ctx.restoreGState() // 结束 body 裁剪

// MARK: - 导出

guard let image = ctx.makeImage() else { exit(1) }
let url = URL(fileURLWithPath: outPath)
let rep = NSBitmapImageRep(cgImage: image)
guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
try data.write(to: url)
print("wrote \(url.path)" + (isSmall ? " (small variant for \(smallVariant!)px)" : ""))
