import Cocoa
import Foundation

/// 单个进程的网络原始数据（从 nettop 解析得到）
struct RawProcessEntry {
    let processName: String
    let pid: Int
    let bytesIn: UInt64
    let bytesOut: UInt64
}

/// per-app 网络监控服务协议
protocol PerAppNetworkMonitorProtocol {
    /// 获取当前网络最活跃的 Top N 个 App
    /// - Parameter limit: 返回数量，默认 5
    /// - Returns: 按总流量降序排列的 App 列表
    func fetchTopApps(limit: Int) -> Result<[PerAppTrafficInfo], AppError>

    /// 判断当前是否有采集正在进行中（防止并发 nettop 调用）
    var isInProgress: Bool { get }
}

/// per-app 网络监控服务实现
///
/// 使用 macOS 原生 `nettop` 工具获取 per-process 网络流量：
/// ```
/// nettop -l 1 -J bytes_in,bytes_out -P
/// ```
///
/// 输出格式示例：
/// ```
/// bytes_in       bytes_out
/// Chrome.1234    63 MiB    494 KiB
/// ```
///
/// 注意：nettop 返回的是累计字节数（进程启动以来的总量），
/// 服务通过维护快照状态并做差分来计算增量。
class PerAppNetworkMonitor: PerAppNetworkMonitorProtocol {
    static let shared = PerAppNetworkMonitor()

    // MARK: - State

    private(set) var isInProgress = false

    /// 上次采集的 per-PID 累计值，用于计算增量
    private var previousSnapshot: [Int: (bytesIn: UInt64, bytesOut: UInt64)] = [:]

    internal init() {}

    // MARK: - Public

    /// 获取当前网络最活跃的 Top N 个 App
    func fetchTopApps(limit: Int = 5) -> Result<[PerAppTrafficInfo], AppError> {
        guard !isInProgress else {
            return .failure(.networkError("网络数据采集中，请稍后重试"))
        }

        isInProgress = true
        defer { isInProgress = false }

        let result = ProcessRunner.run(nettopCommand())

        switch result {
        case .success(let output):
            let rawEntries = parseNettopOutput(output)
            let deltas = computeDeltas(rawEntries)
            let appEntries = mapToApps(deltas)
            let topApps = appEntries.sorted { $0.totalBytes > $1.totalBytes }.prefix(limit)
            return .success(Array(topApps))

        case .failure(let error):
            return .failure(.networkError("无法获取网络数据: \(error.localizedDescription)"))
        }
    }

    // MARK: - Parsing

    /// 解析 nettop 输出文本为原始进程条目
    ///
    /// 每行格式: `Process.Name.1234    70 MiB    6021 KiB`
    /// PID 取最后一个点后的数字，进程名取点之前的部分
    func parseNettopOutput(_ text: String) -> [RawProcessEntry] {
        var entries: [RawProcessEntry] = []

        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("bytes_in") else { continue }

            // nettop 输出格式: "Process.Name.1234    10 MiB    5 MiB"
            // 进程名可能包含空格（如 "Google Chrome H.1646"）
            // 策略：从左找到第一个 "数字+单位" 模式的位置，之前是进程标识符
            guard let dataStartIndex = findDataColumnStart(trimmed),
                  let parsed = parseDataLine(trimmed, dataStartIndex: dataStartIndex) else { continue }

            entries.append(parsed)
        }

