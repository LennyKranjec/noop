import SwiftUI
import Charts
import Combine
import StrandAnalytics
import StrandDesign
import WhoopStore

// TreadmillTestView.swift — the guided VO₂max test. A FIXED 25-minute walk: warm-up, six stages, cool-down, always
// the same, so weekly tests compare stage by stage. It says what to set on the treadmill (in the treadmill's own
// units), counts each stage down and reads the heart rate from the strap. Above 85 % of HRmax, or on stop, it sends
// the walker straight to the cool-down. Without a live heart rate the wearer types the treadmill's reading. What
// stands in speed and incline at the end of a stage is what the stage is scored with.
//
// TIME COMES FROM THE CLOCK, not from counted ticks, so a locked screen never stretches a stage.
//
// At the end the walk is saved as a normal workout, the stage heart rates are kept to compare with the next test,
// and the VO₂max can be banked.

@MainActor
struct TreadmillTestView: View {
    @Environment(\.appModelRef) private var modelRef
    private var model: AppModel { requireAppModel(modelRef) }

    private enum Phase { case idle, running, done }

    @AppStorage("vo2max.treadmillTest.inclineUnit") private var inclineUnit: TreadmillInclineUnit = .percent
    @AppStorage("vo2max.treadmillTest.speedUnit") private var speedUnit: TreadmillSpeedUnit = .kmh
    /// The treadmill's floor, in its own unit: 0 or 1.
    @AppStorage("vo2max.treadmillTest.lowestIncline") private var lowestIncline: Double = 0
    @AppStorage(TreadmillTestReminder.enabledKey) private var remindSaturday = false

    @State private var phase: Phase = .idle
    @State private var activePlan: [TreadmillTest.Stage] = TreadmillTest.plan
    @State private var stageIndex = 0
    @State private var testStart = Date()
    @State private var stageStart = Date()
    @State private var now = Date()
    @State private var speed: Double = TreadmillTest.plan[0].speedKmh
    @State private var grade: Double = TreadmillTest.plan[0].gradePercent
    @State private var bpm: Int?
    @State private var samples: [(at: Date, bpm: Int)] = []
    @State private var typedHr = 0
    @State private var hrSum = 0.0
    @State private var hrCount = 0
    @State private var hrPeak = 0
    @State private var legs: [(speedKmh: Double, seconds: Double)] = []
    @State private var readings: [TreadmillTest.Reading] = []
    @State private var hearts: [TreadmillTest.StageHeart] = []
    @State private var previous: TreadmillTest.Log?
    @State private var result: TreadmillTest.Result?
    @State private var restingHr: Double?
    @State private var saved = false
    @State private var workoutKm: Double?
    @State private var endedBy = ""
    /// Set when the walker was sent to the cool-down early.
    @State private var alert: String?
    @State private var reminderBlocked = false
    /// Every kept test, oldest first; read on open and after a test, not on every tick.
    @State private var history: [TreadmillTest.Log] = []

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var stage: TreadmillTest.Stage { activePlan[min(stageIndex, activePlan.count - 1)] }
    private var remaining: Int { max(0, stage.seconds - Int(now.timeIntervalSince(stageStart))) }
    private var totalRemaining: Int {
        remaining + activePlan.dropFirst(stageIndex + 1).reduce(0) { $0 + $1.seconds }
    }
    private var nextStage: TreadmillTest.Stage? {
        stageIndex + 1 < activePlan.count ? activePlan[stageIndex + 1] : nil
    }
    private var coolStage: TreadmillTest.Stage { activePlan[activePlan.count - 1] }
    private var hrMax: Double { model.profile.zoneHRmaxResolved.bpm }
    private var ceiling: Int { Int(TreadmillTest.ceiling(hrMax: hrMax).rounded()) }

