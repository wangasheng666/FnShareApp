import SwiftUI
import UIKit
import WebKit

/// 把爬取器的 WKWebView 嵌进面板，让用户能看着网页在翻
struct ComicCoverWebView: UIViewRepresentable {
    let web: WKWebView

    func makeUIView(context: Context) -> WKWebView { web }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// 「漫画封面提取」面板
struct ComicCoverSheet: View {
    @ObservedObject var crawler: ComicCoverCrawler
    let folder: String
    let archiveCount: Int
    let onStart: (String, Bool, FnLocator?, Bool) -> Void
    let onClose: () -> Void

    @AppStorage("fn.comicCover.home") private var home = "https://nnhm6.com/"
    @AppStorage("fn.comicCover.skipDone") private var skipDone = true
    @AppStorage("fn.comicCover.popupCount") private var popupCount = 1
    @State private var showLog = false
    @State private var showLocate = false
    @State private var showFull = false
    @State private var showNotFound = false
    @State private var copied = false
    @AppStorage("fn.comicCover.pinyin") private var pinyinMode = false
    @State private var locator: FnLocator?

    var body: some View {
        VStack(spacing: 10) {
            header
            folderRow
            urlRow
            locatorRow
            toggleRow
            progressBox
            webBox
            actionRow
            if showLog { logBox }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .background(Color(hex: 0xF7F8FA))
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .onAppear { reloadLocator() }
        .onChange(of: home) { _, _ in reloadLocator() }
        .onChange(of: crawler.finished) { _, isDone in
            // 跑完停下时，如果有点没搜到的漫画，直接把名字弹出来给你抄
            if isDone && !crawler.running && !crawler.notFoundNames.isEmpty {
                copied = false
                showNotFound = true
            }
        }
        .sheet(isPresented: $showNotFound) { notFoundSheet }
        .fullScreenCover(isPresented: $showLocate) {
            ComicLocateView(startURL: locateURL ?? URL(string: "https://nnhm6.com/")!,
                            popupCount: max(0, popupCount),
                            onDone: { got in
                                locator = got
                                FnLocatorStore.save(got, host: currentHost)
                                showLocate = false
                            },
                            onCancel: { showLocate = false })
        }
        .fullScreenCover(isPresented: $showFull) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                ComicCoverWebView(web: crawler.webView).ignoresSafeArea()
                Button {
                    showFull = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .padding(.top, 50)
                .padding(.trailing, 14)
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 子视图

    private var header: some View {
        HStack {
            Text("漫画封面提取")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(FnColor.ink)
            Spacer()
            Button {
                crawler.stop()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FnColor.meta)
                    .frame(width: 30, height: 30)
                    .background(Color(hex: 0xF2F4F7), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 14)
    }

    private var folderRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.blueLight)
            Text(folder.isEmpty ? "根目录" : folder)
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text("\(archiveCount) 个压缩包")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
        }
    }

    private var urlRow: some View {
        HStack(spacing: 8) {
            Text("漫画站")
                .font(.system(size: 13))
                .foregroundStyle(FnColor.ink)
            TextField("https://nnhm6.com/", text: $home)
                .font(.system(size: 13))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
                .disabled(crawler.running)
        }
    }

    private var locatorRow: some View {
        HStack(spacing: 6) {
            Image(systemName: locator == nil ? "hand.point.up.left" : "checkmark.seal.fill")
                .font(.system(size: 11))
                .foregroundStyle(locator == nil ? FnColor.meta : FnColor.green)
            Text(locator == nil ? "未定位" : "已定位：弹窗 \(locator!.popups.count) 个，封面已记")
                .font(.system(size: 11))
                .foregroundStyle(locator == nil ? FnColor.meta : FnColor.green)
                .lineLimit(1)
            Spacer()
            Text("弹窗")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
            TextField("1", value: $popupCount, format: .number)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 12))
                .frame(width: 38, height: 28)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(FnColor.border, lineWidth: 1))
                .disabled(crawler.running)
            Text("个")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
    }

