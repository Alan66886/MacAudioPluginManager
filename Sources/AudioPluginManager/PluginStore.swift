import Combine
import Foundation

private struct TrashOutcome {
    let succeeded: [String]
    let failures: [TrashFailure]
}

@MainActor
final class PluginStore: ObservableObject {
    @Published private(set) var plugins: [Plugin] = []
    @Published var searchText = ""
    @Published var vendorFilter = ""
    @Published var selectedIDs = Set<String>()
    @Published var isScanning = false
    @Published var isCalculatingSizes = false
    @Published var isTrashing = false
    @Published var statusText = ""
    @Published var scanWarnings: [String] = []
    @Published var showTrashConfirmation = false
    @Published var removalAlert: RemovalAlert?

    private var scanTask: Task<Void, Never>?
    private var sizeTask: Task<Void, Never>?
    private var generation = UUID()
    private var didStart = false

    var rows: [PluginRow] {
        PluginRow.makeRows(from: plugins)
    }

    var vendors: [VendorCount] {
        Dictionary(grouping: rows, by: \.vendor)
            .map { VendorCount(name: $0.key, count: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.name == "未知" { return false }
                if rhs.name == "未知" { return true }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    var filteredRows: [PluginRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        return rows.filter { row in
            if !vendorFilter.isEmpty, row.vendor != vendorFilter {
                return false
            }
            guard !query.isEmpty else { return true }

            if row.name.localizedCaseInsensitiveContains(query)
                || row.vendor.localizedCaseInsensitiveContains(query) {
                return true
            }

            return row.entries.contains {
                $0.path.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var selectedEntries: [Plugin] {
        plugins.filter { selectedIDs.contains($0.id) }
    }

    var trashConfirmationMessage: String {
        let selectedRows = rows.compactMap { row -> (PluginRow, [Plugin])? in
            let entries = row.entries.filter { selectedIDs.contains($0.id) }
            return entries.isEmpty ? nil : (row, entries)
        }

        guard !selectedRows.isEmpty else { return "" }

        let formatCount = selectedRows.reduce(0) { $0 + $1.1.count }
        let lines = selectedRows.prefix(8).map { row, entries in
            "• \(row.name)：\(entries.map { $0.format.rawValue }.joined(separator: " / "))"
        }
        let more = selectedRows.count > 8 ? "\n… 等 \(selectedRows.count) 个插件" : ""

        let needsAdmin = selectedRows
            .flatMap { $0.1 }
            .contains { RemovalPathPolicy.requiresAdmin(path: $0.path) }
        let adminNote = needsAdmin
            ? "\n\n移动 /Library 下的插件会请求一次管理员授权。"
            : ""

        return """
        将 \(formatCount) 个格式（\(selectedRows.count) 个插件）移到废纸篓。

        \(lines.joined(separator: "\n"))\(more)\(adminNote)

        可以从废纸篓还原。
        """
    }

    func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        scan()
    }

    func scan() {
        scanTask?.cancel()
        sizeTask?.cancel()

        let newGeneration = UUID()
        generation = newGeneration

        isScanning = true
        isCalculatingSizes = false
        isTrashing = false
        statusText = "正在扫描…"
        scanWarnings = []
        plugins = []
        selectedIDs = []
        vendorFilter = ""
        showTrashConfirmation = false

        scanTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                PluginScanner.scan()
            }.value

            guard !Task.isCancelled,
                  let self,
                  self.generation == newGeneration else {
                return
            }

            self.plugins = result.plugins
            self.isScanning = false
            let rowCount = PluginRow.makeRows(from: result.plugins).count
            self.statusText = "共 \(rowCount) 个插件 · \(result.plugins.count) 个格式"

            if !result.warnings.isEmpty {
                self.scanWarnings = result.warnings
                self.statusText += " · \(result.warnings.count) 个目录读取失败"
            }

            self.computeSizes(for: result.plugins, generation: newGeneration)
        }
    }

    func toggleRow(_ row: PluginRow) {
        PluginSelection.toggle(row: row, selectedIDs: &selectedIDs)
    }

    private func computeSizes(for plugins: [Plugin], generation: UUID) {
        isCalculatingSizes = true

        sizeTask = Task { [weak self] in
            let sizes: [String: Int64] = await Task.detached(priority: .utility) { () -> [String: Int64] in
                var result: [String: Int64] = [:]
                for plugin in plugins {
                    if Task.isCancelled {
                        return [:]
                    }
                    result[plugin.id] = PluginScanner.size(of: URL(fileURLWithPath: plugin.path))
                }
                return result
            }.value

            guard let self,
                  !Task.isCancelled,
                  self.generation == generation else {
                return
            }

            var updatedPlugins = self.plugins
            for index in updatedPlugins.indices {
                if let size = sizes[updatedPlugins[index].id] {
                    updatedPlugins[index].size = size
                }
            }

            self.plugins = updatedPlugins
            self.isCalculatingSizes = false
        }
    }

    func trashSelected() {
        let targets = selectedEntries
        guard !targets.isEmpty, !isTrashing else { return }

        isTrashing = true
        statusText = "检查宿主软件…"
        let currentGeneration = generation

        Task {
            let runningHosts = HostAppDetector.runningHosts()
            guard self.generation == currentGeneration else { return }

            if !runningHosts.isEmpty {
                self.isTrashing = false
                self.statusText = "未移动：请先退出宿主软件"
                let list = runningHosts.map { "• \($0)" }.joined(separator: "\n")
                self.removalAlert = RemovalAlert(
                    title: "请先退出宿主软件",
                    message: """
                    检测到以下宿主/DAW 正在运行：

                    \(list)

                    请完全退出后再试。
                    """
                )
                return
            }

            let requiresAdmin = targets.contains {
                RemovalPathPolicy.requiresAdmin(path: $0.path)
            }

            if requiresAdmin {
                await self.removeWithAdmin(targets: targets, generation: currentGeneration)
            } else {
                await self.removeDirectly(targets: targets, generation: currentGeneration)
            }
        }
    }

    private func removeDirectly(targets: [Plugin], generation: UUID) async {
        statusText = "正在移到废纸篓…"

        let outcome = await Task.detached(priority: .userInitiated) {
            var succeeded: [String] = []
            var failures: [TrashFailure] = []

            for plugin in targets {
                let url = URL(fileURLWithPath: plugin.path)
                var resultingURL: NSURL?

                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
                    succeeded.append(plugin.id)
                } catch {
                    let nsError = error as NSError
                    failures.append(
                        TrashFailure(
                            name: "\(plugin.name) · \(plugin.format.rawValue)",
                            path: plugin.path,
                            reason: error.localizedDescription,
                            code: "\(nsError.domain) \(nsError.code)"
                        )
                    )
                }
            }

            return TrashOutcome(succeeded: succeeded, failures: failures)
        }.value

        guard self.generation == generation else { return }

        isTrashing = false
        removeSucceeded(outcome.succeeded)

        if outcome.failures.isEmpty {
            statusText = "已把 \(outcome.succeeded.count) 个格式移到废纸篓，可从废纸篓还原。"
            removalAlert = nil
        } else {
            statusText = outcome.succeeded.isEmpty
                ? "未能移动：\(outcome.failures.count) 个格式"
                : "已移动 \(outcome.succeeded.count) 个格式，另有 \(outcome.failures.count) 个失败。"
            removalAlert = RemovalAlert(
                title: outcome.succeeded.isEmpty ? "无法移动插件" : "部分插件未能移动",
                message: failureMessage(outcome.failures)
            )
        }
    }

    private func removeWithAdmin(targets: [Plugin], generation: UUID) async {
        statusText = "等待管理员授权…"

        let result = await Task.detached(priority: .userInitiated) {
            PrivilegedRemovalService.perform(targets: targets)
        }.value

        guard self.generation == generation else { return }

        if result.cancelled {
            isTrashing = false
            statusText = "已取消，没有移动任何插件"
            removalAlert = RemovalAlert(
                title: "已取消管理员授权",
                message: "没有移动任何插件。"
            )
            return
        }

        if let fatalMessage = result.fatalMessage {
            isTrashing = false
            statusText = "未移动插件"
            var message = fatalMessage
            if let batchDirectory = result.batchDirectory {
                message += "\n\n中转目录：\(batchDirectory.path)"
            }
            removalAlert = RemovalAlert(title: "无法移动插件", message: message)
            return
        }

        var failures = result.failures
        let movedIDs = Set(result.moved.keys)

        if !result.moved.isEmpty {
            statusText = "正在放入废纸篓…"
            let targetByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })

            let trashFailures = await Task.detached(priority: .userInitiated) {
                var failures: [TrashFailure] = []

                for (pluginID, destinationURL) in result.moved {
                    do {
                        try FileManager.default.trashItem(
                            at: destinationURL,
                            resultingItemURL: nil
                        )
                    } catch {
                        let nsError = error as NSError
                        let plugin = targetByID[pluginID]
                        failures.append(
                            TrashFailure(
                                name: plugin.map { "\($0.name) · \($0.format.rawValue)" } ?? pluginID,
                                path: destinationURL.path,
                                reason: "已从原目录移出，但未能放入废纸篓：\(error.localizedDescription)",
                                code: "\(nsError.domain) \(nsError.code)"
                            )
                        )
                    }
                }

                return failures
            }.value

            failures.append(contentsOf: trashFailures)

            if let batchDirectory = result.batchDirectory {
                removeIfEmptyDirectory(batchDirectory)
            }
        } else if let batchDirectory = result.batchDirectory {
            removeIfEmptyDirectory(batchDirectory)
        }

        isTrashing = false
        removeSucceeded(Array(movedIDs))

        if failures.isEmpty {
            statusText = "已把 \(movedIDs.count) 个格式移到废纸篓，可从废纸篓还原。"
            removalAlert = nil
        } else {
            statusText = movedIDs.isEmpty
                ? "未能移动：\(failures.count) 个格式"
                : "已移出 \(movedIDs.count) 个格式，另有 \(failures.count) 个失败。"
            var message = failureMessage(failures)
            if let batchDirectory = result.batchDirectory,
               FileManager.default.fileExists(atPath: batchDirectory.path) {
                message += "\n\n中转目录：\(batchDirectory.path)"
            }
            removalAlert = RemovalAlert(
                title: movedIDs.isEmpty ? "无法移动插件" : "部分插件未能移动",
                message: message
            )
        }
    }

    private func removeSucceeded(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let removedIDs = Set(ids)
        plugins.removeAll { removedIDs.contains($0.id) }
        selectedIDs.subtract(removedIDs)

        if !vendorFilter.isEmpty,
           !vendors.contains(where: { $0.name == vendorFilter }) {
            vendorFilter = ""
        }
    }

    private func failureMessage(_ failures: [TrashFailure]) -> String {
        failures.map(\.summary).joined(separator: "\n\n")
    }

    private func removeIfEmptyDirectory(_ directory: URL) {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              contents.isEmpty else {
            return
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
