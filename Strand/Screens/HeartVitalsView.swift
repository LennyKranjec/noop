import SwiftUI
import StrandDesign
import StrandAnalytics

// HeartVitalsView.swift — HRV and resting heart rate together (Home → the strip cell that shows both).
//
// The Charge page's own charts and baselines, one under the other. A finger on either one reads the same day
// on both, so a night can be compared at a glance. The full history of each stays one tap away.

struct HeartVitalsView: View {
    @EnvironmentObject private var repo: Repository
    @State private var model: ChargeDetailModel?
    /// The day the charts end on; set together with `model`.
    @State private var dayKey = ""
    @State private var range: ChargeDetailRange = .month
    @State private var day: String?

    var body: some View {
        ScreenScaffold(title: "HRV and resting heart rate", subtitle: "Night by night, against your baseline",
                       topBackground: liquidScaffoldSky()) {
            if let model {
                let window = ChargeTrendWindow(endingOn: dayKey, range: range)
                SegmentedPillControl(ChargeDetailRange.allCases, selection: $range) { $0.label }
                ChargeTrendCard(spec: .metric(.hrv, model, from: window.cutoff), xDomain: window.xDomain,
                                sharedDay: $day)
                ChargeTrendCard(spec: .metric(.restingHr, model, from: window.cutoff), xDomain: window.xDomain,
                                sharedDay: $day)
                Text("Touch and drag along a chart to read a day.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                link(.hrv, key: "hrv")
                link(.restingHr, key: "rhr")
            } else {
                ComingSoon(what: "Reading your nights…")
            }
        }
        .reloadTask(id: repo.refreshSeq) { await load() }
    }

    @MainActor
    private func load() async {
        let box = ChargeDaysBox(days: await repo.chargeHistoryDays())
        let key = Repository.logicalDayKey(Date())
        let built = await runUnescalated(priority: .userInitiated) {
            ChargeDetailBuilder.build(days: box.days, dayKey: key, restPercent: nil)
        }
        dayKey = key
        model = built
    }

    /// The metric's own page, with its whole history.
    @ViewBuilder
    private func link(_ kind: ChargeDriverLine.Kind, key: String) -> some View {
        if let metric = MetricCatalog.all.first(where: { $0.key == key }) {
            NavigationLink {
                MetricDetailView(metric: metric)
            } label: {
                HStack(spacing: TelosSpace.s) {
                    Image(systemName: kind.glyph)
                        .font(TelosType.glyphRow)
                        .foregroundStyle(kind.tint)
                        .accessibilityHidden(true)
                    Text(verbatim: kind.title)
                        .font(TelosType.subhead.weight(.semibold))
                    Spacer(minLength: TelosSpace.s)
                    Image(systemName: "chevron.right")
                        .font(TelosType.glyphChevron)
                        .foregroundStyle(TelosColor.textTertiary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(TelosColor.textPrimary)
                .padding(.horizontal, TelosSpace.l)
                .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                .frostedCardSurface()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
