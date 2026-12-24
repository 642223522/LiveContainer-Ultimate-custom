//
//  HostAnisette.swift
//  LiveContainerSwiftUI / HostSign
//
//  Remote V3 Anisette node picker + auto-switch.
//
//  Node order is the seeded preference order (jkcoxson,
//  anisette.lillq.me, new.ani.sidestore.io, ani3.stikstore.app),
//  current selection first. Fetch tries the current node, and on
//  failure probes + fails over to the next live node, persisting
//  the winner as the new selection -- the automated version of
//  the manual 2026-12-19/21 node dance. Each node has its own
//  (identifier, adi.pb) pair in Keychain (see HostSignKeychain);
//  a fresh node provisions via SideSign's V3 websocket flow and
//  the returned adi.pb is stored for that node only.
//
//  A new AnisetteDataManager is created per fetch: the manager
//  caches remote headers, and a cached one-time-password reused
//  across portal calls is exactly the kind of stale-identity
//  failure that presents as a 503. Fresh manager, fresh OTP.
//

import Foundation
import SideSign

final class HostAnisette {
    static let selectionDefaultsKey = "hostSign.anisetteURL"
    static let customNodesDefaultsKey = "hostSign.customAnisetteNodes"

    private let defaults: UserDefaults
    private let baseDirectory: URL

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Provisioning scratch (SideSign creates provisioning/
        // under here). Documents so it survives with the app's
        // other signing state; contains no secrets -- adi.pb
        // itself is Keychain-only.
        self.baseDirectory = LCPath.docPath
            .appendingPathComponent("HostSign", isDirectory: true)
            .appendingPathComponent("Anisette", isDirectory: true)
    }

    // MARK: Node list / selection

    var customNodes: [HostAnisetteNode] {
        guard let data = defaults.data(forKey: Self.customNodesDefaultsKey),
              let nodes = try? JSONDecoder().decode([HostAnisetteNode].self, from: data) else {
            return []
        }
        return nodes
    }

    /// Seeded + custom, deduped by address, selection first.
    var nodes: [HostAnisetteNode] {
        var merged: [HostAnisetteNode] = []
        var seen = Set<String>()
        for node in HostAnisetteNode.seeded + customNodes {
            if seen.insert(node.address).inserted { merged.append(node) }
        }
        let current = currentAddress
        if let index = merged.firstIndex(where: { $0.address == current }), index > 0 {
            let selected = merged.remove(at: index)
            merged.insert(selected, at: 0)
        } else if !seen.contains(current) {
            merged.insert(HostAnisetteNode(name: URL(string: current)?.host ?? current,
                                           address: current), at: 0)
        }
        return merged
    }

    var currentAddress: String {
        if let stored = defaults.string(forKey: Self.selectionDefaultsKey), !stored.isEmpty {
            return stored
        }
        return HostAnisetteNode.seeded[0].address
    }

    /// Set + persist the selection; returns the effective value
    /// (mirrors the old guest setAnisetteURL readback contract).
    @discardableResult
    func setCurrentAddress(_ address: String) throws -> String {
        var normalized = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.contains("://") { normalized = "https://" + normalized }
        while normalized.hasSuffix("/") { normalized.removeLast() }
        guard let url = URL(string: normalized), url.host != nil, url.scheme == "https" else {
            throw HostSignError.invalidAnisetteURL(address)
        }
        defaults.set(normalized, forKey: Self.selectionDefaultsKey)
        return normalized
    }

    func addCustomNode(name: String, address: String) throws {
        let effective = try setCurrentAddress(address) // validates + normalizes
        var custom = customNodes.filter { $0.address != effective }
        custom.append(HostAnisetteNode(
            name: name.trimmingCharacters(in: .whitespaces).isEmpty
                ? (URL(string: effective)?.host ?? effective) : name,
            address: effective))
        if let data = try? JSONEncoder().encode(custom) {
            defaults.set(data, forKey: Self.customNodesDefaultsKey)
        }
    }

    // MARK: Health probe

