//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation

class LCContainer : ObservableObject, Hashable {
    @Published var folderName : String
    @Published var name : String
    @Published var isShared : Bool
    
    @Published var storageBookMark: Data?
    @Published var resolvedContainerURL: URL?
    @Published var bookmarkResolved = false
    var bookmarkResolveContinuation: UnsafeContinuation<(), Never>? = nil
    
    @Published var isolateAppGroup : Bool

    @Published var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                // V102: 覆盖保数据。伪装 IDFV 按容器文件夹名
                // 稳定派生，不再随机生成——plist 一旦被重写/
                // 丢失，随机新 ID 会让服务器认成新设备、登录
                // 失效。同一容器永远同一个 ID。
                spoofedIdentifier = LCContainer.stableSpoofedIdentifier(folderName: folderName)
            }
        }
    }
    public var spoofedIdentifier: String?
    private var infoDict : [String:Any]?
    public var containerURL : URL {
        if let resolvedContainerURL {
            return resolvedContainerURL
        }
        
        if isShared {
            return LCPath.lcGroupDataPath.appendingPathComponent("\(folderName)")
        } else {
            return LCPath.dataPath.appendingPathComponent("\(folderName)")
        }
    }
    private var infoDictUrl : URL {
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return -1
            }
            return infoDict["keychainGroupId"] as? Int ?? -1
        }
    }
    
    public var appIdentifier : String? {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return nil
            }
            return infoDict["appIdentifier"] as? String ?? nil
        }
    }
    
    init(folderName: String, name: String, isShared : Bool, isolateAppGroup: Bool = false, spoofIdentifierForVendor: Bool = false, bookmarkData: Data? = nil, resolvedContainerURL: URL? = nil) {
        self.folderName = folderName
        self.name = name
        self.isShared = isShared
        self.isolateAppGroup = isolateAppGroup
        self.spoofIdentifierForVendor = spoofIdentifierForVendor
        self.storageBookMark = bookmarkData
        self.resolvedContainerURL = resolvedContainerURL
    }
    
    static func stableSpoofedIdentifier(folderName: String) -> String {
        var bytes: [UInt8] = []
        var state: UInt64 = 1469598103934665603
        for i in 0..<16 {
            for b in folderName.utf8 {
                state ^= UInt64(b) &+ UInt64(i)
                state &*= 1099511628211
                state ^= state >> 29
            }
            bytes.append(UInt8(truncatingIfNeeded: state >> 32))
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let i = Array(hex)
        return "\(String(i[0..<8]))-\(String(i[8..<12]))-\(String(i[12..<16]))-\(String(i[16..<20]))-\(String(i[20..<32]))".uppercased()
    }

    convenience init(infoDict : [String : Any], isShared : Bool) {
        let bookmarkData : Data? = infoDict["bookmarkData"] as? Data
        
        self.init(folderName: infoDict["folderName"] as? String ?? "ERROR",
                  name: infoDict["name"] as? String ?? "ERROR",
                  isShared: isShared,
                  isolateAppGroup: false,
                  spoofIdentifierForVendor: false,
                  bookmarkData: bookmarkData,
                  resolvedContainerURL: nil
        )
        
        if let bookmarkData {

                do {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)

                    self.resolvedContainerURL = url

                } catch {
                    print(error.localizedDescription)
                }

                self.bookmarkResolved = true
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoDictUrl), format: nil)
            if let plistInfo = plistInfo as? [String : Any] {
                isolateAppGroup = plistInfo["isolateAppGroup"] as? Bool ?? false
                spoofIdentifierForVendor = plistInfo["spoofIdentifierForVendor"] as? Bool ?? false
                spoofedIdentifier = plistInfo["spoofedIdentifierForVendor"] as? String
            }
        } catch {
            
        }
    }
    
    func toDict() -> [String : Any] {
        var ans : [String: Any] = [
            "folderName" : folderName,
            "name" : name
        ]
        if let storageBookMark {
            ans["bookmarkData"] = storageBookMark
        }
        return ans
    }
    
    func makeLCContainerInfoPlist(appIdentifier : String, keychainGroupId : Int) {
        // V102: 覆盖保数据。重写容器 plist 前先读旧的，
        // 隔离标志/伪装 IDFV/旧组号一律保留不丢——以前
        // 整表覆盖，任一调用方对象没加载全就把
        // isolateAppGroup/spoofedIdentifier 写没，覆盖
        // 升级后客人登录就掉。旧值只在新值缺失时兜底，
        // 显式传入的组号仍以传入为准（-1 除外）。
        let old = NSDictionary(contentsOf: infoDictUrl) as? [String: Any]
        if let old {
            if !isolateAppGroup, let v = old["isolateAppGroup"] as? Bool { isolateAppGroup = v }
            if spoofedIdentifier == nil { spoofedIdentifier = old["spoofedIdentifierForVendor"] as? String }
            if !spoofIdentifierForVendor, let v = old["spoofIdentifierForVendor"] as? Bool, v {
                spoofIdentifierForVendor = true
                if spoofedIdentifier == nil { spoofedIdentifier = old["spoofedIdentifierForVendor"] as? String }
            }
        }
        if spoofIdentifierForVendor && spoofedIdentifier == nil {
            spoofedIdentifier = LCContainer.stableSpoofedIdentifier(folderName: folderName)
        }
        let effectiveGroup = keychainGroupId >= 0 ? keychainGroupId
            : (old?["keychainGroupId"] as? Int ?? keychainGroupId)
        infoDict = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : effectiveGroup,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor
        ]
        if let spoofedIdentifier {
            infoDict!["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict as Any, format: .binary, options: 0)
            try plistData.write(to: infoDictUrl)
        } catch {
            
        }
    }
    
    func reloadInfoPlist() {
        infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
    }

    func loadName() {
        reloadInfoPlist()
        guard let infoDict else {
            return
        }
        name = infoDict["name"] as? String ?? "ERROR"
        isolateAppGroup = infoDict["isolateAppGroup"] as? Bool ?? false
        spoofIdentifierForVendor = infoDict["spoofIdentifierForVendor"] as? Bool ?? false
        spoofedIdentifier = infoDict["spoofedIdentifierForVendor"] as? String
    }
    
    static func == (lhs: LCContainer, rhs: LCContainer) -> Bool {
        return lhs === rhs
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}


