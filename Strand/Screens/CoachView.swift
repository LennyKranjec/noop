import SwiftUI
import Combine
import UserNotifications
import StrandDesign

/// Coach, the one feature in NOOP that talks to the network.
///
/// It is strictly opt-in and bring-your-own-key: the user pastes their own OpenAI
/// or Anthropic API key (stored in the macOS Keychain by `AICoachEngine`), and only
/// a compact text summary of their metrics plus their question ever leaves the Mac.
/// Nothing is sent until a key is saved and a question asked.
///
/// This screen compiles against `AICoachEngine`'s public API (the macos-core agent's
/// contract): `hasKey`, `provider` / `provider.modelOptions`, `model`, `messages`,
/// `sending`, `errorText`, `setKey(_:)`, `clearKey()`, and `send(_:)`.
///
/// STREAMING RE-RENDERS ONLY THE LAST MESSAGE (Telos 2.0 §6.9, §2.1 rule 5). The engine republishes
/// `messages` up to ~10 times a second while a reply streams, and every publish used to re-evaluate this
/// whole screen: header, chips, composer and every bubble in the transcript. Now:
///   • `CoachView` is a thin shell. It holds the environment objects and hands them, by reference, to an
///     `Equatable` `CoachScreen`, so a publish re-runs only this three-line body and SwiftUI skips the
///     screen (same objects ⇒ equal).
///   • The screen's chrome reads ONE de-duplicated snapshot (`CoachChromeStore.chrome`: sending, error,
///     provider, model, counts…). A streamed chunk changes none of it, so the screen does not redraw.
///   • The transcript list observes only the ROW LIST (ids + roles, `CoachTranscriptModel`). Each bubble
///     observes its own text box; a chunk updates one box, so one leaf — the last reply — re-renders.
struct CoachView: View {
    @EnvironmentObject var coach: AICoachEngine
    /// K8: used by "Save to Journal" — saves the coach advice as a journal entry with the text
    /// in the notes field, so it appears alongside other journal entries in Insights.
    @EnvironmentObject var repo: Repository
    /// Handed to the Habits hub the Coach links to (it routes back through it).
    @EnvironmentObject var router: NavRouter

    var body: some View {
        CoachScreen(coach: coach, repo: repo, router: router)
            .equatable()
            // A quest the wearer is asking about is parked while the chat is on screen (QuestOfferParking).
            // Written only on a real change: each write publishes, and a tab switch is not a change.
            .onAppear {
                if !QuestOfferParking.shared.coachVisible { QuestOfferParking.shared.coachVisible = true }
            }
            .onDisappear {
                if QuestOfferParking.shared.coachVisible { QuestOfferParking.shared.coachVisible = false }
                if QuestOfferParking.shared.parkedOfferId != nil { QuestOfferParking.shared.parkedOfferId = nil }
            }
    }
}

// MARK: - The chrome snapshot

/// Everything the Coach screen's chrome reads from the engine, as one value. Published only when it
/// CHANGES, so a streamed chunk (which changes only the last message's text) redraws nothing here.
private struct CoachChrome: Equatable {
    var isConfigured: Bool
    var sending: Bool
    var errorText: String?
    var keyRejected: Bool
    var provider: AIProvider
    var model: String
    var availableModels: [String]
    var hasMessages: Bool
    var lastIsAssistant: Bool
    var pendingPrompt: String?
    var dataConsent: Bool
    var suggestions: [String]

    @MainActor
    init(_ coach: AICoachEngine, previous: CoachChrome?, refreshSuggestions: Bool = false) {
        sending = coach.sending
        // `isConfigured` reads the Keychain (`hasKey`). The key cannot change while a reply streams, so
        // mid-send the last reading stands instead of a Keychain read per chunk.
        if sending, let previous {
            isConfigured = previous.isConfigured
        } else {
            isConfigured = coach.isConfigured
        }
        errorText = coach.errorText
        keyRejected = coach.keyRejected
        provider = coach.provider
        model = coach.model
        availableModels = coach.availableModels
        hasMessages = !coach.messages.isEmpty
        lastIsAssistant = coach.messages.last?.role == .assistant
        pendingPrompt = coach.pendingPrompt
        dataConsent = coach.dataConsent
        // Contextual chips from today's bands (`AICoachEngine.suggestions`): re-read when the days change
        // or when nothing is streaming; mid-send the chips are disabled anyway.
        if let previous, sending, !refreshSuggestions {
            suggestions = previous.suggestions
        } else {
            suggestions = coach.suggestions
        }
    }
}

/// Holds the snapshot and keeps it current: one subscription to the engine's change signal (delivered
/// after the change lands) and one to the day list (the chips' data). Built once per screen
/// (`@StateObject`), so the per-chunk shell re-evaluation never rebuilds it.
@MainActor
private final class CoachChromeStore: ObservableObject {
    @Published private(set) var chrome: CoachChrome
    private var subscriptions: Set<AnyCancellable> = []

    init(coach: AICoachEngine, repo: Repository) {
        chrome = CoachChrome(coach, previous: nil)
        coach.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak coach] _ in
                guard let self, let coach else { return }
                self.sync(coach, refreshSuggestions: false)
            }
            .store(in: &subscriptions)
        repo.$days
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak coach] _ in
                guard let self, let coach else { return }
                self.sync(coach, refreshSuggestions: true)
            }
            .store(in: &subscriptions)
    }

    func sync(_ coach: AICoachEngine, refreshSuggestions: Bool) {
        let next = CoachChrome(coach, previous: chrome, refreshSuggestions: refreshSuggestions)
        if next != chrome { chrome = next }
    }
}

// MARK: - The transcript's row list and per-message text

/// One message's text, observed by exactly one bubble.
@MainActor
private final class CoachMessageBox: ObservableObject {
    @Published var text: String
    init(text: String) { self.text = text }
}

/// The transcript as ROWS (id + role) plus a text box per message. `rows` publishes only when a message
/// is added, removed or reordered; a streamed chunk only updates the matching box.
@MainActor
private final class CoachTranscriptModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let role: ChatMessage.Role
    }

    @Published private(set) var rows: [Row] = []
    private var boxes: [UUID: CoachMessageBox] = [:]

    init(messages: [ChatMessage]) {
        apply(messages)
    }

    func box(for id: UUID) -> CoachMessageBox {
        if let box = boxes[id] { return box }
        let box = CoachMessageBox(text: "")
        boxes[id] = box
        return box
    }

    func apply(_ messages: [ChatMessage]) {
        var next: [UUID: CoachMessageBox] = [:]
        next.reserveCapacity(messages.count)
        for message in messages {
            if let box = boxes[message.id] {
                if box.text != message.text { box.text = message.text }
                next[message.id] = box
            } else {
                next[message.id] = CoachMessageBox(text: message.text)
            }
        }
        boxes = next
        let nextRows = messages.map { Row(id: $0.id, role: $0.role) }
        if nextRows != rows { rows = nextRows }
    }
}

// MARK: - The screen

private struct CoachScreen: View, Equatable {
    let coach: AICoachEngine
    let repo: Repository
    let router: NavRouter

    /// Same engine, same repository, same router ⇒ nothing to redraw. What changes inside them reaches
    /// this screen through `chromeStore`, the transcript model and the per-message boxes.
    static func == (lhs: CoachScreen, rhs: CoachScreen) -> Bool {
        lhs.coach === rhs.coach && lhs.repo === rhs.repo && lhs.router === rhs.router
    }

    @StateObject private var chromeStore: CoachChromeStore

    init(coach: AICoachEngine, repo: Repository, router: NavRouter) {
        self.coach = coach
        self.repo = repo
        self.router = router
        _chromeStore = StateObject(wrappedValue: CoachChromeStore(coach: coach, repo: repo))
    }

    private var chrome: CoachChrome { chromeStore.chrome }

    /// Draft text in the composer (the question being typed).
    /// K15: the composer draft is persisted to UserDefaults so it survives an app relaunch.
    /// Restored on first appear, saved once the typing pauses. Keyed identically to the Android twin.
    ///
    /// HELD IN A BOX THIS SCREEN DOES NOT OBSERVE. As `@State` here, every keystroke re-ran this whole
    /// body (transcript, header, dock) and the token estimate under it, which read the Keychain and counted
    /// every message: the typing lag. Only the field, Send and the estimate observe the box (see
    /// `CoachDraftBox`); actions read and write it through `draft`.
    @State private var draftBox = CoachDraftBox()
    private var draft: String {
        get { draftBox.text }
        nonmutating set { draftBox.text = newValue }
    }
    /// The corrected key, typed into the editor a rejection opens. Cleared on save so a secret does not
    /// sit in view state after it has been stored. Twin of the Kotlin `keyFix`.
    @State private var keyFix: String = ""
    @FocusState private var composerFocused: Bool

    /// K2: confirmation gate for the destructive "Clear conversation" action.
    @State private var showClearConfirm = false
    /// The local day the morning brief was last armed from this screen.
    @State private var briefArmedDay: String?
    /// Today's spend on the current model, counted here. Held rather than computed in `body`: it lives
    /// in preferences, so nothing publishes a change and the view has to be told when to re-read.
    @State private var budget: AITokenBudget.Reading?
    /// What the provider itself said about its allowances on its last reply. Outranks `budget` when it
    /// is there — see `budgetGauge`.
    @State private var rateLimit: AIRateLimitReading?
    /// The ⋯ sheet holding consent, instructions, the brief and the connection.
    @State private var showCoachMenu = false
    /// The wearer's own tasks: describe one, the coach structures it, it lands on Today's quest strip.
    @State private var showTaskSheet = false
    /// The Habits hub and Goals, reached from the Coach (decision 3 / 14).
    @State private var showHabits = false
    @State private var showGoals = false
    /// The software keyboard is up. The dock's suggestion row steps aside while it is (see `composerDock`).
    /// Read from the keyboard notifications rather than `composerFocused`, so the key-repair field raising
    /// the keyboard gets the same room.
    @State private var keyboardUp = false
    /// The keyboard's top edge on screen while it is up, nil when it is down. See `chatScreen`.
    @State private var keyboardTop: CGFloat? = nil

    // K4: on-device voice input for the composer (iOS only). macOS gets a no-op stub via
    // `#if os(iOS)` guards — the shared file keeps compiling for both targets.
    #if os(iOS)
    @StateObject private var voiceInput = CoachVoiceInput()
    #endif

    // MARK: The screen
    //
    // THE CHAT IS THE WHOLE SCREEN, which is the Android lane's arrangement and the reason this no longer
    // goes through `ScreenScaffold`. That scaffold puts its content in a vertical scroll, which hands
    // children an unbounded height — and a docked composer needs the opposite: a known viewport to sit at
    // the bottom of. So the chat lays itself out, and the transcript is weighted against the input row.
    //
    // THE HEADER FLOATS; THE COMPOSER SITS ON AN OPAQUE BAND (§6.9: no glass — the transcript scrolls
    // under it). The transcript pads itself by exactly what each takes, so nothing is permanently hidden.
    //
    // EVERYTHING ELSE MOVED INTO A SHEET. Consent, the editable instructions, the morning brief, the
    // provider and the model are one ⋯ button.
    //
    // THE UNCONFIGURED STATE KEEPS THE SCAFFOLD. Setup is a form, a form wants a scroll, and there is no
    // conversation to give the screen to yet.