    /// GET /v3/client_info, alive = HTTP < 400 (same probe the
    /// host UI already uses for its node list).
    func probe(_ node: HostAnisetteNode) async -> HostAnisetteHealth {
        guard let base = node.url else {
            return HostAnisetteHealth(alive: false, latencyMs: nil, detail: "地址无效")
        }
        var request = URLRequest(url: base.appendingPathComponent("v3").appendingPathComponent("client_info"))
        request.timeoutInterval = 6
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let start = Date()
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if let http = response as? HTTPURLResponse {
                return HostAnisetteHealth(alive: http.statusCode < 400, latencyMs: ms,
                                          detail: http.statusCode < 400 ? "通" : "HTTP \(http.statusCode)")
            }
            return HostAnisetteHealth(alive: true, latencyMs: ms, detail: "通")
        } catch {
            return HostAnisetteHealth(alive: false, latencyMs: nil, detail: "连不上")
        }
    }

    func probeAll() async -> [String: HostAnisetteHealth] {
        let targets = nodes
        return await withTaskGroup(of: (String, HostAnisetteHealth).self) { group in
            for node in targets {
                group.addTask { (node.address, await self.probe(node)) }
            }
            var result: [String: HostAnisetteHealth] = [:]
            for await (address, health) in group {
                result[address] = health
            }
            return result
        }
    }

    // MARK: Fetch with auto-switch

    /// Fresh Anisette data from the current node, failing over
    /// across the node list. On success the winning node becomes
    /// the persisted selection and its adi.pb (if newly
    /// provisioned) is stored under that node.
    func fetch(progress: @escaping (String) -> Void = { _ in }) async throws -> SideSign.AnisetteData {
        var lastError: Error?
        for node in nodes {
            do {
                let data = try await fetch(from: node)
                if node.address != currentAddress {
                    progress("宿主：Anisette 已自动切换到 \(node.name)")
                    defaults.set(node.address, forKey: Self.selectionDefaultsKey)
                }
                return data
            } catch {
                lastError = error
                progress("宿主：节点 \(node.name) 失败（\(error.localizedDescription)），试下一个")
                continue
            }
        }
        throw HostSignError.anisetteUnavailable(
            lastError?.localizedDescription ?? "所有节点都连不上")
    }

    private func fetch(from node: HostAnisetteNode) async throws -> SideSign.AnisetteData {
        guard let url = node.url else {
            throw HostSignError.invalidAnisetteURL(node.address)
        }
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let manager = SideSign.AnisetteDataManager(mode: .remote(server: url),
                                                   baseDirectory: baseDirectory)
        let identifier = HostSignKeychain.anisetteIdentifier(nodeAddress: node.address)
        let existingAdiPb = HostSignKeychain.adiPb(nodeAddress: node.address)
        do {
            let result = try await manager.fetchAnisetteData(
                mode: .remote(server: url),
                identifier: identifier,
                existingAdiBlob: existingAdiPb)
            if let newBlob = result.newAdiBlob {
                HostSignKeychain.saveAdiPb(newBlob, nodeAddress: node.address)
            }
            return result.data
        } catch {
            // A stored adi.pb the node rejects (GetHeadersError:
            // blob provisioned elsewhere, node reset its state,
            // identity too old) is recoverable exactly once by
            // re-provisioning with a fresh identifier. Do that
            // here rather than surfacing a dead node.
            let text = error.localizedDescription
            guard existingAdiPb != nil, HostSignError.isAnisetteFailure(text) else {
                throw error
            }
            HostSignKeychain.resetAdiPb(nodeAddress: node.address, signOut: false)
            let freshIdentifier = HostSignKeychain.anisetteIdentifier(nodeAddress: node.address)
            let retryManager = SideSign.AnisetteDataManager(mode: .remote(server: url),
                                                            baseDirectory: baseDirectory)
            let result = try await retryManager.fetchAnisetteData(
                mode: .remote(server: url),
                identifier: freshIdentifier,
                existingAdiBlob: nil)
            if let newBlob = result.newAdiBlob {
                HostSignKeychain.saveAdiPb(newBlob, nodeAddress: node.address)
            }
            return result.data
        }
    }
}
