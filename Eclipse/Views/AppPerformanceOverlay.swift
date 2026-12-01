import Foundation
import SwiftUI
#if canImport(Darwin)
import Darwin
#endif

struct AppPerformanceOverlayPresentation: ViewModifier {
    let startupReady: Bool
    let splashVisible: Bool
    let appMode: String
    let modeSwitchActive: Bool

    @Environment(\\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\\.scenePhase) private var scenePhase
    @Environment(\\.eclipseWindowSceneSessionIdentifier) private var windowSceneSessionIdentifier
    @AppStorage(AppPerformanceOverlaySettings.enabledKey) private var overlayEnabled = AppPerformanceOverlaySettings.defaultEnabled
    @StateObject private var monitor = AppPerformanceMonitor()
    @State private var playerInterfaceCoverage = PlayerInterfaceCoverageState()

    private var playerCoversInterface: Bool {
        playerInterfaceCoverage.isCovered(in: windowSceneSessionIdentifier)
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if overlayEnabled && !playerCoversInterface {
                    AppPerformanceOverlay(snapshot: monitor.snapshot)
                        .padding(.top, 56)
                        .padding(.trailing, 12)
                        .allowsHitTesting(false)
                        .zIndex(10_000)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playerInterfaceCoverageDidChange)) { notification in
                playerInterfaceCoverage.consume(notification)
            }
            .task(id: monitoringStateID) {
                guard shouldSample else {
                    monitor.stop(context: performanceLogContext, reason: stopReason)
                    return
                }
                let sessionID = monitor.beginSampling(context: performanceLogContext)
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    monitor.sampleNow(context: performanceLogContext, sessionID: sessionID)
                }
                monitor.stop(
                    sessionID: sessionID,
                    context: performanceLogContext,
                    reason: "task-cancelled"
                )
            }
    }

    private var shouldSample: Bool {
        overlayEnabled && scenePhase == .active && !playerCoversInterface
    }

    private var performanceLogContext: AppPerformanceLogContext {
        AppPerformanceLogContext(
            surface: AppPerformanceRuntimeContext.shared.surface,
            appMode: appMode,
            startupPhase: startupReady ? "ready" : "hydrating",
            splashVisible: splashVisible,
            reduceMotion: reduceMotion,
            modeSwitchActive: modeSwitchActive
        )
    }

    private var stopReason: String {
        if !overlayEnabled { return "disabled" }
        if scenePhase != .active { return "scene-inactive" }
        if playerCoversInterface { return "player-covered" }
        return "stopped"
    }

    private var monitoringStateID: String {
        [
            String(overlayEnabled),
            String(scenePhase == .active),
            String(playerCoversInterface),
            String(startupReady),
            String(splashVisible),
            appMode,
            String(modeSwitchActive),
            String(reduceMotion)
        ].joined(separator: "-")
    }
}

struct AppPerformanceSnapshot {
    var cpuPercent: Double? = nil
    var memoryFootprintBytes: UInt64? = nil
    var cpuText = "Measuring…"
    var ramText = "Measuring…"
    var thermalState = ProcessInfo.processInfo.thermalState
    var lowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
}

struct AppPerformanceLogContext: Equatable {
    let surface: String
    let appMode: String
    let startupPhase: String
    let splashVisible: Bool
    let reduceMotion: Bool
    let modeSwitchActive: Bool

    var fields: String {
        "surface=\\(surface) mode=\\(appMode) startup=\\(startupPhase) splash=\\(splashVisible ? 1 : 0) reduceMotion=\\(reduceMotion ? 1 : 0) modeSwitch=\\(modeSwitchActive ? 1 : 0)"
    }
}

@MainActor
final class AppPerformanceRuntimeContext {
    static let shared = AppPerformanceRuntimeContext()

    let launchUptime = ProcessInfo.processInfo.systemUptime
    private(set) var surface = "startup"

    var launchElapsedMilliseconds: Int {
        max(Int((ProcessInfo.processInfo.systemUptime - launchUptime) * 1_000), 0)
    }

    func setSurface(_ surface: String) {
        let normalized = surface.trimmingCharacters(in: .whitespacesAndNewlines)
        self.surface = normalized.isEmpty ? "unknown" : normalized
    }
}

@MainActor
final class AppPerformanceMonitor: ObservableObject {
    @Published private(set) var snapshot = AppPerformanceSnapshot()

