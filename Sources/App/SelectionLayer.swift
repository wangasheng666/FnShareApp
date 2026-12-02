import SwiftUI
import UIKit

/// 选择模式下的整层手势接收器（用 UIKit 手势，不用 SwiftUI）
///
/// SwiftUI 的 DragGesture 和 ScrollView 的滚动属于同一套手势系统，谁先识别谁就把对方取消掉，
/// 表现出来就是「划一半就断」「滚动黏在手上」。UIKit 这边可以精确控制：
/// 横向拖动归框选、滚动只在没接管时才走，还能自己驱动边缘自动滚动。
///
/// 行为对齐系统相册（照片 App）的多选：
/// - 点一下：选中 / 取消这一张
/// - 手指从某张卡片按下就往外划：立刻开始连续框选，划过的卡片全部选中（不需要先长按）
/// - 划到列表上/下边缘：自动滚动，继续往更远的卡片上框选
/// - 从卡片之间的空白处按下拖动：不框选，交给页面滚动
struct FnSelectionLayer: UIViewRepresentable {
    /// 回调坐标统一是「窗口坐标」，和 SwiftUI 的 .global 一致
    var onTap: (CGPoint) -> Void
    var onBegin: (CGPoint) -> Void
    var onMove: (CGPoint) -> Void
    var onEnd: () -> Void
    /// 这个点按下能否开始框选（落在卡片上才算）
    var canBeginAt: (CGPoint) -> Bool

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
        press.minimumPressDuration = 0.15
        press.allowableMovement = 24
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

    /// 找得到外层 UIScrollView 才能做边缘自动滚动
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

        init(_ p: FnSelectionLayer) { parent = p }

        /// 手势位置换成窗口坐标（SwiftUI 的 .global 就是窗口坐标）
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
            switch g.state {
            case .began:
                marquee = true
                parent.onBegin(windowPoint(g))
            case .changed:
                if marquee { parent.onMove(windowPoint(g)) }
            case .ended, .cancelled, .failed:
                if marquee { marquee = false; parent.onEnd() }
            default:
                break
            }
        }

        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                marquee = true
                parent.onBegin(windowPoint(g))
            case .changed:
                guard marquee else { return }
                parent.onMove(windowPoint(g))
                autoScroll(windowPoint(g))
            case .ended, .cancelled, .failed:
                if marquee { marquee = false; parent.onEnd() }
            default:
                break
            }
        }

        /// 划到上下边缘时自动滚动列表，能一直选到屏幕外的卡片（和相册一样）
        private func autoScroll(_ windowPoint: CGPoint) {
            guard let sv = host?.scrollView else { return }
            let p = sv.convert(windowPoint, from: nil)
            let edge: CGFloat = 90
            let step: CGFloat = 14
            var offset = sv.contentOffset
            let minY = -sv.adjustedContentInset.top
            let maxY = max(sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height, minY)
            if p.y < edge, offset.y > minY {
                offset.y = max(offset.y - step, minY)
            } else if p.y > sv.bounds.height - edge, offset.y < maxY {
                offset.y = min(offset.y + step, maxY)
            } else {
                return
            }
            UIView.performWithoutAnimation { sv.setContentOffset(offset, animated: false) }
        }

        // 只在「从卡片上按下」时接管拖动；空白处按下留给页面滚动
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard g is UIPanGestureRecognizer else { return true }
            guard let pan = g as? UIPanGestureRecognizer, let host else { return true }
            let start = pan.location(in: host)
            let windowStart = host.window?.convert(start, from: host) ?? start
            return parent.canBeginAt(windowStart)
        }

        // 拖动框选时不要再让滚动跟着动；点击 / 长按与滚动共存
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if g is UIPanGestureRecognizer { return false }
            return true
        }
    }
}
