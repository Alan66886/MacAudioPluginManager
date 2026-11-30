import Foundation

struct RemovalAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct TrashFailure: Identifiable {
    let id = UUID()
    let name: String
    let path: String
    let reason: String
    let code: String

    var summary: String {
        let suffix = code.isEmpty ? "" : "（\(code)）"
        return """
        \(name)
        \(path)
        \(reason)\(suffix)
        """
    }
}

enum RemovalPathPolicy {
    private static let fileManager = FileManager.default

    static var homePath: String {
        fileManager.homeDirectoryForCurrentUser.standardizedFileURL.path
    }

    static var allowedPluginRoots: [String] {
        [
            "/Library/Audio/Plug-Ins/Components",
            "/Library/Audio/Plug-Ins/VST3",
            "/Library/Audio/Plug-Ins/VST",
            "/Library/Audio/Plug-Ins/CLAP",
            homePath + "/Library/Audio/Plug-Ins/Components",
            "/Library/Application Support/Avid/Audio/Plug-Ins"
        ]
    }

    static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static func isAllowedSourcePath(_ path: String) -> Bool {
        let normalized = normalizedPath(path)
        return allowedPluginRoots.contains { root in
            normalized == root || normalized.hasPrefix(root + "/")
        }
    }

    static func requiresAdmin(path: String) -> Bool {
        let normalized = normalizedPath(path)
        guard normalized.hasPrefix(homePath + "/") else {
            return true
        }

        let parent = URL(fileURLWithPath: normalized).deletingLastPathComponent().path
        return !fileManager.isWritableFile(atPath: parent)
    }
}

struct PrivilegedRemovalTarget {
    let pluginID: String
    let displayName: String
    let sourcePath: String
    let destinationURL: URL
}

struct PrivilegedRemovalResult {
    let moved: [String: URL]
    let failures: [TrashFailure]
    let batchDirectory: URL?
    let cancelled: Bool
    let fatalMessage: String?
}

enum PrivilegedRemovalService {
    private enum AdminScriptError: Error {
        case cancelled
        case failed(String)
    }

    static func perform(targets: [Plugin]) -> PrivilegedRemovalResult {
        let fileManager = FileManager.default
        guard !targets.isEmpty else {
            return PrivilegedRemovalResult(
                moved: [:],
                failures: [],
                batchDirectory: nil,
                cancelled: false,
                fatalMessage: nil
            )
        }

        let batchDirectory: URL
        do {
            batchDirectory = try createBatchDirectory()
        } catch {
            return PrivilegedRemovalResult(
                moved: [:],
                failures: [],
                batchDirectory: nil,
                cancelled: false,
                fatalMessage: "无法创建中转目录：\(error.localizedDescription)"
            )
        }

        var failures: [TrashFailure] = []
        var privilegedTargets: [PrivilegedRemovalTarget] = []
        var usedNames = Set<String>()

        for plugin in targets {
            guard RemovalPathPolicy.isAllowedSourcePath(plugin.path) else {
                failures.append(
                    TrashFailure(
                        name: "\(plugin.name) · \(plugin.format.rawValue)",
                        path: plugin.path,
                        reason: "路径不在允许的插件目录内，已跳过",
                        code: ""
                    )
                )
                continue
            }

            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: plugin.path, isDirectory: &isDirectory) else {
                failures.append(
                    TrashFailure(
                        name: "\(plugin.name) · \(plugin.format.rawValue)",
                        path: plugin.path,
                        reason: "源文件不存在，可能已被其他程序移动",
                        code: ""
                    )
                )
                continue
            }

            let sourceURL = URL(fileURLWithPath: plugin.path)
            let baseName = sourceURL.lastPathComponent
            var destinationName = baseName
            var suffix = 2
            while usedNames.contains(destinationName)
                || fileManager.fileExists(atPath: batchDirectory.appendingPathComponent(destinationName).path) {
                destinationName = "\(baseName) (\(suffix))"
                suffix += 1
            }
            usedNames.insert(destinationName)

            privilegedTargets.append(
                PrivilegedRemovalTarget(
                    pluginID: plugin.id,
                    displayName: "\(plugin.name) · \(plugin.format.rawValue)",
                    sourcePath: plugin.path,
                    destinationURL: batchDirectory.appendingPathComponent(destinationName)
                )
            )
        }

