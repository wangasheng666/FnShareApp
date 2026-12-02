import SwiftUI
import UIKit

/// 选择模式下的整层手势接收器（用 UIKit 手势，不用 SwiftUI）
///
/// 为什么不用 SwiftUI 的 DragGesture：它和 ScrollView 的滚动是同一套手势系统里的竞争者，
/// 谁先识别谁就把对方取消掉 —— 表现就是「划一半就断」「滚动黏在手上」。
/// UIKit 这边可以直接告诉系统：横向拖动归我、竖向拖动归滚动，两者井水不犯河水。
///
/// 行为对齐系统相册：
/// - 点一下：选中 / 取消这一张
/// - 横向拖动（明显比竖向大）：连续框选，划过的卡片全选上
/// - 按住约 0.15 秒再拖：任意方向都能框选
/// - 竖向拖动：交给页面滚动
struct FnSelectionLayer: UIViewRepresentable {
    /// 回调坐标统一是「窗口坐标」，和 SwiftUI 的 .global 一致
    var onTap: (CGPoint) -> Void
    var onBegin: (CGPoint) -> Void
    var onMove: (CGPoint) -> Void
    var onEnd: () -> Void

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = false

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coord.handleTap(_:)))
        tap.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coord.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1

        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coord.handlePress(_:)))
        press.minimumPressDuration = 0.15
        press.allowableMovement = 22
        press.delegate = context.coordinator

        // 长按先于拖动：按住不动 → 长按开始框选；直接横向拖 → 拖动开始框选
        tap.require(toFail: press)
        pan.require(toFail: press)

        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(pan)
        v.addGestureRecognizer(press)

        context.coordinator.host = v
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coord: NSObject, UIGestureRecognizerDelegate {
        var parent: FnSelectionLayer
        weak var host: UIView?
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
                if marquee { parent.onMove(windowPoint(g)) }
            case .ended, .cancelled, .failed:
                if marquee { marquee = false; parent.onEnd() }
            default:
                break
            }
        }

        // 只接管「明显横向」的拖动，竖向留给 ScrollView 滚动
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer, let host else { return true }
            let t = pan.translation(in: host)
            return abs(t.x) > 8 && abs(t.x) > abs(t.y) * 1.15
        }

        // 单击 / 长按要和滚动共存；拖动已经开始框选时不要再让滚动跟着动
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if g is UIPanGestureRecognizer { return false }
            return true
        }
    }
}