/// V94: 多开真隔离。钥匙串组以前只在同一个应用条目内
/// 分配，同一个软件单独装多份（多开）时各份互不知道，
/// 会撞到同一组共用钥匙串，登录就串了。分配和修复都
/// 按 Bundle ID 全局扫描所有容器，保证同软件每份容器
/// 一组、互不共用。
enum LCKeychainGroupAllocator {
    struct Entry {
        let folder: String
        let appID: String
        let group: Int
    }

    static func scan() -> [Entry] {
        var out: [Entry] = []
        for base in [LCPath.dataPath, LCPath.lcGroupDataPath] {
            guard let subs = try? FileManager.default
                .contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            else { continue }
            for sub in subs {
                let plist = sub.appendingPathComponent("LCContainerInfo.plist")
                guard let dict = NSDictionary(contentsOf: plist) as? [String: Any],
                      let appID = dict["appIdentifier"] as? String
                else { continue }
                out.append(Entry(folder: sub.lastPathComponent,
                                 appID: appID,
                                 group: dict["keychainGroupId"] as? Int ?? -1))
            }
        }
        return out
    }

    /// 同 Bundle ID 全局没被占用的组；占满返回 nil。
    static func freeGroup(bundleID: String, excludingFolder: String? = nil) -> Int? {
        let used = Set(scan()
            .filter { $0.appID == bundleID && $0.folder != excludingFolder }
            .map { $0.group })
        return (0..<SharedModel.keychainAccessGroupCount)
            .first { !used.contains($0) }
    }

