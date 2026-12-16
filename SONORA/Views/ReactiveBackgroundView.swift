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
    private let blobLayers: [CAGradientLayer] = (0..<3).map { _ in CAGradientLayer() }
    private let pulseLayer = CAGradientLayer()
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: WeakDisplayLinkTarget?
    private var energyProvider: (() -> AudioEnergyAnalyzer.Energy)?
    private var isActive = false
    private var currentImage: UIImage?
    private var lastTimestamp: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0
    private var smooth = AudioEnergyAnalyzer.Energy.zero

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

        let colors: [UIColor] = [
            UIColor(red: 1.00, green: 0.42, blue: 0.55, alpha: 1),
            UIColor(red: 0.36, green: 0.54, blue: 1.00, alpha: 1),
            UIColor(red: 0.68, green: 0.44, blue: 1.00, alpha: 1),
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
        let sizes: [CGFloat] = [width * 0.95, width * 0.85, width * 0.75]
        let centers: [CGPoint] = [
            CGPoint(x: width * 0.22, y: height * 0.22),
            CGPoint(x: width * 0.80, y: height * 0.42),
            CGPoint(x: width * 0.40, y: height * 0.78),
        ]
        for (index, blob) in blobLayers.enumerated() {
            let side = sizes[index]
            blob.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            blob.position = centers[index]
        }
        let pulseSide = max(width, height) * 1.15
        pulseLayer.bounds = CGRect(x: 0, y: 0, width: pulseSide, height: pulseSide)
        pulseLayer.position = CGPoint(x: width * 0.5, y: height * 0.42)
        CATransaction.commit()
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
        // 额外做一次轻量平滑，避免背景抖动。
        let alpha: Float = 0.22
        smooth.bass += (raw.bass - smooth.bass) * alpha
        smooth.lowMid += (raw.lowMid - smooth.lowMid) * alpha
        smooth.highMid += (raw.highMid - smooth.highMid) * alpha
        smooth.treble += (raw.treble - smooth.treble) * alpha
        smooth.overall += (raw.overall - smooth.overall) * alpha

        let idle = Float(0.5 + 0.5 * sin(elapsed * 0.8))
        let bass = max(smooth.bass, idle * 0.12)
        let lowMid = max(smooth.lowMid, idle * 0.10)
        let highMid = max(smooth.highMid, idle * 0.08)
        let treble = max(smooth.treble, idle * 0.05)
        let overall = max(smooth.overall, idle * 0.08)

        let width = bounds.width
        let height = bounds.height
        let baseScale = 1.04 + CGFloat(bass * 0.08 + overall * 0.03)
        let baseRotation = CGFloat(sin(elapsed * 0.12)) * 0.018

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageLayer.transform = CATransform3DConcat(
            CATransform3DMakeScale(baseScale, baseScale, 1),
            CATransform3DMakeRotation(baseRotation, 0, 0, 1)
        )

        let drift0 = CGPoint(x: sin(elapsed * 0.23) * width * 0.12, y: cos(elapsed * 0.19) * height * 0.08)
        let drift1 = CGPoint(x: sin(elapsed * 0.17 + 1.3) * width * 0.14, y: cos(elapsed * 0.21 + 0.7) * height * 0.10)
        let drift2 = CGPoint(x: sin(elapsed * 0.29 + 2.1) * width * 0.12, y: cos(elapsed * 0.16 + 1.7) * height * 0.09)

        blobLayers[0].position = CGPoint(x: width * 0.22 + drift0.x, y: height * 0.22 + drift0.y)
        blobLayers[1].position = CGPoint(x: width * 0.80 + drift1.x, y: height * 0.42 + drift1.y)
        blobLayers[2].position = CGPoint(x: width * 0.40 + drift2.x, y: height * 0.78 + drift2.y)

        let scale0 = 0.98 + CGFloat(bass * 0.78 + lowMid * 0.20)
        let scale1 = 0.92 + CGFloat(lowMid * 0.68 + highMid * 0.28)
        let scale2 = 0.88 + CGFloat(highMid * 0.60 + treble * 0.42)

        blobLayers[0].transform = CATransform3DMakeScale(scale0, scale0, 1)
        blobLayers[1].transform = CATransform3DMakeScale(scale1, scale1, 1)
        blobLayers[2].transform = CATransform3DMakeScale(scale2, scale2, 1)

        blobLayers[0].opacity = Float(0.34 + min(0.62, bass * 0.95))
        blobLayers[1].opacity = Float(0.30 + min(0.60, lowMid * 0.90))
        blobLayers[2].opacity = Float(0.26 + min(0.56, highMid * 0.78 + treble * 0.50))

        let pulseDrift = CGPoint(
            x: sin(elapsed * 0.42) * width * 0.06,
            y: cos(elapsed * 0.37) * height * 0.05
        )
        pulseLayer.position = CGPoint(x: width * 0.5 + pulseDrift.x, y: height * 0.42 + pulseDrift.y)
        let pulseScale = 0.86 + CGFloat(overall * 0.80 + bass * 0.45)
        pulseLayer.transform = CATransform3DMakeScale(pulseScale, pulseScale, 1)
        pulseLayer.opacity = Float(0.10 + min(0.42, overall * 0.62 + bass * 0.36))

        CATransaction.commit()
    }

}
