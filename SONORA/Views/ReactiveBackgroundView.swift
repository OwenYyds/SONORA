import SwiftUI
import UIKit
import QuartzCore

/// CADisplayLink 会强引用 target；用弱代理打断 link → view 的引用环。
final class WeakDisplayLinkTarget: NSObject {
    private weak var target: AnyObject?
    private let handler: (CADisplayLink) -> Void

    init(target: AnyObject, handler: @escaping (CADisplayLink) -> Void) {
        self.target = target
        self.handler = handler
    }

    @objc func tick(_ link: CADisplayLink) {
        guard target != nil else {
            link.invalidate()
            return
        }
        handler(link)
    }
}

/// 轻量音乐律动背景：预模糊封面 + 3 个径向渐变光斑。
/// 用 CADisplayLink 在 30fps 直接更新 CALayer，不触发 SwiftUI 重绘，也不使用 Metal。
struct ReactiveBackgroundView: UIViewRepresentable {
    let image: UIImage?
    let isActive: Bool
    let energyProvider: () -> AudioEnergyAnalyzer.Energy

    func makeUIView(context: Context) -> ReactiveBackgroundUIView {
        let view = ReactiveBackgroundUIView()
        view.update(image: image, isActive: isActive, energyProvider: energyProvider)
        return view
    }

    func updateUIView(_ uiView: ReactiveBackgroundUIView, context: Context) {
        uiView.update(image: image, isActive: isActive, energyProvider: energyProvider)
    }

    static func dismantleUIView(_ uiView: ReactiveBackgroundUIView, coordinator: ()) {
        uiView.stopRendering()
    }
}

final class ReactiveBackgroundUIView: UIView {
    private let baseGradient = CAGradientLayer()
    private let imageLayer = CALayer()
    private let blobLayers: [CAGradientLayer] = (0..<4).map { _ in CAGradientLayer() }
    private let pulseLayer = CAGradientLayer()
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: WeakDisplayLinkTarget?
    private var energyProvider: (() -> AudioEnergyAnalyzer.Energy)?
    private var isActive = false
    private var currentImage: UIImage?
    private var lastTimestamp: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0
    private var envelope = AudioEnergyAnalyzer.Energy.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true

        baseGradient.colors = [
            UIColor(red: 0.95, green: 0.38, blue: 0.55, alpha: 1).cgColor,
            UIColor(red: 0.18, green: 0.14, blue: 0.32, alpha: 1).cgColor,
        ]
        baseGradient.startPoint = CGPoint(x: 0.2, y: 0)
        baseGradient.endPoint = CGPoint(x: 0.8, y: 1)
        layer.addSublayer(baseGradient)

        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer.addSublayer(imageLayer)

        // 4 个柔焦光斑分别对应 bass / lowMid / highMid / treble。
        let colors: [UIColor] = [
            UIColor(red: 1.00, green: 0.42, blue: 0.55, alpha: 1),
            UIColor(red: 0.36, green: 0.54, blue: 1.00, alpha: 1),
            UIColor(red: 0.68, green: 0.44, blue: 1.00, alpha: 1),
            UIColor(red: 0.28, green: 0.78, blue: 0.82, alpha: 1),
        ]
        for (index, blob) in blobLayers.enumerated() {
            let color = colors[index % colors.count]
            blob.type = .radial
            blob.colors = [
                color.withAlphaComponent(0.72).cgColor,
                color.withAlphaComponent(0.28).cgColor,
                color.withAlphaComponent(0.0).cgColor,
            ]
            blob.locations = [0, 0.45, 1]
            blob.startPoint = CGPoint(x: 0.5, y: 0.5)
            blob.endPoint = CGPoint(x: 1, y: 1)
            blob.opacity = 0
            layer.addSublayer(blob)
        }

        // 中心随低频一起呼吸的柔和脉冲层，让律动在浅色背景下也能被看到。
        pulseLayer.type = .radial
        pulseLayer.colors = [
            UIColor.white.withAlphaComponent(0.65).cgColor,
            UIColor.white.withAlphaComponent(0.20).cgColor,
            UIColor.clear.cgColor,
        ]
        pulseLayer.locations = [0, 0.38, 1]
        pulseLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        pulseLayer.endPoint = CGPoint(x: 1, y: 1)
        pulseLayer.opacity = 0
        layer.addSublayer(pulseLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
    }

