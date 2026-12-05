import UIKit

/// 屏幕方向：不锁死任何页面，跟着手机姿态走。
/// 唯一的坑是「播放页手动转屏」用的是 requestGeometryUpdate，iOS 会把场景停在上次请求的那个方向，
/// 退出播放器后列表就卡在那个方向（或反过来卡回竖屏）。所以每次离开播放器都要调用 followDevice()。
enum FnOrientation {

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// iPhone：竖 + 左右横（不倒置）；iPad：四向全开，横着拿就横着用
    static var supported: UIInterfaceOrientationMask { isPad ? .all : .allButUpsideDown }

    static func activeScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    /// 把「跟不跟着手机转」交还给系统。
    /// 注意：这里只交给系统判定——手机开了「竖排方向锁定」时，系统自己就不会转，我们不强转。
    static func followDevice() {
        UIViewController.attemptRotationToDeviceOrientation()
        guard let scene = activeScene() else { return }
        let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
        win?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: supported)) { _ in }
    }

    /// 播放页那个「转屏」按钮：真的把窗口转过去（iOS 16+ 只能走 requestGeometryUpdate）
    static func rotate(to mask: UIInterfaceOrientationMask) {
        guard let scene = activeScene() else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        UIViewController.attemptRotationToDeviceOrientation()
    }
}
