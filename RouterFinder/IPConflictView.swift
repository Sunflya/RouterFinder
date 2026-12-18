import SwiftUI

struct IPConflictView: View {
    @State private var report: IPConflictReport?
    @State private var isScanning = false
    @State private var progress: Double = 0
    @State private var progressText = ""

    var body: some View {
        List {
            Section {
                Button {
                    scan()
                } label: {
                    HStack {
                        Image(systemName: isScanning ? "hourglass" : "exclamationmark.triangle")
                        Text(isScanning ? "正在检测…" : "检测 IP 冲突")
                    }
                }
                .disabled(isScanning)

                if isScanning {
                    ProgressView(value: progress)
                    Text(progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("通过多轮 UDP 探测触发 ARP 解析，比对 IP 与 MAC 的映射关系来发现冲突。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let report = report {
                Section("检测概况") {
                    LabeledContent("本机地址", value: report.localIP)
                    LabeledContent("本机 MAC", value: report.localMAC ?? "未知")
                    LabeledContent("探测 IP 数", value: "\(report.checkedIPs)")
                    LabeledContent("ARP 条目", value: "\(report.arpEntries)")
                    Text(report.diagnostic)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("冲突线索（\(report.conflicts.count)）") {
                    if report.conflicts.isEmpty {
                        Text("未发现冲突。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(report.conflicts) { conflict in
                            ConflictRow(conflict: conflict)
                        }
                    }
                }
            }
        }
        .navigationTitle("IP 冲突检测")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func scan() {
        guard let info = NetworkInfo.detect() else {
            report = IPConflictReport(diagnostic: "未检测到 Wi-Fi 连接，请连接局域网后重试。")
            return
        }
        isScanning = true
        progress = 0
        progressText = "准备探测…"

        Task.detached(priority: .utility) { [self] in
            let result = await IPConflictScanner.detect(networkInfo: info) { value, text in
                DispatchQueue.main.async {
                    self.progress = value
                    self.progressText = text
                }
            }
            DispatchQueue.main.async {
                self.report = result
                self.isScanning = false
            }
        }
    }
}

private struct ConflictRow: View {
    let conflict: IPConflict

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: conflict.isCritical ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(conflict.isCritical ? .red : .orange)
                Text(conflict.kind.rawValue)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(conflict.isCritical ? .red : .orange)
            }
            Text(conflict.title)
                .font(.headline)
            Text("MAC：" + conflict.macs.joined(separator: ", "))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Text(conflict.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}