    var body: some View {
        Group {
            if chrome.isConfigured {
                chatScreen
            } else {
                ScreenScaffold(title: "System",
                               subtitle: "Ask about your charge, effort, rest and workouts, grounded in your own numbers.",
                               topBackground: liquidScaffoldSky()) {
                    CoachSetupCard(coach: coach)
                }
            }
        }
        .sheet(isPresented: $showCoachMenu) {
            CoachMenuSheet(coach: coach, onDone: { showCoachMenu = false })
                .environmentObject(coach)
        }
        // Environment passed explicitly: a sheet on macOS 13 does not inherit it.
        .sheet(isPresented: $showTaskSheet) {
            CustomTaskSheet { showTaskSheet = false }
                .environmentObject(coach)
        }
        .sheet(isPresented: $showHabits) {
            linkedScreen(title: "Habits", onDone: { showHabits = false }) { HabitsHubView() }
        }
        .sheet(isPresented: $showGoals) {
            linkedScreen(title: "Goals", onDone: { showGoals = false }) { GoalsView() }
        }
        // macOS only. On iOS these two live in `connectionMenu` (in the settings sheet) instead, because
        // this bar is hidden for a primary tab root and VISIBLE in the pillar sheet, so leaving them here
        // would render nothing on the Coach tab and a duplicate of the menu in the sheet. (#2206)
        #if os(macOS)
        .toolbar {
            if chrome.isConfigured {
                // K2: wipe the persisted + in-memory conversation. Confirmed, since it's destructive.
                ToolbarItem {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("Clear conversation", systemImage: "trash")
                    }
                    .help("Clear the saved conversation")
                    .accessibilityLabel("Clear conversation")
                    .disabled(!chrome.hasMessages)
                }
                ToolbarItem {
                    Button(role: .destructive) {
                        coach.disconnect()
                    } label: {
                        Label("Disconnect", systemImage: "gearshape")
                    }
                    .help("Forget the saved key and disconnect")
                    .accessibilityLabel("Disconnect provider")
                }
            }
        }
        #endif
        .confirmationDialog(
            "Clear conversation?",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) { coach.clearConversation() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the saved conversation from this device. Coach history is your own notes, not medical advice.")
        }
        // K2 + K5 ordering matters and every step gates on an EMPTY transcript, so this is ONE `.task`
        // running sequentially (separate `.task`s can interleave at their await points on the same
        // actor): restore whatever the prior launch persisted, THEN surface a brief the scheduled
        // notification already generated (if any), THEN the interactive first-open brief — so
        // `startBriefIfNeeded` only ever runs over the network when BOTH of the above left the
        // transcript genuinely empty.
        .task {
            await coach.loadPersistedMessagesIfNeeded()
            // Gated on the transcript BEFORE consuming. `consumeStoredBrief()` clears the unconsumed
            // flag, and `surfaceScheduledBrief` then drops the text if a transcript exists, so a brief
            // that arrived on a day with a conversation already open was consumed and thrown away, gone
            // for good. Android checked first and so only ever failed to SHOW it (#2087).
            if coach.messages.isEmpty, let stored = CoachBriefScheduler.consumeStoredBrief() {
                coach.surfaceScheduledBrief(stored)
            }
            // Armed once a day from here, not on every switch to the tab: arming submits a background task
            // synchronously on the main thread. The foreground hook keeps the catch-up for the rest.
            let armDay = Repository.localDayKey(Date())
            if briefArmedDay != armDay {
                CoachBriefScheduler.activateIfEnabled { await coach.generateBrief() }
                briefArmedDay = armDay
            }
            await coach.startBriefIfNeeded()
        }
        // #1862: a question handed over by the Today launcher sheet. Cleared BEFORE sending so a view
        // rebuild mid-flight cannot send it twice, and gated on `isConfigured` so an unconfigured handoff
        // (which the launcher does not produce, but a future caller might) degrades to showing setup
        // rather than a failed request. Keyed on the snapshot's copy of `pendingPrompt`, which follows
        // the engine's.
        .task(id: chrome.pendingPrompt) {
            guard let prompt = coach.pendingPrompt, !prompt.isEmpty else { return }
            coach.pendingPrompt = nil
            guard coach.isConfigured else { return }
            // NOT awaited in this task: clearing `pendingPrompt` above changes this task's id, so SwiftUI
            // cancels it, and a send awaited here died with "cancelled" before the reply arrived. The
            // engine outlives the view, so the send runs on its own.
            let engine = coach
            Task { @MainActor in await engine.send(prompt) }
        }
        // K15: the composer draft is persisted by `CoachDraftBox` itself (debounced), so a keystroke
        // touches neither this body nor the defaults.
        // K14: haptic feedback when a reply arrives (sending goes true → false).
        .onChangeCompat(of: chrome.sending) { isSending in
            if !isSending && !coach.messages.isEmpty {
                TelosHaptics.play(.settle)
            }
        }
        // A consent toggle AFTER the initial load re-checks the brief (the original `.task(id:)`
        // behaviour); the guard inside `startBriefIfNeeded` (messages.isEmpty) keeps this a no-op once
        // a conversation exists.
        .onChangeCompat(of: chrome.dataConsent) { _ in
            Task { await coach.startBriefIfNeeded() }
        }
        // THE CHAT SHOWS WHEN IT IS ASKED FOR. Everything that opens the Coach (`router.openCoach()`: the
        // Today launcher, a quest, a workout's feedback, the Habits hub's "Ask the coach") lands on this
        // tab. If one of this screen's own sheets is up, that request switches to a tab that is already
        // selected and leaves the sheet covering the conversation, and the Habits hub opened FROM here has
        // exactly such a button. So a coach request closes them. `$requestedDestination` publishes on
        // every assignment, before the shell resets it to nil; the replay on subscription is a no-op.
        .onReceive(router.$requestedDestination) { destination in
            guard destination == .coach else { return }
            showHabits = false
            showGoals = false
            showTaskSheet = false
            showCoachMenu = false
        }
        #if os(iOS)
        // The dock's chip rows step aside while the keyboard is up (see `composerDock`).
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            if !keyboardUp { keyboardUp = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if keyboardUp { keyboardUp = false }
            withAnimation(.easeOut(duration: 0.25)) { keyboardTop = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let seconds = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            // An end frame at or below the screen's bottom is a keyboard on its way out.
            let top: CGFloat? = frame.minY < UIScreen.main.bounds.maxY ? frame.minY : nil
            // Only a real move: a repeat notice (the keyboard re-announces its frame while typing) must
            // not re-run this body and animate the chat's layout.
            guard top != keyboardTop else { return }
            withAnimation(.easeOut(duration: seconds)) { keyboardTop = top }
        }
        // A dictation left running when the wearer switches tab keeps the microphone open behind a
        // screen they can no longer see. The words so far are already in the draft.
        .onDisappear {
            if voiceInput.isRecording { voiceInput.stopTranscribing { _ in } }
        }
        #endif
    }

