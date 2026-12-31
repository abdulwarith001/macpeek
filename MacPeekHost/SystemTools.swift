import AppKit
import Darwin
import Foundation
import IOKit.ps

enum SystemTools {
    private static let cpuLock = NSLock()
    private static var previousCPUTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?

    // MARK: - Spotlight File & Folder Search (Strictly scoped to ~)

    static func searchHomeFiles(query: String) -> StreamCodec.SearchResultsPayload {
        guard let sanitized = StreamCodec.sanitizeSearchQuery(query) else {
            return StreamCodec.SearchResultsPayload(
                query: query,
                files: [],
                folders: [],
                error: "Enter at least 2 characters to search."
            )
        }

        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        let homePath = homeURL.path

        // Use Spotlight index directly via argument array (never a shell string).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-onlyin", homePath, "-name", sanitized]

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return StreamCodec.SearchResultsPayload(
                query: sanitized,
                files: [],
                folders: [],
                error: "Search unavailable: \(error.localizedDescription)"
            )
        }

        let timeoutItem = DispatchWorkItem { [weak process] in
            if process?.isRunning == true {
                process?.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0, execute: timeoutItem)

        let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeoutItem.cancel()

        let rawOutput = String(decoding: outputData, as: UTF8.self)
        let lines = rawOutput.split(whereSeparator: \.isNewline)

        var files: [StreamCodec.SearchResultFile] = []
        var folders: [StreamCodec.SearchResultFolder] = []
        var seenFiles = Set<String>()
        var seenFolders = Set<String>()

        for line in lines {
            if files.count >= 40 && folders.count >= 15 { break }
            let path = String(line)
            let itemURL = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            let resolvedPath = itemURL.path
            guard resolvedPath.hasPrefix(homePath + "/") else { continue }

            let relative = String(resolvedPath.dropFirst(homePath.count + 1))
            // Reuse strict Home-relative validator to block hidden folders (`.ssh`, `.git`) and top-level `Library`/`Applications`.
            guard let normalized = StreamCodec.normalizeRelativePath(relative),
                  !normalized.isEmpty else {
                continue
            }

            guard let attrs = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey]) else {
                continue
            }