    /// The treadmill's floor as percent grade.
    private var lowestGrade: Double {
        guard lowestIncline > 0 else { return 0 }
        return inclineUnit == .degrees ? TreadmillTest.gradePercent(fromDegrees: lowestIncline) : lowestIncline
    }
    private var shownPlan: [TreadmillTest.Stage] {
        phase == .idle ? TreadmillTest.planned(lowestGrade: lowestGrade) : activePlan
    }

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
        .tabBarClearance()   // ends above the floating tab bar
        .background(TelosColor.groundGradient.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "VO₂max-Test"))
        .onReceive(ticker) { tick($0) }
        .onReceive(model.$bpm.removeDuplicates()) { bpm = $0 }
        .onAppear { model.startRealtimeHR() }
        .onDisappear {
            model.stopRealtimeHR()
            ScreenIdle.keepAwake(false)
        }
        .task {
            history = TreadmillTestHistory.all()
            await loadRestingHr()
            await TreadmillTestReminder.refresh()
        }
    }

    // MARK: Units

    private func speedText(_ kmh: Double) -> String {
        speedUnit == .mph ? String(format: "%.1f mph", TreadmillTest.mph(fromKmh: kmh))
            : String(format: "%.1f km/h", kmh)
    }

    private func speedAlt(_ kmh: Double) -> String {
        speedUnit == .mph ? String(format: "= %.1f km/h", kmh)
            : String(format: "≈ %.1f mph", TreadmillTest.mph(fromKmh: kmh))
    }

    private func inclineText(_ g: Double) -> String {
        switch inclineUnit {
        case .percent: return String(format: "%.1f %%", g)
        case .degrees: return String(format: "%.1f°", TreadmillTest.degrees(fromGradePercent: g))
        case .level: return String(format: "%.1f", g)
        }
    }

    private func inclineAlt(_ g: Double) -> String {
        let deg = TreadmillTest.degrees(fromGradePercent: g)
        switch inclineUnit {
        case .percent: return String(format: "≈ %.1f°", deg)
        case .degrees: return String(format: "= %.1f %%", g)
        case .level: return String(format: "= %.1f %% ≈ %.1f°", g, deg)
        }
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func stageName(_ index: Int, _ s: TreadmillTest.Stage) -> String {
        switch s.kind {
        case .warmup: return "Aufwärmen"
        case .cooldown: return "Abkühlen"
        case .work: return "Stufe \(index)"
        }
    }

    // MARK: Before

    private var intro: some View {
        VStack(alignment: .leading, spacing: TelosSpace.cardGap) {
            startCard
            if history.count >= 2 {
                progressCard
            }
            planCard
            rulesCard
            treadmillCard
        }
    }

    private var startCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: "Gehen auf dem Laufband, kein Rennen")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: "Fester Ablauf, immer \(TreadmillTest.totalSeconds() / 60) Minuten: aufwärmen, \(TreadmillTest.workStageCount) Stufen zu je drei Minuten, abkühlen. So lässt sich jeder Test mit dem letzten vergleichen.")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.textSecondary)
                Text(verbatim: bpm.map { "Live-Puls: \($0)" } ?? "Kein Live-Puls. Du kannst den Puls während des Tests selbst eintragen.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                if restingHr == nil {
                    Text(verbatim: "Dein Ruhepuls ist noch nicht gemessen. Trag das Band ein paar Nächte, dann kann die App rechnen.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.warning)
                }
                Button { start() } label: {
                    Text(verbatim: "Test starten").frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(restingHr == nil)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planCard: some View {
        let stages = shownPlan
        let walk: [(speedKmh: Double, seconds: Double)] = stages.map { (speedKmh: $0.speedKmh, seconds: Double($0.seconds)) }
        let km = TreadmillTest.distanceMeters(walk) / 1000
        return StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text(verbatim: "Ablauf")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                planHeader
                ForEach(stages.indices, id: \.self) { i in
                    planRow(i, stages[i])
                }
                Divider()
                Text(verbatim: "Gesamt \(TreadmillTest.totalSeconds(stages) / 60) Minuten · " + String(format: "%.2f km", km))
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planHeader: some View {
        HStack(spacing: TelosSpace.s) {
            Text(verbatim: "Stufe").frame(width: 80, alignment: .leading)
            Text(verbatim: "Dauer").frame(width: 44, alignment: .leading)
            Text(verbatim: "Tempo").frame(width: 80, alignment: .leading)
            Text(verbatim: "Steigung")
            Spacer(minLength: 0)
        }
        .font(TelosType.caption)
        .foregroundStyle(TelosColor.textTertiary)
    }

    private func planRow(_ index: Int, _ s: TreadmillTest.Stage) -> some View {
        let current = phase == .running && index == stageIndex
        return HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
            Text(verbatim: stageName(index, s))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 80, alignment: .leading)
            Text(verbatim: "\(s.seconds / 60) min").frame(width: 44, alignment: .leading)
            Text(verbatim: speedText(s.speedKmh))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 80, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: inclineText(s.gradePercent))
                Text(verbatim: inclineAlt(s.gradePercent))
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
            }
            Spacer(minLength: 0)
        }
        .font(TelosType.subhead.monospacedDigit())
        .foregroundStyle(current ? TelosColor.textPrimary : TelosColor.textSecondary)
    }

    private var rulesCard: some View {
        let rules = [
            "Nicht an den Griffen festhalten. Das nimmt dir Arbeit ab und verfälscht das Ergebnis.",
            "Gleiche Tageszeit wie beim letzten Test.",
            "Zwei Stunden vorher kein Koffein.",
            "Nicht am Tag nach einem harten Training.",
            "Immer gehen, nie laufen, auch auf den steilen Stufen.",
        ]
        return StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text(verbatim: "Damit es vergleichbar bleibt")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                ForEach(rules, id: \.self) { rule in
                    Text(verbatim: "• " + rule)
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textSecondary)
                }
                Text(verbatim: "Über Puls \(ceiling) (85 % deines HFmax), bei Schmerzen in der Brust, Schwindel oder starker Atemnot: sofort auf die Abkühl-Werte und langsam weitergehen.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.warning)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var treadmillCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: "Dein Laufband")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    fieldLabel("Steigung am Laufband")
                    Picker(selection: $inclineUnit) {
                        ForEach(TreadmillInclineUnit.allCases) { unit in
                            Text(verbatim: unit.label).tag(unit)
                        }
                    } label: {
                        Text(verbatim: "Steigung am Laufband")
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    Text(verbatim: "Zeigt dein Laufband nur eine Zahl wie 5.0, ist das fast immer Prozent: 5 m Höhe auf 100 m, also etwa 2.9°, nicht 50 %. Grad zeigen nur wenige Geräte.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                }
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    fieldLabel("Tempo")
                    Picker(selection: $speedUnit) {
                        ForEach(TreadmillSpeedUnit.allCases) { unit in
                            Text(verbatim: unit.label).tag(unit)
                        }
                    } label: {
                        Text(verbatim: "Tempo")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    fieldLabel("Niedrigste Steigung")
                    Picker(selection: $lowestIncline) {
                        Text(verbatim: "0").tag(0.0)
                        Text(verbatim: "1.0").tag(1.0)
                    } label: {
                        Text(verbatim: "Niedrigste Steigung")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(verbatim: "Beginnt dein Laufband bei 1.0, laufen Aufwärmen und Abkühlen auf 1.0. Die Stufen bleiben gleich.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                }
                Toggle(isOn: reminderBinding) {
                    Text(verbatim: "Samstags erinnern")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textPrimary)
                }
                Text(verbatim: "Samstag um 9 Uhr, außer du hast in den sechs Tagen davor schon getestet.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                if reminderBlocked && remindSaturday {
                    Button { NotificationPermission.openSettings() } label: {
                        Text(verbatim: "Mitteilungen sind aus. In den Einstellungen erlauben")
                            .font(TelosType.footnote)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(verbatim: text)
            .font(TelosType.caption)
            .foregroundStyle(TelosColor.textTertiary)
    }

    private var reminderBinding: Binding<Bool> {
        Binding(get: { remindSaturday }, set: { on in
            remindSaturday = on
            Task {
                if on {
                    let status = await NotificationPermission.requestFromUserAction()
                    reminderBlocked = !NotificationPermission.delivers(status)
                }
                await TreadmillTestReminder.refresh()
            }
        })
    }

    // MARK: During

    private var running: some View {
        VStack(alignment: .leading, spacing: TelosSpace.cardGap) {
            if let message = alert {
                alertCard(message)
            }
            stageCard
            heartCard
            Button(role: .destructive) { stop() } label: {
                Text(verbatim: stage.isCooldown ? "Test beenden" : "Abbrechen und abkühlen")
                    .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            }
            .buttonStyle(.bordered)
            planCard
        }
    }

    private func alertCard(_ message: String) -> some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text(verbatim: message)
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.critical)
                Text(verbatim: "Jetzt einstellen: " + speedText(coolStage.speedKmh) + " · "
                     + inclineText(coolStage.gradePercent) + ". Langsam weitergehen, nicht abrupt stehen bleiben.")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.textPrimary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var stageTitle: String {
        switch stage.kind {
        case .warmup: return "Aufwärmen"
        case .cooldown: return "Abkühlen"
        case .work: return "Stufe \(stageIndex) von \(TreadmillTest.workStageCount)"
        }
    }

    private var stageCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: stageTitle)
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.textSecondary)
                Text(verbatim: clock(remaining))
                    .telosNumeral(.hero)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: "Gesamt noch " + clock(totalRemaining))
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                Text(verbatim: "Stell jetzt ein:")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                setting("Tempo", speedText(speed), speedAlt(speed), speedBinding, 0.1, speedBounds)
                setting("Steigung", inclineText(grade), inclineAlt(grade), gradeBinding, 0.5, gradeBounds)
                if let next = nextStage {
                    Text(verbatim: "Danach: " + speedText(next.speedKmh) + " · " + inclineText(next.gradePercent))
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textSecondary)
                }
                Text(verbatim: "Nicht festhalten. Immer gehen, nie laufen.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.warning)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var heartCard: some View {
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
                Text(verbatim: "Über \(ceiling): sofort abkühlen.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
            }
        }
    }

    private var heartText: String {
        if let bpm { return String(bpm) }
        return typedHr > 0 ? String(typedHr) : TelosType.absent
    }

    /// Speed in the chosen unit; the engine keeps km/h.
    private var speedBinding: Binding<Double> {
        guard speedUnit == .mph else { return $speed }
        return Binding(get: { TreadmillTest.mph(fromKmh: speed) },
                       set: { speed = TreadmillTest.kmh(fromMph: $0) })
    }

    private var speedBounds: ClosedRange<Double> {
        guard speedUnit == .mph else { return TreadmillTest.speedRange }
        let low = TreadmillTest.mph(fromKmh: TreadmillTest.speedRange.lowerBound)
        let high = TreadmillTest.mph(fromKmh: TreadmillTest.speedRange.upperBound)
        return low...high
    }

    /// Incline in the chosen unit; the engine keeps percent grade.
    private var gradeBinding: Binding<Double> {
        guard inclineUnit == .degrees else { return $grade }
        return Binding(get: { TreadmillTest.degrees(fromGradePercent: grade) },
                       set: { grade = TreadmillTest.gradePercent(fromDegrees: $0) })
    }

    private var gradeBounds: ClosedRange<Double> {
        guard inclineUnit == .degrees else { return TreadmillTest.gradeRange }
        let low = TreadmillTest.degrees(fromGradePercent: TreadmillTest.gradeRange.lowerBound)
        let high = TreadmillTest.degrees(fromGradePercent: TreadmillTest.gradeRange.upperBound)
        return low...high
    }

    private func setting(_ name: String, _ text: String, _ alt: String, _ value: Binding<Double>, _ step: Double,
                         _ range: ClosedRange<Double>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                Text(verbatim: text)
                    .telosNumeral(.numeralM)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: alt)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
            }
            Spacer(minLength: TelosSpace.s)
            Stepper(value: value, in: range, step: step) { Text(verbatim: name) }
                .labelsHidden()
        }
    }

    // MARK: After

    private var finished: some View {
        VStack(alignment: .leading, spacing: TelosSpace.cardGap) {
            resultCard
            if !hearts.isEmpty {
                heartsCard
            }
            if history.count >= 2 {
                progressCard
            }
            Button { phase = .idle } label: { Text(verbatim: "Zurück") }
        }
    }

    private var resultCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: endedBy)
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                if let result {
                    Text(verbatim: "VO₂max " + String(format: "%.1f", result.vo2max) + " ±" + String(format: "%.1f", result.spread))
                        .telosNumeral(.numeralL)
                        .foregroundStyle(TelosColor.textPrimary)
                    Text(verbatim: "Median aus \(result.stages) Stufen, ± ist die Streuung zwischen ihnen. Das ist eine Schätzung, kein Labortest.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textSecondary)
                    Button { save(result) } label: {
                        Text(verbatim: saved ? "Gespeichert" : "VO₂max speichern")
                            .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saved)
                } else {
                    Text(verbatim: "Zu wenig brauchbare Stufen für einen VO₂max. Es braucht mindestens zwei, in denen dein Puls deutlich über Ruhe und unter der Grenze liegt.")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textPrimary)
                }
                if let km = workoutKm {
                    Text(verbatim: "Als Training gespeichert: Laufband gehen, " + String(format: "%.2f km", km) + ".")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var heartsCard: some View {
        let changes = TreadmillTest.compare(hearts, with: previous?.stages ?? [])
        return StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text(verbatim: "Puls pro Stufe")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: comparisonSummary(changes))
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                heartsHeader
                ForEach(hearts.indices, id: \.self) { i in
                    heartRow(hearts[i], changes[i])
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var heartsHeader: some View {
        HStack(spacing: TelosSpace.s) {
            Text(verbatim: "Stufe").frame(width: 56, alignment: .leading)
            Text(verbatim: "Steigung").frame(width: 72, alignment: .leading)
            Text(verbatim: "Heute").frame(width: 48, alignment: .trailing)
            Text(verbatim: "Zuletzt").frame(width: 56, alignment: .trailing)
            Text(verbatim: "Δ").frame(width: 40, alignment: .trailing)
            Spacer(minLength: 0)
        }
        .font(TelosType.caption)
        .foregroundStyle(TelosColor.textTertiary)
    }

    private func heartRow(_ h: TreadmillTest.StageHeart, _ c: TreadmillTest.StageChange) -> some View {
        HStack(spacing: TelosSpace.s) {
            Text(verbatim: "\(h.stage)").frame(width: 56, alignment: .leading)
            Text(verbatim: inclineText(h.gradePercent))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 72, alignment: .leading)
            Text(verbatim: String(format: "%.0f", c.now)).frame(width: 48, alignment: .trailing)
            Text(verbatim: c.before.map { String(format: "%.0f", $0) } ?? TelosType.absent)
                .frame(width: 56, alignment: .trailing)
            Text(verbatim: c.delta.map { String(format: "%+.0f", $0) } ?? TelosType.absent)
                .foregroundStyle(deltaColor(c.delta))
                .frame(width: 40, alignment: .trailing)
            Spacer(minLength: 0)
        }
        .font(TelosType.subhead.monospacedDigit())
        .foregroundStyle(TelosColor.textPrimary)
    }

    /// Lower at the same work is fitter.
    private func deltaColor(_ delta: Double?) -> Color {
        guard let delta else { return TelosColor.textTertiary }
        if delta <= -1 { return TelosColor.positive }
        if delta >= 1 { return TelosColor.warning }
        return TelosColor.textSecondary
    }

    private func comparisonSummary(_ changes: [TreadmillTest.StageChange]) -> String {
        guard let previous else {
            return "Erster Test mit Puls pro Stufe. Beim nächsten Test steht hier der Vergleich."
        }
        let day = previous.at.formatted(.dateTime.day().month())
        guard let mean = TreadmillTest.meanChange(changes) else {
            return "Keine Stufe mit gleichem Tempo und gleicher Steigung wie am \(day)."
        }
        if mean <= -1 {
            return "Bei gleicher Belastung im Schnitt \(Int((-mean).rounded())) Schläge weniger als am \(day). Weniger Puls für dieselbe Arbeit heißt fitter."
        }
        if mean >= 1 {
            return "Im Schnitt \(Int(mean.rounded())) Schläge mehr als am \(day). Schlaf, Stress, Koffein oder ein harter Vortag heben den Puls auch."
        }
        return "Praktisch gleich wie am \(day)."
    }

    // MARK: Over all tests

    private var progressCard: some View {
        let course = TreadmillTest.vo2Course(history)
        let series = TreadmillTest.stageSeries(history).filter { $0.points.count >= 2 }
        let progress = TreadmillTest.progress(history)
        return StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Text(verbatim: "Verlauf")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: progressSummary(progress))
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                if course.count >= 2 {
                    vo2Chart(course)
                }
                if !series.isEmpty {
                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        Text(verbatim: "Puls pro Stufe über die Tests")
                            .font(TelosType.subhead)
                            .foregroundStyle(TelosColor.textPrimary)
                        Text(verbatim: "Nur bei gleichem Tempo und gleicher Steigung. Weniger Puls für dieselbe Arbeit heißt fitter.")
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                        ForEach(series.indices, id: \.self) { i in
                            stageTrendRow(series[i])
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private struct Whisker {
        let at: Date
        let low: Double
        let high: Double
    }

    private func whiskers(_ course: [TreadmillTest.VO2Point]) -> [Whisker] {
        var out: [Whisker] = []
        for p in course {
            if let s = p.spread { out.append(Whisker(at: p.at, low: p.vo2max - s, high: p.vo2max + s)) }
        }
        return out
    }

    /// VO₂max per test, the stage spread as whiskers. A tap opens the scrubbable detail with date and value.
    private func vo2Chart(_ course: [TreadmillTest.VO2Point]) -> some View {
        let bars = whiskers(course)
        let values: [Double] = course.map { $0.vo2max } + bars.map { $0.low } + bars.map { $0.high }
        let domain = paddedDomain(values, minPad: 1)
        return VStack(alignment: .leading, spacing: TelosSpace.xs) {
            Text(verbatim: "VO₂max je Test, Strich = Streuung der Stufen")
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
            Chart {
                ForEach(bars.indices, id: \.self) { i in
                    RuleMark(x: .value("Datum", bars[i].at),
                             yStart: .value("Von", bars[i].low),
                             yEnd: .value("Bis", bars[i].high))
                        .foregroundStyle(TelosColor.mint.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                ForEach(course.indices, id: \.self) { i in
                    LineMark(x: .value("Datum", course[i].at), y: .value("VO₂max", course[i].vo2max))
                        .foregroundStyle(TelosColor.mint)
                        .lineStyle(StrokeStyle(lineWidth: TelosStroke.data, lineCap: .round, lineJoin: .round))
                }
                ForEach(course.indices, id: \.self) { i in
                    PointMark(x: .value("Datum", course[i].at), y: .value("VO₂max", course[i].vo2max))
                        .symbolSize(24)
                        .foregroundStyle(TelosColor.mint)
                }
            }
            .chartYScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
                        .foregroundStyle(TelosColor.lineStrong)
                    AxisValueLabel()
                        .foregroundStyle(TelosColor.textTertiary)
                        .font(TelosType.scaleNumber)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
                        .foregroundStyle(TelosColor.lineStrong)
                    AxisValueLabel()
                        .foregroundStyle(TelosColor.textTertiary)
                        .font(TelosType.scaleNumber)
                }
            }
            .frame(height: 150)
            .chartDetail(title: Text(verbatim: "VO₂max"), decimals: 1, tint: TelosColor.mint,
                         series: course.map { ChartSeriesPoint(date: $0.at, value: $0.vo2max) })
        }
    }

    /// One workload: "Stufe 4: 142 → 136 bpm über 8 Tests", tinted by direction, with a tappable sparkline.
    private func stageTrendRow(_ s: TreadmillTest.StageSeries) -> some View {
        let tint = deltaColor(s.change)
        let points = s.points
        let domain = paddedDomain(points.map { $0.heartRate }, minPad: 2)
        return HStack(alignment: .center, spacing: TelosSpace.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Stufe \(s.stage) · " + inclineText(s.gradePercent) + " · " + speedText(s.speedKmh))
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(verbatim: stageTrendText(s))
                    .font(TelosType.subhead.monospacedDigit())
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: TelosSpace.s)
            Chart {
                ForEach(points.indices, id: \.self) { i in
                    LineMark(x: .value("Datum", points[i].at), y: .value("Puls", points[i].heartRate))
                        .foregroundStyle(tint)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .chartYScale(domain: domain)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(width: 96, height: 32)
            .chartDetail(title: Text(verbatim: "Puls Stufe \(s.stage)"), unit: "bpm", tint: tint,
                         series: points.map { ChartSeriesPoint(date: $0.at, value: $0.heartRate) })
        }
    }

    private func stageTrendText(_ s: TreadmillTest.StageSeries) -> String {
        guard let a = s.first, let b = s.last else { return TelosType.absent }
        return "\(Int(a.rounded())) → \(Int(b.rounded())) bpm über \(s.points.count) Tests"
    }

    private func paddedDomain(_ values: [Double], minPad: Double) -> ClosedRange<Double> {
        let lo = values.min() ?? 0
        let hi = values.max() ?? 1
        let pad = max((hi - lo) * 0.15, minPad)
        return (lo - pad)...(hi + pad)
    }

    /// One line: change since the first test and over the last few, VO₂max and mean heart rate per stage.
    private func progressSummary(_ p: TreadmillTest.Progress) -> String {
        var parts: [String] = []
        let sinceFirst = changeText(vo2: p.vo2SinceFirst, heart: p.heartSinceFirst)
        if !sinceFirst.isEmpty { parts.append("Seit dem ersten Test: " + sinceFirst) }
        let recent = changeText(vo2: p.vo2Recent, heart: p.heartRecent)
        if !recent.isEmpty { parts.append("Letzte \(TreadmillTest.recentTests) Tests: " + recent) }
        guard !parts.isEmpty else {
            return "\(p.tests) Tests gespeichert. Noch kein Vergleich bei gleicher Belastung."
        }
        return parts.joined(separator: " · ")
    }

    private func changeText(vo2: Double?, heart: Double?) -> String {
        var bits: [String] = []
        if let vo2 { bits.append("VO₂max " + String(format: "%+.1f", vo2)) }
        if let heart { bits.append("Puls " + String(format: "%+.0f", heart) + " bpm je Stufe") }
        return bits.joined(separator: ", ")
    }

    // MARK: Running it

    private func loadRestingHr() async {
        let rest = model.profile.zoneRestingHR
        guard rest.source != .fallback else { return }
        restingHr = await model.repo.wakingRestingHR(day: Repository.localDayKey(Date()), sleepRestingHR: rest.bpm)
    }

    private func start() {
        activePlan = TreadmillTest.planned(lowestGrade: lowestGrade)
        readings = []
        hearts = []
        legs = []
        hrSum = 0
        hrCount = 0
        hrPeak = 0
        previous = nil
        result = nil
        saved = false
        workoutKm = nil
        alert = nil
        testStart = Date()
        begin(stage: 0)
        phase = .running
        ScreenIdle.keepAwake(true)
    }

    private func begin(stage index: Int) {
        stageIndex = index
        stageStart = Date()
        now = stageStart
        samples = []
        speed = activePlan[index].speedKmh
        grade = activePlan[index].gradePercent
        TelosHaptics.play(.select)
    }

    private func tick(_ date: Date) {
        guard phase == .running else { return }
        now = date
        if let bpm {
            samples.append((at: date, bpm: bpm))
            hrSum += Double(bpm)
            hrCount += 1
            hrPeak = Swift.max(hrPeak, bpm)
        }
        let hr = Double(bpm ?? typedHr)
        if !stage.isCooldown, hr > 0, hr >= TreadmillTest.ceiling(hrMax: hrMax) {
            coolDown("Puls über \(ceiling). Sofort abkühlen.")
        } else if remaining == 0 {
            closeStage()
            if stageIndex + 1 < activePlan.count {
                begin(stage: stageIndex + 1)
            } else {
                finish(alert == nil ? "Alle Stufen geschafft." : "Abkühlen beendet.")
            }
        }
    }

    /// Book the stage's distance and, for a work stage, its reading.
    private func closeStage() {
        legs.append((speedKmh: speed, seconds: Swift.max(0, now.timeIntervalSince(stageStart))))
        record()
    }

    /// The stage's reading: the mean of its last minute, or the typed figure. A stage cut short of two minutes has not
    /// settled and is not read.
    private func record() {
        guard stage.isWork, now.timeIntervalSince(stageStart) >= 120 else { return }
        let from = now.addingTimeInterval(-Double(TreadmillTest.readingSeconds))
        let last = samples.filter { $0.at >= from }.map { Double($0.bpm) }
        let hr: Double = last.isEmpty ? Double(typedHr) : last.reduce(0, +) / Double(last.count)
        guard hr > 0 else { return }
        readings.append(TreadmillTest.Reading(speedKmh: speed, gradePercent: grade, heartRate: hr))
        hearts.append(TreadmillTest.StageHeart(stage: stageIndex, speedKmh: speed, gradePercent: grade, heartRate: hr))
    }

    /// Straight to the cool-down; the stage just walked still counts if it had settled.
    private func coolDown(_ reason: String) {
        guard !stage.isCooldown else { return }
        closeStage()
        alert = reason
        begin(stage: activePlan.count - 1)
        TelosHaptics.play(.warning)
    }

    private func stop() {
        if stage.isCooldown {
            closeStage()
            finish("Von dir beendet.")
        } else {
            coolDown("Von dir abgebrochen.")
        }
    }

    private func finish(_ reason: String) {
        endedBy = reason
        result = restingHr.flatMap { TreadmillTest.result(readings, restingHr: $0, hrMax: hrMax) }
        previous = TreadmillTestHistory.all().last
        if !hearts.isEmpty {
            TreadmillTestHistory.append(TreadmillTest.Log(at: testStart, vo2max: result?.vo2max,
                                                          spread: result?.spread, stages: hearts))
        }
        history = TreadmillTestHistory.all()
        phase = .done
        ScreenIdle.keepAwake(false)
        saveWorkout(end: now)
        Task { await TreadmillTestReminder.refresh() }
    }

    /// The walk as an ordinary workout, through the same path as a manually added one. Under five minutes is no workout.
    private func saveWorkout(end: Date) {
        guard end.timeIntervalSince(testStart) >= 300 else { return }
        let distance = TreadmillTest.distanceMeters(legs)
        let avg: Int? = hrCount > 0 ? Int((hrSum / Double(hrCount)).rounded()) : nil
        guard let base = WorkoutSource.buildManualRowFromSpan(start: testStart, end: end, sport: "Treadmill walk",
                                                              avgHr: avg, energyKcal: nil, distanceM: distance)
        else { return }
        let row = WorkoutRow(startTs: base.startTs, endTs: base.endTs, sport: base.sport, source: base.source,
                             durationS: base.durationS, energyKcal: nil, avgHr: base.avgHr,
                             maxHr: hrPeak > 0 ? hrPeak : nil, strain: nil, distanceM: base.distanceM,
                             zonesJSON: nil, notes: Repository.treadmillTestWorkoutNote, steps: nil)
        workoutKm = distance / 1000
        let repo = model.repo
        let intelligence = model.intelligence
        Task {
            await repo.saveManualWorkout(row)
            // Strain and calories from the strap's own HR for the window, as after a manual add.
            await intelligence.analyzeRecent()
        }
    }

    private func save(_ result: TreadmillTest.Result) {
        saved = true
        Task { await model.repo.bankTreadmillTest(vo2max: result.vo2max) }
    }
}