    private var lastCPUProcessTime: TimeInterval?
    private var lastCPUWallTime: TimeInterval?
    private var diagnosticSessionID = ""
    private var diagnosticSequence = 0
    private var diagnosticSessionActive = false
    private var recentCPUValues: [Double] = []
    private var consecutiveRecoverySamples = 0
    private var spikeActive = false
    private var lastSpikeLogUptime: TimeInterval = 0
    private var lastLogContext: AppPerformanceLogContext?

    @discardableResult
    func beginSampling(context: AppPerformanceLogContext) -> String {
        if diagnosticSessionActive {
            stop(context: lastLogContext, reason: "context-restart")
        }
        resetBaselines()
        diagnosticSessionID = String(UUID().uuidString.prefix(8))
        diagnosticSequence = 0
        diagnosticSessionActive = true
        recentCPUValues.removeAll(keepingCapacity: true)
        consecutiveRecoverySamples = 0
        spikeActive = false
        lastSpikeLogUptime = 0
        lastLogContext = context
        Logger.shared.log(
            "perf event=begin sid=\(diagnosticSessionID) launchMs=\(launchElapsedMilliseconds) overlay=visible \(context.fields)",
            type: "Performance"
        )
        _ = sample()
        return diagnosticSessionID
    }

    func stop(
        sessionID: String? = nil,
        context: AppPerformanceLogContext? = nil,
        reason: String = "stopped"
    ) {
        if let sessionID, sessionID != diagnosticSessionID { return }
        if diagnosticSessionActive {
            let fields = (context ?? lastLogContext)?.fields ?? "surface=unknown"
            Logger.shared.log(
                "perf event=end sid=\(diagnosticSessionID) seq=\(diagnosticSequence) launchMs=\(launchElapsedMilliseconds) reason=\(reason) \(fields)",
                type: "Performance"
            )
        }
        diagnosticSessionActive = false
        resetBaselines()
    }

    func sampleNow(context: AppPerformanceLogContext, sessionID: String) {
        guard diagnosticSessionActive, sessionID == diagnosticSessionID else { return }
        let sampled = sample()
        diagnosticSequence += 1

        if lastLogContext != context {
            Logger.shared.log(
                "perf event=context sid=\(diagnosticSessionID) seq=\(diagnosticSequence) launchMs=\(launchElapsedMilliseconds) \(context.fields)",
                type: "Performance"
            )
            lastLogContext = context
            recentCPUValues.removeAll(keepingCapacity: true)
            spikeActive = false
            consecutiveRecoverySamples = 0
        }

        guard let cpu = sampled.cpuPercent else { return }
        let baseline = median(recentCPUValues)
        let relativeSpike = baseline.map { cpu >= 20 && cpu - $0 >= 15 } ?? false
        let thresholdSpike = cpu >= 30 || relativeSpike
        let now = ProcessInfo.processInfo.systemUptime

        if thresholdSpike, !spikeActive || now - lastSpikeLogUptime >= 10 {
            Logger.shared.log(
                "perf event=spike sid=\(diagnosticSessionID) seq=\(diagnosticSequence) launchMs=\(launchElapsedMilliseconds) \(metricFields(sampled, baseline: baseline)) \(context.fields)",
                type: "Performance"
            )
            spikeActive = true
            consecutiveRecoverySamples = 0
            lastSpikeLogUptime = now
        } else if spikeActive {
            let recoveryCeiling = (baseline ?? 10) + 5
            consecutiveRecoverySamples = cpu <= recoveryCeiling ? consecutiveRecoverySamples + 1 : 0
            if consecutiveRecoverySamples >= 3 {
                Logger.shared.log(
                    "perf event=recovery sid=\(diagnosticSessionID) seq=\(diagnosticSequence) launchMs=\(launchElapsedMilliseconds) \(metricFields(sampled, baseline: baseline)) \(context.fields)",
                    type: "Performance"
                )
                spikeActive = false
                consecutiveRecoverySamples = 0
            }
        }

        if diagnosticSequence.isMultiple(of: 5) {
            Logger.shared.log(
                "perf event=sample sid=\(diagnosticSessionID) seq=\(diagnosticSequence) launchMs=\(launchElapsedMilliseconds) \(metricFields(sampled, baseline: baseline)) \(context.fields)",
                type: "Performance"
            )
        }

        recentCPUValues.append(cpu)
        if recentCPUValues.count > 10 {
            recentCPUValues.removeFirst(recentCPUValues.count - 10)
        }
    }