        return entries
    }

    /// 找到数据列的起始位置（第一个 "数字+空格+单位" 模式）
    private func findDataColumnStart(_ line: String) -> String.Index? {
        // 匹配模式：数字（可能带小数点）后面跟着空格和单位
        let pattern = #"(\d+(?:\.\d+)?)\s+[A-Za-z]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }

        return Range(match.range, in: line)?.lowerBound
    }

    /// 解析一行数据，给定数据列的起始位置
    private func parseDataLine(_ line: String, dataStartIndex: String.Index) -> RawProcessEntry? {
        let processIdentifier = String(line[..<dataStartIndex]).trimmingCharacters(in: .whitespaces)
        let dataPart = String(line[dataStartIndex...]).trimmingCharacters(in: .whitespaces)

        // 数据部分: "10 MiB    5 MiB"
        let parts = dataPart.split { $0.isWhitespace }
        guard parts.count >= 4,
              let pidAndName = splitProcessIdentifier(processIdentifier),
              let bytesIn = parseBytes(String(parts[0]) + " " + String(parts[1])),
              let bytesOut = parseBytes(String(parts[2]) + " " + String(parts[3])) else { return nil }

        return RawProcessEntry(
            processName: pidAndName.name,
            pid: pidAndName.pid,
            bytesIn: bytesIn,
            bytesOut: bytesOut
        )
    }

    /// 分割 `Process.Name.1234` 为 (name: "Process.Name", pid: 1234)
    private func splitProcessIdentifier(_ identifier: String) -> (name: String, pid: Int)? {
        guard let lastDotIndex = identifier.lastIndex(of: "."),
              lastDotIndex > identifier.startIndex,
              lastDotIndex < identifier.index(before: identifier.endIndex) else { return nil }

        let name = String(identifier[..<lastDotIndex])
        let pidString = String(identifier[identifier.index(after: lastDotIndex)...])
        guard let pid = Int(pidString) else { return nil }

        return (name: name, pid: pid)
    }

    /// 解析带单位的字节数（如 "70 MiB"、"6062 KiB"、"0 B"、"7895 B"）
    func parseBytes(_ value: String) -> UInt64? {
        let parts = value.trimmingCharacters(in: .whitespaces).split { $0.isWhitespace }
        guard parts.count >= 1 else { return nil }

        guard let number = Double(String(parts[0])) else { return nil }
        let unit = parts.count >= 2 ? String(parts[1]).lowercased() : "b"

        switch unit {
        case "b": return UInt64(number)
        case "kib": return UInt64(number * 1024)
        case "mib": return UInt64(number * 1024 * 1024)
        case "gib": return UInt64(number * 1024 * 1024 * 1024)
        case "tib": return UInt64(number * 1024 * 1024 * 1024 * 1024)
        default: return UInt64(number)
        }
    }

    // MARK: - Delta Computation

    /// 将累计值转换为增量（与上次快照的差值）
    private func computeDeltas(_ entries: [RawProcessEntry]) -> [RawProcessEntry] {
        var currentSnapshot: [Int: (bytesIn: UInt64, bytesOut: UInt64)] = [:]
        var deltas: [RawProcessEntry] = []

        for entry in entries {
            let previous = previousSnapshot[entry.pid] ?? (0, 0)
            let bytesInDelta = entry.bytesIn >= previous.bytesIn
                ? entry.bytesIn - previous.bytesIn
                : entry.bytesIn // 进程重启后从 0 开始
            let bytesOutDelta = entry.bytesOut >= previous.bytesOut
                ? entry.bytesOut - previous.bytesOut
                : entry.bytesOut

            currentSnapshot[entry.pid] = (entry.bytesIn, entry.bytesOut)

            deltas.append(RawProcessEntry(
                processName: entry.processName,
                pid: entry.pid,
                bytesIn: bytesInDelta,
                bytesOut: bytesOutDelta
            ))
        }

        previousSnapshot = currentSnapshot
        return deltas
    }

    // MARK: - App Mapping

    /// 将原始条目按 App 聚合（通过 PID → NSRunningApplication 映射）
    private func mapToApps(_ entries: [RawProcessEntry]) -> [PerAppTrafficInfo] {
        // 按 bundle ID 聚合
        var appMap: [String: (bytesIn: UInt64, bytesOut: UInt64, name: String)] = [:]

        for entry in entries {
            let app = NSRunningApplication(processIdentifier: Int32(entry.pid))
            let bundleId = app?.bundleIdentifier ?? "pid_\(entry.pid)"
            let displayName = app?.localizedName ?? entry.processName

            if var existing = appMap[bundleId] {
                existing.bytesIn += entry.bytesIn
                existing.bytesOut += entry.bytesOut
                appMap[bundleId] = existing
            } else {
                appMap[bundleId] = (entry.bytesIn, entry.bytesOut, displayName)
            }
        }

        return appMap.map { _, value in
            let icon = value.name == "kernel_task" ? nil
                : findIcon(for: value.name)
            return PerAppTrafficInfo(
                name: value.name,
                bytesOut: value.bytesOut,
                bytesIn: value.bytesIn,
                icon: icon
            )
        }
    }

    /// 尝试根据进程名查找 App 图标
    private func findIcon(for processName: String) -> NSImage? {
        // 遍历所有运行中的 App，匹配进程名
        for app in NSWorkspace.shared.runningApplications {
            if let localName = app.localizedName,
               processName.contains(localName) || localName.contains(processName) {
                return app.icon
            }
        }
        return nil
    }

    // MARK: - Command

    private func nettopCommand() -> String {
        "nettop -l 1 -J bytes_in,bytes_out -P"
    }
}

/// 进程执行工具（可测试化）
struct ProcessRunner {
    static func run(_ command: String) -> Result<String, Error> {
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                return .failure(NSError(domain: "ProcessRunner", code: Int(process.terminationStatus)))
            }

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else {
                return .failure(NSError(domain: "ProcessRunner", code: -1))
            }

            return .success(output)
        } catch {
            return .failure(error)
        }
    }
}
