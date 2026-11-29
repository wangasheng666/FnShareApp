# 飞牛共享（FnShare）iOS 原生 App

iPhone 上直连飞牛 NAS 的 SMB 共享，浏览文件夹、网格卡片封面、分页，内置 VLC 内核原生播放器（硬解 + 全格式 + 字幕 / 音轨 / 倍速 / 剧集上下集）。

## 目录结构

```
FnShareApp/
├─ project.yml                     # XcodeGen 工程定义（改 bundle id、部署版本在这里）
├─ Podfile                         # AMSMB2（SMB2/3 读写）+ MobileVLCKit（播放器）
├─ Sources/
│  ├─ Info.plist                   # 由 project.yml 的 info: 段生成
│  ├─ Assets.xcassets/             # App 图标（1024 已放好）
│  └─ App/
│     ├─ FnShareApp.swift          # @main 入口
│     ├─ HomeView.swift            # 服务器列表 + 添加/编辑 SMB 地址
│     ├─ BrowseView.swift          # 文件夹网格、分页、封面、新建文件夹
│     ├─ PlayerView.swift          # VLC 播放器：剧集抽屉、字幕、音轨、倍速、上下集
│     ├─ AppModel.swift            # 服务器持久化 + 密码存钥匙串
│     ├─ SMBStore.swift            # AMSMB2 封装（actor 串行）
│     └─ Models.swift              # 数据模型 + 自然排序 + SMB URL 拼装
└─ .github/workflows/build-ipa.yml # 无 Mac 时用 GitHub Actions 云编译出 ipa
```

## 路线 A：手上有 Mac（最稳）

1. 安装工具（终端执行一次）：
   ```bash
   brew install xcodegen
   sudo gem install cocoapods
   ```
2. 在本目录执行：
   ```bash
   xcodegen generate
   pod install
   open FnShare.xcworkspace      # 注意打开 .xcworkspace，不是 .xcodeproj
   ```
3. Xcode 里：选中 FnShare target → Signing & Capabilities → Team 选你的 Apple ID（个人免费账号即可，Bundle Identifier 若冲突就改 `com.fnshare.app` 成 `com.你的名字.fnshare`）。
4. 手机用数据线连电脑，Xcode 顶部设备选你的 iPhone → ⌘R 运行。
5. 首次运行手机上要「信任」：设置 → 通用 → VPN与设备管理 → 信任你的开发者证书。

## 路线 B：没有 Mac（GitHub Actions 云编译）

1. 在 GitHub 新建一个**私有**仓库，把 `FnShareApp` 目录推到仓库根（`.github` 要一起推）。
2. 打开仓库的 Actions 页 → 左侧 `Build IPA` → `Run workflow`。
3. 等 10~15 分钟，进那次运行，底部 `Artifacts` 下载 `FnShare-ipa`，解压得到 `FnShare-unsigned.ipa`。
4. Windows 上用 [Sideloadly](https://sideloadly.io/) 侧载：
   - 电脑装 iTunes（或 Apple Devices 应用）以装驱动；
   - 手机连电脑并「信任此电脑」；
   - Sideloadly 里选设备 → 拖入 ipa → 填 Apple ID → Start；
   - 手机上：设置 → 通用 → VPN与设备管理 → 信任描述文件。
5. 免费 Apple ID 签名 **7 天过期**，到期重跑一次 Sideloadly 即可（不用重下 ipa）。

## 首次使用（App 内）

点右上 `+` 添加服务器，按你的飞牛 NAS 填：

- 地址：`192.168.31.162`
- 端口：`445`
- 用户名：`wang`，密码：你的 SMB 密码（存在系统钥匙串）
- 共享名（必须准确，以下任选其一）：
  - `外接存储-st3000dm001-1er166`（网页里的「硬盘隐私1」）
  - `外接存储-st3000vm002-1et166`（「硬盘隐私2 / 硬盘影视」）
  - `xunlei`（迅雷网盘）
  - `远程挂载-夸克网盘_坚韧不拔的青松`
  - `远程挂载-百度网盘_5事半功倍`
- 起始目录：`/`

点「测试连接」能读到条目数就说明对了，再「保存」。

## 已知限制（提前知道，避免误判为 bug）

- **8K 视频**（如 `第100部` 里 6.12 GB 的 8K 片）iPhone 芯片硬解吃不下，VLC 会退回软解，仍然会卡——这是硬件上限，不是 App 问题。
- **RMVB / 少数老编码**同样只能软解。
- 字幕优先读片内封字幕；同名外挂 `.srt/.ass/.vtt` 会尝试追加，SMB 直读外挂字幕若失败可在二期加"字幕目录缓存到本地"的方案。
- 二期待做：批量复制 / 粘贴 / 移动（含同名三策略）、搜索、上传下载、显示数量持久化。

## 编译报错怎么办

第一次用 Actions 很可能有个别 API 名字对不上（AMSMB2 / VLCKit 版本差异）。把 Actions 里 `build.log` 的报错行（`error:` 开头的）发回来，我按报错逐条改。