        guard !privilegedTargets.isEmpty else {
            try? fileManager.removeItem(at: batchDirectory)
            return PrivilegedRemovalResult(
                moved: [:],
                failures: failures,
                batchDirectory: nil,
                cancelled: false,
                fatalMessage: nil
            )
        }

        let script = buildScript(targets: privilegedTargets)
        let output: String
        do {
            output = try runAdminScript(script)
        } catch AdminScriptError.cancelled {
            removeIfEmpty(batchDirectory)
            return PrivilegedRemovalResult(
                moved: [:],
                failures: failures,
                batchDirectory: nil,
                cancelled: true,
                fatalMessage: nil
            )
        } catch AdminScriptError.failed(let message) {
            removeIfEmpty(batchDirectory)
            return PrivilegedRemovalResult(
                moved: [:],
                failures: failures,
                batchDirectory: fileManager.fileExists(atPath: batchDirectory.path) ? batchDirectory : nil,
                cancelled: false,
                fatalMessage: message
            )
        } catch {
            removeIfEmpty(batchDirectory)
            return PrivilegedRemovalResult(
                moved: [:],
                failures: failures,
                batchDirectory: nil,
                cancelled: false,
                fatalMessage: "执行管理员脚本失败：\(error.localizedDescription)"
            )
        }

        let parsed = parseOutput(output, targets: privilegedTargets)
        failures.append(contentsOf: parsed.failures)

        if parsed.moved.isEmpty {
            removeIfEmpty(batchDirectory)
        }

        let batchStillExists = fileManager.fileExists(atPath: batchDirectory.path)

