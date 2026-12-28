import AVFoundation
#if !targetEnvironment(macCatalyst)
import ActivityKit
#endif
import Foundation
import Observation
import os

/// Hands-free conversation with Hermes: listen, send, speak the reply, listen again. The mic is
/// muted while Hermes talks; the Quiet button cuts a reply off. Permission and clarify requests
/// are read aloud and can be answered by voice.
@Observable @MainActor
final class VoiceController: VoiceChatCommands {
    enum State: Equatable { case idle, listening, thinking, speaking }
    enum Answering: Equatable { case none, approval, clarify }

    private(set) var state: State = .idle {
        didSet {
            if state != oldValue {
                Self.log.notice("state \(String(describing: oldValue), privacy: .public) -> \(String(describing: self.state), privacy: .public)")
                publish()
            }
        }
    }
    private(set) var answering: Answering = .none
    /// Live text of the utterance being spoken by the person.
    private(set) var transcript = ""
    /// Microphone level 0…1 for the meter in the voice bar.
    private(set) var micLevel: Float = 0
    /// The system microphone mode while listening; the screen suggests Voice Isolation when it is
    /// Standard, since that is the one filter for room noise and other voices the phone offers.
    private(set) var microphoneMode: AVCaptureDevice.MicrophoneMode?
    /// Meter readings taken while the current utterance's words were arriving, for the loudness of
    /// each utterance in the bench log: the data a "too quiet, someone else" gate would be tuned on.
    @ObservationIgnored private var utteranceLevels: [Float] = []
    /// When the current utterance's first words arrived; the verifier's audio window starts a
    /// little before it, since the recognizer reports words a moment after they are spoken.
    @ObservationIgnored private var utteranceStartedAt: Date?
    /// Speaker verification of the utterance in progress, started while words still arrive so
    /// the verdict is normally ready when the silence timer fires.
    @ObservationIgnored private var verifying: Task<Float?, Never>?
    @ObservationIgnored private var lastVerdict: Float?
    /// Words dropped because they were not the enrolled voice; shown briefly on the voice screen.
    private(set) var ignoredSpeech: String?
    /// The running score of the utterance in progress is under the bar: the screen fades the live
    /// transcript so a rejection does not come as a surprise.
    private(set) var otherVoiceLikely = false
    var error: String?
    var isActive: Bool { state != .idle }
    /// The microphone is ignored and nothing is sent; Hermes waits. Its current reply still finishes.
    private(set) var isPaused = false { didSet { if isPaused != oldValue { publish() } } }
    var isVoiceChatActive: Bool { isActive }

    private let recognizer = SpeechRecognizer()
    #if !targetEnvironment(macCatalyst)
    @ObservationIgnored private var activity: Activity<VoiceChatActivityAttributes>?
    #endif
    @ObservationIgnored private var startedAt: Date?
    private static let log = Logger(subsystem: "com.sainaney.talaria", category: "voice")
    private let speaker = HermesSpeaker()
    private var splitter = SpeechSentenceSplitter()
    private var silenceTask: Task<Void, Never>?
    private var workingCueTask: Task<Void, Never>?
    /// Set after a barge-in so the rest of the interrupted reply stays silent.
    private var muteReply = false
    /// What is playing is a cue or a question of the app's own, not Hermes's reply; cutting it
    /// off must not silence the reply that follows.
    private var speakingCue = false
    /// Whether the person cut the last reply off; told to Hermes on the next turn.
    private var interruptedLastReply = false
    /// Session switched to the fast alias for voice, and what to restore afterwards.
    private var fastAppliedTo: String?
    private var restoreTo: (model: String, effort: String)?
    /// Words the phone itself said recently, to reject its own speech coming back through the mic.
    private var recentlySpoken: [(at: Date, words: Set<String>)] = []
    private unowned let chat: ChatStore
    private let skills: SkillsStore
    private let settings: ServerSettings

