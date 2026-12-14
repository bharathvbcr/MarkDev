//
//  IntelligenceService.swift
//  MarkDevKit
//
//  The only place MarkDev talks to the on-device model.
//

import FoundationModels
import Foundation

/// A model request that failed in a way worth saying out loud.
///
/// `GenerationError` is thorough and unreadable — its descriptions talk about
/// context windows and guardrails. This is the same information in the two or
/// three sentences a writer can act on, and it is a plain enum so the mapping
/// from framework error to sentence is a pure function with a test.
public enum IntelligenceFailure: Error, Equatable, LocalizedError {
    case unavailable(IntelligenceState)
    case tooMuchText
    case refused
    case unsupportedLanguage
    case busy
    case timedOut
    case invalidInstruction
    case invalidResponse
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let state):
            state.guidance.isEmpty ? state.headline : state.guidance
        case .tooMuchText:
            "That’s more text than the on-device model can hold at once. Try a smaller selection."
        case .refused:
            "Apple Intelligence declined to work on this text."
        case .unsupportedLanguage:
            "Apple Intelligence doesn’t support this text’s language yet."
        case .busy:
            "Apple Intelligence is handling too many requests right now. Try again in a moment."
        case .timedOut:
            "Apple Intelligence didn’t answer in time."
        case .invalidInstruction:
            "That custom instruction is too long. Keep it under 1,024 bytes."
        case .invalidResponse:
            "Apple Intelligence returned a result outside MarkDev’s safety limits. Try again."
        case .failed(let detail):
            detail
        }
    }
}

/// MarkDev's access to the on-device language model.
///
/// # Why a session per request
///
/// `LanguageModelSession` accumulates a transcript, and the transcript shares
/// the context window with the text being worked on. Reusing one session
/// across a writing session would mean the tenth rewrite has a fraction of the
/// room the first one had, failing with a context-window error that has
/// nothing to do with the paragraph in front of the user. Every request here
/// is independent, so every request gets its own session and the whole window.
///
/// # Why two models
///
/// Rewriting the author's own prose is a content transformation, and the
/// default guardrails are tuned for generated content rather than for text the
/// user already has: a note about a medical diagnosis or a crime novel draft
/// is refused outright. `permissiveContentTransformations` exists for exactly
/// this and is used for anything that transforms text the author supplied.
/// Tasks that ask the model to *write* something new keep the default
/// guardrails, because there the model is the author.
@available(macOS 26.0, *)
@MainActor
private final class FoundationModelsRuntime {
    let transforming: SystemLanguageModel
    let authoring: SystemLanguageModel
    /// Held only to keep the model's assets resident after ``prewarm()``.
    var warmed: LanguageModelSession?

    init() {
        transforming = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        authoring = SystemLanguageModel()
    }

    func prewarm() {
        guard warmed == nil else { return }
        let session = LanguageModelSession(
            model: transforming, instructions: WritingPrompt.instructions)
        session.prewarm()
        warmed = session
    }
}

@MainActor
@Observable
public final class IntelligenceService {
    /// Whether the model can run, refreshed on demand.
    public private(set) var state: IntelligenceState

    /// How long any single request may take before it is abandoned.
    ///
    /// Generation is local, so this is not a network timeout — it is a
    /// backstop against a wedged request leaving a spinner on screen with no
    /// way back. Generous enough that a slow first run, which has to page the
    /// model in, is not cut off.
    public nonisolated static let requestTimeout: Duration = .seconds(90)
    public nonisolated static let maximumInputBytes = AssistScope.maximumLength * 4
    public nonisolated static let proofreadingResponseTokenBudget = 2_048
    public nonisolated static let briefResponseTokenBudget = 512

    @ObservationIgnored private let runtimeStorage: AnyObject?

