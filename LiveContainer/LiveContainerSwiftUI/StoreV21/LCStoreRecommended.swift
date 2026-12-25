//
//  LCStoreRecommended.swift
//  LiveContainer V21 — 热门推荐源（静态清单）
//
//  规矩：只展示、点一下才添加，绝不预订阅、不预拉取。
//  清单只收开发者自营源，不收聚合/改包源。URL 于 2026-12-25 经公开文档核对，
//  合并前主号再点一遍确认可达（本批未在真机/模拟器里实际拉取验证）。
//  想加推荐源只改这个数组；已添加的会在 UI 上显示「已添加」并禁用按钮。
//

import Foundation

enum LCStoreRecommended {
    static let all: [LCStoreRecommendedSource] = [
        LCStoreRecommendedSource(
            name: "AltStore 官方源",
            detail: "AltStore / Delta / Clip，开发者自营",
            kind: .altStore,
            locator: "https://apps.altstore.io",
            suggestedRemark: "AltStore 官方"
        ),
        LCStoreRecommendedSource(
            name: "UTM",
            detail: "虚拟机（UTM / UTM SE），开发者自营",
            kind: .altStore,
            locator: "https://alt.getutm.app",
            suggestedRemark: "UTM 官方"
        ),
        LCStoreRecommendedSource(
            name: "Aidoku",
            detail: "漫画阅读器，开发者自营",
            kind: .altStore,
            locator: "https://raw.githubusercontent.com/Aidoku/Aidoku/altstore/apps.json",
            suggestedRemark: "Aidoku 官方"
        ),
        // LiveContainer 官方源：apps.json 的确切 raw 路径（仓库根目录 vs .github/）
        // 本批没核实到可直接写死的程度，先不放，避免给用户一个 404 的推荐。
        // 主号在 3.8.16 代码树里确认 update_json.py 写的路径后再补一行即可。
    ]
}