    /// Quiet gap after the transcript stops changing that ends an utterance. Longer while Hermes
    /// is already working, since nothing is waiting on the words and mid-thought pauses are common.
    /// Benchmark experiment 3 (2026-10-03): 1.3 s → 0.8 s; the trailing-connective grace below
    /// still covers a sentence that is clearly unfinished.
    private var endOfUtterance: Duration { chat.isRunning ? .seconds(2) : .milliseconds(800) }
    /// Extra wait granted, at most twice, when the sentence so far clearly is not finished.
    private let unfinishedGrace: Duration = .seconds(1)
    private static let trailingConnectives: Set<String> = [
        "and", "or", "but", "so", "because", "then", "like", "example", "with", "to", "the", "a", "an",
        "of", "in", "on", "at", "for", "is", "are", "was", "if", "that", "which", "i", "we", "you", "it",
        "um", "uh", "er", "also", "plus", "minus", "not", "no", "very", "really", "just",
    ]

    init(chat: ChatStore, skills: SkillsStore, settings: ServerSettings) {
        self.chat = chat
        self.skills = skills
        self.settings = settings
        speaker.auth = { [weak settings] in settings?.auth }
        speaker.output = recognizer
        recognizer.onText = { [weak self] in self?.heard($0) }
        recognizer.onError = { [weak self] in self?.error = $0.localizedDescription }
        recognizer.onLevel = { [weak self] level in
            guard let self else { return }
            micLevel = level
            if !transcript.isEmpty { utteranceLevels.append(level) }
        }
        recognizer.onMicrophoneMode = { [weak self] in self?.microphoneMode = $0 }
        speaker.onFinished = { [weak self] in self?.finishedSpeaking() }
        chat.signal = { [weak self] in self?.handle($0) }
    }

    func start() async {
        guard state == .idle else { return }
        error = nil
        guard await SpeechRecognizer.requestPermissions() else {
            error = VoiceError.permissionDenied.localizedDescription
            return
        }
        do { try recognizer.start() } catch { self.error = error.localizedDescription; return }
        speaker.useServer = settings.serverVoice
        speaker.resetSession()
        transcript = ""
        muteReply = false
        startedAt = Date()
        startActivity()
        state = chat.isRunning ? .thinking : .listening
        promptForPendingRequest()
        // Load (and on a fresh install, compile) the speaker model now, not on the first utterance.
        if settings.voiceOnlyMine, SpeakerVerifier.hasProfile { Task.detached(priority: .utility) { await SpeakerVerifier.shared.warmUp() } }
    }

    /// Pause the microphone only: Hermes keeps working and its reply is still spoken. A sentence
    /// that was just finished (words heard, endpoint timer still running) is sent rather than lost,
    /// since tapping Pause right after speaking is the common case.
    func pause() {
        Self.log.notice("pause requested, pending transcript \(self.transcript.count) chars")
        guard isActive, !isPaused else { return }
        isPaused = true
        if !transcript.isEmpty {
            silenceTask?.cancel()
            utteranceEnded()
        } else {
            silenceTask?.cancel()
            transcript = ""
            recognizer.nextUtterance()
        }
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        transcript = ""
        recognizer.nextUtterance()
        if state == .listening || state == .thinking { state = chat.isRunning ? .thinking : .listening }
    }

    /// Drop the words being understood right now so they are never sent. The mic keeps listening.
    func discardUtterance() {
        guard !transcript.isEmpty else { return }
        silenceTask?.cancel()
        transcript = ""
        utteranceLevels = []
        utteranceStartedAt = nil
        verifying?.cancel()
        verifying = nil
        lastVerdict = nil
        otherVoiceLikely = false
        recognizer.nextUtterance()
    }

    /// Cut off what Hermes is saying right now. The rest of that reply stays silent; the mic and
    /// the chat go on, and Hermes is told next turn that it was cut off.
    func shush() {
        Self.log.notice("shush requested in state \(String(describing: self.state), privacy: .public)")
        guard state == .speaking else { return }
        interruptReply("quiet button")
        finishedSpeaking()
    }