    private func resetBaselines() {
        lastCPUProcessTime = nil
        lastCPUWallTime = nil
        snapshot = AppPerformanceSnapshot()
    }

    @discardableResult
    private func sample() -> AppPerformanceSnapshot {
        let cpuPercent = processCPUUsagePercent()
        let cpuText = cpuPercent.map { String(format: "%.0f%%", $0) } ?? "Measuring…"
        let memoryFootprintBytes = processMemoryFootprintBytes()
        let ramText = memoryFootprintBytes.map(formatMemory) ?? "n/a"
        let sampled = AppPerformanceSnapshot(
            cpuPercent: cpuPercent,
            memoryFootprintBytes: memoryFootprintBytes,
            cpuText: cpuText,
            ramText: ramText,
            thermalState: ProcessInfo.processInfo.thermalState,
            lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        snapshot = sampled
        return sampled
    }

    private var launchElapsedMilliseconds: Int {
        AppPerformanceRuntimeContext.shared.launchElapsedMilliseconds
    }

    private func metricFields(_ snapshot: AppPerformanceSnapshot, baseline: Double?) -> String {
        let cpu = snapshot.cpuPercent.map { String(format: "%.1f", $0) } ?? "na"
        let ramMB = snapshot.memoryFootprintBytes.map { String(format: "%.1f", Double($0) / 1_048_576.0) } ?? "na"
        let median = baseline.map { String(format: "%.1f", $0) } ?? "na"
        return "cpuCore=\(cpu) cpuMedian=\(median) ramMB=\(ramMB) thermal=\(thermalName(snapshot.thermalState)) power=\(snapshot.lowPowerModeEnabled ? "low" : "normal")"
    }

    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func processCPUUsagePercent() -> Double? {
#if canImport(Darwin)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }

        let userTime = TimeInterval(usage.ru_utime.tv_sec) + TimeInterval(usage.ru_utime.tv_usec) / 1_000_000.0
        let systemTime = TimeInterval(usage.ru_stime.tv_sec) + TimeInterval(usage.ru_stime.tv_usec) / 1_000_000.0
        let processTime = userTime + systemTime
        let wallTime = ProcessInfo.processInfo.systemUptime

        guard let previousProcessTime = lastCPUProcessTime,
              let previousWallTime = lastCPUWallTime else {
            lastCPUProcessTime = processTime
            lastCPUWallTime = wallTime
            return nil
        }

        let wallDelta = wallTime - previousWallTime
        let processDelta = processTime - previousProcessTime
        lastCPUProcessTime = processTime
        lastCPUWallTime = wallTime
        guard wallDelta > 0.05, processDelta >= 0 else { return nil }
        return min(max((processDelta / wallDelta) * 100.0, 0), 999)
#else
        return nil
#endif
    }

    private func processMemoryFootprintBytes() -> UInt64? {
#if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integerPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
#else
        return nil
#endif
    }

    private func formatMemory(_ bytes: UInt64) -> String {
        String(format: "%.0f MB", Double(bytes) / 1_048_576.0)
    }
}

struct AppPerformanceOverlay: View {
    let snapshot: AppPerformanceSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            row("CPU", snapshot.cpuText)
            row("RAM", snapshot.ramText)
            row("Thermal", thermalName)
            row("Power", snapshot.lowPowerModeEnabled ? "Low Power" : "Normal")
        }
        .frame(width: isTvOS ? 310 : 150, alignment: .leading)
        .padding(.horizontal, isTvOS ? 18 : 10)
        .padding(.vertical, isTvOS ? 15 : 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(valueColor(label: label, value: value))
        }
        .font(.system(size: isTvOS ? 22 : 11, weight: .semibold, design: .monospaced))
        .lineLimit(1)
    }

    private var thermalName: String {
        switch snapshot.thermalState {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    private func valueColor(label: String, value: String) -> Color {
        if label == "Thermal" {
            switch snapshot.thermalState {
            case .nominal: return .green
            case .fair: return .yellow
            case .serious: return .orange
            case .critical: return .red
            @unknown default: return .white
            }
        }
        if label == "Power", snapshot.lowPowerModeEnabled { return .yellow }
        if value == "n/a" || value == "Measuring…" { return .white.opacity(0.7) }
        return .white
    }
}

