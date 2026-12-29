//
//  LCMultitaskSettingView.swift
//  LiveContainer
//
//  Created by s s on 2026/3/21.
//

import SwiftUI

struct LCMultitaskSettingView: View {
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    // V21: default on; keep in sync with MultitaskManager.registerV21Defaults()
    @AppStorage("LCLaunchInMultitaskMode") var launchInMultitaskMode = true
    @AppStorage("LCLaunchMultitaskMaximized") var launchMultitaskMaximized = false
    @AppStorage("LCMultitaskBottomWindowBar", store: LCUtils.appGroupUserDefault) var bottomWindowBar = false
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = false
    @AppStorage("LCRestartTerminatedApp", store: LCUtils.appGroupUserDefault) var restartTerminatedApp = false
    @AppStorage("LCMaxOneAppOnStage", store: LCUtils.appGroupUserDefault) var onlyOneAppOnStage = false
    // V79: 快捷栏宽度/隐藏折叠 Dock 已删（LCSwitcher 边缘手势接管），换手势设置
    @AppStorage("LCFHGEdgeGestureLeft", store: LCUtils.appGroupUserDefault) var edgeGestureLeft: Bool = true
    @AppStorage("LCFHGEdgeGestureRight", store: LCUtils.appGroupUserDefault) var edgeGestureRight: Bool = true
    @AppStorage("LCFHGEdgeGestureDistance", store: LCUtils.appGroupUserDefault) var edgeGestureDistance: Double = 28
    @AppStorage("LCRedirectURLToHost", store: LCUtils.appGroupUserDefault) var redirectURLToHost = false
    // V31: 三合一「后台与显示」保活恢复
    @ObservedObject private var keepAlive = LCBackgroundKeepAliveManager.shared
    
    var body: some View {
        List {
            Section {
                if(UIApplication.shared.supportsMultipleScenes) {
                    Picker(selection: $multitaskMode) {
                        Text("lc.settings.multitaskMode.virtualWindow".loc).tag(MultitaskMode.virtualWindow)
                        Text("lc.settings.multitaskMode.nativeWindow".loc).tag(MultitaskMode.nativeWindow)
                    } label: {
                        Text("lc.settings.multitaskMode".loc)
                    }
                }
                Toggle(isOn: $launchInMultitaskMode) {
                    Text("lc.settings.autoLaunchInMultitaskMode".loc)
                }
                
                if multitaskMode == .virtualWindow {
                    Toggle(isOn: $launchMultitaskMaximized) {
                        Text("lc.settings.launchMultitaskMaximized".loc)
                    }
                    if launchMultitaskMaximized {
                        Toggle(isOn: $onlyOneAppOnStage) {
                            Text("lc.settings.onlyOneAppOnStage".loc)
                        }
                    }
                    // V23: no auto-PiP option — PiP is manual-only
                    // from the title-bar button, one control only.
                    Toggle(isOn: $skipTerminatedScreen) {
                        Text("lc.settings.skipTerminatedScreen".loc)
                    }
                    if skipTerminatedScreen {
                        Toggle(isOn: $restartTerminatedApp) {
                            Text("lc.settings.restartTerminatedApp".loc)
                        }
                    }
                    Toggle(isOn: $bottomWindowBar) {
                        Text("lc.settings.bottomWindowBar".loc)
                    }
                    Toggle(isOn: $redirectURLToHost) {
                        Text("lc.settings.redirectURLToHost".loc)
                    }

                }
            }
            
            Section {
                Toggle(isOn: Binding(
                    get: { keepAlive.isEnabled },
                    set: { keepAlive.setEnabled($0) }
                )) {
                    Text("后台保活")
                }
                if keepAlive.isEnabled {
                    Picker(selection: Binding(
                        get: { keepAlive.autoOffMinutes },
                        set: { keepAlive.setAutoOffMinutes($0) }
                    )) {
                        Text("永不自动关闭").tag(0)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                    } label: {
                        Text("保活定时关闭")
                    }
                    HStack {
                        Text("保活状态")
                        Spacer()
                        Text(keepAlive.isActive ? "运行中" : "未运行")
                            .foregroundStyle(keepAlive.isActive ? .green : .secondary)
                    }
                }
            } header: {
                Text("后台与显示")
            } footer: {
                Text("宿主静音音频保活，切后台/锁屏客人更不易被杀。")
            }

            Section {
                Toggle(isOn: $edgeGestureLeft) {
                    Text("左边缘手势唤出")
                }
                Toggle(isOn: $edgeGestureRight) {
                    Text("右边缘手势唤出")
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("触发距离")
                            .foregroundColor(.primary)
                        Spacer()
                        Text("\(Int(edgeGestureDistance))px")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                    Slider(value: $edgeGestureDistance, in: 16...60, step: 2) {
                        Text("触发距离")
                    }
                    .tint(.accentColor)
                }
                .padding(.vertical, 4)
            } header: {
                Text("多任务手势")
            } footer: {
                Text("从屏幕左/右边缘向内滑唤出多任务抽屉，无悬浮按钮。")
            }
        }
        .navigationTitle("多任务与小窗")
        .navigationBarTitleDisplayMode(.inline)
    }
}