    private func interruptReply(_ reason: String) {
        Self.log.notice("\(self.speakingCue ? "cue" : "reply", privacy: .public) interrupted: \(reason, privacy: .public)")
        speaker.stop()
        if speakingCue {
            // Only the app's own cue was cut; Hermes's reply is still wanted.
            speakingCue = false
        } else {
            splitter = SpeechSentenceSplitter()
            muteReply = true
            interruptedLastReply = true
        }
    }

    func stop() {
        Self.log.notice("voice stop requested in state \(String(describing: self.state), privacy: .public)")
        isPaused = false
        restoreModel()
        silenceTask?.cancel()
        workingCueTask?.cancel()
        speaker.stop()
        recognizer.stop()
        splitter = SpeechSentenceSplitter()
        transcript = ""
        answering = .none
        state = .idle
        startedAt = nil
        endActivity()
    }

    // MARK: Widget and Live Activity

    /// What the widget and the Live Activity show.
    private var shared: VoiceChatState {
        let phase: VoiceChatState.Phase
        if state == .idle { phase = .off }
        else if isPaused { phase = .paused }
        else {
            switch state {
            case .listening: phase = .listening
            case .thinking: phase = .thinking
            case .speaking: phase = .speaking
            case .idle: phase = .off
            }
        }
        return VoiceChatState(phase: phase, startedAt: startedAt, title: chat.session?.title)
    }

