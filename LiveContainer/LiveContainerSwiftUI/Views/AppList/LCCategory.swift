//
//  LCCategory.swift
//  LiveContainerSwiftUI
//
//  V31: restored from 三合一缝合怪 V19 (LCContainerHome) — editable
//  container grouping: category chips + management sheet, same
//  persistence keys (LCCategories / LCAppCategories) as V19.
//

import SwiftUI
import UIKit

// MARK: - Categories

final class LCCategoryManager: ObservableObject {
    static let shared = LCCategoryManager()

    static let presetCategories = ["社交", "游戏", "工具", "影音", "常用"]

    /// Custom v11: ALL categories (presets included) are deletable and
    /// renameable. The full ordered list persists under LCCategories;
    /// first run seeds presets + any v10 custom categories, assignments
    /// carry over untouched.
    @Published var categories: [String] {
        didSet {
            LCUtils.appGroupUserDefault.set(categories, forKey: "LCCategories")
        }
    }
    /// uniqueId (bundleId:relativeBundlePath) -> category name
    @Published var assignments: [String: String] {
        didSet {
            LCUtils.appGroupUserDefault.set(assignments, forKey: "LCAppCategories")
        }
    }

    private init() {
        if let stored = LCUtils.appGroupUserDefault.array(forKey: "LCCategories") as? [String] {
            categories = stored
        } else {
            let legacyCustom = LCUtils.appGroupUserDefault.array(forKey: "LCCustomCategories") as? [String] ?? []
            categories = Self.presetCategories + legacyCustom.filter { !Self.presetCategories.contains($0) }
        }
        assignments = LCUtils.appGroupUserDefault.dictionary(forKey: "LCAppCategories") as? [String: String] ?? [:]
    }

    var allCategories: [String] { categories }

    /// V43: 容器页当前选中分组收进 manager，改名/删除时在这里
    /// 同步（改名跟随新名、删除回全部），容器页不再各存一份
    /// 选中态导致改名后选中失效、删除后残留选中。
    @Published var selectedCategory: String? = nil

    static func uniqueId(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        return "\(bundleId):\(relativePath)"
    }

    func category(for app: LCAppModel) -> String? {
        guard let id = Self.uniqueId(for: app) else { return nil }
        return assignments[id]
    }

    func setCategory(_ category: String?, for app: LCAppModel) {
        guard let id = Self.uniqueId(for: app) else { return }
        if let category {
            assignments[id] = category
        } else {
            assignments.removeValue(forKey: id)
        }
    }

    func addCategory(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !categories.contains(trimmed) else { return }
        categories.append(trimmed)
    }

    /// Deleting a category never deletes apps; they fall back to
    /// uncategorized （全部）.
    func removeCategory(_ name: String) {
        categories.removeAll { $0 == name }
        assignments = assignments.filter { $0.value != name }
        if selectedCategory == name {
            selectedCategory = nil
        }
    }

    func renameCategory(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName, !categories.contains(trimmed),
              let index = categories.firstIndex(of: oldName) else { return }
        categories[index] = trimmed
        assignments = assignments.mapValues { $0 == oldName ? trimmed : $0 }
        if selectedCategory == oldName {
            selectedCategory = trimmed
        }
    }
}

// MARK: - Category chip

struct LCCategoryChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(selected
                        ? Color(uiColor: UIColor.label)
                        : Color(uiColor: UIColor.secondarySystemBackground))
                )
                .foregroundColor(selected
                    ? Color(uiColor: UIColor.systemBackground)
                    : Color(uiColor: UIColor.label))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Category management sheet

struct LCCategoryManageView: View {
    @ObservedObject private var manager = LCCategoryManager.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @State private var newCategoryName = ""
    @State private var renameTarget: String? = nil
    @State private var renameText = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(manager.allCategories, id: \.self) { category in
                        HStack {
                            Text(category)
                            Spacer()
                            Button {
                                renameTarget = category
                                renameText = category
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .buttonStyle(.plain)
                            Button(role: .destructive) {
                                manager.removeCategory(category)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        TextField("新分类名称".loc, text: $newCategoryName)
                        Button("添加".loc) {
                            manager.addCategory(newCategoryName)
                            newCategoryName = ""
                        }
                        .disabled(newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("沙盒分类".loc)
                }

                Section {
                    // V43: 解锁后隐藏应用一并归类，未解锁不露出。
                    ForEach(sharedModel.isHiddenAppUnlocked
                            ? sharedModel.apps + sharedModel.hiddenApps
                            : sharedModel.apps, id: \.self) { app in
                        HStack {
                            Text(app.displayName)
                                .lineLimit(1)
                            Spacer()
                            Menu {
                                Button("未分类".loc) {
                                    manager.setCategory(nil, for: app)
                                }
                                ForEach(manager.allCategories, id: \.self) { category in
                                    Button {
                                        manager.setCategory(category, for: app)
                                    } label: {
                                        if manager.category(for: app) == category {
                                            Label(category, systemImage: "checkmark")
                                        } else {
                                            Text(category)
                                        }
                                    }
                                }
                            } label: {
                                Text(manager.category(for: app) ?? "未分类".loc)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("应用归类".loc)
                }
            }
            .alert("重命名分类".loc, isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("新分类名称".loc, text: $renameText)
                Button("lc.common.cancel".loc, role: .cancel) { renameTarget = nil }
                Button("保存".loc) {
                    if let target = renameTarget {
                        manager.renameCategory(target, to: renameText)
                    }
                    renameTarget = nil
                }
            }
            .navigationTitle("分类管理".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

