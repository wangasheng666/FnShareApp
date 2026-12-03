// swift-tools-version:5.9
import PackageDescription

// 这层壳只干两件事：
// 1) 把 KSPlayer 固定到 2.3.4（这个版本是真机可编译的源码版本，main 分支的二进制包没有 iOS 真机切片）
// 2) 把 FFmpegKit 固定到 6.1.3（KSPlayer 的 Package.swift 只写了 from: 6.1.3，
//    不锁死会被解析到 9.x，API 对不上直接编译失败）
let package = Package(
    name: "KSPlayerDep",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "KSPlayerDep", targets: ["KSPlayerDep"]),
    ],
    dependencies: [
        .package(url: "https://github.com/kingslay/KSPlayer.git", exact: "2.3.4"),
        .package(url: "https://github.com/kingslay/FFmpegKit.git", exact: "6.1.3"),
    ],
    targets: [
        .target(
            name: "KSPlayerDep",
            dependencies: [
                .product(name: "KSPlayer", package: "KSPlayer"),
            ]
        ),
    ]
)