    public init() {
        if #available(macOS 26.0, *) {
            runtimeStorage = FoundationModelsRuntime()
        } else {
            runtimeStorage = nil
        }
        state = IntelligenceAvailability.current()
    }

    /// Re-reads availability.
    ///
    /// Worth calling when a panel appears: the model finishes downloading, or
    /// the user turns Apple Intelligence on, without the app being relaunched.
    public func refreshAvailability() {
        state = IntelligenceAvailability.current()
    }

    /// Loads the model's assets so the first request is not also the first
    /// page-in. Cheap to call more than once.
    public func prewarm() {
        guard #available(macOS 26.0, *), state.isReady,
            let runtime = runtimeStorage as? FoundationModelsRuntime
        else { return }
        runtime.prewarm()
    }

    // MARK: - Requests

    /// Rewrites `text` for `task`, reporting the answer as it arrives.
    ///
    /// `onPartial` receives the whole answer so far, not a delta — that is the
    /// shape the framework streams in, and re-deriving deltas only to
    /// reassemble them in the view would be work for its own sake.
    @discardableResult
    public func rewrite(
        task: WritingTask,
        text: String,
        onPartial: (String) -> Void = { _ in }
    ) async throws -> String {
        try requireReady()
        guard #available(macOS 26.0, *),
            let runtime = runtimeStorage as? FoundationModelsRuntime
        else { throw IntelligenceFailure.unavailable(.unsupportedOS) }
        try Self.validateInput(text)
        guard !task.directive.isEmpty,
            BoundedText.fitsUTF8(
                task.directive, maximum: WritingTask.maximumCustomInstructionBytes)
        else { throw IntelligenceFailure.invalidInstruction }
        let session = LanguageModelSession(
            model: task.output == .derived ? runtime.authoring : runtime.transforming,
            instructions: WritingPrompt.instructions)

        var latest = ""
        do {
            let stream = session.streamResponse(
                to: WritingPrompt.prompt(for: task, text: text),
                options: Self.options(for: task, inputLength: text.count))
            for try await snapshot in stream {
                try Task.checkCancellation()
                guard let admitted = WritingResponse.admit(snapshot.content) else {
                    throw IntelligenceFailure.invalidResponse
                }
                latest = admitted
                onPartial(admitted)
            }
        } catch {
            throw Self.describe(error)
        }
        return latest
    }

    /// Proofreads one passage.
    ///
    /// Structured output rather than prose: a list of findings the editor can
    /// locate and act on is a different thing from a paragraph describing
    /// them, and only the first can put an underline in the right place.
    public func proofread(_ text: String) async throws -> ProofreadingBatch {
        try requireReady()
        guard #available(macOS 26.0, *),
            let runtime = runtimeStorage as? FoundationModelsRuntime
        else { throw IntelligenceFailure.unavailable(.unsupportedOS) }
        try Self.validateInput(text)
        let session = LanguageModelSession(
            model: runtime.transforming, instructions: ProofreadingPrompt.instructions)
        do {
            let response = try await session.respond(
                to: ProofreadingPrompt.prompt(for: text),
                generating: GeneratedProofreadingReport.self,
                options: GenerationOptions(
                    temperature: 0.1,
                    maximumResponseTokens: Self.proofreadingResponseTokenBudget))
            return response.content.value.normalization
        } catch {
            throw Self.describe(error)
        }
    }

    /// Reads a whole note and reports on it as fields.
    ///
    /// Structured output, and authored rather than transformed: the summary and
    /// the title are the model's own sentences about the note, so this keeps
    /// the default guardrails rather than the permissive ones — the permissive
    /// set exists for text the *author* wrote and this request produces none of
    /// the author's text back.
    ///
    /// Cold rather than creative. A title suggested twice for the same note
    /// coming back differently reads as the feature being unreliable, which is
    /// worse than it reading as unimaginative.
    public func brief(_ text: String) async throws -> NoteBriefNormalization {
        try requireReady()
        guard #available(macOS 26.0, *),
            let runtime = runtimeStorage as? FoundationModelsRuntime
        else { throw IntelligenceFailure.unavailable(.unsupportedOS) }
        try Self.validateInput(text)
        let session = LanguageModelSession(
            model: runtime.authoring, instructions: NoteBriefPrompt.instructions)
        do {
            let response = try await session.respond(
                to: NoteBriefPrompt.prompt(for: text),
                generating: GeneratedNoteBrief.self,
                options: GenerationOptions(
                    temperature: 0.2,
                    maximumResponseTokens: Self.briefResponseTokenBudget))
            return response.content.value.normalization
        } catch {
            throw Self.describe(error)
        }
    }

    private func requireReady() throws {
        // Re-read rather than trust the cached value: the model can finish
        // downloading between the panel opening and a button being pressed,
        // and reporting "still preparing" for a model that is now ready is a
        // worse failure than the extra check costs.
        refreshAvailability()
        guard state.isReady else { throw IntelligenceFailure.unavailable(state) }
    }

    nonisolated private static func validateInput(_ text: String) throws {
        guard BoundedText.fitsUTF8(text, maximum: maximumInputBytes),
            (text as NSString).length <= AssistScope.maximumLength
        else { throw IntelligenceFailure.tooMuchText }
    }

    // MARK: - Options

    /// Sampling and length bounds for `task`.
    ///
    /// Rewrites run cold — the same paragraph rewritten twice should not come
    /// back differently for no reason — while tasks that author new text get
    /// enough freedom to write a readable sentence.
    @available(macOS 26.0, *)
    nonisolated static func options(for task: WritingTask, inputLength: Int) -> GenerationOptions {
        GenerationOptions(
            temperature: task.output == .derived ? 0.6 : 0.2,
            maximumResponseTokens: responseTokenBudget(for: task, inputLength: inputLength))
    }

    /// A ceiling on the answer's length.
    ///
    /// Unbounded generation on a rewrite is how a two-line note comes back as
    /// six paragraphs of the model talking to itself. The budget is derived
    /// from the input because a rewrite is about as long as its source, with
    /// enough headroom for `Expand` to be worth pressing.
    nonisolated static func responseTokenBudget(for task: WritingTask, inputLength: Int) -> Int {
        // Four characters to a token is the usual rough figure for English;
        // doubling it leaves room for a longer rewrite without inviting an
        // essay.
        let proportional = max(1, inputLength / 4) * 2
        return min(2_048, max(256, proportional))
    }

    // MARK: - Errors

    /// Turns anything thrown by a request into something worth showing.
    nonisolated static func describe(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let failure = error as? IntelligenceFailure { return failure }

        if #available(macOS 26.0, *),
            let generation = error as? LanguageModelSession.GenerationError
        {
            switch generation {
            case .exceededContextWindowSize:
                return IntelligenceFailure.tooMuchText
            case .guardrailViolation, .refusal:
                return IntelligenceFailure.refused
            case .unsupportedLanguageOrLocale:
                return IntelligenceFailure.unsupportedLanguage
            case .rateLimited, .concurrentRequests:
                return IntelligenceFailure.busy
            case .assetsUnavailable:
                return IntelligenceFailure.unavailable(.modelNotReady)
            case .decodingFailure, .unsupportedGuide:
                // The model produced something that did not fit the schema. Not
                // actionable, but saying so beats an empty result that looks like
                // "your document is perfect".
                return IntelligenceFailure.invalidResponse
            @unknown default:
                return IntelligenceFailure.failed(
                    generation.errorDescription ?? "Apple Intelligence couldn’t complete that.")
            }
        }
        return IntelligenceFailure.failed(error.localizedDescription)
    }
}