        return PrivilegedRemovalResult(
            moved: parsed.moved,
            failures: failures,
            batchDirectory: batchStillExists ? batchDirectory : nil,
            cancelled: false,
            fatalMessage: parsed.fatalMessage
        )
    }

    static func buildScript(targets: [PrivilegedRemovalTarget]) -> String {
        var lines = [
            "#!/bin/sh",
            "set -u",
            "TARGET_UID=\(getuid())",
            "TARGET_GID=\(getgid())",
            "b64() { printf '%s' \"$1\" | /usr/bin/base64 | /usr/bin/tr -d '\\n'; }"
        ]

        for target in targets {
            let source = shellQuote(target.sourcePath)
            let destination = shellQuote(target.destinationURL.path)

            lines.append("SRC=\(source)")
            lines.append("DST=\(destination)")
            lines.append("if ERR=$(/bin/mv -f \"$SRC\" \"$DST\" 2>&1); then")
            lines.append("  if ERR=$(/usr/sbin/chown -R -h \"$TARGET_UID:$TARGET_GID\" \"$DST\" 2>&1); then")
            lines.append("    printf 'OK\\t%s\\t%s\\n' \"$(b64 \"$SRC\")\" \"$(b64 \"$DST\")\"")
            lines.append("  else")
            lines.append("    ROLLBACK_ERR=$(/bin/mv -f \"$DST\" \"$SRC\" 2>&1)")
            lines.append("    if [ $? -eq 0 ]; then")
            lines.append("      printf 'ERR\\t%s\\t%s\\t%s\\n' \"$(b64 \"$SRC\")\" \"\" \"$(b64 \"chown failed: $ERR; rolled back\")\"")
            lines.append("    else")
            lines.append("      printf 'ERR\\t%s\\t%s\\t%s\\n' \"$(b64 \"$SRC\")\" \"$(b64 \"$DST\")\" \"$(b64 \"chown failed: $ERR; rollback failed: $ROLLBACK_ERR\")\"")
            lines.append("    fi")
            lines.append("  fi")
            lines.append("else")
            lines.append("  printf 'ERR\\t%s\\t%s\\t%s\\n' \"$(b64 \"$SRC\")\" \"\" \"$(b64 \"mv failed: $ERR\")\"")
            lines.append("fi")
        }

        lines.append("exit 0")
        return lines.joined(separator: "\n")
    }

    static func parseOutput(
        _ output: String,
        targets: [PrivilegedRemovalTarget]
    ) -> (moved: [String: URL], failures: [TrashFailure], fatalMessage: String?) {
        let targetBySource = Dictionary(uniqueKeysWithValues: targets.map { ($0.sourcePath, $0) })
        var moved: [String: URL] = [:]
        var failures: [TrashFailure] = []
        var seenSources = Set<String>()
        var fatalMessage: String?

        for line in output.components(separatedBy: .newlines) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            let fields = line
                .split(separator: "\t", omittingEmptySubsequences: false)
                .map(String.init)

            if fields.first == "FATAL" {
                fatalMessage = fields.count > 1 ? decodeBase64(fields[1]) : "管理员脚本执行失败"
                break
            }

            guard fields.count >= 3,
                  let sourceData = Data(base64Encoded: fields[1]),
                  let sourcePath = String(data: sourceData, encoding: .utf8),
                  let target = targetBySource[sourcePath] else {
                continue
            }

            seenSources.insert(sourcePath)

            switch fields[0] {
            case "OK":
                guard fields.count >= 3,
                      let destinationData = Data(base64Encoded: fields[2]),
                      let destinationPath = String(data: destinationData, encoding: .utf8) else {
                    failures.append(
                        TrashFailure(
                            name: target.displayName,
                            path: target.sourcePath,
                            reason: "管理员脚本返回了无效的移动结果",
                            code: ""
                        )
                    )
                    continue
                }
                moved[target.pluginID] = URL(fileURLWithPath: destinationPath)

            case "ERR":
                var message: String
                if fields.count > 3 {
                    message = decodeBase64(fields[3])
                } else {
                    message = "移动失败"
                }
                if fields.count > 2, !fields[2].isEmpty {
                    message += "\n中转位置：\(decodeBase64(fields[2]))"
                }
                failures.append(
                    TrashFailure(
                        name: target.displayName,
                        path: target.sourcePath,
                        reason: message,
                        code: ""
                    )
                )

            default:
                failures.append(
                    TrashFailure(
                        name: target.displayName,
                        path: target.sourcePath,
                        reason: "无法解析管理员脚本的结果",
                        code: ""
                    )
                )
            }
        }

        for target in targets where !seenSources.contains(target.sourcePath) {
            failures.append(
                TrashFailure(
                    name: target.displayName,
                    path: target.sourcePath,
                    reason: "没有收到这个条目的移动结果",
                    code: ""
                )
            )
        }

        if moved.isEmpty, failures.isEmpty, fatalMessage == nil {
            fatalMessage = output.isEmpty
                ? "管理员脚本没有返回结果"
                : "管理员脚本没有返回可识别的结果"
        }

        return (moved, failures, fatalMessage)
    }

    private static func createBatchDirectory() throws -> URL {
        let fileManager = FileManager.default
        let quarantineRoot = URL(
            fileURLWithPath: RemovalPathPolicy.homePath,
            isDirectory: true
        )
        .appendingPathComponent("Library/Application Support/PluginManager/Quarantine", isDirectory: true)

        try fileManager.createDirectory(
            at: quarantineRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: quarantineRoot.path)

        let batchDirectory = quarantineRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: batchDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return batchDirectory
    }

    private static func runAdminScript(_ script: String) throws -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        let appleScript = "do shell script \"/bin/echo \(encoded) | /usr/bin/base64 -D | /bin/sh\" with administrator privileges"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw AdminScriptError.failed("无法启动管理员授权：\(error.localizedDescription)")
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var outputData = Data()
        var errorData = Data()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            outputData = data
            lock.unlock()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            errorData = data
            lock.unlock()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        lock.lock()
        let stdout = String(data: outputData, encoding: .utf8) ?? ""
        let stderr = String(data: errorData, encoding: .utf8) ?? ""
        lock.unlock()

        if process.terminationStatus != 0 {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.contains("-128")
                || message.localizedCaseInsensitiveContains("cancel")
                || message.contains("取消") {
                throw AdminScriptError.cancelled
            }
            throw AdminScriptError.failed(
                message.isEmpty ? "管理员授权失败，osascript 退出码 \(process.terminationStatus)" : message
            )
        }

        return stdout
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func decodeBase64(_ value: String) -> String {
        guard let data = Data(base64Encoded: value),
              let decoded = String(data: data, encoding: .utf8) else {
            return value
        }
        return decoded
    }

    private static func removeIfEmpty(_ directory: URL) {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(atPath: directory.path),
              contents.isEmpty else {
            return
        }
        try? fileManager.removeItem(at: directory)
    }
}
