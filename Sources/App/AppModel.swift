import Foundation
import Security
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var servers: [ServerConfig] = []
    @Published var pageSize: Int = 30
    @Published var lastError: String?
    @Published var toastText: String?
    @Published var clipboard: [FileItem] = []
    @Published var clipMode: ClipMode = .none
    @Published var clipboardDir: String = "/"
    /// 浠?SMB 鐩綍閫€鍥為椤垫椂璁颁笅鍒氱寮€鐨勭洰褰曪紝棣栭〉灏辫兘銆屽墠杩涖€嶅洖鍒板畠
    @Published var homeForward: [FolderRoute] = []
    /// 銆屾墜鍔ㄦ彁鍙栧皝闈€嶆ā寮忓紑鍏筹細鎵撳紑鍚庣偣瑙嗛涓嶅啀鍏ㄥ睆鎾斁锛岃€屾槸寮规椂闂磋酱鎶藉抚
    @Published var coverPickMode: Bool = false
    /// 鎶藉抚鏃剁殑涓存椂棰勮鍥撅紙鍙敤浜庡崱鐗囧皝闈㈤瑙堬紝涓嶅啓鐩橈級
    @Published var coverPickPreview: UIImage? = nil
    @Published var coverPickPreviewPath: String? = nil

    private var toastTask: Task<Void, Never>?

    private let serversKey = "fn.servers"
    private let pageSizeKey = "fn.pageSize"
    private let defaults = UserDefaults(suiteName: "group.fnshare") ?? .standard

    init() {
        load()
    }

    // MARK: - 鏈嶅姟鍣ㄥ鍒犳敼

    func load() {
        if let data = defaults.data(forKey: serversKey),
           let decoded = try? JSONDecoder().decode([ServerConfig].self, from: data) {
            servers = decoded
        }
        let ps = defaults.integer(forKey: pageSizeKey)
        if ps >= 1 { pageSize = ps }
    }

    func saveServers() {
        if let data = try? JSONEncoder().encode(servers) {
            defaults.set(data, forKey: serversKey)
        }
    }

    func upsert(_ server: ServerConfig, password: String) {
        if let idx = servers.firstIndex(where: { $0.id == server.id }) {
            servers[idx] = server
        } else {
            servers.append(server)
        }
        saveServers()
        Keychain.set(password, account: "smb.\(server.id.uuidString)")
        Task { await SMBStore.shared.disconnect(server) }
    }

    func remove(_ server: ServerConfig) {
        servers.removeAll { $0.id == server.id }
        saveServers()
        Keychain.delete(account: "smb.\(server.id.uuidString)")
        Task { await SMBStore.shared.disconnect(server) }
    }

    func password(for server: ServerConfig) -> String {
        Keychain.get(account: "smb.\(server.id.uuidString)") ?? ""
    }

    func setPageSize(_ n: Int) {
        // 鏈€灏?1 涓紝鏈€澶т笉璁句笂闄愶紙绛変簬銆屽叏閮ㄣ€嶏級锛涗笂闄愬彧鏄槻姝㈡墜婊戝～涓ぉ鏂囨暟瀛?        pageSize = max(1, min(100000, n))
        defaults.set(pageSize, forKey: pageSizeKey)
    }

    // MARK: - 鎻愮ず鏉?
    func toast(_ text: String) {
        toastTask?.cancel()
        toastText = text
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.toastText = nil }
        }
    }

    // MARK: - 甯哥敤璇锋眰

    func list(_ server: ServerConfig, path: String) async throws -> [FileItem] {
        let pwd = password(for: server)
        let items = try await SMBStore.shared.list(server: server, password: pwd, path: path)
        return FnUtils.sorted(items.filter { !$0.isFolderCover || true })
    }

    // MARK: - 澶囦唤鍥剧墖锛堝彧澶囦唤銆屽綋鍓嶆墦寮€鐨勬枃浠跺す銆嶏紝鍚畠鐨勬墍鏈夊瓙鏂囦欢澶癸級

    /// 澶囦唤杩涘害娴獥鏄惁鏄剧ず锛堝叏灞€锛屾寕鍦?App 鏍硅鍥句笂锛?    @Published var backupVisible = false
    @Published var backupValue: Double = 0
    @Published var backupLabel = ""
    @Published var backupDetail = ""
    @Published var backupRunning = false
    /// 褰撳墠杩欎竴寮犲浘鐨勪笅杞借繘搴︼紙0~1锛夊拰鍚嶅瓧锛屽崟鐙竴鏉¤繘搴︽潯鐢?    @Published var backupFileValue: Double = 0
    @Published var backupFileName = ""
    private var backupTask: Task<Void, Never>?

    /// NAS 鑷繁鐨勭缉鐣ュ浘 / 鍥炴敹绔欑洰褰曪紝鎵繘鍘诲彧浼氭嫋鎱㈤€熷害锛岀洿鎺ヨ烦杩?    private static let backupSkipDirs: Set<String> = [
        "@eadir", "#recycle", "#snapshot", "@recycle", ".trashes", ".@__thumb",
        "$recycle.bin", "system volume information", ".thumbnails", ".git"
    ]

    /// 鎵弿鍑烘潵鐨勫浘鐗囨寜璺緞鎺掑ソ搴忥紝涓€寮犱竴寮犳寜椤哄簭涓嬶紙涓嶅苟鍙戯紝涔熶笉闄愬ぇ灏忥級
    private func sortedForBackup(_ items: [FileItem]) -> [FileItem] {
        items.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// 鐐广€屽浠藉浘鐗囥€嶏細鍙壂褰撳墠杩欎竴涓枃浠跺す锛堝瓙鏂囦欢澶瑰叏閮ㄥ寘鍚級銆?    /// 鍦ㄥ叡浜牴鐩綍鐐癸紝灏辨槸鎵繖涓叡浜殑鏁翠釜鐩綍锛涚粷涓嶅啀鍘荤炕鍒殑鍏变韩銆?    func startImageBackup(server: ServerConfig, path: String) {
        guard !backupRunning else { return }
        backupRunning = true
        backupVisible = true
        backupValue = 0
        let root = normRoot(path)
        backupLabel = root == "/" ? "姝ｅ湪鎵弿鏁翠釜鍏变韩鈥? : "姝ｅ湪鎵弿銆孿(FnUtils.fileName(root))銆嶁€?
        backupDetail = ""
        backupFileValue = 0
        backupFileName = ""

        backupTask = Task { [weak self] in
            guard let self else { return }
            await self.runImageBackup(server: server, root: root)
        }
    }

    /// 涓€斿彇娑堬紙娴獥涓婄偣涓€涓嬪氨鑳藉仠锛?    func cancelImageBackup() {
        backupTask?.cancel()
    }

    private func normRoot(_ p: String) -> String {
        var s = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = "/" }
        if !s.hasPrefix("/") { s = "/" + s }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func runImageBackup(server: ServerConfig, root: String) async {
        let pwd = password(for: server)
        await SMBStore.shared.resetAbandoned()

        // 绗竴閬嶏細鍙線涓嬭蛋褰撳墠杩欎竴妫垫爲锛岀粷涓嶈秺鍒颁笂涓€绾с€佷篃涓嶇鍒殑鍏变韩
        var found: [FileItem] = []
        var queue: [String] = [root]
        var seen = Set<String>()
        var scannedDirs = 0

        while !queue.isEmpty {
            if Task.isCancelled { await finishBackup(message: "宸插彇娑堝浠?); return }
            let dir = queue.removeFirst()
            if !seen.insert(dir).inserted { continue }
            scannedDirs += 1
            backupLabel = "鎵弿绗?\(scannedDirs) 涓洰褰?
            backupDetail = "\(FnUtils.fileName(dir)) 路 宸叉壘鍒?\(found.count) 寮犲浘"
            guard let items = try? await SMBStore.shared.list(server: server, password: pwd, path: dir) else { continue }
            for it in items {
                if it.isDirectory {
                    if Self.backupSkipDirs.contains(it.name.lowercased()) { continue }
                    queue.append(it.path)
                } else if it.isImage {
                    found.append(it)
                }
            }
        }

        guard !found.isEmpty else {
            backupLabel = "娌℃壘鍒板浘鐗?
            backupDetail = ""
            backupValue = 1
            await finishBackup(message: "杩欎釜鏂囦欢澶归噷娌℃湁鍙浠界殑鍥剧墖")
            return
        }

        // 绗簩閬嶏細鎸夎矾寰勯『搴忎竴寮犱竴寮犲湴澶囦唤锛堜竴娆″彧璺戜竴寮狅紝涓嶅苟鍙戯級銆?        // 鏈湴宸叉湁涓斿ぇ灏忎竴鑷寸殑鐩存帴璺宠繃锛屽彧琛ユ柊澧?鍙樺寲鐨?        let ordered = sortedForBackup(found)
        var added = 0, replaced = 0, failed = 0, skipped = 0
        var failedItems: [(FileItem, String)] = []

        for (i, f) in ordered.enumerated() {
            if Task.isCancelled { await finishBackup(message: "宸插彇娑堝浠?); return }
            backupValue = Double(i) / Double(ordered.count)
            backupLabel = "澶囦唤 \(i + 1) / \(ordered.count)"
            let sizeText = ByteCountFormatter.string(fromByteCount: max(0, f.size), countStyle: .file)
            backupDetail = "\(sizeText) 路 鏂板 \(added) 路 瑕嗙洊 \(replaced) 路 璺宠繃 \(skipped)"
                + (failed > 0 ? " 路 澶辫触 \(failed)" : "")

            let local = CoverStore.shared.localSize(share: server.share, path: f.path)
            if local > 0 && local == f.size { skipped += 1; continue }

            backupFileValue = 0
            backupFileName = f.name

            let firstResult = await backupOne(server: server, pwd: pwd, item: f) { done, total in
                guard total > 0 else { return }
                let ratio = min(1, Double(done) / Double(total))
                Task { @MainActor [weak self] in
                    self?.backupFileValue = ratio
                }
            }
            switch firstResult {
            case .none:
                if local > 0 { replaced += 1 } else { added += 1 }
            case .some(let why):
                failed += 1
                failedItems.append((f, why))
                // 杩炵潃鎶婂ソ鍑犳潯杩炴帴褰诲簳鍗℃锛岃鏄?NAS 杩欎細鍎挎槸鐪熶笉琛屼簡锛?                // 缁х画纭帹鍙細鎶婄嚎绋?鍙ユ焺鍫嗘弧鐒跺悗琚郴缁熸潃鎺夛紝鍙婃椂鏀舵墜
                if await SMBStore.shared.abandonedCount() >= 6 {
                    backupLabel = "宸插仠姝?
                    backupDetail = "NAS 杩炴帴杩炵画鍗℃锛屽凡淇濆瓨杩涘害"
                    await finishBackup(message: "NAS 杩炴帴杩炵潃鍗℃ 4 娆★紝鍏堝仠浜嗛伩鍏嶉棯閫€锛涘凡瀹屾垚鐨勯兘鍦紝鍐嶇偣澶囦唤浼氭帴鐫€鍋?)
                    return
                }
            }
            backupFileValue = 0
            // 涓€寮犲啓瀹屽厛鍠樺彛姘旓細璁╀笂涓€寮犵殑缂撳啿鐪熸閲婃斁鎺夊啀寮€涓嬩竴寮?            await Task.yield()
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        // 绗笁閬嶏細澶辫触鐨勮嚜鍔ㄨˉ璺戯紝鏈€澶氫袱杞紝鍏ㄨ嚜鍔紝涓嶉渶瑕佺敤鎴峰啀鎸変竴娆℃寜閽€?        // 鍙窇澶辫触鐨勯偅鍑犲紶锛屼笉閲嶆柊鎵弿銆佷笉閲嶆柊姣斿宸插畬鎴愮殑
        if !failedItems.isEmpty && !Task.isCancelled {
            for round in 1...2 {
                if Task.isCancelled { break }
                let pending = failedItems
                if pending.isEmpty { break }
                backupLabel = "鑷姩琛ヨ窇 绗?\(round) 杞紙\(pending.count) 寮狅級"
                var stillFailed: [(FileItem, String)] = []
                for (k, pair) in pending.enumerated() {
                    if Task.isCancelled { break }
                    let f = pair.0
                    backupValue = Double(k) / Double(max(1, pending.count))
                    backupDetail = "琛ヨ窇 \(FnUtils.fileName(FnUtils.parentPath(f.path))) 路 绗?\(round) 杞?
                    backupFileValue = 0
                    backupFileName = f.name
                    let retryResult = await backupOne(server: server, pwd: pwd, item: f) { done, total in
                        guard total > 0 else { return }
                        let ratio = min(1, Double(done) / Double(total))
                        Task { @MainActor [weak self] in
                            self?.backupFileValue = ratio
                        }
                    }
                    switch retryResult {
                    case .none:
                        failed = max(0, failed - 1)
                        added += 1
                    case .some(let why):
                        stillFailed.append((f, why))
                        if await SMBStore.shared.abandonedCount() >= 6 {
                            failedItems = stillFailed
                            backupLabel = "宸插仠姝?
                            backupDetail = "NAS 杩炴帴杩炵画鍗℃锛屽凡淇濆瓨杩涘害"
                            await finishBackup(message: "NAS 杩炴帴杩炵潃鍗℃ 4 娆★紝鍏堝仠浜嗛伩鍏嶉棯閫€锛涘啀鐐瑰浠戒細浠庢病鐢ㄨ繃鐨勫浘鎺ョ潃鍋?)
                            return
                        }
                    }
                    backupFileValue = 0
                    await Task.yield()
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                failedItems = stillFailed
                if failedItems.isEmpty { break }
                // 涓よ疆涔嬮棿鍋滀竴涓嬶紝绛?NAS 缂撹繃鏉?                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            failed = failedItems.count
        }

        backupValue = 1
        backupLabel = failed > 0 ? "澶囦唤瀹屾垚锛圽(failed) 寮犳病涓嬫潵锛? : "澶囦唤瀹屾垚"
        backupDetail = "鏂板 \(added) 路 瑕嗙洊 \(replaced) 路 璺宠繃 \(skipped)" + (failed > 0 ? " 路 澶辫触 \(failed)" : "")
        var msg = "澶囦唤瀹屾垚锛氭柊澧?\(added)锛岃烦杩?\(skipped)"
        if failed > 0 {
            let names = failedItems.prefix(3).map { $0.0.name }.joined(separator: "銆?)
            msg += "锛孿(failed) 寮犻噸璇曞悗浠嶅け璐ワ紙\(names)\(failed > 3 ? "鈥? : "")锛?
        }
        await finishBackup(message: msg)
    }

    /// 鍗曞紶鍥撅細鍒嗗潡浠?NAS 鍙栵紙姣忔 256KB锛夌洿鎺ュ啓鏈湴锛屽唴瀛橀噷姘歌繙鍙湁涓€灏忓潡銆?    /// 鍐呴儴鑷甫銆岃秴鏃?+ 鏂嚎閲嶈繛 + 閲嶈瘯 3 娆°€嶏紝涓€寮犲伓鍙戝崱浣忕殑鍥捐嚜宸辨晳鍥炴潵锛屼笉鍔崇敤鎴峰啀鎸変竴娆?    private func backupOne(server: ServerConfig, pwd: String, item: FileItem,
                           onBytes: @escaping (Int64, Int64) -> Void) async -> String? {
        let dest = CoverStore.shared.localURL(share: server.share, path: item.path)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            return "寤虹洰褰曞け璐?
        }
        do {
            try await SMBStore.shared.downloadChunkedWithRetry(
                server: server, password: pwd, path: item.path, to: dest,
                expectedSize: item.size, attempts: 2, perAttemptSeconds: 15,
                progress: onBytes)
            return nil
        } catch is CancellationError {
            return "宸插彇娑?
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: 娓呯悊澶囦唤锛堟簮涓婂凡缁忓垹鎺夌殑鏂囦欢锛屾湰鍦板浠介噷涔熷垹鎺夛級

    /// 鍗曠嫭鐨勩€屾竻鐞嗐€嶅叆鍙ｏ細鍙垹銆孨AS 涓婂凡缁忎笉瀛樺湪銆嶇殑鏈湴澶囦唤鏂囦欢锛屼笉鍋氫换浣曚笅杞?    func startCleanupBackup(server: ServerConfig, path: String) {
        guard !backupRunning else { toast("杩樻湁浠诲姟鍦ㄨ窇锛岀瓑瀹冪粨鏉熷啀鏉?); return }
        backupRunning = true
        backupVisible = true
        backupValue = 0
        backupFileValue = 0
        backupFileName = ""
        let root = normRoot(path)
        let title = root == "/" ? "鏁翠釜鍏变韩" : FnUtils.fileName(root)
        backupLabel = "姝ｅ湪鏍稿銆孿(title)銆嶇殑澶囦唤鈥?
        backupDetail = ""

        backupTask = Task { [weak self] in
            guard let self else { return }
            await self.runCleanupBackup(server: server, root: root)
        }
    }

    private func runCleanupBackup(server: ServerConfig, root: String) async {
        let pwd = password(for: server)

        // 鍏堟妸杩欎釜鏂囦欢澶癸紙鍚瓙鏂囦欢澶癸級鍦?NAS 涓婄幇瀛樼殑鍏ㄩ儴鏂囦欢鍒楀嚭鏉?        var remote = Set<String>()
        // 姣忎釜鐩綍閲屻€岃繕鍦ㄧ殑瑙嗛銆嶇殑鍚屽悕鍩猴紙鐢ㄦ潵鍒ゆ柇灏侀潰鍥捐繕璇ヤ笉璇ョ暀锛?        var videoBases: [String: Set<String>] = [:]
        var queue: [String] = [root]
        var seen = Set<String>()
        var scanned = 0
        var failedDirs = 0

        while !queue.isEmpty {
            if Task.isCancelled { await finishBackup(message: "宸插彇娑堟竻鐞?); return }
            let dir = queue.removeFirst()
            if !seen.insert(dir).inserted { continue }
            scanned += 1
            backupLabel = "鏍稿 NAS 绗?\(scanned) 涓洰褰?
            backupDetail = FnUtils.fileName(dir)
            do {
                let items = try await SMBStore.shared.list(server: server, password: pwd, path: dir)
                for it in items {
                    if it.isDirectory {
                        if Self.backupSkipDirs.contains(it.name.lowercased()) { continue }
                        queue.append(it.path)
                    } else {
                        remote.insert(it.path)
                        if it.isVideo {
                            let base = ((it.name as NSString).deletingPathExtension).lowercased()
                            videoBases[dir, default: []].insert(base)
                        }
                    }
                }
            } catch {
                failedDirs += 1
            }
        }

        // 瀹夊叏闂革細鍙鏈夌洰褰曟病璇诲埌灏辨暣鎵逛笉鍒犮€?        // 瀹佸彲鐣欎竴鍫嗗瀮鍦撅紝涔熶笉鑳藉洜涓虹綉缁滄娊椋庢妸澶囦唤鍏ㄦ竻绌?        guard failedDirs == 0 else {
            await finishBackup(message: "鏈?\(failedDirs) 涓洰褰曡涓嶅埌锛屼负闃茶鍒狅紝鏈涓嶆竻鐞?)
            return
        }
        guard !remote.isEmpty else {
            await finishBackup(message: "杩欎釜鏂囦欢澶瑰湪 NAS 涓婃槸绌虹殑锛屼负闃茶鍒狅紝鏈涓嶆竻鐞?)
            return
        }

        // 鍐嶉€愪釜姣斿鏈湴澶囦唤锛氭簮涓婃病鏈夌殑鎵嶅垹銆?        // 鍏抽敭渚嬪锛氭墜鍔?鎵归噺鎻愬彇鐨勫皝闈㈠彧瀛樺湪鎵嬫満閲岋紙涓嶅啓 NAS锛夛紝
        // 鍙銆屽搴旈偅涓€闆嗚棰戣繕鍦ㄣ€嶏紝杩欏紶灏侀潰灏卞繀椤荤暀鐫€锛屽惁鍒欎竴娓呯悊灏辨妸灏侀潰鍏ㄥ垹鍏?        let locals = CoverStore.shared.listLocalFiles(share: server.share, subPath: root)
        var removed = 0
        var kept = 0
        for (i, p) in locals.enumerated() {
            if Task.isCancelled { await finishBackup(message: "宸插彇娑堟竻鐞?); return }
            backupValue = locals.isEmpty ? 1 : Double(i) / Double(locals.count)
            backupLabel = "娓呯悊 \(i + 1) / \(locals.count)"
            backupDetail = FnUtils.fileName(p)
            if remote.contains(p) { kept += 1; continue }
            if Self.isCoverOfLivingVideo(localPath: p, videoBases: videoBases) { kept += 1; continue }
            CoverStore.shared.remove(share: server.share, path: p)
            removed += 1
            if i % 20 == 19 { await Task.yield() }
        }

        CoverStore.shared.pruneEmptyDirs()
        backupValue = 1
        backupLabel = "娓呯悊瀹屾垚"
        backupDetail = "淇濈暀 \(kept) 路 鍒犻櫎 \(removed)"
        await finishBackup(message: "娓呯悊瀹屾垚锛氬垹鎺?\(removed) 涓凡涓嶅瓨鍦ㄧ殑鏂囦欢锛屼繚鐣?\(kept) 涓?)
    }

    /// 杩欏紶鏈湴鏂囦欢鏄笉鏄€屾煇涓€闆嗚繕鍦ㄧ殑瑙嗛銆嶇殑灏侀潰锛?    /// 1) 鏀惧湪 鍥剧墖/ 閲屻€佸悕瀛楋紙鍘绘帀鎵╁睍鍚嶏級璺熶笂涓€绾х洰褰曚腑鏌愪釜鐜板瓨瑙嗛鍚屽悕 鈫?鐣欑潃
    /// 2) 灏辨槸 灏侀潰.jpg / cover.jpg / folder.jpg / poster.jpg 杩欑被鐩綍灏侀潰 鈫?鐣欑潃
    private static func isCoverOfLivingVideo(localPath: String, videoBases: [String: Set<String>]) -> Bool {
        let name = FnUtils.fileName(localPath)
        if MediaKind.isCoverName(name) { return true }
        let dir = FnUtils.parentPath(localPath)
        let base = ((name as NSString).deletingPathExtension)
            .precomposedStringWithCanonicalMapping.lowercased()

        if FnUtils.fileName(dir) == "鍥剧墖" {
            let videoDir = FnUtils.parentPath(dir)
            if let set = videoBases[videoDir], set.contains(base) { return true }
        }
        if let set = videoBases[dir], set.contains(base) { return true }
        return false
    }

    private func finishBackup(message: String) async {
        toast(message)
        backupRunning = false
        backupFileValue = 0
        backupFileName = ""
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        backupVisible = false
    }
}

// MARK: - Keychain

enum Keychain {
    static func set(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = value.data(using: .utf8)!
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