    private var toggleRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                FnButton(title: locator == nil ? "开始定位" : "重新定位", style: .white,
                         disabled: crawler.running || locateURL == nil) {
                    showLocate = true
                }
                if locator != nil {
                    FnButton(title: "清除定位", style: .white, disabled: crawler.running) {
                        FnLocatorStore.clear(host: currentHost)
                        locator = nil
                    }
                }
                Toggle(isOn: $skipDone) {
                    Text("跳过已有封面的包")
                        .font(.system(size: 11))
                        .foregroundStyle(FnColor.meta)
                }
                .disabled(crawler.running)
            }
            HStack(spacing: 8) {
                Toggle(isOn: $pinyinMode) {
                    Text("鸟鸟漫画专用")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(pinyinMode ? FnColor.blue : FnColor.meta)
                }
                .disabled(crawler.running)
                Spacer(minLength: 0)
                Text(pinyinMode ? "搜索没结果 → 用拼音网址 /comic/拼音.html 再试一次" : "开启后，搜不到就按拼音网址进详情页抓封面")
                    .font(.system(size: 10))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var progressBox: some View {
        VStack(spacing: 4) {
            ProgressView(value: crawler.total == 0 ? 0 : Double(crawler.doneCount) / Double(crawler.total))
                .tint(FnColor.blueLight)
            HStack {
                Text(crawler.running ? "\(crawler.doneCount)/\(crawler.total)  \(crawler.current)" : summaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("成功 \(crawler.okCount) · 没有 \(crawler.notFoundCount) · 失败 \(crawler.failCount)")
                    .font(.system(size: 10))
                    .foregroundStyle(FnColor.meta)
            }
            if !crawler.notFoundNames.isEmpty {
                Button {
                    copied = false
                    showNotFound = true
                } label: {
                    Text("查看没搜到的 \(crawler.notFoundNames.count) 部名称")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(FnColor.blue)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var webBox: some View {
        ZStack(alignment: .topTrailing) {
            ComicCoverWebView(web: crawler.webView)
                .frame(height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
            Button {
                showFull = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text("全屏")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.45), in: Capsule())
            }
            .padding(6)
            .buttonStyle(.plain)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            FnButton(title: crawler.running ? "正在爬取…" : "开始提取", style: .blue,
                     disabled: crawler.running || archiveCount == 0) {
                onStart(home, skipDone, locator, pinyinMode)
            }
            if crawler.running {
                FnButton(title: "停止", style: .white) { crawler.stop() }
                    .frame(width: 90)
            } else {
                FnButton(title: showLog ? "收起详情" : "失败详情", style: .white) {
                    showLog.toggle()
                }
                .frame(width: 90)
            }
        }
    }

    private var logBox: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if crawler.logs.isEmpty {
                    Text("还没有记录").font(.system(size: 11)).foregroundStyle(FnColor.meta)
                }
                ForEach(crawler.logs) { item in
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: item.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(item.ok ? FnColor.green : FnColor.red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(FnColor.ink)
                                .lineLimit(1)
                            Text(item.message)
                                .font(.system(size: 10))
                                .foregroundStyle(FnColor.meta)
                                .lineLimit(3)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 130)
        .padding(8)
        .background(Color(hex: 0xF7F8FA), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: 工具

    private var currentHost: String {
        var s = home.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        return URL(string: s)?.host ?? ""
    }

    private var locateURL: URL? {
        var s = home.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        return URL(string: s)
    }

    private func reloadLocator() {
        locator = FnLocatorStore.load(host: currentHost)
    }

    private var summaryText: String {
        if crawler.finished && crawler.total > 0 {
            return "已完成：共 \(crawler.total)，成功 \(crawler.okCount)，没有 \(crawler.notFoundCount)，失败 \(crawler.failCount)"
        }
        return locator == nil ? "先点「开始定位」把页面点一遍，再开始提取" : "点开始后逐个搜索，存到「同目录/图片/同名.jpg」"
    }

    // MARK: - 没搜到的漫画名（可复制）

    private var notFoundText: String {
        crawler.notFoundNames.joined(separator: "\n")
    }

    private var notFoundSheet: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("有 \(crawler.notFoundNames.count) 部站内搜不到")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FnColor.ink)
                    Text("已自动跳过，下面是这些漫画名（已去掉 .zip 等扩展名）")
                        .font(.system(size: 11))
                        .foregroundStyle(FnColor.meta)
                }
                Spacer()
                Button {
                    showNotFound = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(FnColor.meta)
                        .frame(width: 28, height: 28)
                        .background(Color(hex: 0xF2F4F7), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(crawler.notFoundNames.enumerated()), id: \.offset) { i, name in
                        HStack(alignment: .top, spacing: 6) {
                            Text("\(i + 1).")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(FnColor.meta)
                                .frame(width: 26, alignment: .trailing)
                            Text(name)
                                .font(.system(size: 12))
                                .foregroundStyle(FnColor.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }

            HStack(spacing: 8) {
                FnButton(title: copied ? "已复制" : "复制全部名称", style: copied ? .white : .blue) {
                    UIPasteboard.general.string = notFoundText
                    copied = true
                }
                FnButton(title: "关闭", style: .white) { showNotFound = false }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
        }
        .background(Color(hex: 0xF7F8FA))
        .presentationDetents([.medium, .large])
    }
}