            if attrs.isDirectory == true && attrs.isPackage != true {
                guard folders.count < 15, seenFolders.insert(normalized).inserted else { continue }
                folders.append(
                    StreamCodec.SearchResultFolder(
                        name: itemURL.lastPathComponent,
                        relativePath: normalized
                    )
                )
            } else if attrs.isRegularFile == true {
                guard files.count < 40, seenFiles.insert(normalized).inserted else { continue }
                files.append(
                    StreamCodec.SearchResultFile(
                        name: itemURL.lastPathComponent,
                        relativePath: normalized,
                        size: UInt64(max(0, attrs.fileSize ?? 0)),
                        modifiedUnix: UInt64(max(0, attrs.contentModificationDate?.timeIntervalSince1970 ?? 0))
                    )
                )
            }
        }

        folders.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        files.sort { $0.modifiedUnix > $1.modifiedUnix }
        return StreamCodec.SearchResultsPayload(query: sanitized, files: files, folders: folders, error: nil)
    }

    // MARK: - Installed + Running Mac Apps

    @MainActor
    static func listAllApps() -> [StreamCodec.MacAppInfo] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfBundleID = Bundle.main.bundleIdentifier ?? ""
        var appsByKey: [String: StreamCodec.MacAppInfo] = [:]

        // 1. Running regular GUI apps first (have PID + active flag).
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  app.processIdentifier != selfPID else {
                continue
            }
            let bundleID = app.bundleIdentifier ?? ""
            let name = app.localizedName ?? bundleID
            guard !name.isEmpty else { continue }
            let key = bundleID.isEmpty ? name.lowercased() : bundleID.lowercased()
            appsByKey[key] = StreamCodec.MacAppInfo(
                pid: app.processIdentifier,
                name: name,
                bundleID: bundleID,
                isActive: app.isActive,
                isRunning: true
            )
        }

        // 2. Installed applications across standard macOS app directories.
        let fm = FileManager.default
        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for item in items where item.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: item),
                      let bundleID = bundle.bundleIdentifier,
                      !bundleID.isEmpty,
                      bundleID != selfBundleID else {
                    continue
                }
                let key = bundleID.lowercased()
                if appsByKey[key] != nil { continue }

                let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? item.deletingPathExtension().lastPathComponent
                let cleanedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanedName.isEmpty else { continue }

                appsByKey[key] = StreamCodec.MacAppInfo(
                    pid: 0,
                    name: cleanedName,
                    bundleID: bundleID,
                    isActive: false,
                    isRunning: false
                )
            }
        }

        return appsByKey.values.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static let iconCacheLock = NSLock()
    private static var iconCache: [String: Data] = [:]

    @MainActor
    static func renderAppIconPNG(bundleID: String) -> Data? {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        iconCacheLock.lock()
        if let cached = iconCache[trimmed] {
            iconCacheLock.unlock()
            return cached
        }
        iconCacheLock.unlock()

        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) else {
            return nil
        }

        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        let targetSize = NSSize(width: 64, height: 64)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 64,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        icon.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        iconCacheLock.lock()
        if iconCache.count >= 250 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[trimmed] = png
        iconCacheLock.unlock()
        return png
    }

    @MainActor
    static func launchApp(bundleID: String) async -> (ok: Bool, message: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) else {
            return (false, "App could not be found on your Mac.")
        }

        let name = appURL.deletingPathExtension().lastPathComponent
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return (true, "Opened \(name).")
        } catch {
            return (false, "Could not open \(name): \(error.localizedDescription)")
        }
    }

    @MainActor
    static func performAppAction(action: StreamCodec.AppActionKind, pid: Int32) -> (ok: Bool, message: String) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard pid > 1, pid != selfPID else {
            return (false, "Cannot perform that action on this process.")
        }

        // Only allow managing processes owned by the current user.
        var bsdInfo = proc_bsdinfo()
        let bsdSize = MemoryLayout<proc_bsdinfo>.stride
        let readBytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(bsdSize))
        guard readBytes == bsdSize else {
            return (false, "App or process is no longer running.")
        }
        guard bsdInfo.pbi_uid == getuid() else {
            return (false, "Only apps owned by your Mac user can be controlled.")
        }

        let runningApp = NSRunningApplication(processIdentifier: pid)
        let appName = runningApp?.localizedName ?? executableName(for: pid) ?? "Process \(pid)"

        switch action {
        case .activate:
            guard let runningApp else {
                return (false, "Cannot bring a background process to the front.")
            }
            let ok = runningApp.activate()
            return (ok, ok ? "Switched to \(appName)." : "Could not activate \(appName).")

        case .quit:
            if let runningApp {
                let ok = runningApp.terminate()
                return (ok, ok ? "Asked \(appName) to quit." : "Could not quit \(appName).")
            } else {
                let res = kill(pid, SIGTERM)
                return (res == 0, res == 0 ? "Sent quit signal to \(appName)." : "Failed to stop \(appName).")
            }

        case .forceQuit:
            if let runningApp {
                let ok = runningApp.forceTerminate()
                return (ok, ok ? "Force quit \(appName)." : "Could not force quit \(appName).")
            } else {
                let res = kill(pid, SIGKILL)
                return (res == 0, res == 0 ? "Force quit \(appName)." : "Failed to force quit \(appName).")
            }
        }
    }

    // MARK: - System Monitor (CPU, Memory, Disk, Battery, Grouped Human-Readable Apps)

    @MainActor
    static func collectSystemStats() -> StreamCodec.SystemStatsPayload {
        let cpuPercent = sampleCPUPercent()
        let (memUsed, memTotal) = sampleMemoryBytes()
        let (diskFree, diskTotal) = sampleDiskBytes()
        let battery = sampleBattery()
        let topProcesses = sampleTopProcesses()

        return StreamCodec.SystemStatsPayload(
            cpuPercent: cpuPercent,
            memoryUsedBytes: memUsed,
            memoryTotalBytes: memTotal,
            diskFreeBytes: diskFree,
            diskTotalBytes: diskTotal,
            batteryPercent: battery.percent,
            isCharging: battery.isCharging,
            isPluggedIn: battery.isPluggedIn,
            topProcesses: topProcesses
        )
    }

    private static func executableName(for pid: Int32) -> String? {
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard len > 0 else { return nil }
        let fullPath = String(cString: pathBuffer)
        return (fullPath as NSString).lastPathComponent
    }

    /// Resolves the outermost `.app` bundle name for any process or helper (e.g. `Google Chrome Helper (Renderer)` → `Google Chrome`).
    private static func enclosingAppName(for pid: Int32) -> String? {
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard len > 0 else { return nil }
        let fullPath = String(cString: pathBuffer)
        let components = fullPath.split(separator: "/")
        for comp in components {
            if comp.hasSuffix(".app") {
                return String(comp.dropLast(4))
            }
        }
        return nil
    }

    private static func sampleCPUPercent() -> Float {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var cpuLoad = host_cpu_load_info()
        let result = withUnsafeMutablePointer(to: &cpuLoad) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let current = (
            user: UInt64(cpuLoad.cpu_ticks.0),
            system: UInt64(cpuLoad.cpu_ticks.1),
            idle: UInt64(cpuLoad.cpu_ticks.2),
            nice: UInt64(cpuLoad.cpu_ticks.3)
        )

        cpuLock.lock()
        defer {
            previousCPUTicks = current
            cpuLock.unlock()
        }

        guard let prev = previousCPUTicks else { return 0 }
        let userDiff = current.user &- prev.user
        let sysDiff = current.system &- prev.system
        let idleDiff = current.idle &- prev.idle
        let niceDiff = current.nice &- prev.nice
        let total = userDiff + sysDiff + idleDiff + niceDiff
        guard total > 0 else { return 0 }
        let active = userDiff + sysDiff + niceDiff
        return Float(min(100, max(0, (Double(active) / Double(total)) * 100.0)))
    }

    private static func sampleMemoryBytes() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else {
            return (0, total)
        }
        let usedPages = UInt64(vmStats.active_count)
            + UInt64(vmStats.wire_count)
            + UInt64(vmStats.compressor_page_count)
        let used = min(total, usedPages &* UInt64(pageSize))
        return (used, total)
    }

    private static func sampleDiskBytes() -> (free: UInt64, total: UInt64) {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        let values = try? homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ])
        let free = UInt64(max(0, values?.volumeAvailableCapacityForImportantUsage ?? 0))
        let total = UInt64(max(0, values?.volumeTotalCapacity ?? 0))
        return (free, total)
    }

    private static func sampleBattery() -> (percent: Int?, isCharging: Bool, isPluggedIn: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (nil, false, false)
        }

        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let type = desc[kIOPSTypeKey] as? String,
                  type == kIOPSInternalBatteryType else {
                continue
            }
            let current = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maxCap = max(1, desc[kIOPSMaxCapacityKey] as? Int ?? 100)
            let percent = min(100, max(0, Int((Double(current) / Double(maxCap)) * 100.0)))
            let isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
            let state = desc[kIOPSPowerSourceStateKey] as? String ?? ""
            let isPluggedIn = (state == kIOPSACPowerValue)
            return (percent, isCharging, isPluggedIn)
        }

        return (nil, false, false)
    }

    @MainActor
    private static func sampleTopProcesses() -> [StreamCodec.MacProcessInfo] {
        let guiAppsByPID: [Int32: String] = Dictionary(
            uniqueKeysWithValues: NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && !$0.isTerminated }
                .map { ($0.processIdentifier, $0.localizedName ?? $0.bundleIdentifier ?? "App") }
        )

        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimatedCount) + 64)
        let bytesWritten = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard bytesWritten > 0 else { return [] }
        let actualCount = Int(bytesWritten) / MemoryLayout<pid_t>.stride

        let currentUID = getuid()

        struct AppBucket {
            var mainPID: Int32
            var name: String
            var memoryBytes: UInt64
            var helperCount: Int
            var isMainGUI: Bool
        }

        var groupedApps: [String: AppBucket] = [:]
        var backgroundDaemons: [StreamCodec.MacProcessInfo] = []

        for idx in 0..<actualCount {
            let pid = pids[idx]
            guard pid > 1 else { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = MemoryLayout<proc_bsdinfo>.stride
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(bsdSize)) == bsdSize,
                  bsdInfo.pbi_uid == currentUID else {
                continue
            }

            var taskInfo = proc_taskinfo()
            let taskSize = MemoryLayout<proc_taskinfo>.stride
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, Int32(taskSize)) == taskSize else {
                continue
            }

            let memBytes = taskInfo.pti_resident_size
            guard memBytes > 8 * 1024 * 1024 else { continue }

            if let guiName = guiAppsByPID[pid] {
                let key = guiName.lowercased()
                if var existing = groupedApps[key] {
                    existing.mainPID = pid
                    existing.name = guiName
                    existing.memoryBytes += memBytes
                    existing.isMainGUI = true
                    groupedApps[key] = existing
                } else {
                    groupedApps[key] = AppBucket(
                        mainPID: pid,
                        name: guiName,
                        memoryBytes: memBytes,
                        helperCount: 0,
                        isMainGUI: true
                    )
                }
            } else if let appName = enclosingAppName(for: pid) {
                let key = appName.lowercased()
                if var existing = groupedApps[key] {
                    existing.memoryBytes += memBytes
                    existing.helperCount += 1
                    groupedApps[key] = existing
                } else {
                    groupedApps[key] = AppBucket(
                        mainPID: pid,
                        name: appName,
                        memoryBytes: memBytes,
                        helperCount: 1,
                        isMainGUI: false
                    )
                }
            } else {
                let fullName = executableName(for: pid) ?? withUnsafePointer(to: bsdInfo.pbi_comm) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
                        String(cString: $0)
                    }
                }
                guard !fullName.isEmpty else { continue }
                backgroundDaemons.append(
                    StreamCodec.MacProcessInfo(
                        pid: pid,
                        name: fullName,
                        memoryBytes: memBytes,
                        cpuPercent: 0,
                        isGUI: false,
                        helperCount: 0
                    )
                )
            }
        }

        let appRows: [StreamCodec.MacProcessInfo] = groupedApps.values
            .filter { $0.memoryBytes > 12 * 1024 * 1024 }
            .map {
                StreamCodec.MacProcessInfo(
                    pid: $0.mainPID,
                    name: $0.name,
                    memoryBytes: $0.memoryBytes,
                    cpuPercent: 0,
                    isGUI: true,
                    helperCount: $0.helperCount
                )
            }
            .sorted { $0.memoryBytes > $1.memoryBytes }

        let daemonRows = backgroundDaemons
            .filter { $0.memoryBytes > 24 * 1024 * 1024 }
            .sorted { $0.memoryBytes > $1.memoryBytes }

        // Put grouped human-readable apps first (up to 15), plus top background processes (up to 10) for optional toggle.
        return Array(appRows.prefix(15)) + Array(daemonRows.prefix(10))
    }
}
