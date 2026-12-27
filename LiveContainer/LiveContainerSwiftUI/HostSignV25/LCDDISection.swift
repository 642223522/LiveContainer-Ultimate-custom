// LCDDISection.swift — 缝合怪
// ⚡️页 DDI 区（原在 LCHostSignViews.swift，ID 登录整块删除后单独成文件）。

import SwiftUI

/// ⚡️页 DDI 区：拉取到本地开。合并时放启动器选择下方。
struct LCDDISection: View {
    @ObservedObject private var ddi = LCDDIManager.shared

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("JIT 开发者镜像 (DDI)")
                    Text("\(ddi.variant.displayName) · 拉取到本地")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(ddi.state.label)
                    .font(.footnote)
                    .foregroundStyle(ddi.state == .mounted ? .green : .secondary)
            }
            if ddi.isDownloaded {
                Text("本地缓存 \(ByteCountFormatter.string(fromByteCount: ddi.cachedBytes, countStyle: .file))")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("删除本地 DDI", role: .destructive) { ddi.deleteCache() }
            } else {
                Button("拉取 DDI 到本地") {
                    Task { await ddi.download() }
                }
            }
        } header: {
            Text("开发者镜像")
        } footer: {
            Text("拉取后存本机，只拉取不等于已挂载；挂载走上面远程 JIT 区的「挂载 DDI（经隧道）」。"
                + "删除本地 DDI 会同步清掉已挂载状态（隧道保持连接，下次带 JIT 启动重新挂）。")
        }
        .onAppear { ddi.refreshState() }
    }
}
