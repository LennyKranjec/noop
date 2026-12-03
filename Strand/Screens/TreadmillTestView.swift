import SwiftUI
import Combine
import StrandAnalytics
import StrandDesign

// TreadmillTestView.swift — the guided VO₂max test. It says what to set on the treadmill now, counts the stage down,
// reads the heart rate from the strap while it walks, and ends by itself at 85 % of HRmax. Without a live heart rate
// the wearer types the treadmill's own reading. Speed and incline can be corrected at any time; what stands there at
// the end of a stage is what the stage is scored with.
//
// TIME COMES FROM THE CLOCK, not from counted ticks, so a locked screen never stretches a stage.

@MainActor
struct TreadmillTestView: View {
    @Environment(\.appModelRef) private var modelRef
    private var model: AppModel { requireAppModel(modelRef) }

    private enum Phase { case idle, running, done }

    @State private var phase: Phase = .idle
    @State private var stageIndex = 0
    @State private var stageStart = Date()
    @State private var now = Date()
    @State private var speed: Double = TreadmillTest.plan[0].speedKmh
    @State private var grade: Double = TreadmillTest.plan[0].gradePercent
    @State private var bpm: Int?
    @State private var samples: [(at: Date, bpm: Int)] = []
    @State private var typedHr = 0
    @State private var readings: [TreadmillTest.Reading] = []
    @State private var result: TreadmillTest.Result?
    @State private var restingHr: Double?
    @State private var saved = false
    @State private var endedBy = ""

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var stage: TreadmillTest.Stage { TreadmillTest.plan[min(stageIndex, TreadmillTest.plan.count - 1)] }
    private var remaining: Int { max(0, stage.seconds - Int(now.timeIntervalSince(stageStart))) }
    private var hrMax: Double { model.profile.zoneHRmaxResolved.bpm }
    private var ceiling: Int { Int(TreadmillTest.ceiling(hrMax: hrMax).rounded()) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TelosSpace.cardGap) {
                switch phase {
                case .idle: intro
                case .running: running
                case .done: finished
                }
            }
            .padding(.horizontal, TelosSpace.pageGutter)
            .padding(.vertical, TelosSpace.l)
        }
        .background(TelosColor.groundGradient.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "VO₂max-Test"))
        .onReceive(ticker) { tick($0) }
        .onReceive(model.$bpm.removeDuplicates()) { bpm = $0 }
        .onAppear { model.startRealtimeHR() }
        .onDisappear {
            model.stopRealtimeHR()
            ScreenIdle.keepAwake(false)
        }
        .task { await loadRestingHr() }
    }

    // MARK: Before

    private var intro: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: "Gehen auf dem Laufband, kein Rennen")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: "Vier Minuten Aufwärmen, dann alle drei Minuten etwas steiler. Die App sagt dir, was du einstellst. Sie endet von selbst bei Puls \(ceiling).")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.textSecondary)
                Text(verbatim: "Halte dich nicht an den Griffen fest. Brich ab bei Schmerzen in der Brust, Schwindel oder starker Atemnot.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.warning)
                Text(verbatim: bpm.map { "Live-Puls: \($0)" } ?? "Kein Live-Puls. Du kannst den Puls während des Tests selbst eintragen.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                if restingHr == nil {
                    Text(verbatim: "Dein Ruhepuls ist noch nicht gemessen. Trag das Band ein paar Nächte, dann kann die App rechnen.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.warning)
                }
                Button { start() } label: {
                    Text(verbatim: "Testlauf starten").frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(restingHr == nil)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: During

    private var running: some View {
        VStack(alignment: .leading, spacing: TelosSpace.cardGap) {
            StrandCard {
                VStack(alignment: .leading, spacing: TelosSpace.m) {
                    Text(verbatim: stage.isWarmup ? "Aufwärmen" : "Stufe \(stageIndex) von \(TreadmillTest.plan.count - 1)")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textSecondary)
                    Text(verbatim: String(format: "%d:%02d", remaining / 60, remaining % 60))
                        .telosNumeral(.hero)
                        .foregroundStyle(TelosColor.textPrimary)
                    Text(verbatim: "Stell jetzt ein:")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                    setting("Tempo", String(format: "%.1f km/h", speed), $speed, 0.1, TreadmillTest.speedRange)
                    setting("Steigung", String(format: "%.1f %%", grade), $grade, 0.5, TreadmillTest.gradeRange)
                }
            }
            StrandCard {
                VStack(alignment: .leading, spacing: TelosSpace.s) {
                    Text(verbatim: "Puls")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textSecondary)
                    Text(verbatim: heartText)
                        .telosNumeral(.numeralL)
                        .foregroundStyle(TelosColor.heart)
                    if bpm == nil {
                        Stepper(value: $typedHr, in: 0...220, step: 1) {
                            Text(verbatim: "Puls eintragen")
                                .font(TelosType.footnote)
                        }
                        Button { typedHr = max(typedHr, 100) } label: { Text(verbatim: "Bei 100 beginnen") }
                            .font(TelosType.footnote)
                    }
                    Text(verbatim: "Der Test endet bei \(ceiling).")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                }
            }
            Button(role: .destructive) { finish("Von dir beendet.") } label: {
                Text(verbatim: "Test beenden").frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            }
            .buttonStyle(.bordered)
        }
    }

    private var heartText: String {
        if let bpm { return String(bpm) }
        return typedHr > 0 ? String(typedHr) : TelosType.absent
    }

    private func setting(_ name: String, _ text: String, _ value: Binding<Double>, _ step: Double,
                         _ range: ClosedRange<Double>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                Text(verbatim: text)
                    .telosNumeral(.numeralM)
                    .foregroundStyle(TelosColor.textPrimary)
            }
            Spacer(minLength: TelosSpace.s)
            Stepper(value: value, in: range, step: step) { Text(verbatim: name) }
                .labelsHidden()
        }
    }

    // MARK: After

    private var finished: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: endedBy)
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                if let result {
                    Text(verbatim: "VO₂max " + String(format: "%.1f", result.vo2max))
                        .telosNumeral(.numeralL)
                        .foregroundStyle(TelosColor.textPrimary)
                    Text(verbatim: "Aus \(result.stages) Stufen, Streuung ±" + String(format: "%.1f", result.spread)
                         + ". Das ist eine Schätzung, kein Labortest.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textSecondary)
                    Button { save(result) } label: {
                        Text(verbatim: saved ? "Gespeichert" : "Ergebnis speichern")
                            .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saved)
                } else {
                    Text(verbatim: "Zu wenig brauchbare Stufen. Es braucht mindestens zwei, in denen dein Puls deutlich über Ruhe liegt.")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textPrimary)
                }
                Button { phase = .idle } label: { Text(verbatim: "Zurück") }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Running it

    private func loadRestingHr() async {
        let rest = model.profile.zoneRestingHR
        guard rest.source != .fallback else { return }
        restingHr = await model.repo.wakingRestingHR(day: Repository.localDayKey(Date()), sleepRestingHR: rest.bpm)
    }

    private func start() {
        readings = []
        result = nil
        saved = false
        begin(stage: 0)
        phase = .running
        ScreenIdle.keepAwake(true)
    }

    private func begin(stage index: Int) {
        stageIndex = index
        stageStart = Date()
        now = stageStart
        samples = []
        speed = TreadmillTest.plan[index].speedKmh
        grade = TreadmillTest.plan[index].gradePercent
        TelosHaptics.play(.select)
    }

    private func tick(_ date: Date) {
        guard phase == .running else { return }
        now = date
        if let bpm { samples.append((at: date, bpm: bpm)) }
        if Double(bpm ?? typedHr) >= TreadmillTest.ceiling(hrMax: hrMax) {
            record()
            finish("Pulsgrenze erreicht.")
        } else if remaining == 0 {
            record()
            if stageIndex + 1 < TreadmillTest.plan.count {
                begin(stage: stageIndex + 1)
            } else {
                finish("Alle Stufen geschafft.")
            }
        }
    }

    /// The stage's reading: the mean of its last minute, or the typed figure. A stage cut short of two minutes has not
    /// settled and is not read.
    private func record() {
        guard !stage.isWarmup, now.timeIntervalSince(stageStart) >= 120 else { return }
        let from = now.addingTimeInterval(-Double(TreadmillTest.readingSeconds))
        let last = samples.filter { $0.at >= from }.map { Double($0.bpm) }
        let hr: Double = last.isEmpty ? Double(typedHr) : last.reduce(0, +) / Double(last.count)
        guard hr > 0 else { return }
        readings.append(TreadmillTest.Reading(speedKmh: speed, gradePercent: grade, heartRate: hr))
    }

    private func finish(_ reason: String) {
        endedBy = reason
        result = restingHr.flatMap { TreadmillTest.result(readings, restingHr: $0, hrMax: hrMax) }
        phase = .done
        ScreenIdle.keepAwake(false)
    }

    private func save(_ result: TreadmillTest.Result) {
        saved = true
        Task { await model.repo.bankTreadmillTest(vo2max: result.vo2max) }
    }
}