    func stopRendering() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
    }

    func update(image: UIImage?, isActive: Bool, energyProvider: @escaping () -> AudioEnergyAnalyzer.Energy) {
        if currentImage !== image {
            currentImage = image
            imageLayer.contents = image?.cgImage
            imageLayer.contentsScale = max(1, traitCollection.displayScale)
        }
        self.energyProvider = energyProvider
        if self.isActive != isActive {
            self.isActive = isActive
            if isActive {
                lastTimestamp = 0
                startDisplayLink()
            } else {
                // 只停表，不复位图层；转场结束后从当前背景状态继续，避免背景突然跳一下。
                stopRendering()
                lastTimestamp = 0
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseGradient.frame = bounds
        imageLayer.frame = bounds
        let width = bounds.width
        let height = bounds.height
        let sizes: [CGFloat] = [width * 0.95, width * 0.85, width * 0.78, width * 0.62]
        let centers: [CGPoint] = [
            CGPoint(x: width * 0.24, y: height * 0.26),
            CGPoint(x: width * 0.80, y: height * 0.42),
            CGPoint(x: width * 0.42, y: height * 0.78),
            CGPoint(x: width * 0.68, y: height * 0.14),
        ]
        for (index, blob) in blobLayers.enumerated() {
            let side = sizes[index]
            blob.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            blob.position = centers[index]
        }
        let pulseSide = width * 1.25
        pulseLayer.bounds = CGRect(x: 0, y: 0, width: pulseSide, height: pulseSide)
        pulseLayer.position = CGPoint(x: width * 0.5, y: height * 0.42)
        CATransaction.commit()
    }

    private func follow(_ current: Float, _ target: Float, dt: Float, attack: Float, release: Float) -> Float {
        let rate = target > current ? attack : release
        return current + (target - current) * (1 - Float(exp(-Double(rate) * Double(dt))))
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let target = WeakDisplayLinkTarget(target: self) { [weak self] link in
            self?.tick(link)
        }
        let link = CADisplayLink(target: target, selector: #selector(WeakDisplayLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkTarget = target
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard isActive, bounds.width > 0, bounds.height > 0, let energyProvider else { return }
        if lastTimestamp == 0 { lastTimestamp = link.timestamp }
        let dt = min(0.1, max(0.001, link.timestamp - lastTimestamp))
        lastTimestamp = link.timestamp
        elapsed += dt

        let raw = energyProvider()
        let fdt = Float(dt)
        // 快起慢落：起音快速跟鼓点，释放稍慢，避免颜色变化拖沓也避免闪烁。
        envelope.bass = follow(envelope.bass, raw.bass, dt: fdt, attack: 28, release: 4.5)
        envelope.lowMid = follow(envelope.lowMid, raw.lowMid, dt: fdt, attack: 24, release: 4.2)
        envelope.highMid = follow(envelope.highMid, raw.highMid, dt: fdt, attack: 22, release: 3.8)
        envelope.treble = follow(envelope.treble, raw.treble, dt: fdt, attack: 20, release: 3.4)
        envelope.overall = follow(envelope.overall, raw.overall, dt: fdt, attack: 24, release: 4.0)

        let idle = Float(0.5 + 0.5 * sin(elapsed * 0.8))
        let bass = max(envelope.bass, idle * 0.12)
        let lowMid = max(envelope.lowMid, idle * 0.10)
        let highMid = max(envelope.highMid, idle * 0.08)
        let treble = max(envelope.treble, idle * 0.05)
        let overall = max(envelope.overall, idle * 0.08)

        let width = bounds.width
        let height = bounds.height
        let baseScale = 1.02 + CGFloat(bass * 0.05 + overall * 0.02)
        let baseRotation = CGFloat(sin(elapsed * 0.12)) * 0.012

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageLayer.transform = CATransform3DConcat(
            CATransform3DMakeScale(baseScale, baseScale, 1),
            CATransform3DMakeRotation(baseRotation, 0, 0, 1)
        )

        let drift0 = CGPoint(x: sin(elapsed * 0.23) * width * 0.10, y: cos(elapsed * 0.19) * height * 0.07)
        let drift1 = CGPoint(x: sin(elapsed * 0.17 + 1.3) * width * 0.11, y: cos(elapsed * 0.21 + 0.7) * height * 0.08)
        let drift2 = CGPoint(x: sin(elapsed * 0.29 + 2.1) * width * 0.10, y: cos(elapsed * 0.16 + 1.7) * height * 0.07)
        let drift3 = CGPoint(x: sin(elapsed * 0.21 + 0.6) * width * 0.08, y: cos(elapsed * 0.25 + 2.4) * height * 0.06)

        blobLayers[0].position = CGPoint(x: width * 0.24 + drift0.x, y: height * 0.26 + drift0.y)
        blobLayers[1].position = CGPoint(x: width * 0.80 + drift1.x, y: height * 0.42 + drift1.y)
        blobLayers[2].position = CGPoint(x: width * 0.42 + drift2.x, y: height * 0.78 + drift2.y)
        blobLayers[3].position = CGPoint(x: width * 0.68 + drift3.x, y: height * 0.14 + drift3.y)

        let scale0 = 0.92 + CGFloat(bass * 0.42)
        let scale1 = 0.88 + CGFloat(lowMid * 0.38)
        let scale2 = 0.86 + CGFloat(highMid * 0.34 + treble * 0.08)
        let scale3 = 0.82 + CGFloat(treble * 0.36)

        blobLayers[0].transform = CATransform3DMakeScale(scale0, scale0, 1)
        blobLayers[1].transform = CATransform3DMakeScale(scale1, scale1, 1)
        blobLayers[2].transform = CATransform3DMakeScale(scale2, scale2, 1)
        blobLayers[3].transform = CATransform3DMakeScale(scale3, scale3, 1)

        blobLayers[0].opacity = Float(0.20 + min(0.55, bass * 0.60 + overall * 0.10))
        blobLayers[1].opacity = Float(0.18 + min(0.52, lowMid * 0.58))
        blobLayers[2].opacity = Float(0.18 + min(0.50, highMid * 0.54 + treble * 0.12))
        blobLayers[3].opacity = Float(0.16 + min(0.46, treble * 0.52))

        let pulseDrift = CGPoint(
            x: sin(elapsed * 0.42) * width * 0.05,
            y: cos(elapsed * 0.37) * height * 0.04
        )
        pulseLayer.position = CGPoint(x: width * 0.5 + pulseDrift.x, y: height * 0.42 + pulseDrift.y)
        let pulseScale = 0.86 + CGFloat(overall * 0.35 + bass * 0.20)
        pulseLayer.transform = CATransform3DMakeScale(pulseScale, pulseScale, 1)
        pulseLayer.opacity = Float(0.06 + min(0.34, overall * 0.22 + bass * 0.12))

        CATransaction.commit()
    }

}
