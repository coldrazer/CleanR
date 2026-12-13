import SwiftUI
import AppKit
import CleanRKit

/// Optimization → Resource Hogs (issue #51). Lists the busiest processes on the
/// machine — GUI apps and background processes alike — with CPU, memory and GPU
/// activity, and offers a confirmed Stop plus a way to Start what was stopped.
struct ResourceHogsView: View {
    @State private var rows: [ResourceHogRow] = []
    @State private var stopped: [StoppedProcess] = []
    @State private var sortBy: ResourceHogsPolicy.SortKey = .cpu
    @State private var isLoading = true
    @State private var pendingStop: ResourceHogRow?
    @State private var showStopConfirm = false
    @State private var showBulkConfirm = false
    @State private var statusMessage: String?
    @State private var showStatus = false
    @State private var cpuThreshold: Double = 5
    @State private var gpuUtilization: Double = 0

    private let collector = ProcessStatsCollector()
    private let listLimit = 40

    /// Everything a bulk stop would act on right now.
    private var bulkTargets: [ResourceHogRow] {
        ResourceHogsPolicy.bulkStopTargets(rows, cpuThreshold: cpuThreshold)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            content
        }
        .task {
            await collector.refreshLaunchdSnapshot()
            await refresh()
            // CPU% needs a second sample; one beat later fills real numbers.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await refresh()
            }
        }
        .onChange(of: sortBy) { _, _ in
            Task { await refresh() }
        }
        .alert(stopTitle, isPresented: $showStopConfirm) {
            Button(L10n.tr("取消", "Cancel", "Отмена"), role: .cancel) {
                pendingStop = nil
            }
            Button(L10n.tr("停止", "Stop", "Остановить"), role: .destructive) {
                stopPending()
            }
        } message: {
            Text(L10n.tr(
                "未保存的工作可能会丢失。",
                "Unsaved work may be lost.",
                "Несохранённая работа может быть потеряна."
            ))
        }
        .alert(bulkTitle, isPresented: $showBulkConfirm) {
            Button(L10n.tr("取消", "Cancel", "Отмена"), role: .cancel) {}
            Button(L10n.tr("全部停止", "Stop All", "Остановить все"), role: .destructive) {
                stopAll()
            }
        } message: {
            Text(bulkMessage)
        }
        .alert(statusMessage ?? "", isPresented: $showStatus) {
            Button("OK") { showStatus = false }
        }
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: 12) {
            Picker(L10n.tr("排序", "Sort", "Сортировка"), selection: $sortBy) {
                Text(L10n.tr("CPU", "CPU", "CPU")).tag(ResourceHogsPolicy.SortKey.cpu)
                Text(L10n.tr("内存", "Memory", "Память")).tag(ResourceHogsPolicy.SortKey.memory)
                Text(L10n.tr("GPU", "GPU", "GPU")).tag(ResourceHogsPolicy.SortKey.gpu)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)

            Picker(L10n.tr("阈值", "Threshold", "Порог"), selection: $cpuThreshold) {
                Text("3%").tag(3.0)
                Text("5%").tag(5.0)
                Text("10%").tag(10.0)
                Text("20%").tag(20.0)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220)
            .help(L10n.tr(
                "批量停止的 CPU 阈值",
                "CPU threshold for Stop All",
                "Порог CPU для остановки всех"
            ))

            Spacer()

            Text(gpuSummary)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Button {
                showBulkConfirm = true
            } label: {
                Label(
                    L10n.tr("停止全部", "Stop All", "Остановить все") + " (\(bulkTargets.count))",
                    systemImage: "stop.circle"
                )
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(bulkTargets.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var gpuSummary: String {
        String(
            format: L10n.tr("GPU %.0f%%", "GPU %.0f%%", "GPU %.0f%%"),
            gpuUtilization
        )
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if isLoading && rows.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                ProgressView().controlSize(.large).tint(.primary)
                Text(L10n.tr("正在读取进程…", "Reading processes…", "Чтение процессов…"))
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.6))
                Spacer()
            }
        } else if rows.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 32))
                    .foregroundStyle(.tertiary)
                Text(L10n.tr("没有可显示的进程", "No processes to show", "Нет процессов для отображения"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            List {
                if !stopped.isEmpty {
                    Section(L10n.tr("已停止", "Stopped", "Остановленные")) {
                        ForEach(stopped) { item in
                            StoppedRowView(item: item) { startAgain(item) }
                        }
                    }
                }

                Section(L10n.tr("运行中", "Running", "Запущенные")) {
                    ForEach(rows) { row in
                        ResourceHogRowView(row: row) {
                            pendingStop = row
                            showStopConfirm = true
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: - Data

    @MainActor
    private func refresh() async {
        let stats = await collector.getProcessStats()
        let snapshots = stats.map {
            ResourceHogSnapshot(
                pid: $0.id,
                name: $0.name,
                cpuPercent: $0.cpuPercent,
                memoryBytes: $0.memoryBytes,
                bundleIdentifier: $0.bundleIdentifier,
                executablePath: $0.executablePath,
                uid: $0.uid,
                agentLabel: $0.agentLabel,
                isUserAgent: $0.isUserAgent,
                gpuShare: $0.gpuShare
            )
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        rows = ResourceHogsPolicy.rows(
            from: snapshots,
            sortBy: sortBy,
            limit: listLimit,
            selfPID: selfPID,
            ancestors: ProcessControl.ancestorPIDs(of: selfPID)
        )
        gpuUtilization = await collector.gpuDeviceUtilization()
        isLoading = false
    }

    // MARK: - Actions

    private var stopTitle: String {
        L10n.tr(
            "停止 \(pendingStop?.snapshot.name ?? "")？",
            "Stop \(pendingStop?.snapshot.name ?? "")?",
            "Остановить \(pendingStop?.snapshot.name ?? "")?"
        )
    }

    private var bulkTitle: String {
        L10n.tr(
            "停止 \(bulkTargets.count) 个进程？",
            "Stop \(bulkTargets.count) processes?",
            "Остановить процессов: \(bulkTargets.count)?"
        )
    }

    private var bulkMessage: String {
        let names = bulkTargets.prefix(8).map(\.snapshot.name).joined(separator: ", ")
        let more = bulkTargets.count > 8
            ? L10n.tr(" 等", " and more", " и другие")
            : ""
        return L10n.tr(
            "将停止：\(names)\(more)。系统进程已自动排除，未保存的工作可能会丢失。",
            "Will stop: \(names)\(more). System processes are excluded automatically; unsaved work may be lost.",
            "Будут остановлены: \(names)\(more). Системные процессы исключены автоматически; несохранённая работа может быть потеряна."
        )
    }

    private func stopPending() {
        guard let row = pendingStop else { return }
        pendingStop = nil
        stop(row)
    }

    private func stopAll() {
        for row in bulkTargets { stop(row) }
        Task { await refresh() }
    }

    private func stop(_ row: ResourceHogRow) {
        let snapshot = row.snapshot
        do {
            try ProcessControl.stop(pid: snapshot.pid, expectedPath: snapshot.executablePath)
        } catch {
            present(error.localizedDescription)
            return
        }

        // Record what is needed to bring it back before it disappears from the
        // next scan. The plist path has to come from the collector: without it
        // a job that was booted out cannot be reloaded, and Start would fail
        // with a launch error instead of restarting the service.
        Task {
            let plistPath: String?
            if let label = snapshot.agentLabel {
                plistPath = await collector.plistPath(forLabel: label)
            } else {
                plistPath = nil
            }

            let record = StoppedProcess(
                pid: snapshot.pid,
                name: snapshot.name,
                executablePath: snapshot.executablePath,
                appBundlePath: snapshot.executablePath.flatMap(ProcessControl.appBundlePath(fromExecutable:)),
                agentLabel: snapshot.agentLabel,
                agentPlistPath: plistPath
            )
            if !stopped.contains(where: { $0.pid == record.pid }) {
                stopped.insert(record, at: 0)
            }
            await refresh()
        }
    }

    private func startAgain(_ item: StoppedProcess) {
        Task {
            do {
                try await ProcessControl.start(item)
                stopped.removeAll { $0.id == item.id }
                try? await Task.sleep(nanoseconds: 800_000_000)
                await refresh()
            } catch {
                present(error.localizedDescription)
            }
        }
    }

    private func present(_ message: String) {
        statusMessage = message
        showStatus = true
    }
}

// MARK: - Rows

private struct ResourceHogRowView: View {
    let row: ResourceHogRow
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            appIcon
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.snapshot.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("PID \(row.snapshot.pid)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    if let label = row.snapshot.agentLabel {
                        Text(label)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            metric(String(format: "%.1f%%", row.snapshot.cpuPercent), width: 56)
            metric(FileSizeFormatter.format(row.snapshot.memoryBytes), width: 64)
            metric(
                row.snapshot.gpuShare > 0
                    ? String(format: "%.0f%%", row.snapshot.gpuShare * 100)
                    : "—",
                width: 48
            )
            .help(L10n.tr(
                "近期 GPU 提交轮询中该进程所占的比例，并非 GPU 占用时间。",
                "Share of recent GPU submission polls, not GPU time.",
                "Доля последних опросов отправки GPU, а не время GPU."
            ))

            if row.canQuit {
                Button(L10n.tr("停止", "Stop", "Остановить"), action: onStop)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(width: 52)
                    .help(blockReason)
            }
        }
        .padding(.vertical, 2)
    }

    private var blockReason: String {
        switch row.decision.reason {
        case .criticalProcess:
            return L10n.tr("系统核心进程，无法停止", "Core system process — cannot stop", "Системный процесс — нельзя остановить")
        case .selfProcess:
            return L10n.tr("这是 CleanR 本身", "This is CleanR itself", "Это сам CleanR")
        case .ancestorProcess:
            return L10n.tr("CleanR 的上级进程", "A parent of CleanR", "Родительский процесс CleanR")
        case .protectedBundleID:
            return L10n.tr("受保护，无法停止", "Protected — cannot stop", "Защищён — нельзя остановить")
        case .systemPath:
            return L10n.tr("系统路径，无法停止", "System path — cannot stop", "Системный путь — нельзя остановить")
        case .notOnAllowlist:
            return L10n.tr("不在允许停止的范围内", "Not in a location this app will stop", "Не входит в список разрешённых")
        case .rootOwned:
            return L10n.tr("root 进程，无法停止", "Owned by root — cannot stop", "Процесс root — нельзя остановить")
        case nil:
            return ""
        }
    }

    private func metric(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing)
    }

    @ViewBuilder
    private var appIcon: some View {
        if let bid = row.snapshot.bundleIdentifier,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                .resizable()
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 20))
                .foregroundStyle(.tertiary)
        }
    }
}

private struct StoppedRowView: View {
    let item: StoppedProcess
    let onStart: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "stop.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(
                    item.isRestartable
                        ? L10n.tr("已停止", "Stopped", "Остановлен")
                        : L10n.tr("已停止 · 无法重启", "Stopped · cannot restart", "Остановлен · перезапуск невозможен")
                )
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if item.isRestartable {
                Button(L10n.tr("启动", "Start", "Запустить"), action: onStart)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.green)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(width: 52)
            }
        }
        .padding(.vertical, 2)
    }
}