/// A single in-flight model request, with a watchdog.
///
/// Every call site needs the same three things — hold the task so it can be
/// cancelled, replace it when a new request starts, and give up if it never
/// returns — and getting the third one wrong leaves a spinner that spins
/// forever. Keeping them together means no caller has to remember all three.
@MainActor
public final class IntelligenceRequest {
    // Mutated only from the main actor, but `deinit` runs wherever the last
    // reference is dropped and has to be able to cancel a run that outlived
    // its owner. `nonisolated(unsafe)` is what lets the teardown path reach
    // them; every other access in this file is on the main actor.
    private nonisolated(unsafe) var task: Task<Void, Never>?
    private nonisolated(unsafe) var watchdog: Task<Void, Never>?
    /// Exact authority for the current run, so a watchdog that wakes after its
    /// own run has been replaced cannot cancel the new one. `nil` means that
    /// no callback retains publication authority.
    private var currentRunIdentity: UUID?

    /// Whether the last run was stopped by the watchdog rather than by the
    /// reader or by finishing on its own.
    public private(set) var didTimeOut = false

    public init() {}

    public var isRunning: Bool { task != nil }

    /// Starts `operation`, cancelling whatever was running before it.
    ///
    /// A timeout surfaces to `operation` as ordinary cancellation; the caller
    /// tells the two apart with ``didTimeOut``.
    public func start(
        timeout: Duration = IntelligenceService.requestTimeout,
        operation: @escaping @MainActor () async -> Void
    ) {
        cancel()
        didTimeOut = false
        let identity = UUID()
        currentRunIdentity = identity

        task = Task { @MainActor [weak self] in
            await operation()
            self?.finish(ifCurrent: identity)
        }

        watchdog = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return  // Replaced or finished; nothing to police.
            }
            guard let self, self.currentRunIdentity == identity,
                let running = self.task
            else { return }
            self.didTimeOut = true
            self.currentRunIdentity = nil
            running.cancel()
            self.task = nil
            self.watchdog = nil
        }
    }

    /// Only the task holding the current identity may retire the watchdog and
    /// task references. A cancellation-resistant predecessor fails closed.
    private func finish(ifCurrent identity: UUID) {
        guard currentRunIdentity == identity else { return }
        currentRunIdentity = nil
        watchdog?.cancel()
        watchdog = nil
        task = nil
    }

    public func cancel() {
        currentRunIdentity = nil
        watchdog?.cancel()
        watchdog = nil
        task?.cancel()
        task = nil
    }

    deinit {
        watchdog?.cancel()
        task?.cancel()
    }
}