    private func publish() {
        let s = shared
        s.save()
        #if !targetEnvironment(macCatalyst)
        if let activity {
            Task { await activity.update(ActivityContent(state: .init(phase: s.phase, title: s.title), staleDate: nil)) }
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        for old in Activity<VoiceChatActivityAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        do {
            activity = try Activity.request(attributes: VoiceChatActivityAttributes(startedAt: startedAt ?? Date()),
                                            content: ActivityContent(state: .init(phase: .listening, title: chat.session?.title), staleDate: nil))
        } catch {
            Self.log.error("live activity: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func endActivity() {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
    #else
    private func startActivity() {}
    private func endActivity() {}
    #endif

    // MARK: Listening

    private func heard(_ text: String) {
        guard !isPaused else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != transcript else { return }
        // The input is muted inside the voice-processing unit while the phone talks, so nothing
        // arrives here during a reply; anything that still does is dropped rather than trusted.
        if speaker.isSpeaking { return }
        // Not while answering: the prompt just said "allow" and "deny", the very words expected back.
        if answering == .none, isEcho(trimmed) { return }
        Bench.mark("partial", "chars=\(trimmed.count)")
        if transcript.isEmpty { utteranceStartedAt = Date() }
        transcript = trimmed
        verifyInProgress()
        silenceTask?.cancel()
        let pause = endOfUtterance
        silenceTask = Task { [weak self, unfinishedGrace] in
            try? await Task.sleep(for: pause)
            var extensions = 0
            while !Task.isCancelled, let self, extensions < 2, Self.soundsUnfinished(self.transcript) {
                extensions += 1
                try? await Task.sleep(for: unfinishedGrace)
            }
            guard !Task.isCancelled else { return }
            self?.utteranceEnded()
        }
    }


    private func utteranceEnded() {
        let text = transcript
        transcript = ""
        recognizer.nextUtterance()
        let levels = utteranceLevels
        utteranceLevels = []
        let started = utteranceStartedAt
        utteranceStartedAt = nil
        let pending = verifying
        verifying = nil
        let earlier = lastVerdict
        lastVerdict = nil
        otherVoiceLikely = false
        guard !text.isEmpty, answering != .none || !isEcho(text) else { return }
        let peak = levels.max() ?? 0
        let mean = levels.isEmpty ? 0 : levels.reduce(0, +) / Float(levels.count)
        Bench.mark("utterance_end", "chars=\(text.count) answering=\(answering != .none) peak=\(String(format: "%.2f", peak)) mean=\(String(format: "%.2f", mean)) mic=\(microphoneMode.map(SpeechRecognizer.describe) ?? "-")")
        guard settings.voiceOnlyMine, SpeakerVerifier.hasProfile else { act(on: text); return }
        Task { [weak self] in
            // The verdict in flight covers the utterance up to its start; one that finished earlier
            // covers less. Either is this utterance's voice, which is what matters.
            // Never hold a turn for the verifier: past 1.5 s (model still compiling, slow path) the
            // words go through unverified and the log says so.
            let score: Float?
            var timedOut = false
            if let earlier, pending == nil {
                score = earlier
            } else {
                let work = pending ?? Task { [weak self] in await self?.verify(since: started) }
                score = await withTaskGroup(of: Float??.self) { group in
                    group.addTask { await work.value }
                    group.addTask { try? await Task.sleep(for: .milliseconds(1500)); return .some(nil) }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first ?? nil
                } ?? earlier
                timedOut = score == nil && earlier == nil
            }
            guard let self else { return }
            let ok = score.map { $0 >= SpeakerVerifier.threshold } ?? true
            Bench.mark("speaker", "score=\(score.map { String(format: "%.2f", $0) } ?? "-") accepted=\(ok)\(timedOut ? " timeout" : "")")
            if ok { act(on: text) } else { ignore(text, score: score ?? 0) }
        }
    }

    private func act(on text: String) {
        switch answering {
        case .approval: answerApproval(text)
        case .clarify: answerClarify(text)
        case .none: Task { await submit(text) }
        }
    }

    /// Score the audio of the utterance so far, unless a verification is already running; the
    /// window starts a second before the first words were reported.
    private func verifyInProgress() {
        guard settings.voiceOnlyMine, SpeakerVerifier.hasProfile, verifying == nil else { return }
        let started = utteranceStartedAt
        verifying = Task { [weak self] in
            let score = await self?.verify(since: started)
            guard let self, !Task.isCancelled else { return score }
            if let score {
                lastVerdict = score
                otherVoiceLikely = score < SpeakerVerifier.threshold
            }
            verifying = nil
            return score
        }
    }

    private func verify(since started: Date?) async -> Float? {
        let seconds = min(20, Date().timeIntervalSince(started ?? Date()) + 1.0)
        let samples = recognizer.recentAudio(seconds: seconds)
        return await SpeakerVerifier.shared.similarity(samples)
    }

    private func ignore(_ text: String, score: Float) {
        Self.log.notice("ignored speech, not the enrolled voice (score \(score)): \(text.prefix(60), privacy: .private)")
        ignoredSpeech = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.ignoredSpeech == text { self?.ignoredSpeech = nil }
        }
    }

    private static let stopWords: Set<String> = ["stop", "cancel", "nevermind", "never mind", "halt"]

    private func submit(_ text: String) async {
        if Self.isStopWord(text) {
            if chat.isRunning { await chat.stop() }
            return
        }
        if chat.isRunning {
            // A stray word while Hermes works is noise, not a redirection.
            guard Self.wordCount(text) >= 2 else { return }
        }
        muteReply = false
        splitter = SpeechSentenceSplitter()
        state = .thinking
        scheduleWorkingCue()
        let turn = ChatStore.VoiceTurn(context: chat.recentExchange(), interrupted: interruptedLastReply)
        interruptedLastReply = false
        if !chat.isRunning { await applyFastModelIfNeeded() }
        Bench.mark("submit", chat.isRunning ? "while_running" : "")
        if chat.isRunning {
            // Add to what Hermes is doing rather than cutting it off; 'stop' is the way to interrupt.
            if await chat.steer(text, viaVoice: true) == false {
                await chat.enqueue(text, voice: turn)
            }
        } else {
            await chat.send(text, skills: skills, voice: turn)
        }
        if let e = chat.error, state == .thinking {
            Self.log.error("send failed: \(e, privacy: .public)")
            error = e
            sayNow("I could not reach Hermes. " + e)
            state = .listening
        }
    }

    // MARK: Fast model while talking

    private func applyFastModelIfNeeded() async {
        guard settings.voiceFastModel else { return }
        await chat.ensureSession()
        guard let sid = chat.session?.liveId, fastAppliedTo != sid else { return }
        restoreTo = chat.currentInfo
        fastAppliedTo = sid
        let alias = settings.voiceModelAlias.trimmingCharacters(in: .whitespaces)
        if !alias.isEmpty { _ = await chat.setSessionConfig("model", alias) }
        _ = await chat.setSessionConfig("reasoning", "low")
    }

    private func restoreModel() {
        guard let sid = fastAppliedTo else { return }
        fastAppliedTo = nil
        guard chat.session?.liveId == sid else { return }
        let previous = restoreTo
        restoreTo = nil
        let switchedModel = !settings.voiceModelAlias.trimmingCharacters(in: .whitespaces).isEmpty
        // Nothing recorded (session.info had not arrived yet) means the configured default, medium.
        let effort = previous.map(\.effort).flatMap { $0.isEmpty ? nil : $0.lowercased() } ?? "medium"
        Task {
            if switchedModel, let m = previous?.model, !m.isEmpty { _ = await chat.setSessionConfig("model", m) }
            _ = await chat.setSessionConfig("reasoning", effort)
        }
    }

    /// A short spoken cue when a turn runs long with nothing said yet: once at 15 s, since
    /// a normal turn produces its first words well before that.
    private func scheduleWorkingCue() {
        workingCueTask?.cancel()
        workingCueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.state == .thinking, !self.splitter.receivedAny else { return }
            Self.log.notice("working cue")
            self.sayNow("Still working on it.")
        }
    }

    // MARK: Replies

    private func handle(_ s: ChatSignal) {
        guard isActive else { return }
        switch s {
        case .turnStarted:
            muteReply = false
            if state == .listening { state = .thinking }
        case .assistantDelta(let text):
            guard !muteReply else { return }
            workingCueTask?.cancel()
            for chunk in splitter.push(text) { say(chunk) }
        case .turnComplete(let final, let status):
            Self.log.notice("turn complete status=\(status ?? "-", privacy: .public) muted=\(self.muteReply) receivedAny=\(self.splitter.receivedAny) final=\(final?.count ?? 0) chars")
            workingCueTask?.cancel()
            if !muteReply {
                if !splitter.receivedAny, let final, status != "interrupted" { _ = splitter.push(final) }
                for chunk in splitter.flush() { say(chunk) }
            }
            splitter = SpeechSentenceSplitter()
            speaker.finish()
            if !speaker.isSpeaking, state == .thinking { state = .listening }
        case .requestsChanged:
            promptForPendingRequest()
        }
    }

    /// One more sentence of the reply in progress; `speaker.finish()` follows the last one.
    private func say(_ text: String) {
        speakingCue = false
        state = .speaking
        recentlySpoken.append((Date(), Set(Self.words(text))))
        speaker.speak(text)
    }

    /// A complete utterance of its own (a cue or a question), not part of a streamed reply.
    private func sayNow(_ text: String) {
        say(text)
        speakingCue = true
        speaker.finish()
    }

    /// True when most of the words were spoken by the phone in the last 20 seconds: its own
    /// voice coming back through the microphone rather than the person.
    private func isEcho(_ text: String) -> Bool {
        let cutoff = Date().addingTimeInterval(-20)
        recentlySpoken.removeAll { $0.at < cutoff }
        let heard = Self.words(text)
        guard !heard.isEmpty, !recentlySpoken.isEmpty else { return false }
        let spoken = recentlySpoken.reduce(into: Set<String>()) { $0.formUnion($1.words) }
        let overlap = heard.filter { spoken.contains($0) }.count
        return Double(overlap) / Double(heard.count) >= 0.6
    }

    /// Why the server voice was not used this session, if it failed.
    var serverVoiceError: String? { speaker.lastError }
    /// Speaking, but the audio has not arrived from the server yet.
    var isPreparingVoice: Bool { state == .speaking && speaker.isPreparing }

    /// The reply's last sample has played back through the hardware (see `HermesSpeaker`), and the
    /// input is open again. Start a fresh utterance so the recognizer begins from silence.
    private func finishedSpeaking() {
        guard state == .speaking else { return }
        speakingCue = false
        silenceTask?.cancel()
        transcript = ""
        recognizer.nextUtterance()
        state = chat.isRunning ? .thinking : .listening
    }

    // MARK: Permission and clarify requests by voice

    private static let spokenChoice = ["once": "allow", "session": "allow for this session", "always": "always allow", "deny": "deny"]
    private static let allowWords: Set<String> = ["allow", "yes", "ok", "okay", "approve", "sure", "yep", "yeah", "go", "proceed", "confirm"]
    private static let denyWords: Set<String> = ["deny", "no", "don't", "dont", "stop", "cancel", "reject", "nope"]

    private func promptForPendingRequest() {
        if let a = chat.pendingApproval {
            answering = .approval
            let what = !a.description.isEmpty ? a.description : (!a.command.isEmpty ? a.command : (a.toolName ?? "a command"))
            let choices = a.choices.compactMap { Self.spokenChoice[$0] }.joined(separator: ", ")
            sayNow("Hermes needs permission to run \(SpeechText.brief(what)). Say \(choices).")
        } else if let c = chat.pendingClarify {
            answering = .clarify
            var q = c.question
            if !c.choices.isEmpty { q += ". The options are: " + c.choices.joined(separator: ", ") + "." }
            sayNow(SpeechText.brief(q, limit: 400))
        } else if answering != .none {
            // Answered on screen while we were still asking.
            answering = .none
            if state == .speaking { Self.log.notice("request answered on screen; stopping the question"); speaker.stop(); finishedSpeaking() }
        }
    }

    private func answerApproval(_ spoken: String) {
        guard let a = chat.pendingApproval else { answering = .none; return }
        let words = Set(Self.words(spoken))
        let allow = !words.isDisjoint(with: Self.allowWords)
        let deny = !words.isDisjoint(with: Self.denyWords)
        var choice: String?
        if words.contains("always"), a.choices.contains("always") { choice = "always" }
        else if words.contains("session"), a.choices.contains("session") { choice = "session" }
        else if deny && !allow { choice = "deny" }
        else if allow && !deny { choice = a.choices.contains("once") ? "once" : a.choices.first }
        guard let choice else {
            sayNow("I didn't catch that. Say \(a.choices.compactMap { Self.spokenChoice[$0] }.joined(separator: ", ")).")
            return
        }
        answering = .none
        guard chat.respond(to: a, choice: choice) else {
            answering = .approval
            sayNow("I could not reach Hermes. Say it again in a moment.")
            return
        }
        sayNow(choice == "deny" ? "Denied." : "Allowed.")
    }

    private func answerClarify(_ spoken: String) {
        guard let c = chat.pendingClarify else { answering = .none; return }
        var answer = spoken
        if !c.choices.isEmpty {
            let s = spoken.lowercased()
            let hits = c.choices.filter { let o = $0.lowercased(); return s.contains(o) || o.contains(s) }
            guard hits.count == 1 else {
                sayNow("Which one: " + c.choices.joined(separator: ", ") + "?")
                return
            }
            answer = hits[0]
        }
        answering = .none
        guard chat.respond(to: c, answer: answer) else {
            answering = .clarify
            sayNow("I could not reach Hermes. Say it again in a moment.")
            return
        }
        state = .thinking
    }

    /// A sentence that trails off on a connective or a comma is probably still being spoken.
    private static func soundsUnfinished(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(",") || t.hasSuffix("…") || t.hasSuffix("-") { return true }
        guard let last = words(t).last else { return false }
        return trailingConnectives.contains(last)
    }

    private static func isStopWord(_ s: String) -> Bool {
        stopWords.contains(words(s).joined(separator: " "))
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    }

    private static func wordCount(_ s: String) -> Int { words(s).count }
}
