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
        private var lastY: CGFloat = 0
        private var lastMoveTime = Date.distantPast
        /// 本次拖动最后一次的手指纵向方向：+1 往下滑，-1 往上滑，0 还没滑过
        private var lastDir: CGFloat = 0
        private var scrollTimer: Timer?
        private var reapplyScheduled = false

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
                lastY = lastPoint.y
                lastMoveTime = Date()
                lastDir = 0
                parent.onBegin(lastPoint)
                startEdgeTimer()
            case .changed:
                guard marquee else { return }
                let pt = windowPoint(g)
                let dy = pt.y - lastY
                lastY = pt.y
                lastPoint = pt
                lastMoveTime = Date()
                // 跟手滚：手指往上滑页面就往上走，往下滑就往下走，1:1 不多不少。
                // 这里绝不能再叠边缘自动滚动，否则手指往上滑的同时边缘往回推，
                // 两个方向对着顶，看着就是「卡住 + 方向反了」
                if abs(dy) > 0.3 {
                    lastDir = dy > 0 ? 1 : -1
                    _ = scrollBy(dy)
                }
                parent.onMove(lastPoint)
                // 页面刚滚过，卡片位置要下一帧才更新：等布局落定再补一次框选，
                // 否则滚进来的卡片要等手指再动一下才会被勾上
                if abs(dy) > 0.3 { reapplySoon() }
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

        /// 合并多次滚动触发的补选，最多每 30ms 一次，避免高频重写整片状态
        private func reapplySoon() {
            guard !reapplyScheduled else { return }
            reapplyScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self else { return }
                self.reapplyScheduled = false
                guard self.marquee else { return }
                self.parent.onMove(self.lastPoint)
            }
        }

        private func startEdgeTimer() {
            guard scrollTimer == nil else { return }
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                guard let self, self.marquee else { return }
                // 手指还在动的时候，页面完全由手指带；只有手指停在边缘不动超过 0.1 秒，
                // 才由这里慢慢继续滚，避免两边同时推页面造成卡顿和方向打架
                guard Date().timeIntervalSince(self.lastMoveTime) > 0.1 else { return }
                if self.autoScroll(self.lastPoint) {
                    self.parent.onMove(self.lastPoint)
                    self.reapplySoon()
                }
            }
            // 关键：手指按住不放时 RunLoop 处于 tracking 模式，只加在 default 模式的计时器会
            // 被降频、抽帧，看起来就是一顿一顿。加进 common 模式才能保持 60fps 连续滚
            RunLoop.main.add(t, forMode: .common)
            scrollTimer = t
        }

        private func stopEdgeTimer() {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }

        @discardableResult
        private func scrollBy(_ delta: CGFloat) -> Bool {
            guard let sv = host?.scrollView else { return false }
            let h = sv.bounds.height
            let minY = -sv.adjustedContentInset.top
            let maxY = max(sv.contentSize.height + sv.adjustedContentInset.bottom - h, minY)
            let y = min(max(sv.contentOffset.y + delta, minY), maxY)
            if abs(y - sv.contentOffset.y) < 0.01 { return false }
            UIView.performWithoutAnimation {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: y), animated: false)
            }
            return true
        }

        @discardableResult
        private func autoScroll(_ windowPoint: CGPoint) -> Bool {
            guard let sv = host?.scrollView else { return false }
            let p = sv.convert(windowPoint, from: nil)
            let h = sv.bounds.height
            let edge: CGFloat = 120
            let nearTop = p.y < edge
            let nearBottom = p.y > h - edge
            guard nearTop || nearBottom else { return false }
            // 越靠近边缘滚得越快（最快 8pt/帧，约 480pt/秒，不再一下甩到底）
            let depth = nearTop
                ? min(1, max(0, (edge - p.y) / edge))
                : min(1, max(0, (p.y - (h - edge)) / edge))
            let speed = max(3, 8 * depth)
            // 方向延续刚才手指滑动的方向：刚才往上滑就继续往上滑慢慢滚，
            // 刚才往下滑就继续往下滑慢慢滚；这次拖动还没产生方向时才按所在边缘推断
            var dir: CGFloat = nearTop ? -1 : 1
            if lastDir != 0 { dir = lastDir }
            return scrollBy(dir * speed)
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { true }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if g is UIPanGestureRecognizer { return false }
            return true
        }
    }
}