    /// V99: 同 Bundle ID 已装副本数（按 Applications
    /// 文件夹名）。只数容器会漏检：分身装了还没打开
    /// 过就没有容器 plist，先打开的那份检测不到
    /// 兄弟、isolateAppGroup 不开，App Group 落
    /// 共用路径。安装命名是 <bundleID>.app 或
    /// <bundleID>_<时间戳>.app。
    static func installedCopies(bundleID: String) -> Int {
        var count = 0
        for base in [LCPath.bundlePath, LCPath.lcGroupBundlePath] {
            guard let subs = try? FileManager.default
                .contentsOfDirectory(atPath: base.path)
            else { continue }
            for name in subs where name.hasSuffix(".app") {
                let stem = String(name.dropLast(4))
                if stem == bundleID || stem.hasPrefix(bundleID + "_") {
                    count += 1
                }
            }
        }
        return count
    }

    /// 容器组缺失（-1）或与同软件其它容器撞组时，换一个
    /// 全局空组并写回。撞组时先启动的那份换组（旧共用
    /// 登录留在另一份），之后每份各登各的、真隔离。
    static func ensureUnique(container: LCContainer, bundleID: String,
                             siblingContainers: Int = 0) {
        let entries = scan()
        let current = container.keychainGroupId
        let siblings = entries.filter {
            $0.appID == bundleID && $0.folder != container.folderName
        }
        let clash = siblings.contains { $0.group == current }
        // V98: 多开串号不只钥匙串组。App Group 文件容器
        // 默认所有多开共用同一路径（Data/AppGroup/<组名>），
        // 登录态存 App Group 的软件（Muse 分身）组分开
        // 也还是同一份内容。同软件有多份容器时强制
        // isolateAppGroup，App Group 落到本容器目录；
        // 客人侧见此标志同时给钥匙串条目加容器命名空间，
        // 双保险。单份软件不受影响。
        // V100: 同一个应用条目挂多个容器（容器多开）
        // 也算多开。以前只数兄弟容器 plist 和已装
        // 副本，单条目多容器时兄弟 plist 的
        // appIdentifier 缺失/未写就会漏检，
        // isolateAppGroup 不开、App Group 共用串号。
        let multiClone = !siblings.isEmpty
            || installedCopies(bundleID: bundleID) > 1
            || siblingContainers > 0
        let forceIsolate = multiClone && !container.isolateAppGroup
        // V99: 多开同时强制 IDFV 伪装（每容器一个
        // 稳定 UUID），不让分身在服务器/设备绑定
        // 层面看起来是同一台设备同一份应用。
        let forceSpoof = multiClone && !container.spoofIdentifierForVendor
        if current >= 0 && !clash && !forceIsolate && !forceSpoof { return }
        var group = current
        if current < 0 || clash {
            guard let free = freeGroup(bundleID: bundleID,
                                       excludingFolder: container.folderName)
            else { return }
            group = free
        }
        if forceIsolate {
            container.isolateAppGroup = true
        }
        if forceSpoof {
            container.spoofIdentifierForVendor = true
        }
        container.makeLCContainerInfoPlist(appIdentifier: bundleID,
                                           keychainGroupId: group)
    }
}

extension LCAppInfo {
    var containers : [LCContainer] {
        get {
            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            
            var upgrade = false
            // upgrade
            if let oldDataUUID = dataUUID, containerInfo == nil {
                containerInfo = [[
                    "folderName": oldDataUUID,
                    "name": oldDataUUID
                ]]
                upgrade = true
            }
            let dictArr = containerInfo as? [[String : Any]] ?? []
            return dictArr.map{ dict in
                let ans = LCContainer(infoDict: dict, isShared: isShared)
                if upgrade {
                    ans.makeLCContainerInfoPlist(appIdentifier: bundleIdentifier()!, keychainGroupId: LCKeychainGroupAllocator.freeGroup(bundleID: bundleIdentifier()!, excludingFolder: ans.folderName) ?? 0)
                }
                return ans
            }
        }
        set {
            containerInfo = newValue.map { container in
                return container.toDict()
            }
        }
    }

}
