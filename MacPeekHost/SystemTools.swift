import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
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

    // MARK: - 24-Hour Local Clipboard Vault (Text, Links & Images; skips concealed entries)

    private static let clipboardLock = NSLock()
    private static var clipboardItems: [StreamCodec.ClipboardHistoryItem] = []
    private static var didLoadClipboard = false
    private static var lastChangeCount: Int = -1
    private static let maxClipboardItems = 30
    private static let maxClipboardTextBytes = 8192
    private static let clipboardRetentionSeconds: TimeInterval = 24 * 60 * 60

    private static let ignoredPasteboardTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.AutoGeneratedType",
        "org.nspasteboard.TransientType",
        "com.agilebits.onepassword"
    ]

    private static var vaultDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("MacPeekHost", isDirectory: true)
    }

    private static var vaultFileURL: URL {
        vaultDirectoryURL.appendingPathComponent("clipboard-history.json")
    }

    private static var vaultImagesURL: URL {
        vaultDirectoryURL.appendingPathComponent("clipboard-images", isDirectory: true)
    }

    private static func ensureVaultDirectories() {
        let fm = FileManager.default
        for dir in [vaultDirectoryURL, vaultImagesURL] {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            var resourceURL = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? resourceURL.setResourceValues(values)
        }
    }

    private static func loadClipboardIfNeededLocked() {
        guard !didLoadClipboard else { return }
        didLoadClipboard = true
        ensureVaultDirectories()
        guard let data = try? Data(contentsOf: vaultFileURL),
              let decoded = try? JSONDecoder().decode([StreamCodec.ClipboardHistoryItem].self, from: data) else {
            clipboardItems = []
            return
        }
        clipboardItems = decoded
        pruneExpiredLocked(now: Date().timeIntervalSince1970)
    }

    private static func saveClipboardLocked() {
        ensureVaultDirectories()
        guard let data = try? JSONEncoder().encode(clipboardItems) else { return }
        try? data.write(to: vaultFileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultFileURL.path)
    }

    @discardableResult
    private static func pruneExpiredLocked(now: TimeInterval) -> Bool {
        let cutoff = now - clipboardRetentionSeconds
        let expired = clipboardItems.filter { TimeInterval($0.timestampUnix) < cutoff }
        guard !expired.isEmpty else { return false }
        for item in expired where item.kind == .image {
            removeImageFile(id: item.id)
        }
        clipboardItems.removeAll { TimeInterval($0.timestampUnix) < cutoff }
        return true
    }

    private static func removeImageFile(id: String) {
        guard isSafeUUIDToken(id) else { return }
        let url = vaultImagesURL.appendingPathComponent("\(id).jpg")
        try? FileManager.default.removeItem(at: url)
    }

    private static func isSafeUUIDToken(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    private static func classifyText(_ raw: String) -> StreamCodec.ClipboardItemKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: { $0.isWhitespace }),
           let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           url.host != nil {
            return .link
        }
        return .text
    }

    private static func encodeClipboardJPEG(from image: NSImage) -> (data: Data, width: Int, height: Int)? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        let maxSide: CGFloat = 1024
        let srcW = CGFloat(max(1, rep.pixelsWide))
        let srcH = CGFloat(max(1, rep.pixelsHigh))
        let scale = min(1.0, maxSide / max(srcW, srcH))
        let dstW = max(1, Int((srcW * scale).rounded()))
        let dstH = max(1, Int((srcH * scale).rounded()))

        let finalRep: NSBitmapImageRep
        if scale < 0.99,
           let resized = NSBitmapImageRep(
               bitmapDataPlanes: nil,
               pixelsWide: dstW,
               pixelsHigh: dstH,
               bitsPerSample: 8,
               samplesPerPixel: 4,
               hasAlpha: true,
               isPlanar: false,
               colorSpaceName: .deviceRGB,
               bytesPerRow: 0,
               bitsPerPixel: 0
           ) {
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: resized) {
                NSGraphicsContext.current = ctx
                ctx.imageInterpolation = .high
                rep.draw(in: NSRect(x: 0, y: 0, width: dstW, height: dstH))
                ctx.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
            finalRep = resized
        } else {
            finalRep = rep
        }

        guard let jpeg = finalRep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]),
              jpeg.count <= 2 * 1024 * 1024 else {
            return nil
        }
        return (jpeg, dstW, dstH)
    }

    static func pollAndSnapshotClipboard() -> StreamCodec.ClipboardHistoryPayload {
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        let typeNames = Set((pb.types ?? []).map(\.rawValue))
        let isConcealed = !typeNames.isDisjoint(with: ignoredPasteboardTypes)
        let now = Date().timeIntervalSince1970

        clipboardLock.lock()
        loadClipboardIfNeededLocked()
        var dirty = pruneExpiredLocked(now: now)

        if currentCount != lastChangeCount {
            lastChangeCount = currentCount
            if !isConcealed {
                let rawText = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let text = rawText, !text.isEmpty {
                    let fullText = clampedUTF8(pb.string(forType: .string) ?? text, maxBytes: maxClipboardTextBytes)
                    let kind = classifyText(fullText)
                    if let existingIdx = clipboardItems.firstIndex(where: { $0.kind == kind && $0.text == fullText }) {
                        clipboardItems.remove(at: existingIdx)
                    }
                    let item = StreamCodec.ClipboardHistoryItem(
                        id: UUID().uuidString,
                        kind: kind,
                        text: fullText,
                        imageWidth: nil,
                        imageHeight: nil,
                        timestampUnix: UInt64(max(0, now))
                    )
                    clipboardItems.insert(item, at: 0)
                    dirty = true
                } else if let nsImage = NSImage(pasteboard: pb),
                          let encoded = encodeClipboardJPEG(from: nsImage) {
                    let id = UUID().uuidString
                    ensureVaultDirectories()
                    let imgURL = vaultImagesURL.appendingPathComponent("\(id).jpg")
                    if (try? encoded.data.write(to: imgURL, options: [.atomic])) != nil {
                        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: imgURL.path)
                        let item = StreamCodec.ClipboardHistoryItem(
                            id: id,
                            kind: .image,
                            text: nil,
                            imageWidth: encoded.width,
                            imageHeight: encoded.height,
                            timestampUnix: UInt64(max(0, now))
                        )
                        clipboardItems.insert(item, at: 0)
                        dirty = true
                    }
                }

                if clipboardItems.count > maxClipboardItems {
                    let overflow = clipboardItems.suffix(from: maxClipboardItems)
                    for item in overflow where item.kind == .image {
                        removeImageFile(id: item.id)
                    }
                    clipboardItems.removeLast(clipboardItems.count - maxClipboardItems)
                    dirty = true
                }
            }
        }

        if dirty {
            saveClipboardLocked()
        }
        let snapshot = clipboardItems
        clipboardLock.unlock()
        return StreamCodec.ClipboardHistoryPayload(items: snapshot)
    }

    static func clipboardImageData(id: String) -> Data? {
        guard isSafeUUIDToken(id) else { return nil }
        let url = vaultImagesURL.appendingPathComponent("\(id).jpg")
        return try? Data(contentsOf: url)
    }

    static func deleteClipboardItem(id: String) {
        clipboardLock.lock()
        loadClipboardIfNeededLocked()
        if let idx = clipboardItems.firstIndex(where: { $0.id == id }) {
            let item = clipboardItems.remove(at: idx)
            if item.kind == .image {
                removeImageFile(id: item.id)
            }
            saveClipboardLocked()
        }
        clipboardLock.unlock()
    }

    static func clearClipboardHistory() {
        clipboardLock.lock()
        loadClipboardIfNeededLocked()
        for item in clipboardItems where item.kind == .image {
            removeImageFile(id: item.id)
        }
        clipboardItems.removeAll()
        saveClipboardLocked()
        clipboardLock.unlock()
    }

    private static func clampedUTF8(_ string: String, maxBytes: Int) -> String {
        guard string.utf8.count > maxBytes else { return string }
        var end = string.startIndex
        var bytes = 0
        for ch in string {
            let n = ch.utf8.count
            if bytes + n > maxBytes { break }
            bytes += n
            end = string.index(after: end)
        }
        return String(string[..<end]) + "…"
    }

    // MARK: - Quick Mac Controls (Volume, Media Keys, Sleep Display, Lock Screen)

    static func getMacControlsState() -> StreamCodec.MacControlsState {
        guard let deviceID = defaultOutputDeviceID() else {
            return StreamCodec.MacControlsState(volume: 0, isMuted: false, supportsVolume: false)
        }

        var vol: Float32 = 0
        var volSize = UInt32(MemoryLayout<Float32>.size)
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let supportsVolume = AudioObjectHasProperty(deviceID, &volAddr)
            && AudioObjectGetPropertyData(deviceID, &volAddr, 0, nil, &volSize, &vol) == noErr

        var muted: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let isMuted = AudioObjectHasProperty(deviceID, &muteAddr)
            && AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &muteSize, &muted) == noErr
            && muted != 0

        return StreamCodec.MacControlsState(
            volume: max(0, min(1, vol)),
            isMuted: isMuted,
            supportsVolume: supportsVolume
        )
    }

    static func setMacControls(volume: Float, isMuted: Bool) -> StreamCodec.MacControlsState {
        if let deviceID = defaultOutputDeviceID() {
            var v = Float32(max(0, min(1, volume)))
            let vSize = UInt32(MemoryLayout<Float32>.size)
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(deviceID, &volAddr) {
                _ = AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, vSize, &v)
            }

            var m: UInt32 = isMuted ? 1 : 0
            let mSize = UInt32(MemoryLayout<UInt32>.size)
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                _ = AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, mSize, &m)
            }
        }
        return getMacControlsState()
    }

    static func sendMediaKey(_ key: StreamCodec.MacMediaKey) {
        let nxKey: Int
        switch key {
        case .playPause: nxKey = 16 // NX_KEYTYPE_PLAY
        case .next: nxKey = 17      // NX_KEYTYPE_NEXT
        case .previous: nxKey = 18  // NX_KEYTYPE_PREVIOUS
        }

        func postKey(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = (nxKey << 16) | ((down ? 0xa : 0xb) << 8)
            guard let nsEvent = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ), let cgEvent = nsEvent.cgEvent else { return }
            cgEvent.post(tap: .cghidEventTap)
        }

        postKey(down: true)
        postKey(down: false)
    }

    static func performSystemAction(_ action: StreamCodec.MacSystemAction) {
        switch action {
        case .sleepDisplay:
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["sleepnow"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        case .lockScreen:
            // macOS system shortcut Control + Command + Q
            guard let source = CGEventSource(stateID: .hidSystemState),
                  let down = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: false) else {
                return
            }
            let flags: CGEventFlags = [.maskCommand, .maskControl]
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr && deviceID != 0) ? deviceID : nil
    }

    // MARK: - Storage Breakdown & Safe Move to Trash

    private static let protectedTopLevelHomeNames: Set<String> = [
        "Library", "Applications", "Public"
    ]

    static func scanStorageBreakdown() async -> StreamCodec.StorageBreakdownPayload {
        let disk = sampleDiskBytes()
        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()

        struct ScanTarget: Sendable {
            let url: URL
            let name: String
            let isDirectory: Bool
            let canTrash: Bool
            let minBytes: UInt64
            let maxDepth: Int
            let note: String
        }

        var targets: [ScanTarget] = []
        if let items = try? fm.contentsOfDirectory(
            at: homeURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in items {
                let name = url.lastPathComponent
                if name == "Library" { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = values?.isDirectory ?? false
                targets.append(
                    ScanTarget(
                        url: url,
                        name: name,
                        isDirectory: isDir,
                        canTrash: !protectedTopLevelHomeNames.contains(name),
                        minBytes: 10 * 1024 * 1024,
                        maxDepth: 5,
                        note: isDir ? "Home folder" : "File in Home"
                    )
                )
            }
        }

        let derivedData = homeURL.appendingPathComponent("Library/Developer/Xcode/DerivedData")
        if fm.fileExists(atPath: derivedData.path) {
            targets.append(
                ScanTarget(
                    url: derivedData,
                    name: "Xcode DerivedData",
                    isDirectory: true,
                    canTrash: true,
                    minBytes: 10 * 1024 * 1024,
                    maxDepth: 4,
                    note: "Safe build cache (rebuilds automatically)"
                )
            )
        }

        let cachesURL = homeURL.appendingPathComponent("Library/Caches")
        if fm.fileExists(atPath: cachesURL.path) {
            targets.append(
                ScanTarget(
                    url: cachesURL,
                    name: "App Caches",
                    isDirectory: true,
                    canTrash: false,
                    minBytes: 50 * 1024 * 1024,
                    maxDepth: 3,
                    note: "Read-only summary (Library/Caches)"
                )
            )
        }

        let entries = await withTaskGroup(of: StreamCodec.StorageEntry?.self) { group in
            for target in targets {
                group.addTask {
                    if !target.isDirectory {
                        let values = try? target.url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                        let size = UInt64(max(0, values?.totalFileAllocatedSize ?? values?.fileSize ?? 0))
                        guard size >= target.minBytes else { return nil }
                        return StreamCodec.StorageEntry(
                            path: target.url.path,
                            name: target.name,
                            sizeBytes: size,
                            isDirectory: false,
                            canTrash: target.canTrash,
                            isPartial: false,
                            note: target.note
                        )
                    }
                    let result = fastDirectorySize(at: target.url, maxDepth: target.maxDepth, timeBudget: 1.5, maxEntries: 4000)
                    guard result.bytes >= target.minBytes else { return nil }
                    let note = result.isPartial ? "At least this size • \(target.note)" : target.note
                    return StreamCodec.StorageEntry(
                        path: target.url.path,
                        name: target.name,
                        sizeBytes: result.bytes,
                        isDirectory: true,
                        canTrash: target.canTrash,
                        isPartial: result.isPartial,
                        note: note
                    )
                }
            }

            var collected: [StreamCodec.StorageEntry] = []
            for await entry in group {
                if let entry { collected.append(entry) }
            }
            return collected
        }

        let sorted = entries.sorted { $0.sizeBytes > $1.sizeBytes }
        return StreamCodec.StorageBreakdownPayload(
            totalDiskBytes: disk.total,
            freeDiskBytes: disk.free,
            entries: Array(sorted.prefix(25))
        )
    }

    static func moveItemToTrash(rawPath: String) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let homePath = homeURL.path
        let candidate = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
        let candidatePath = candidate.path

        guard candidatePath != homePath, candidatePath.hasPrefix(homePath + "/") else {
            return (false, "Only items inside your Home folder can be moved to Trash.")
        }

        let rel = String(candidatePath.dropFirst(homePath.count + 1))
        let topName = rel.split(separator: "/").first.map(String.init) ?? ""
        let isXcodeDerivedData = (rel == "Library/Developer/Xcode/DerivedData")
            || rel.hasPrefix("Library/Developer/Xcode/DerivedData/")

        if !isXcodeDerivedData {
            if topName.isEmpty || topName.hasPrefix(".") || protectedTopLevelHomeNames.contains(topName) {
                return (false, "This system or protected folder can't be moved to Trash.")
            }
        }

        guard fm.fileExists(atPath: candidatePath) else {
            return (false, "Item no longer exists.")
        }

        do {
            try fm.trashItem(at: candidate, resultingItemURL: nil)
            return (true, "Moved \(candidate.lastPathComponent) to Trash.")
        } catch {
            return (false, "Couldn't move to Trash: \(error.localizedDescription)")
        }
    }

    private static func fastDirectorySize(
        at url: URL,
        maxDepth: Int,
        timeBudget: TimeInterval,
        maxEntries: Int
    ) -> (bytes: UInt64, isPartial: Bool) {
        let fm = FileManager.default
        let baseComponents = url.pathComponents.count
        let deadline = CFAbsoluteTimeGetCurrent() + timeBudget
        var total: UInt64 = 0
        var isPartial = false
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else {
            return (0, false)
        }

        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            if count > maxEntries || (count & 63) == 0 && CFAbsoluteTimeGetCurrent() > deadline {
                isPartial = true
                break
            }
            if fileURL.pathComponents.count - baseComponents > maxDepth {
                enumerator.skipDescendants()
                continue
            }
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
               values.isRegularFile == true {
                let bytes = values.totalFileAllocatedSize ?? values.fileSize ?? 0
                if bytes > 0 {
                    total &+= UInt64(bytes)
                }
            }
        }
        return (total, isPartial)
    }
}
