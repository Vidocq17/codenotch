import SwiftUI

/// The CPU reading's detail, under its ring: how busy each core is and which
/// processes are using the most. It samples while it is on screen and stops
/// when it goes, so a card left closed costs nothing.
struct SystemCPUDetail: View {
    @State private var sampler = SystemProcessSampler()
    @State private var reading: SystemProcessSampler.Snapshot?
    @Environment(\.codenotchAccentColor) private var accentColor
    @Environment(\.tooltipSecondaryInk) private var secondaryInk
    @Environment(\.typographyScale) private var typographyScale

    /// Two seconds: a list that reorders faster than it can be read is noise.
    private static let interval: UInt64 = 2_000_000_000

    /// "Cores · 8 (4 performance, 4 efficiency)" on Apple Silicon. Read once:
    /// the layout does not change while the Mac runs.
    private static let coresTitle: String = {
        let total = ProcessInfo.processInfo.activeProcessorCount
        let performance = SystemProcessSampler.sysctlInt("hw.perflevel0.logicalcpu")
        let efficiency = SystemProcessSampler.sysctlInt("hw.perflevel1.logicalcpu")
        guard let performance, let efficiency else {
            return "\(L10n.t("Cores")) · \(total)"
        }
        return "\(L10n.t("Cores")) · \(total) (\(performance) \(L10n.t("performance")), "
            + "\(efficiency) \(L10n.t("efficiency")))"
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Self.coresTitle)
                .foregroundStyle(secondaryInk)
                .padding(.top, NotchLayout.headerToBlock)
            coreStrip
                .padding(.top, NotchLayout.sessionRowGap)
            Text(L10n.t("Top processes"))
                .foregroundStyle(secondaryInk)
                .padding(.top, NotchLayout.blockSpacing)
            VStack(spacing: NotchLayout.sessionRowGap) {
                // Always the same number of rows, so the card keeps the height
                // it was solved for while the list fills in.
                ForEach(0..<SystemProcessSampler.processCount, id: \.self) { index in
                    processRow(reading?.processes[safe: index])
                }
            }
            .padding(.top, NotchLayout.sessionRowGap)
        }
        .font(Typography.cardBody(scale: typographyScale))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                reading = await sampler.sample()
                try? await Task.sleep(nanoseconds: Self.interval)
            }
        }
    }

    /// One bar per logical CPU, busiest first. Sorted rather than in kernel
    /// order, so the bars read as a load and never as a guess at which core
    /// is which.
    private var coreStrip: some View {
        let height = NotchLayout.cpuCoreStripHeight(scale: typographyScale)
        let cores = (reading?.cores ?? []).sorted(by: >)
        return HStack(alignment: .bottom, spacing: Design.px(4)) {
            ForEach(Array(cores.enumerated()), id: \.offset) { _, busy in
                ZStack(alignment: .bottom) {
                    Capsule().fill(Palette.barTrack)
                    Capsule().fill(accentColor)
                        .frame(height: max(Design.px(3), height * CGFloat(busy)))
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: height)
    }

    private func processRow(_ process: ProcessLoad?) -> some View {
        let trailing: String
        if let process {
            let percent = Int(process.cpuPercent.rounded())
            trailing = "\(percent) % · \(SystemMetricMath.bytes(process.residentBytes))"
        } else {
            trailing = ""
        }
        return SplitRow(leading: process?.name ?? "", trailing: trailing)
    }
}

private extension SystemProcessSampler {
    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}