    /// A screen the Coach links to (Habits, Goals), in its own navigation stack with a Done button. The
    /// environment is passed explicitly: a sheet on macOS 13 does not inherit it.
    @ViewBuilder
    private func linkedScreen<Content: View>(title: LocalizedStringKey, onDone: @escaping () -> Void,
                                             @ViewBuilder content: () -> Content) -> some View {
        if let model = resolvedAppModel(nil) {
            NavigationStack {
                content()
                    .background(TelosColor.canvas.ignoresSafeArea())
                    .navigationTitle(Text(title))
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", action: onDone)
                        }
                    }
            }
            .environmentObject(model)
            .environmentObject(model.repo)
            .environmentObject(model.live)
            .environmentObject(model.profile)
            .environmentObject(coach)
            .environmentObject(router)
            #if os(iOS)
            .presentationBackground(TelosColor.canvas)
            #endif
        }
    }

    // MARK: - Connected state

    /// THE MODEL, one tap from the conversation — and at the BOTTOM of it.
    ///
    /// It started in the title row, which is exactly where the level strip's pentagon hangs a third of
    /// itself over every screen: the chip sat under it and could not be tapped. Above the composer it is
    /// out of the pentagon's way, and it is also nearer the thing it affects — switching between a fast
    /// model and a thorough one is what you do as you type a question, not while setting the screen up.
    private var modelChip: some View {
        HStack {
            Menu {
                Picker("Model", selection: Binding(get: { chrome.model }, set: { coach.model = $0 })) {
                    ForEach(chrome.availableModels, id: \.self) { m in Text(m).tag(m) }
                }
                Divider()
                Button {
                    Task { await coach.refreshModels() }
                } label: {
                    Label("Refresh models", systemImage: "arrow.clockwise")
                }
                .disabled(!coach.hasKey)
            } label: {
                HStack(spacing: TelosSpace.xs) {
                    Image(systemName: "cpu")
                        .font(TelosType.glyphDelta)
                    Text(shortModelName)
                        .font(TelosType.scaleNumber)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(TelosType.glyphDelta)
                }
                .foregroundStyle(TelosColor.textSecondary)
                .padding(.horizontal, TelosSpace.m)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Model")
            ideasMenu
            Spacer(minLength: 0)
            if keyboardUp { hideKeyboardButton } else { budgetPill }
        }
        // Re-read after every turn, and whenever the model changes — the reading lives in preferences
        // rather than on the engine, so nothing publishes it. `sending` is the trigger that matters:
        // it goes false exactly once a turn has been paid for.
        .onAppear { refreshBudget() }
        .onChangeCompat(of: chrome.sending) { _ in refreshBudget() }
        .onChangeCompat(of: chrome.model) { _ in refreshBudget() }
    }

    /// TODAY'S ALLOWANCE, beside the model it belongs to: TOKENS, out of the day's ceiling.
    ///
    /// The free tier is metered per model, and running out looks from the inside exactly like the app
    /// breaking: the coach stops answering, mid-conversation, with nothing said about why. A bar that
    /// fills as the day goes on is the difference between a cliff and a slope you can see.
    ///
    /// WHERE THE NUMBER COMES FROM, in order of authority:
    ///
    ///   1. A daily token window in the response headers, if the provider sends one — live and exact.
    ///   2. The provider's own statement of the day's usage, which Groq makes on a daily-limit rejection
    ///      ("tokens per day (TPD): Limit 200000, Used …"). The count snaps to it and stays synced.
    ///   3. The tokens this app's replies reported, summed.
    ///
    /// Groq's API does not publish daily token usage on an ordinary reply — its headers carry requests
    /// per DAY and tokens per MINUTE, and the per-day token figure lives on the dashboard — so between
    /// rejections (3) is what there is, and it cannot see what the same key spent elsewhere. The menu
    /// says which of the three is on screen.
    ///
    /// ALWAYS ON, including at zero on a fresh morning. A gauge that is absent exactly when the answer
    /// is "all of it" is a gauge you cannot learn to trust.
    @ViewBuilder
    private var budgetPill: some View {
        if let gauge = budgetGauge {
            Menu {
                Text(gauge.detail)
                if let budget, gauge.isLocal {
                    if budget.unmetered > 0 {
                        // SAID OUT LOUD. Those turns cost something the provider did not report, so the
                        // figure above is a floor. A budget that quietly under-counts is worse than none.
                        Text("\(budget.unmetered) turn(s) today reported no usage, so this is a floor.")
                    }
                    if let synced = budget.syncedAt {
                        Text("Last set to the provider's own figure at "
                             + synced.formatted(date: .omitted, time: .shortened) + ".")
                    } else {
                        Text("Not yet confirmed by the provider today. It states the real figure when "
                             + "the day's limit is reached, and this count snaps to it then.")
                    }
                }
                if let limits = rateLimit {
                    // EVERYTHING ELSE THE PROVIDER SAID on its last reply, spelled out — the window that
                    // bites first is not always the one on the bar.
                    if let r = limits.requests {
                        Text("Requests: \(r.remaining) of \(r.limit) left, resets in \(shortDuration(r.resetSeconds))")
                    }
                    if let t = limits.tokens, !t.isDaily {
                        Text("Tokens this minute: \(t.remaining.formatted()) of \(t.limit.formatted()) left")
                    }
                }
                Divider()
                Button {
                    AITokenBudget.reset(model: coach.model)
                    AIRateLimit.forget(model: coach.model)
                    refreshBudget()
                } label: {
                    Label("Reset the local count", systemImage: "arrow.counterclockwise")
                }
            } label: {
                HStack(spacing: TelosSpace.xs) {
                    // A short bar rather than a percentage: the question is "how much is left", which
                    // is a length, and a length is read without being parsed.
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(TelosColor.surfaceInset)
                            .overlay(Capsule().strokeBorder(TelosColor.line, lineWidth: TelosStroke.hair))
                            .frame(width: 34, height: 3)
                        Capsule()
                            .fill(gauge.isWarning ? TelosColor.warning : StrandPalette.accent)
                            .frame(width: max(2, 34 * CGFloat(gauge.fraction)), height: 3)
                    }
                    Text(gauge.label)
                        .font(TelosType.scaleNumber)
                        .foregroundStyle(gauge.isWarning ? TelosColor.warning : TelosColor.textTertiary)
                }
                .padding(.horizontal, TelosSpace.m)
                .frame(minHeight: 28)
                .background(TelosColor.surfaceInset, in: Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(TelosColor.line, lineWidth: TelosStroke.line))
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Token allowance"))
            .accessibilityValue(Text(gauge.detail))
        }
    }

    /// What the bar draws, and where the numbers came from.
    private struct BudgetGauge {
        let label: String
        let detail: String
        let fraction: Double
        /// True when this is the local count rather than a live provider window.
        let isLocal: Bool
        var isWarning: Bool { fraction >= AITokenBudget.warnAt }
    }

    /// Tokens today, from the most authoritative source available — see `budgetPill`.
    private var budgetGauge: BudgetGauge? {
        if let tokens = rateLimit?.dailyTokens, let model = rateLimit?.model {
            return BudgetGauge(
                label: shortCount(tokens.used) + " / " + shortCount(tokens.limit),
                detail: "\(tokens.used.formatted()) of \(tokens.limit.formatted()) tokens used today on "
                    + "\(model), live from the provider.",
                fraction: tokens.fraction,
                isLocal: false)
        }
        guard let budget else { return nil }
        let origin = budget.syncedAt == nil
            ? "counted from this app's replies"
            : "synced to the provider's figure, plus this app's replies since"
        return BudgetGauge(
            label: shortCount(budget.used) + " / " + shortCount(budget.limit),
            detail: "\(budget.used.formatted()) of \(budget.limit.formatted()) tokens today on "
                + "\(budget.model), \(origin).",
            fraction: budget.fraction,
            isLocal: true)
    }

    /// "12.4k", "200k", "840". Thousands, because the exact token count of a conversation is not a
    /// number anybody acts on and six digits beside a model name is just noise; the precise figure is
    /// one tap away in the menu.
    private func shortCount(_ n: Int) -> String {
        if n >= 100_000 { return "\(n / 1000)k" }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    /// A reset window, as a person would say it.
    private func shortDuration(_ seconds: Double) -> String {
        if seconds >= 3600 { return "\(Int((seconds / 3600).rounded()))h" }
        if seconds >= 60 { return "\(Int((seconds / 60).rounded()))m" }
        return "\(Int(seconds.rounded()))s"
    }

    private func refreshBudget() {
        // Written only on a change, so a visit that finds the same reading draws nothing again.
        let b = AITokenBudget.reading(model: coach.model)
        let r = AIRateLimit.reading(model: coach.model)
        if budget != b { budget = b }
        if rateLimit != r { rateLimit = r }
    }

    /// One round header button: a 32 pt icon disc (`surfaceInset` + `line`), the pre-2.0 size, in a
    /// 34 × 44 pt target. They sit in the title row and must not drift apart.
    ///
    /// NARROW ON PURPOSE. The level strip's pentagon hangs about 20 pt into the top of every tab, centred.
    /// Four 44 pt-wide buttons reached back under it on a 375–390 pt phone, and the pentagon (which takes
    /// taps: it opens the level timeline) swallowed the left one. At 34 pt with 2 pt gaps the four take
    /// 142 pt from the trailing edge and stay right of it, where the pre-2.0 row of three always sat.
    private func coachHeaderGlyph(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(TelosType.glyphRow)
            .foregroundStyle(TelosColor.textSecondary)
            .frame(width: 32, height: 32)
            .background(TelosColor.surfaceInset, in: Circle())
            .overlay(Circle().strokeBorder(TelosColor.line, lineWidth: TelosStroke.line))
            .frame(width: 34, height: TelosSpace.hitTarget)
            .contentShape(Rectangle())
    }

    private func coachHeaderButton(_ icon: String, _ label: String,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            coachHeaderGlyph(icon)
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityLabel(Text(label))
    }

    /// The model id with its vendor prefix dropped, so "openai/gpt-oss-20b" fits a header chip as
    /// "gpt-oss-20b". The full id is still what the picker shows and what is sent.
    private var shortModelName: String {
        let id = chrome.model
        return id.contains("/") ? String(id.split(separator: "/").last ?? "") : id
    }

    /// Puts the keyboard away. In the dock rather than in a bar on top of the keyboard: that bar is one more
    /// strip the first layout did not count, and it pushed the conversation further up.
    private var hideKeyboardButton: some View {
        Button {
            composerFocused = false
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .font(TelosType.glyphRow)
                .foregroundStyle(TelosColor.textSecondary)
                .frame(width: TelosSpace.hitTarget, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityLabel("Hide the keyboard")
    }

    /// What the floating title row takes: the 44 pt buttons plus the padding around them. The transcript
    /// insets by exactly this, so the first message starts clear of the title instead of under it.
    private var coachTitleOverlayHeight: CGFloat {
        TelosSpace.hitTarget + Self.levelUpRowHeight + TelosSpace.xxs + TelosSpace.xs
    }

    /// The Level-up button's row under "+".
    private static let levelUpRowHeight: CGFloat = 30

    /// The full-screen chat, lifted clear of the keyboard.
    ///
    /// MEASURED, NOT LEFT TO SWIFTUI. The tab bar leaves the layout the moment the keyboard appears, so the
    /// screen grew downward after the system had already worked out how far to move, and the input line sat
    /// under the keyboard on the first tap. The lift is now the real overlap: this view's bottom edge against
    /// the keyboard's top edge, worked out again whenever either moves.
    @ViewBuilder
    private var chatScreen: some View {
        #if os(iOS)
        GeometryReader { geo in
            chatContent
                .padding(.bottom, max(0, geo.frame(in: .global).maxY - (keyboardTop ?? .greatestFiniteMagnitude)))
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(TelosColor.canvas.ignoresSafeArea())
        #else
        chatContent
        #endif
    }

    /// Transcript underneath, title row floating over it, composer docked below.
    private var chatContent: some View {
        ZStack(alignment: .top) {
            TelosColor.canvas.ignoresSafeArea()

            CoachTranscriptList(coach: coach, repo: repo, sending: chrome.sending, onSave: saveAdvice)
                // Skipped when only the screen's own state moved (keyboard, focus, budget, voice).
                .equatable()
                // PUTTING THE KEYBOARD AWAY. On a phone the keyboard covers most of the reply, and the
                // composer's own Send is the only thing that used to dismiss it — so reading an answer
                // meant sending something first. Dragging the transcript now lowers it, and the dock
                // carries a hide button for the case where there is nothing to scroll.
                .scrollDismissesKeyboard(.interactively)
                // The room the title takes, so the first message can still be scrolled clear of it.
                .safeAreaInset(edge: .top, spacing: 0) {
                    Color.clear.frame(height: coachTitleOverlayHeight)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { composerDock }

            titleOverlay
        }
    }

    /// Title and the header buttons, over a fade to the canvas so text scrolling under it does not collide.
    /// The fade is one static gradient (no material, no blur).
    private var titleOverlay: some View {
        // TOP-aligned, so the Level-up button can hang under "+" without moving the title or the other
        // buttons; the title keeps the buttons' height so it still reads centred against them.
        HStack(alignment: .top, spacing: TelosSpace.xxs) {
            // NO TITLE (owner, 2026-12: "remove the System title, give the chat more room"). The tab bar
            // already names the tab; the buttons keep the row.
            Spacer(minLength: TelosSpace.s)
            // HABITS AND GOALS, one tap from the coach that plans toward them (decisions 3 and 14).
            Menu {
                Button {
                    showHabits = true
                } label: {
                    Label("Habits", systemImage: "flask")
                }
                Button {
                    showGoals = true
                } label: {
                    Label("Goals", systemImage: "flag.checkered")
                }
            } label: {
                coachHeaderGlyph("flask")
            }
            .accessibilityLabel(Text("Habits and goals"))
            // YOUR OWN TASKS. Describe one, the coach turns it into a task, it appears on Today.
            coachHeaderButton("checklist", "Your tasks") {
                TelosHaptics.play(.tap)
                showTaskSheet = true
            }
            coachHeaderButton("line.3.horizontal", "System settings") { showCoachMenu = true }
            // NO CONFIRMATION. "New chat" is not a destructive act in the sense a dialog is for: the
            // transcript is the app's own notes, the next question rebuilds the context from the same
            // data, and asking every time made starting a fresh thread a two-tap decision. The
            // destructive-sounding "Clear conversation" in the settings sheet keeps its dialog, because
            // that one is phrased as a deletion and is reached deliberately.
            VStack(spacing: 0) {
                coachHeaderButton("plus", "New chat") {
                    TelosHaptics.play(.tap)
                    coach.clearConversation()
                }
                levelUpButton
            }
        }
        .padding(.leading, TelosSpace.l)
        .padding(.trailing, TelosSpace.s)
        .padding(.top, TelosSpace.xxs)
        .padding(.bottom, TelosSpace.xs)
        .background(
            LinearGradient(
                colors: [TelosColor.canvas, TelosColor.canvas.opacity(0.92), TelosColor.canvas.opacity(0)],
                startPoint: .top, endPoint: .bottom)
        )
    }

    /// LEVEL-UP: a new chat and one prepared question — the single biggest lever on the Level — sent over a
    /// dossier built for it (`AICoachEngine.sendLevelUp`, `CoachLevelUp`). The app's one gold, small, under "+".
    private var levelUpButton: some View {
        Button {
            TelosHaptics.play(.select)
            composerFocused = false
            let engine = coach
            Task { await engine.sendLevelUp() }
        } label: {
            Image(systemName: "arrow.up.circle.fill")
                .font(TelosType.glyphControl)
                .foregroundStyle(TelosColor.bestGold)
                .frame(width: 34, height: Self.levelUpRowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .disabled(chrome.sending)
        .opacity(chrome.sending ? TelosOpacity.disabled : 1)
        .accessibilityLabel(Text("Level-up"))
    }

    /// The composer, the chips above it, and the things that only appear when they have something to
    /// say — the pre-2.0 dock, in the pre-2.0 order, on an OPAQUE `surface` band with a hairline top edge
    /// (§6.9: no glass). Opaque on purpose: the transcript ENDS at the band instead of running on under
    /// the chips, so no chip ever sits on top of a line of the conversation.
    ///
    /// IT SITS ABOVE THE FLOATING TAB BAR, never under it: this is a bottom safe-area inset on the
    /// transcript, and the shell (`RootTabView.tab`) insets every tab root by the bar's height
    /// (`TelosTabBarMetrics.contentInset`), so the band's bottom edge is the bar's top edge. With the
    /// keyboard up the shell drops that inset and hides the bar, and the band rides the keyboard.
    ///
    /// COMPACT, SO THE CONVERSATION KEEPS THE SCREEN (owner: "more suggestions on screen than coach text").
    /// An empty chat offers two suggestions in one row. Once there is a conversation there is no row at all:
    /// follow-ups and the named analyses are behind one "Ideas" button in the model row. Chrome text is capped at
    /// xxLarge (as the tab bar caps its own) so a large text size cannot grow the band over the chat;
    /// the input line itself still scales fully.
    private var composerDock: some View {
        VStack(spacing: TelosSpace.s) {
            if let error = chrome.errorText, !error.isEmpty {
                CoachErrorBanner(message: error)
                // A rejected key is the one failure the wearer can act on from here. Rendered INSIDE the
                // error branch, never on its own flag, so it cannot outlive the message justifying it.
                if chrome.keyRejected { keyRepairPanel }
            }
            if !keyboardUp, !chrome.hasMessages {
                suggestionChips
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            modelChip
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            composer
            CoachTokenEstimate(box: draftBox)
        }
        .padding(.horizontal, TelosSpace.l)
        .padding(.top, TelosSpace.s)
        // A little air under the input line, so it never touches the tab bar or the keyboard.
        .padding(.bottom, TelosSpace.m)
        .background(TelosColor.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(TelosColor.line).frame(height: TelosStroke.line)
        }
    }

    /// The inline "your key was turned away, here is the field" repair, shown under a rejection.
    ///
    /// Saving goes through `setKey`, which replaces the stored key and leaves the transcript alone. The
    /// existing route was the Disconnect button, which also wipes the conversation and un-commits a
    /// custom provider: far more than correcting a typo asks for, and named for an outcome the wearer
    /// is trying to avoid. Twin of the Kotlin editor in `CoachChat`.
    private var keyRepairPanel: some View {
        StrandCard(padding: TelosSpace.m) {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text("Paste the corrected key. Your conversation is kept.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("Paste your \(chrome.provider.displayName) API key", text: $keyFix)
                    .coachFieldStyle()
                    .onSubmit(saveRepairedKey)
                    .accessibilityLabel("Corrected API key")
                HStack {
                    NoopButton("Update key", systemImage: "key.fill", kind: .primary, action: saveRepairedKey)
                        .disabled(keyFix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }
            }
        }
    }

    /// Store the corrected key and drop it from view state. `setKey` clears the error and the rejection
    /// flag, which is what closes this panel.
    private func saveRepairedKey() {
        let trimmed = keyFix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        coach.setKey(trimmed)
        keyFix = ""
    }

    private var suggestionChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: TelosSpace.s) {
                ForEach(chrome.suggestions.prefix(2), id: \.self) { prompt in
                    Button {
                        send(prompt)
                    } label: {
                        CoachChipLabel(text: prompt)
                    }
                    .buttonStyle(TelosPressButtonStyle())
                    .disabled(chrome.sending)
                    .accessibilityLabel("Suggested prompt: \(prompt)")
                }
            }
            .padding(.vertical, 1)
        }
    }

    /// Every other suggestion, one tap away: follow-ups after a reply, and the named deep analyses (the row
    /// shows only the name, the model gets the full brief).
    private var ideasMenu: some View {
        Menu {
            if showFollowUpChips {
                Section {
                    ForEach(AICoachEngine.followUpSuggestions, id: \.self) { prompt in
                        Button(prompt) { send(prompt) }
                    }
                }
            }
            Section {
                ForEach(CoachAnalysisPreset.all) { preset in
                    Button {
                        sendAnalysis(preset)
                    } label: {
                        Label(preset.title, systemImage: preset.symbol)
                    }
                }
            }
        } label: {
            CoachChipLabel(text: String(localized: "Ideas"), symbol: "lightbulb")
        }
        .disabled(chrome.sending)
    }

    private func sendAnalysis(_ preset: CoachAnalysisPreset) {
        guard !coach.sending else { return }
        composerFocused = false
        Task { await coach.send(preset.title, wireText: preset.instruction) }
    }

    /// K7: True when the ideas menu should lead with follow-ups — i.e. the transcript is non-empty, the last message is from the assistant, and a reply
    /// is not currently in flight.
    private var showFollowUpChips: Bool {
        chrome.hasMessages && chrome.lastIsAssistant && !chrome.sending
    }

    /// The input row: the field on `surfaceInset`, the voice button in the icon style, and Send in the
    /// accent. No frosted panel (the dock band is already opaque).
    private var composer: some View {
        HStack(alignment: .bottom, spacing: TelosSpace.s) {
            CoachComposerField(box: draftBox, coach: coach, focus: $composerFocused,
                               isFocused: composerFocused, onSubmit: { send($0) })

            // K4: on-device voice input (iOS only). macOS compiles this section out entirely.
            #if os(iOS)
            micButton
            #endif

            CoachSendButton(box: draftBox, sending: chrome.sending, onSend: { send($0) })
        }
    }

    // MARK: - K4: Voice input (iOS only)

    #if os(iOS)
    /// Mic button: starts/stops on-device speech recognition. Disabled when the locale lacks
    /// on-device support or permission is denied; tapping when permission is not yet determined
    /// triggers the system prompt.
    private var micButton: some View {
        Button {
            toggleVoice()
        } label: {
            Group {
                if voiceInput.isRecording {
                    Image(systemName: "stop.circle.fill")
                        .font(TelosType.glyphControl)
                        .foregroundStyle(TelosColor.critical)
                } else {
                    Image(systemName: "mic.fill")
                        .font(TelosType.glyphRow)
                        .foregroundStyle(canUseVoice ? TelosColor.textSecondary : TelosColor.textTertiary)
                }
            }
            .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
            .background(TelosColor.surfaceInset, in: Circle())
            .overlay(Circle().strokeBorder(TelosColor.line, lineWidth: TelosStroke.line))
            .contentShape(Circle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .disabled(!micButtonEnabled)
        .help(voiceInput.statusMessage ?? "Ask out loud")
        .accessibilityLabel(voiceInput.isRecording ? "Stop voice input" : "Voice input")
        .accessibilityHint(voiceInput.statusMessage ?? "Transcribes your question on-device")
        // NO PERMISSION PROMPT ON APPEAR. This used to ask for speech + microphone access the moment the
        // chat was shown, so the first visit to the Coach opened with two system alerts over it, before
        // anyone had touched the mic. The button is enabled while the answer is undetermined, and its
        // first tap asks (`toggleVoice`).
    }

    /// Whether the mic button is tappable: not while sending, and only if voice is either
    /// already usable or permission hasn't been asked yet (first tap triggers the prompt).
    private var canUseVoice: Bool { voiceInput.canUseVoice }
    private var micButtonEnabled: Bool {
        !chrome.sending && (canUseVoice || voiceInput.authorization == .notDetermined)
    }

    private func toggleVoice() {
        if voiceInput.isRecording {
            voiceInput.stopTranscribing { finalText in
                let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    // Append to the draft (not replace) so a user can speak into existing text.
                    draft = draft.isEmpty ? trimmed : "\(draft) \(trimmed)"
                }
            }
        } else {
            // First tap with undetermined permission triggers the system prompt; if granted,
            // start transcribing immediately on the next tap. If already authorized, start now.
            if voiceInput.authorization == .notDetermined {
                voiceInput.requestAuthorization { state in
                    if state == .authorized {
                        voiceInput.startTranscribing { partial in
                            draft = partial
                        }
                    }
                }
            } else {
                voiceInput.startTranscribing { partial in
                    draft = partial
                }
            }
        }
    }
    #endif

    // MARK: - Actions

    private func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !coach.sending else { return }
        draft = ""
        composerFocused = false
        Task { await coach.send(trimmed) }
    }

    /// K8: Save a coach reply to the journal as a note, so it appears alongside other journal
    /// entries in Insights and can be reviewed later. Uses the existing journal API with a
    /// fixed question ("Coach advice") and the reply text in the notes field.
    private func saveAdvice(_ text: String) {
        let day = Repository.localDayKey(Date())
        let repo = self.repo
        Task {
            await repo.saveJournalAnswer(
                day: day,
                question: "Coach advice",
                answeredYes: true,
                notes: text
            )
        }
    }
}

// MARK: - The composer's draft

/// The composer's text, outside `CoachScreen`'s state so a keystroke re-renders only the views that show
/// it. Persisted for a relaunch (K15) 600 ms after the typing pauses, never per letter. Only ever
/// written from the main thread (the field, the voice input and the screen's actions).
private final class CoachDraftBox: ObservableObject {
    static let defaultsKey = "coach.composerDraft"

    @Published var text: String
    /// The request's token estimate for `text`, worked out once the typing pauses (see `CoachComposerField`).
    @Published var tokenEstimate: Int?
    private var saveTask: Task<Void, Never>?
    private var subscription: AnyCancellable?

    init() {
        text = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? ""
        subscription = $text.dropFirst().sink { [weak self] value in
            self?.scheduleSave(value)
        }
    }

    private func scheduleSave(_ value: String) {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(value, forKey: Self.defaultsKey)
        }
    }
}

/// The input field. Observes the draft box only; the token estimate is worked out 300 ms after the last
/// keystroke rather than on every one (it reads the Keychain and walks the whole transcript).
private struct CoachComposerField: View {
    @ObservedObject var box: CoachDraftBox
    let coach: AICoachEngine
    let focus: FocusState<Bool>.Binding
    let isFocused: Bool
    let onSubmit: (String) -> Void

    var body: some View {
        TextField("Ask Coach about your data…", text: $box.text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(TelosType.body)
            .foregroundStyle(TelosColor.textPrimary)
            .lineLimit(1...5)
            .focused(focus)
            .padding(.horizontal, TelosSpace.m)
            .padding(.vertical, 10)
            .frame(minHeight: TelosSpace.hitTarget)
            .background(TelosColor.surfaceInset,
                        in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                .strokeBorder(isFocused ? StrandPalette.focusRing : TelosColor.line,
                              lineWidth: isFocused ? TelosStroke.focus : TelosStroke.line))
            .onSubmit { onSubmit(box.text) }
            .accessibilityLabel("Question")
            .task(id: box.text) {
                let text = box.text
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    if box.tokenEstimate != nil { box.tokenEstimate = nil }
                    return
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                let next = coach.estimatedTokens(forDraft: text)
                if box.tokenEstimate != next { box.tokenEstimate = next }
            }
    }
}

/// Send, enabled while there is something to send.
private struct CoachSendButton: View {
    @ObservedObject var box: CoachDraftBox
    let sending: Bool
    let onSend: (String) -> Void

    var body: some View {
        Button {
            onSend(box.text)
        } label: {
            Group {
                if sending {
                    ProgressView().controlSize(.small).tint(TelosColor.onAccent)
                } else {
                    Image(systemName: "arrow.up")
                        .font(TelosType.glyphControl)
                }
            }
            .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
            .foregroundStyle(TelosColor.onAccent)
            .background(StrandPalette.accent,
                        in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
        }
        .buttonStyle(TelosPressButtonStyle())
        .disabled(sending || box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityLabel("Send")
    }
}

/// K12: A subtle token estimate shown below the composer when the draft is non-empty.
/// Uses the ~4 chars/token heuristic — an estimate only, not an exact tokenizer count.
private struct CoachTokenEstimate: View {
    @ObservedObject var box: CoachDraftBox

    var body: some View {
        if let tokens = box.tokenEstimate,
           !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            HStack(spacing: TelosSpace.xs) {
                Image(systemName: "speedometer")
                    .font(TelosType.glyphDelta)
                    .foregroundStyle(TelosColor.textTertiary)
                    .accessibilityHidden(true)
                Text("~\(tokens) tokens")
                    .font(TelosType.scaleNumber)
                    .foregroundStyle(TelosColor.textTertiary)
                if tokens > 8000 {
                    Text("· may exceed small context windows")
                        .font(TelosType.scaleNumber)
                        .foregroundStyle(TelosColor.textTertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, TelosSpace.xxs)
        }
    }
}

// MARK: - The transcript

/// The conversation. Observes the ROW list only (`CoachTranscriptModel`), fed from the engine's
/// `messages` publisher; each bubble observes its own text. A streamed chunk re-renders one bubble.
private struct CoachTranscriptList: View, Equatable {
    let coach: AICoachEngine
    /// Handed down, never observed: only an inline chart reads it, once per message.
    let repo: Repository
    let sending: Bool
    let onSave: (String) -> Void

    /// EQUATABLE, so a screen pass (keyboard frame, focus, budget, voice) does not re-run every row.
    /// `onSave` is left out: it only ever writes through `repo`, which is compared.
    static func == (lhs: CoachTranscriptList, rhs: CoachTranscriptList) -> Bool {
        lhs.coach === rhs.coach && lhs.repo === rhs.repo && lhs.sending == rhs.sending
    }

    @StateObject private var model: CoachTranscriptModel

    init(coach: AICoachEngine, repo: Repository, sending: Bool, onSave: @escaping (String) -> Void) {
        self.coach = coach
        self.repo = repo
        self.sending = sending
        self.onSave = onSave
        _model = StateObject(wrappedValue: CoachTranscriptModel(messages: coach.messages))
    }

    var body: some View {
        Group {
            if model.rows.isEmpty {
                emptyTranscript
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // Lazy so off-screen bubbles aren't all resident/laid-out at once; with the
                        // `maxStoredMessages` cap the transcript is already bounded, this keeps render cost flat.
                        LazyVStack(alignment: .leading, spacing: TelosSpace.l) {
                            ForEach(model.rows) { row in
                                // Only the newest reply streams; every other row is a finished value.
                                CoachMessageRow(id: row.id, role: row.role, box: model.box(for: row.id),
                                                streaming: sending && row.id == model.rows.last?.id,
                                                repo: repo, onSave: onSave)
                                    .id(row.id)
                            }
                            if sending {
                                typingIndicator.id("typing")
                            }
                        }
                        .padding(.horizontal, TelosSpace.l)
                        .padding(.vertical, TelosSpace.xxs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // #697 parity: this screen builds its OWN ScrollView rather than going through
                    // ScreenScaffold, so it never inherited the scaffold's horizontal-bounce suppression.
                    #if os(iOS)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    #endif
                    .onChangeCompat(of: model.rows.count) { _ in
                        scrollToEnd(proxy)
                    }
                    .onChangeCompat(of: sending) { _ in
                        scrollToEnd(proxy)
                    }
                }
            }
        }
        .onReceive(coach.$messages) { model.apply($0) }
    }

    private var emptyTranscript: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            Text("Ask your first question")
                .font(TelosType.headline)
                .foregroundStyle(TelosColor.textPrimary)
            Text("Coach reads a summary of your last two weeks plus 30-day averages and recent workouts, then answers in plain language. Try a suggestion below.")
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, TelosSpace.l)
        // FILLS THE VIEWPORT, not 180 points of it. The composer is a bottom safe-area inset on the
        // transcript, so a short empty state pulled it up to just under the text — the input line sat in
        // the middle of the screen for the first question and jumped to the bottom for the second.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var typingIndicator: some View {
        HStack(spacing: TelosSpace.s) {
            ProgressView().controlSize(.small).tint(StrandPalette.accent)
            Text("Coach is thinking…")
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.textSecondary)
            Spacer(minLength: 0)
        }
        .accessibilityLabel("Coach is thinking")
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        withAnimation(TelosMotion.fade) {
            if sending {
                proxy.scrollTo("typing", anchor: .bottom)
            } else if let last = model.rows.last {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }
}

/// One message. Observes ONLY its own text box, so a streamed chunk re-renders this leaf and no other.
private struct CoachMessageRow: View {
    let id: UUID
    let role: ChatMessage.Role
    @ObservedObject var box: CoachMessageBox
    let streaming: Bool
    let repo: Repository
    let onSave: (String) -> Void

    var body: some View {
        switch role {
        case .user:
            UserBubble(text: box.text)
        case .assistant:
            // EQUATABLE, SO A KEYSTROKE DOES NOT RE-RENDER THE CONVERSATION: a reply whose text has not
            // changed skips its body. Memory commands are hidden while a reply is still streaming; they
            // are stripped for good when it finishes (see `CoachMemory.apply`).
            AssistantBubble(id: id, text: CoachMemory.hidingCommands(box.text), streaming: streaming,
                            repo: repo, onSave: onSave)
                .equatable()
        }
    }
}

/// The wearer's message: right-aligned on a `surfaceInset` bubble without a border, radius 18, verbatim text (typed `*`
/// or `#` never turn into formatting).
private struct UserBubble: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            Text(text)
                .font(TelosType.body)
                .foregroundStyle(TelosColor.textPrimary)
                .textSelection(.enabled)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, TelosSpace.m)
                .padding(.vertical, 10)
                .background(TelosColor.surfaceInset,
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: 520, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You said: \(text)")
    }
}

/// One assistant reply: plain text, full width on the canvas, no rail and no bubble (owner: simpler).
///
/// PARSED ONCE, DRAWN AS A FEW TEXTS. The reply is parsed into blocks by `CoachReplyCache` (keyed by message
/// id + text, so a row the lazy stack rebuilds on scroll does not parse again) and each block is one `Text`
/// or one small chart. No Markdown view tree, no text-selection layer, no forced `fixedSize` measuring:
/// those were what made scrolling past finished replies stutter. `Equatable` on id, text and streaming.
private struct AssistantBubble: View, Equatable {
    let id: UUID
    let text: String
    let streaming: Bool
    let repo: Repository
    let onSave: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && lhs.streaming == rhs.streaming
    }

    var body: some View {
        let reply = CoachReplyCache.shared.reply(id: id, text: text, streaming: streaming)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<reply.blocks.count, id: \.self) { i in
                CoachReplyBlockView(block: reply.blocks[i], messageId: id, repo: repo)
                    .padding(.top, i == 0 ? 0 : Self.gap(before: reply.blocks[i], after: reply.blocks[i - 1]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // K8: Copy / Share / Save context menu on assistant replies (chart tokens left out).
        .contextMenu {
            Button {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(reply.plain, forType: .string)
                #else
                UIPasteboard.general.string = reply.plain
                #endif
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            ShareLink(item: reply.plain) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Button {
                onSave(reply.plain)
            } label: {
                Label("Save to Journal", systemImage: "square.and.pencil")
            }
        }
    }

    /// Paragraph spacing: list items sit close, a heading gets air above it, everything else a paragraph gap.
    private static func gap(before block: CoachReplyBlock, after previous: CoachReplyBlock) -> CGFloat {
        switch (previous, block) {
        case (.bullet, .bullet): return TelosSpace.xs + 2
        case (_, .heading): return TelosSpace.l
        case (.heading, _), (.note, _): return TelosSpace.xs
        default: return TelosSpace.m
        }
    }
}

/// One block of a reply, in the app's type: body text with comfortable leading, quiet headings, bullets
/// with a hanging indent, and the inline chart. Links in the text are tappable (accent tint).
private struct CoachReplyBlockView: View {
    let block: CoachReplyBlock
    let messageId: UUID
    let repo: Repository

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .font(TelosType.body)
                .foregroundStyle(TelosColor.textPrimary)
                .lineSpacing(4)
                .tint(StrandPalette.accent)
        case .heading(let text):
            Text(text)
                .font(TelosType.subhead.weight(.semibold))
                .foregroundStyle(TelosColor.textSecondary)
        case .bullet(let marker, let text, let level):
            HStack(alignment: .firstTextBaseline, spacing: TelosSpace.xs) {
                Text(verbatim: marker)
                    .font(marker == "•" ? TelosType.body : TelosType.body.monospacedDigit())
                    .foregroundStyle(TelosColor.textTertiary)
                    .frame(minWidth: 16, alignment: .leading)
                Text(text)
                    .font(TelosType.body)
                    .foregroundStyle(TelosColor.textPrimary)
                    .lineSpacing(4)
                    .tint(StrandPalette.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(level) * TelosSpace.l)
        case .note(let text):
            Text(text)
                .font(TelosType.footnote.weight(.semibold))
                .foregroundStyle(TelosColor.textTertiary)
        case .quote(let text):
            // Indented and secondary; deliberately no bar on the left edge.
            Text(text)
                .font(TelosType.body)
                .foregroundStyle(TelosColor.textSecondary)
                .lineSpacing(4)
                .padding(.leading, TelosSpace.l)
        case .code(let code):
            Text(verbatim: code)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(TelosColor.textPrimary)
                .padding(TelosSpace.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TelosColor.surfaceInset,
                            in: RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous))
        case .chart(let token):
            CoachInlineChart(token: token, messageId: messageId, repo: repo)
        case .chip(let text):
            // What the app did with a reminder the coach asked for (`CoachReminderStore.apply`).
            HStack(spacing: TelosSpace.xs) {
                Image(systemName: "bell.fill")
                    .font(TelosType.glyphDelta)
                    .foregroundStyle(TelosColor.bestGold)
                    .accessibilityHidden(true)
                Text(verbatim: text)
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, TelosSpace.m)
            .padding(.vertical, TelosSpace.xs + 2)
            .background(TelosColor.surfaceInset, in: Capsule(style: .continuous))
        }
    }
}

/// A small chart the coach placed in its reply (`[[chart:hrv:30]]`): the wearer's OWN stored series over
/// the window, its title and unit, the newest value and its date. Tap opens the scrubbable detail sheet.
///
/// The series is read once per message and token (`CoachChartCache`) and the row's first draw takes it
/// from there, so a reply scrolling back into view does not read or jump. Nothing to draw → nothing shown.
private struct CoachInlineChart: View {
    let token: CoachChartToken
    let messageId: UUID
    let repo: Repository

    @State private var load: CoachChartLoad

    /// Larger than the first cut (owner, 2026-12: "make the coach's charts a bit bigger").
    static let height: CGFloat = 150

    init(token: CoachChartToken, messageId: UUID, repo: Repository) {
        self.token = token
        self.messageId = messageId
        self.repo = repo
        _load = State(initialValue: CoachChartCache.shared.state(messageId: messageId, token: token))
    }

    var body: some View {
        Group {
            switch load {
            case .pending:
                RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                    .fill(TelosColor.surfaceInset)
                    .frame(height: Self.height)
                    .task(id: token) {
                        let result = await CoachChartCache.shared.load(messageId: messageId, token: token, repo: repo)
                        if result != load { load = result }
                    }
            case .empty:
                EmptyView()
            case .ready(let series):
                card(series)
            }
        }
    }

    private func card(_ series: CoachChartSeries) -> some View {
        let metric = token.metric
        let last = series.last
        let value = Self.number(last.value, decimals: metric.decimals)
        let date = last.date.formatted(.dateTime.day().month(.abbreviated).locale(AppLanguage.activeLocale))
        let unit = series.unit
        return VStack(alignment: .leading, spacing: TelosSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: TelosSpace.xs) {
                Text(verbatim: metric.title)
                    .font(TelosType.footnote.weight(.semibold))
                    .foregroundStyle(TelosColor.textSecondary)
                    .lineLimit(1)
                if !unit.isEmpty {
                    Text(verbatim: unit)
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                }
                Spacer(minLength: TelosSpace.s)
                Text(verbatim: value)
                    .font(TelosType.subhead.weight(.semibold).monospacedDigit())
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: date)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineLimit(1)
            }
            // Clear of the detail sheet's corner glyph.
            .padding(.trailing, TelosSpace.s)
            ZStack {
                CoachSparkline(xs: series.xs, ys: series.ys)
                    .stroke(StrandPalette.accent,
                            style: StrokeStyle(lineWidth: TelosStroke.data, lineCap: .round, lineJoin: .round))
                CoachSparkDot(x: series.xs.last ?? 1, y: series.ys.last ?? 0.5)
                    .fill(StrandPalette.accent)
            }
            .frame(maxHeight: .infinity)
            // The scale the taller card has room for: the window's high and low, and its two ends.
            .overlay(alignment: .topLeading) { scaleLabel(series.points.map(\.value).max(), decimals: metric.decimals) }
            .overlay(alignment: .bottomLeading) { scaleLabel(series.points.map(\.value).min(), decimals: metric.decimals) }
            if let first = series.points.first?.date, let end = series.points.last?.date {
                HStack {
                    Text(verbatim: first.formatted(.dateTime.day().month(.abbreviated).locale(AppLanguage.activeLocale)))
                    Spacer(minLength: TelosSpace.s)
                    Text(verbatim: end.formatted(.dateTime.day().month(.abbreviated).locale(AppLanguage.activeLocale)))
                }
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, TelosSpace.m)
        .padding(.vertical, TelosSpace.s)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TelosColor.surfaceInset,
                    in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(metric.title), \(value) \(unit), \(date)"))
        // Tap: the shared scrubbable detail sheet (Screens/Charts), over the same points.
        .chartDetail(title: Text(verbatim: metric.title), unit: unit, decimals: metric.decimals,
                     tint: StrandPalette.accent,
                     series: series.points.map { ChartSeriesPoint(date: $0.date, value: $0.value) })
    }

    @ViewBuilder
    private func scaleLabel(_ v: Double?, decimals: Int) -> some View {
        if let v {
            Text(verbatim: Self.number(v, decimals: decimals))
                .font(TelosType.caption.monospacedDigit())
                .foregroundStyle(TelosColor.textTertiary)
                .padding(.horizontal, 3)
                .background(TelosColor.surfaceInset.opacity(0.85), in: Capsule())
                .accessibilityHidden(true)
        }
    }

    private static func number(_ v: Double, decimals: Int) -> String {
        v.formatted(.number.precision(.fractionLength(decimals)).locale(AppLanguage.activeLocale))
    }
}

/// The chart's line through points already placed on a 0…1 square (`CoachChartSeries.xs` / `.ys`).
private struct CoachSparkline: Shape {
    let xs: [Double]
    let ys: [Double]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let inset: CGFloat = 3
        let r = rect.insetBy(dx: inset, dy: inset)
        for i in 0..<min(xs.count, ys.count) {
            let p = CGPoint(x: r.minX + CGFloat(xs[i]) * r.width, y: r.maxY - CGFloat(ys[i]) * r.height)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

/// The newest point, as a dot on the line's end.
private struct CoachSparkDot: Shape {
    let x: Double
    let y: Double

    func path(in rect: CGRect) -> Path {
        let inset: CGFloat = 3
        let r = rect.insetBy(dx: inset, dy: inset)
        let c = CGPoint(x: r.minX + CGFloat(x) * r.width, y: r.maxY - CGFloat(y) * r.height)
        return Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6))
    }
}

// MARK: - Small shared pieces

/// A prompt / analysis chip: capsule on `surfaceInset` with a hairline (an accent hairline for the named
/// analyses), 32 pt visual in a 36 pt row: the pre-2.0 density, so the dock does not eat the transcript.
private struct CoachChipLabel: View {
    let text: String
    var symbol: String? = nil
    var emphasised = false

    var body: some View {
        HStack(spacing: TelosSpace.xs) {
            if let symbol {
                Image(systemName: symbol)
                    .font(TelosType.glyphDelta)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(TelosType.footnote)
                .lineLimit(1)
        }
        .foregroundStyle(emphasised ? TelosColor.textPrimary : TelosColor.textSecondary)
        .padding(.horizontal, TelosSpace.m)
        .frame(minHeight: 32)
        .background(TelosColor.surfaceInset, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous)
            .strokeBorder(emphasised ? StrandPalette.accent.opacity(0.45) : TelosColor.line,
                          lineWidth: TelosStroke.line))
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

/// An error line from the engine: the warning glyph and the message in `critical` ink on its wash.
private struct CoachErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: TelosSpace.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.critical)
                .accessibilityHidden(true)
            Text(message)
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.critical)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(TelosSpace.m)
        .background(TelosColor.criticalWash,
                    in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Error: \(message)")
    }
}

/// The privacy line under the setup card and the settings sheet.
private struct CoachPrivacyFootnote: View {
    let provider: AIProvider

    var body: some View {
        Label {
            Text(provider == .custom
                 ? "Coach talks only to the server URL you set. Point it at a local model (Ollama, LM Studio, llama.cpp) to keep everything on your own machine. Nothing is sent until you ask."
                 : "This is the only feature that leaves \(Platform.deviceNounPhrase). It sends a summary of your metrics to \(provider.displayName) using your own key. Nothing is sent until you ask.")
                .font(TelosType.footnote)
                .foregroundStyle(TelosColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "lock.shield")
                .foregroundStyle(TelosColor.textTertiary)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    /// The setup / repair text field: `surfaceInset`, radius `control`, 1 pt `line`, 44 pt tall.
    func coachFieldStyle() -> some View {
        self
            .textFieldStyle(.plain)
            .font(TelosType.body)
            .foregroundStyle(TelosColor.textPrimary)
            .padding(.horizontal, TelosSpace.m)
            .padding(.vertical, 10)
            .frame(minHeight: TelosSpace.hitTarget)
            .background(TelosColor.surfaceInset,
                        in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                .strokeBorder(TelosColor.line, lineWidth: TelosStroke.line))
    }
}

/// A settings-sheet row card: the glass card with a toggle row inside (icon · title + line · switch).
private struct CoachToggleCard: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let accessibilityLabel: LocalizedStringKey
    @Binding var isOn: Bool

    var body: some View {
        StrandCard(padding: TelosSpace.m) {
            HStack(spacing: TelosSpace.m) {
                Image(systemName: icon)
                    .font(TelosType.glyphRow)
                    .foregroundStyle(isOn ? StrandPalette.accent : TelosColor.textTertiary)
                    .frame(width: 28, height: 28)
                    .background(TelosColor.surfaceInset,
                                in: RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                    Text(title)
                        .font(TelosType.subhead.weight(.semibold))
                        .foregroundStyle(TelosColor.textPrimary)
                    Text(detail)
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: TelosSpace.s)
                Toggle("", isOn: $isOn)
                    .labelsHidden().toggleStyle(.switch).tint(StrandPalette.accent)
                    .accessibilityLabel(Text(accessibilityLabel))
            }
        }
    }
}

// MARK: - Setup (no key yet)

/// The one setup card (§6.9): provider as chips, fields on `surfaceInset` radius 12, the model, the key.
/// Observes the engine directly — nothing streams while the coach is unconfigured.
private struct CoachSetupCard: View {
    @ObservedObject var coach: AICoachEngine

    /// Pending key text (never persisted here, handed to `setKey`).
    @State private var keyDraft: String = ""
    /// Whether the model selector is in free-text "Custom…" mode.
    @State private var customModel: Bool = false
    /// The id typed in the "Custom…" field.
    @State private var customModelDraft: String = ""

    /// Sentinel tag for the "Custom…" entry in the model Picker.
    private let customModelTag = "__custom__"

    var body: some View {
        StrandCard(padding: TelosSpace.l) {
            VStack(alignment: .leading, spacing: TelosSpace.l) {
                HStack(spacing: TelosSpace.s) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(StrandPalette.accent)
                        .accessibilityHidden(true)
                    Text("Connect a provider")
                        .font(TelosType.headline)
                        .foregroundStyle(TelosColor.textPrimary)
                }

                Text("Coach uses your own API key. Pick a provider, paste a key, and choose a model. Your key is stored securely in the Keychain and never leaves \(Platform.deviceNounPhrase) except as the request you make.")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Provider — as chips (§6.9), bound to the same `provider`.
                VStack(alignment: .leading, spacing: TelosSpace.s) {
                    Text("Provider").strandOverline()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: TelosSpace.s) {
                            ForEach(AIProvider.allCases) { p in
                                TelosChip(verbatim: p.displayName, isOn: coach.provider == p) {
                                    coach.provider = p
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Provider")
                }

                // Server URL (Custom / local LLM only)
                if coach.provider == .custom {
                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        Text("Server URL").strandOverline()
                        TextField("http://localhost:11434/v1", text: $coach.customBaseURL)
                            .coachFieldStyle()
                            .disableAutocorrection(true)
                            .accessibilityLabel("Server URL")
                        Text("Any OpenAI-compatible server: Ollama, LM Studio, llama.cpp, or your own gateway. Stays on your network; nothing leaves \(Platform.deviceNounPhrase).")
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        Text("Key header").strandOverline()
                        Picker("Key header", selection: $coach.customAuthHeader) {
                            ForEach(CustomAIAuthHeader.allCases) { header in
                                Text(header.displayName).tag(header)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Key header")
                        Text("Use Bearer for most local servers; use x-api-key for gateways that require the key in that header.")
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // Model
                modelSelector

                // Key
                VStack(alignment: .leading, spacing: TelosSpace.s) {
                    Text(coach.provider == .custom ? "API key (optional)" : "API key").strandOverline()
                    SecureField(coach.provider == .custom
                                ? "Only if your server requires one"
                                : "Paste your \(coach.provider.displayName) API key", text: $keyDraft)
                        .coachFieldStyle()
                        .onSubmit { coach.provider == .custom ? connectCustom() : saveKey() }
                        .accessibilityLabel("API key")
                }

                HStack {
                    if coach.provider == .custom {
                        NoopButton("Connect", systemImage: "link", kind: .primary, action: connectCustom)
                            .disabled(coach.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        NoopButton("Save key", systemImage: "key.fill", kind: .primary, action: saveKey)
                            .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Spacer()
                }

                // Whatever the last attempt from THIS card ran into. The setup card had no error line
                // at all, so every way it can fail before a key is committed failed silently: a Refresh
                // the provider turned away, a Connect to a server that wants auth. No repair affordance
                // beside it, unlike the chat: the key field is already on screen.
                if let error = coach.errorText, !error.isEmpty {
                    CoachErrorBanner(message: error)
                }

                Rectangle().fill(TelosColor.lineSoft).frame(height: TelosStroke.line)
                CoachPrivacyFootnote(provider: coach.provider)
            }
        }
    }

    /// Model selector: a Picker over `coach.availableModels` with a free-text "Custom…" path and a
    /// "Refresh models" button that fetches the provider's live list.
    private var modelSelector: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            HStack {
                Text("Model").strandOverline()
                Spacer()
                Button {
                    Task { await coach.refreshModels() }
                } label: {
                    Label("Refresh models", systemImage: "arrow.clockwise")
                        .font(TelosType.footnote)
                        .labelStyle(.titleAndIcon)
                        .frame(minHeight: TelosSpace.hitTarget)
                }
                .buttonStyle(.plain)
                .foregroundStyle(StrandPalette.accent)
                .disabled(!coach.hasKey)
                .help("Fetch the available models from \(coach.provider.displayName) using your saved key")
                .accessibilityLabel("Refresh models from provider")
            }

            Picker("Model", selection: modelPickerSelection) {
                ForEach(coach.availableModels, id: \.self) { m in
                    Text(m).tag(m)
                }
                Divider()
                Text("Custom…").tag(customModelTag)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityLabel("Model")

            if customModel {
                HStack(spacing: TelosSpace.s) {
                    TextField("Enter a model id", text: $customModelDraft)
                        .coachFieldStyle()
                        .onSubmit(applyCustomModel)
                        .accessibilityLabel("Custom model id")

                    Button("Use", action: applyCustomModel)
                        .buttonStyle(NoopButtonStyle(.secondary))
                        .disabled(customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Use custom model")
                }
            }
        }
    }

    /// Bridges the model Picker to `coach.model`, with a "Custom…" sentinel that opens the free-text
    /// field instead of selecting a real id.
    private var modelPickerSelection: Binding<String> {
        Binding(
            get: { customModel ? customModelTag : coach.model },
            set: { newValue in
                if newValue == customModelTag {
                    customModel = true
                    if customModelDraft.isEmpty { customModelDraft = coach.model }
                } else {
                    customModel = false
                    coach.model = newValue
                }
            }
        )
    }

    private func applyCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        coach.setCustomModel(trimmed)
        customModel = false
    }

    private func saveKey() {
        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        coach.setKey(trimmed)
        keyDraft = ""
    }

    /// Commit the Custom (local) provider: save an optional key, then connect on the entered URL.
    private func connectCustom() {
        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            coach.setKey(trimmed)
            keyDraft = ""
        }
        coach.connectCustom()
    }
}

// MARK: - The coach instructions editor

/// The editable system prompt. Holds its own working text, so a keystroke re-renders this editor and not
/// the whole settings sheet, and hands it to the engine 400 ms after the typing pauses (and as the editor
/// goes away): every hand-over is a defaults write plus a publish from the engine that each coach view
/// redraws for, which per keystroke was the lag. The edit still takes effect on the next message.
private struct CoachPromptEditor: View {
    @ObservedObject var coach: AICoachEngine
    @State private var text: String
    /// An edit not yet handed to the engine.
    @State private var dirty = false
    @State private var saveTask: Task<Void, Never>?

    init(coach: AICoachEngine, initial: String) {
        _coach = ObservedObject(wrappedValue: coach)
        _text = State(initialValue: initial)
    }

    @ViewBuilder
    var body: some View {
        TextEditor(text: $text)
            .font(TelosType.body)
            .foregroundStyle(TelosColor.textPrimary)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 140, maxHeight: 240)
            .padding(TelosSpace.s)
            .background(TelosColor.surfaceInset,
                        in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                .strokeBorder(TelosColor.line, lineWidth: TelosStroke.line))
            .onChangeCompat(of: text) { _ in
                dirty = true
                saveTask?.cancel()
                saveTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard !Task.isCancelled else { return }
                    commit()
                }
            }
            .onDisappear { commit() }
            .accessibilityLabel("Coach instructions editor")

        HStack {
            Spacer()
            Button {
                saveTask?.cancel()
                dirty = false
                coach.resetSystemPrompt()
                text = coach.customSystemPrompt
            } label: {
                Label("Reset to default", systemImage: "arrow.uturn.backward")
                    .font(TelosType.footnote)
                    .labelStyle(.titleAndIcon)
                    .frame(minHeight: TelosSpace.hitTarget)
            }
            .buttonStyle(.plain)
            .foregroundStyle(StrandPalette.accent)
            .disabled(!coach.hasCustomSystemPrompt)
            .accessibilityLabel("Reset coach instructions to default")
        }
    }

    private func commit() {
        saveTask?.cancel()
        guard dirty else { return }
        dirty = false
        coach.customSystemPrompt = text
    }
}

// MARK: - The settings sheet ("System settings")

/// Everything that used to sit above the transcript. One sheet, opened from the header, so the chat
/// screen is a chat screen. Observes the engine while it is open (the toggles bind to it).
private struct CoachMenuSheet: View {
    @ObservedObject var coach: AICoachEngine
    let onDone: () -> Void

    /// K2: confirmation gate for "Clear conversation", held HERE. It used to be raised on the chat
    /// underneath, and a dialog cannot present from a view that is covered by a sheet, so the menu item
    /// did nothing at all.
    @State private var showClearConfirm = false

    /// Whether the editable-system-prompt section is expanded. Collapsed by default.
    @State private var promptExpanded: Bool = false
    // K5: scheduled morning-brief notification settings (CoachBriefScheduler).
    @State private var briefEnabled: Bool = CoachBriefScheduler.isEnabled
    @State private var briefMinutes: Int = CoachBriefScheduler.timeMinutes
    @State private var briefGenerating = false
    @State private var briefStatus: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: TelosSpace.m) {
                    connectedHeader
                    consentBar
                    // v5: a SECOND opt-in, only meaningful once data access is on.
                    if coach.dataConsent { onDeviceSignalsBar }
                    systemPromptBar
                    morningBriefBar
                    remindersLink
                    CoachMemoryPanel()
                    CoachPrivacyFootnote(provider: coach.provider)
                }
                .padding(TelosSpace.l)
            }
            .background(TelosColor.canvas.ignoresSafeArea())
            .navigationTitle("System settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
            .confirmationDialog(
                "Clear conversation?",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear", role: .destructive) { coach.clearConversation() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes the saved conversation from this device. Coach history is your own notes, not medical advice.")
            }
        }
        #if os(iOS)
        .presentationBackground(TelosColor.canvas)
        #endif
    }

    private var connectedHeader: some View {
        HStack(spacing: TelosSpace.s) {
            StatePill("\(coach.provider.displayName) · \(coach.model)", tone: .accent, showsDot: true)
            Spacer()
            if coach.sending {
                StatePill("Thinking", tone: .accent, pulsing: true)
            }
            #if os(iOS)
            connectionMenu
            #endif
        }
    }

    #if os(iOS)
    /// #2206: Clear conversation and Disconnect, drawn where iPhone can reach them.
    ///
    /// `RootTabView.tab(...)` wraps every primary tab root in a NavigationStack and applies
    /// `.toolbar(.hidden, for: .navigationBar)`, because each screen draws its own in-content header.
    /// So these two were being placed into a bar this platform never shows. Disconnect is the ONLY route
    /// back to the setup card, which is the only place an API key can be typed. A menu rather than a bare
    /// button because it needs two taps to reach a destructive action.
    ///
    /// Worth knowing before changing `disconnect()`: neither `hasKey` nor `isConfigured` is published,
    /// since `hasKey` reads the Keychain on each evaluation. The setup card reappears because
    /// `disconnect()` publishes (it clears the transcript and the error), which re-reads the chrome
    /// snapshot and with it `isConfigured`.
    private var connectionMenu: some View {
        Menu {
            Button {
                showClearConfirm = true
            } label: {
                Label("Clear conversation", systemImage: "trash")
            }
            .disabled(coach.messages.isEmpty)
            Button(role: .destructive) {
                coach.disconnect()
            } label: {
                Label("Disconnect", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(TelosType.headline)
                .foregroundStyle(TelosColor.textSecondary)
                .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Connection")
    }
    #endif

    /// Explicit, revocable permission for the coach to read & send the user's data. Off by default.
    private var consentBar: some View {
        // The ON line NAMES what a session carries rather than saying "workouts" and leaving the reader
        // to guess how much that is: the sport, how long, how far and how hard, per session. This toggle
        // is the only place someone is asked to agree to it. Android says the same sentence (#2033).
        CoachToggleCard(
            icon: coach.dataConsent ? "lock.open.fill" : "lock.fill",
            title: "Let the coach use my data",
            detail: coach.dataConsent
                ? "On: your charge, rest, HRV and workouts are sent to the provider, each workout with its sport, duration, distance and heart rate."
                : "Off: the coach answers generally and sends none of your metrics.",
            accessibilityLabel: "Let the coach use my data",
            isOn: $coach.dataConsent)
    }

    /// The v5 second opt-in: the LAB BOOK summary. It no longer carries the wearer's patterns — those
    /// ride the habit summary that goes with data access (they replaced the raw 7-day journal dump,
    /// which was already sent under data access) — so the copy says the Lab Book and nothing more.
    /// Summary-only, never raw readings, so the no-raw-egress posture holds.
    private var onDeviceSignalsBar: some View {
        CoachToggleCard(
            icon: coach.includeOnDeviceSignals ? "checklist.checked" : "checklist",
            title: "Also share my Lab Book",
            detail: coach.includeOnDeviceSignals
                ? "On: a short summary of your logged health numbers is added. Summaries only, never raw readings."
                : "Off: your Lab Book is not shared.",
            accessibilityLabel: "Also share my Lab Book with the coach",
            isOn: $coach.includeOnDeviceSignals)
    }

    /// Editable system prompt, the instructions that frame the coach. Collapsed by default; expanding
    /// reveals a TextEditor bound to the engine (edits persist to UserDefaults and take effect on the
    /// next message) plus a Reset-to-default control.
    private var systemPromptBar: some View {
        StrandCard(padding: TelosSpace.m) {
            VStack(alignment: .leading, spacing: promptExpanded ? TelosSpace.s : 0) {
                Button {
                    withAnimation(TelosMotion.fade) {
                        promptExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: TelosSpace.m) {
                        Image(systemName: "text.alignleft")
                            .font(TelosType.glyphRow)
                            .foregroundStyle(coach.hasCustomSystemPrompt ? StrandPalette.accent : TelosColor.textTertiary)
                            .frame(width: 28, height: 28)
                            .background(TelosColor.surfaceInset,
                                        in: RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                            Text("Coach instructions")
                                .font(TelosType.subhead.weight(.semibold))
                                .foregroundStyle(TelosColor.textPrimary)
                            Text(coach.hasCustomSystemPrompt
                                 ? "Customised. Your edited instructions frame every reply."
                                 : "Edit how the coach thinks and talks. Takes effect on your next message.")
                                .font(TelosType.footnote)
                                .foregroundStyle(TelosColor.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: TelosSpace.s)
                        Image(systemName: promptExpanded ? "chevron.up" : "chevron.down")
                            .font(TelosType.glyphChevron)
                            .foregroundStyle(TelosColor.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(promptExpanded ? "Collapse coach instructions" : "Edit coach instructions")

                if promptExpanded {
                    // Its own view with its own text: see `CoachPromptEditor`.
                    CoachPromptEditor(coach: coach, initial: coach.customSystemPrompt)
                }
            }
        }
    }

    /// The reminders the coach set from the chat (and any the wearer keeps), one tap away.
    private var remindersLink: some View {
        NavigationLink {
            CoachRemindersView()
        } label: {
            StrandCard(padding: TelosSpace.m) {
                HStack(spacing: TelosSpace.m) {
                    Image(systemName: "bell")
                        .font(TelosType.glyphRow)
                        .foregroundStyle(TelosColor.bestGold)
                        .frame(width: 28, height: 28)
                        .background(TelosColor.surfaceInset,
                                    in: RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                        Text("Reminders")
                            .font(TelosType.subhead.weight(.semibold))
                            .foregroundStyle(TelosColor.textPrimary)
                        Text("Ask the coach in the chat to remind you of something; it appears here.")
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: TelosSpace.s)
                    Image(systemName: "chevron.right")
                        .font(TelosType.glyphChevron)
                        .foregroundStyle(TelosColor.textTertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }

    /// K5: the scheduled morning-brief notification settings — enable toggle, time-of-day picker, and an
    /// explicit "Generate now" button.
    private var morningBriefBar: some View {
        StrandCard(padding: TelosSpace.m) {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                HStack(spacing: TelosSpace.m) {
                    Image(systemName: briefEnabled ? "sunrise.fill" : "sunrise")
                        .font(TelosType.glyphRow)
                        .foregroundStyle(briefEnabled ? StrandPalette.accent : TelosColor.textTertiary)
                        .frame(width: 28, height: 28)
                        .background(TelosColor.surfaceInset,
                                    in: RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                        Text("Morning brief")
                            .font(TelosType.subhead.weight(.semibold))
                            .foregroundStyle(TelosColor.textPrimary)
                        Text(briefEnabled
                             ? "A local notification with today's readiness + training plan, generated on-device each morning."
                             : "Off: nothing is generated or sent on a schedule.")
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: TelosSpace.s)
                    Toggle("", isOn: $briefEnabled)
                        .labelsHidden().toggleStyle(.switch).tint(StrandPalette.accent)
                        .accessibilityLabel("Morning brief")
                }
                .onChangeCompat(of: briefEnabled) { on in
                    CoachBriefScheduler.setEnabled(on, generateBrief: { await coach.generateBrief() }) { outcome in
                        if outcome == .denied {
                            briefEnabled = false
                            briefStatus = "Notifications are off for NOOP — enable them in Settings first."
                        }
                    }
                }

                if briefEnabled {
                    Rectangle().fill(TelosColor.lineSoft).frame(height: TelosStroke.line)
                    HStack {
                        Text("Time")
                            .font(TelosType.subhead)
                            .foregroundStyle(TelosColor.textPrimary)
                        Spacer()
                        DatePicker("", selection: briefTimeBinding, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .accessibilityLabel("Morning brief time")
                    }
                    .frame(minHeight: TelosSpace.hitTarget)
                    Text("At \(Platform.deviceNounPhrase == "Mac" ? "this time" : "or soon after"), NOOP will use your key to generate today's brief. Best-effort: \(Platform.deviceNounPhrase) decides exactly when a backgrounded app wakes.")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    NoopButton(briefGenerating ? "Generating…" : "Generate now", systemImage: "sparkles", kind: .secondary) {
                        generateBriefNow()
                    }
                    .disabled(briefGenerating)
                    if let briefStatus {
                        Text(briefStatus)
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textTertiary)
                    }
                }
            }
        }
    }

    private var briefTimeBinding: Binding<Date> {
        Binding(
            get: {
                var c = DateComponents()
                c.hour = briefMinutes / 60
                c.minute = briefMinutes % 60
                return Calendar.current.date(from: c) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                // A picker time always carries both components; 07:00 is the scheduler's own default.
                let m = (c.hour ?? 7) * 60 + (c.minute ?? 0)
                briefMinutes = m
                CoachBriefScheduler.setTimeMinutes(m, generateBrief: { await coach.generateBrief() })
            }
        )
    }

    private func generateBriefNow() {
        Task {
            briefGenerating = true
            briefStatus = nil
            defer { briefGenerating = false }
            let text = await CoachBriefScheduler.generateNow { await coach.generateBrief() }
            if let text {
                coach.appendGeneratedBrief(text)
            } else {
                briefStatus = "Couldn't generate a brief right now — check your key and data access."
            }
        }
    }
}

// MARK: - Reminders

/// Every reminder, with what the OS will actually deliver and a way to delete each (or all).
private struct CoachRemindersView: View {
    @ObservedObject private var store = CoachReminderStore.shared
    @State private var status: UNAuthorizationStatus?
    @State private var confirmClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                permissionCard
                if store.items.isEmpty {
                    Text("No reminders yet. Ask the coach, for example: “Remind me at 22:00 every day to wind down.”")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    StrandCard(padding: TelosSpace.m) {
                        VStack(alignment: .leading, spacing: TelosSpace.s) {
                            ForEach(store.items) { item in
                                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.m) {
                                    VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                                        Text(verbatim: "\(item.timeLabel) · \(item.repeatLabel)")
                                            .font(TelosType.subhead.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(TelosColor.textPrimary)
                                        Text(verbatim: item.context)
                                            .font(TelosType.footnote)
                                            .foregroundStyle(TelosColor.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: TelosSpace.s)
                                    Button {
                                        store.remove(id: item.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(TelosColor.textTertiary)
                                            .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Delete reminder")
                                }
                            }
                        }
                    }
                    Button("Delete all reminders", role: .destructive) { confirmClear = true }
                        .font(TelosType.footnote)
                        .frame(minHeight: TelosSpace.hitTarget)
                }
            }
            .padding(TelosSpace.l)
        }
        .background(TelosColor.canvas.ignoresSafeArea())
        .navigationTitle("Reminders")
        .task { status = await NotificationPermission.status() }
        .confirmationDialog("Delete all reminders?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { store.clear() }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// What the OS says, read rather than assumed, with the one action that can change it.
    @ViewBuilder
    private var permissionCard: some View {
        if let status, !NotificationPermission.delivers(status) {
            StrandCard(padding: TelosSpace.m) {
                VStack(alignment: .leading, spacing: TelosSpace.s) {
                    Text("Notifications are off, so reminders cannot appear.")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    if status == .notDetermined {
                        NoopButton("Allow notifications", systemImage: "bell", kind: .secondary) {
                            Task {
                                let next = await NotificationPermission.requestFromUserAction()
                                self.status = next
                                if NotificationPermission.delivers(next) { store.rescheduleAll() }
                            }
                        }
                    } else {
                        NoopButton("Open Settings", systemImage: "gear", kind: .secondary) {
                            NotificationPermission.openSettings()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - The coach's memory file

/// What the coach has written down, and a way to strike any of it.
///
/// The coach adds and removes entries itself as it talks; this is where the wearer sees exactly what it
/// is carrying from one session to the next, and removes anything wrong or out of date.
private struct CoachMemoryPanel: View {
    @ObservedObject private var memory = CoachMemory.shared

    var body: some View {
        StrandCard(padding: TelosSpace.m) {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                HStack {
                    Text("MEMORY")
                        .telosScale()
                        .foregroundStyle(TelosColor.textSecondary)
                    Spacer()
                    if !memory.items.isEmpty {
                        Button("Clear all", role: .destructive) { memory.clear() }
                            .font(TelosType.caption)
                            .frame(minHeight: TelosSpace.hitTarget)
                    }
                }
                Text("Notes the coach keeps between sessions — plans, injuries, what worked. It reads them "
                     + "at the start of every session and adds or removes them as it goes.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if memory.items.isEmpty {
                    Text("Nothing written yet.")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textTertiary)
                } else {
                    ForEach(memory.items) { item in
                        HStack(alignment: .top, spacing: TelosSpace.s) {
                            Text(item.text)
                                .font(TelosType.subhead)
                                .foregroundStyle(TelosColor.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                memory.remove(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(TelosColor.textTertiary)
                                    .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete memory")
                        }
                    }
                }
            }
        }
    }
}
