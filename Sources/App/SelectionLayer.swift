import SwiftUI
import UIKit

/// 选择模式下的整层手势接收器（UIKit 实现）
///
/// 把手指当成鼠标用：
/// - 点一下卡片 = 选中 / 取消这一张；点空白 = 取消全部选中
/// - 手指按下的位置就是鼠标左键起点，往哪拉都算框选，划过的卡片逐个勾上
/// - 拉到列表上下边缘不动，页面持续自动滚动，框选范围继续往下覆盖，松手才结束
/// - 只显示卡片自己的勾选状态，不画任何框选方框
/// - 长按卡片标题栏 = 进入 / 退出选择模式
struct FnSelectionLayer: UIViewRepresentable {
    var onTap: (CGPoint) -> Void
    var onBegin: (CGPoint) -> Void
    var onMove: (CGPoint) -> Void
    var onEnd: () -> Void
    var onTitleLongPress: (CGPoint) -> Void
    var isTitlePoint: (CGPoint) -> Bool

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIView(context: Context) -> UIView {
        let v = HostView()
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = false

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coord.handleTap(_:)))
        tap.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coord.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1

        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coord.handlePress(_:)))
        press.minimumPressDuration = 0.4
        press.allowableMovement = 12
        press.delegate = context.coordinator

        tap.require(toFail: press)

        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(pan)
        v.addGestureRecognizer(press)

        context.coordinator.host = v
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class HostView: UIView {
        weak var scrollView: UIScrollView?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            var v: UIView? = superview
            while let cur = v {
                if let sv = cur as? UIScrollView { scrollView = sv; break }
                v = cur.superview
            }
        }
    }

    final class Coord: NSObject, UIGestureRecognizerDelegate {
        var parent: FnSelectionLayer
        weak var host: HostView?
        private var marquee = false
        private var lastPoint = CGPoint.zero
        private var scrollTimer: Timer?

        init(_ p: FnSelectionLayer) { parent = p }

        deinit { scrollTimer?.invalidate() }

        private func windowPoint(_ g: UIGestureRecognizer) -> CGPoint {
            guard let host else { return g.location(in: nil) }
            let p = g.location(in: host)
            return host.window?.convert(p, from: host) ?? p
        }

        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            parent.onTap(windowPoint(g))
        }

        @objc func handlePress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began else { return }
            let pt = windowPoint(g)
            guard parent.isTitlePoint(pt) else { return }
            parent.onTitleLongPress(pt)
        }

        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                marquee = true
                lastPoint = windowPoint(g)
                parent.onBegin(lastPoint)
                startEdgeTimer()
            case .changed:
                guard marquee else { return }
                lastPoint = windowPoint(g)
                parent.onMove(lastPoint)
                _ = autoScroll(lastPoint)
            case .ended, .cancelled, .failed:
                if marquee {
                    marquee = false
                    stopEdgeTimer()
                    parent.onEnd()
                }
            default:
                break
            }
        }

        private func startEdgeTimer() {
            guard scrollTimer == nil else { return }
            scrollTimer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { [weak self] _ in
                guard let self, self.marquee else { return }
                if self.autoScroll(self.lastPoint) {
                    self.parent.onMove(self.lastPoint)
                }
            }
        }

        private func stopEdgeTimer() {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }

        @discardableResult
        private func autoScroll(_ windowPoint: CGPoint) -> Bool {
            guard let sv = host?.scrollView else { return false }
            let p = sv.convert(windowPoint, from: nil)
            let h = sv.bounds.height
            let edge: CGFloat = 120
            var delta: CGFloat = 0
            if p.y < edge {
                // 往上顶：越靠近上边缘滚得越快（最快 26pt/帧）
                let depth = (edge - p.y) / edge
                delta = -max(6, 26 * depth)
            } else if p.y > h - edge {
                let depth = (p.y - (h - edge)) / edge
                delta = max(6, 26 * depth)
            } else {
                return false
            }
            var offset = sv.contentOffset
            let minY = -sv.adjustedContentInset.top
            let maxY = max(sv.contentSize.height + sv.adjustedContentInset.bottom - h, minY)
            let target = min(max(offset.y + delta, minY), maxY)
            if abs(target - offset.y) < 0.5 { return false }
            offset.y = target
            UIView.performWithoutAnimation { sv.setContentOffset(offset, animated: false) }
            return true
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { true }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if g is UIPanGestureRecognizer { return false }
            return true
        }
    }
}