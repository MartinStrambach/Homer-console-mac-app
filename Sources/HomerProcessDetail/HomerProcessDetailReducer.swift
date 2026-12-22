import ComposableArchitecture
import Foundation
import HomerCore
import HomerWorkflowGraph

/// A process's page (`app/(dashboard)/processes/[id]/page.tsx`), natively: its status and
/// actions, runner, open questions, status timeline, the runs around it — a root's whole flow,
/// any other run's children — and executions, each with its output, and the LangGraph
/// workflow's state for the command that runs one. Kept current by polling, as the list is,
/// while it is on screen (`shown`/`hidden`, from the instance). A retry, a resume, a flow run's
/// or a sub run's link opens the other run here, and Back returns — past the first run, to the
/// page that opened it (`delegate(.back)`).
@Reducer
public struct HomerProcessDetailReducer: Sendable {
	/// The list's cadence: the poll stands in for the console's status stream.
	static let pollInterval: Duration = .seconds(5)
	/// The console's `refetchInterval` for the open workflow.
	static let workflowPollInterval: Duration = .seconds(5)
	/// Runs read for the Flow or Child runs list, the console's `FLOW_RUNS_LIMIT`: a flow is one
	/// debugging unit, so the list says when it is cut rather than paging.
	static let relatedRunsLimit = 500

	/// Whether the run has a LangGraph workflow, from the cheap probe.
	public enum LangGraphProbe: Equatable, Sendable {
		case unknown
		case probing
		/// No workflow when asked. The workflow's artifact is written before its graph starts,
		/// so a run asked before its LangGraph command began is asked again once a command runs
		/// that the answer did not see.
		case none(currentCommand: String?)
		/// The label of the command that runs the workflow.
		case found(label: String)
	}

	@ObservableState
	public struct State: Equatable {
		public let baseURL: String
		public let user: HomerUser
		public internal(set) var processId: Int
		/// The runs this page showed before, most recent last — Back returns to them.
		public internal(set) var backStack: [Int] = []
		/// Between `shown` and `hidden`: the run, and its workflow while that is open, poll.
		public internal(set) var isShown = false
		public internal(set) var process: HomerProcess?
		/// The last refresh's failure; the last good process stays on screen under it.
		public internal(set) var loadError: String?

		public internal(set) var expandedExecutions: Set<Int> = []
		/// The running command's workflow, shown under it.
		public internal(set) var isLiveWorkflowExpanded = false
		public internal(set) var langGraphProbe: LangGraphProbe = .unknown
		/// The workflow's node states, polled while it is shown.
		public internal(set) var workflow: HomerLangGraphStatus?
		var isPollingWorkflow = false
		/// The runs around this one (ADR-0058), read after each poll of the run: a flow root's
		/// whole flow, oldest first; any other run's direct children. Nil until read.
		public internal(set) var relatedRuns: HomerProcessPage?
		/// Whether the Flow list shows the root agent's own resume segments, hidden by default.
		public internal(set) var showsResumeSegments = false

		/// The run's inbox (Homer 1.38), oldest first, read with the run while it can still take
		/// messages. Nil until read, and from a server without one — the section stays hidden.
		public internal(set) var messages: [HomerRunMessage]?
		/// The message being written to the run.
		public var messageDraft = ""
		public internal(set) var isSendingMessage = false
		/// Why the last send failed, in the server's words; the draft stays for another try.
		public internal(set) var messageError: String?

		/// Kill, retry or resume still waiting on the server.
		public internal(set) var actionInFlight: Action.ProcessAction?
		/// Artifacts of the executions' rows being saved.
		public internal(set) var downloadingPaths: Set<String> = []

		/// A command's output, over the page.
		@Presents
		public var output: HomerProcessOutputReducer.State?
		@Presents
		public var artifacts: HomerArtifactsReducer.State?
		@Presents
		public var alert: AlertState<Action.Alert>?
		/// The run in the web console — a sheet over this one. It draws the graph of a workflow
		/// whose server sends only Mermaid, which this page cannot.
		public var webPage: HomerWebPage?

		public init(baseURL: String, processId: Int, user: HomerUser) {
			self.baseURL = baseURL
			self.processId = processId
			self.user = user
		}

		public var langGraphLabel: String? {
			if case let .found(label) = langGraphProbe {
				return label
			}
			return workflow?.label
		}

		/// The running command is the workflow, so it can show the graph's state live.
		public var liveCommandIsWorkflow: Bool {
			guard let current = process?.currentCommand else {
				return false
			}
			return current == langGraphLabel
		}

		/// A root run's page lists its whole flow; a descendant's lists its direct children.
		public var isFlowRoot: Bool {
			process.map { $0.rootProcessId == nil } ?? false
		}

		/// The root agent's own runs in the flow: the segments a resume of the orchestrator
		/// starts. Matched by agent name, not by parent — a resume's parent is the run it
		/// replays, which may be deep in the flow.
		public var hasResumeSegments: Bool {
			guard isFlowRoot, let process, let runs = relatedRuns?.processes else {
				return false
			}
			return runs.contains { $0.agentName == process.agentName }
		}

		/// The flow's runs as listed: without the root agent's resume segments unless asked.
		public var visibleFlowRuns: [HomerProcess] {
			guard isFlowRoot, let process, let runs = relatedRuns?.processes else {
				return []
			}
			return showsResumeSegments ? runs : runs.filter { $0.agentName != process.agentName }
		}

		public var canKill: Bool {
			process.map { $0.isKillable && user.canKill($0) } ?? false
		}

		/// Messages go to a run that has not ended, from who may control it — the server's
		/// `canControl`, the rule Kill follows — on a server with an inbox.
		public var canSendMessage: Bool {
			messages != nil && canKill
		}

		/// The section shows the messages already sent, and the box to send one while that can
		/// happen (`RunMessagePanel`).
		public var showsMessages: Bool {
			guard let messages else {
				return false
			}
			return !messages.isEmpty || canSendMessage
		}

		public var canRetry: Bool {
			process.map { $0.isRetryable && user.canRetry($0) } ?? false
		}

		/// Only a run that ended badly and has a workflow checkpoint to start again from.
		public var canResume: Bool {
			guard let process, process.isResumeEligible, case .found = langGraphProbe else {
				return false
			}
			return user.canRetry(process)
		}

		/// Whether the workflow's node states are on screen: under the expanded execution that
		/// ran it, or under the running command.
		var showsWorkflow: Bool {
			guard let label = langGraphLabel, let process else {
				return false
			}
			let expandedRunsIt = expandedExecutions.contains { index in
				process.executions.indices.contains(index) && process.executions[index].label == label
			}
			return expandedRunsIt || (isLiveWorkflowExpanded && liveCommandIsWorkflow)
		}

		/// The probe is asked only when its answer is used: by Resume, by an expanded
		/// execution, or by the running command's workflow toggle.
		var needsProbe: Bool {
			guard let process,
			      process.isResumeEligible || !expandedExecutions.isEmpty || process.currentCommand != nil
			else {
				return false
			}
			switch langGraphProbe {
			case .unknown:
				return true
			case let .none(currentCommand):
				return process.currentCommand != nil && process.currentCommand != currentCommand
			case .probing, .found:
				return false
			}
		}
	}

	public enum Action: BindableAction {
		case binding(BindingAction<State>)
		/// The page came on screen; it polls until `hidden` or until it is closed.
		case shown
		case hidden
		case refreshTapped
		case processLoaded(processId: Int, Result<HomerProcess, any Error>)
		case langGraphProbed(processId: Int, currentCommand: String?, Result<HomerLangGraphStatus?, any Error>)
		case workflowLoaded(processId: Int, Result<HomerLangGraphStatus?, any Error>)
		case relatedRunsLoaded(processId: Int, Result<HomerProcessPage, any Error>)
		case messagesLoaded(processId: Int, Result<[HomerRunMessage]?, any Error>)
		case sendMessageTapped
		case messageSent(processId: Int, Result<HomerRunMessage, any Error>)

		case executionToggled(index: Int)
		case liveWorkflowToggled
		case resumeSegmentsToggled
		/// `executionIndex` is the row's position; the running command's is one past the last.
		case viewOutputTapped(executionIndex: Int, stream: HomerOutputStream)
		case downloadTapped(path: String)
		case downloadFinished(path: String, Result<URL, any Error>)
		case browseArtifactsTapped

		case killTapped
		case retryTapped
		case resumeTapped
		case actionFinished(processId: Int, ProcessAction, Result<Int?, any Error>)
		/// Another run: a sub run of the workflow, or the run a retry or resume started.
		case processLinkTapped(processId: Int)
		case backTapped
		case openInWebConsoleTapped

		case output(PresentationAction<HomerProcessOutputReducer.Action>)
		case artifacts(PresentationAction<HomerArtifactsReducer.Action>)
		case alert(PresentationAction<Alert>)
		case delegate(Delegate)

		public enum Alert: Equatable, Sendable {
			case killConfirmed
		}

		public enum ProcessAction: Equatable, Sendable {
			case kill
			case retry
			case resume
		}

		public enum Delegate: Equatable, Sendable {
			/// A call answered 401: the instance's session expired.
			case unauthorized
			/// The run's open-question count moved: the instance's questions are stale.
			case questionsChanged
			/// Back past the first run shown: the page that opened this one comes back.
			case back
		}
	}

	private nonisolated enum CancelID: Hashable {
		case processPolling
		case probe
		case workflowPolling
	}

	@Dependency(HomerProcessDetailClient.self)
	private var client

	@Dependency(HomerClient.self)
	private var homerClient

	@Dependency(\.continuousClock)
	private var clock

	public init() {}

	public var body: some Reducer<State, Action> {
		BindingReducer()
		Reduce(core)
			.ifLet(\.$output, action: \.output) {
				HomerProcessOutputReducer()
			}
			.ifLet(\.$artifacts, action: \.artifacts) {
				HomerArtifactsReducer()
			}
			.ifLet(\.$alert, action: \.alert)
	}

	private func core(_ state: inout State, _ action: Action) -> Effect<Action> {
		switch action {
		case .binding:
			return .none

		case .shown:
			guard !state.isShown else {
				return .none
			}
			state.isShown = true
			// The run's answer restarts the workflow's poll if it is open.
			return poll(state)

		case .hidden:
			guard state.isShown else {
				return .none
			}
			state.isShown = false
			state.isPollingWorkflow = false
			return .merge(
				.cancel(id: CancelID.processPolling),
				.cancel(id: CancelID.workflowPolling)
			)

		case .refreshTapped:
			return state.isShown ? poll(state) : .none

		case let .processLoaded(processId, .success(process)):
			guard processId == state.processId else {
				return .none
			}
			let questionsChanged = state.process.map { ($0.openQuestions ?? 0) != (process.openQuestions ?? 0) } ?? false
			state.process = process
			state.loadError = nil
			return .merge(
				syncWorkflow(&state),
				questionsChanged ? .send(.delegate(.questionsChanged)) : .none
			)

		case let .processLoaded(processId, .failure(error)):
			guard processId == state.processId else {
				return .none
			}
			if error as? HomerAPIError == .unauthorized {
				return .send(.delegate(.unauthorized))
			}
			state.loadError = error.localizedDescription
			return .none

		case let .langGraphProbed(processId, currentCommand, result):
			guard processId == state.processId else {
				return .none
			}
			switch result {
			case let .success(status?):
				state.langGraphProbe = .found(label: status.label)
			case .success(nil):
				state.langGraphProbe = .none(currentCommand: currentCommand)
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				// Taken as no workflow: Resume and the graph stay hidden, as in the console.
				state.langGraphProbe = .none(currentCommand: currentCommand)
			}
			return syncWorkflow(&state)

		case let .workflowLoaded(processId, result):
			guard processId == state.processId, state.isPollingWorkflow else {
				return .none
			}
			switch result {
			case let .success(status):
				state.workflow = status
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				// The workflow's own errors arrive in `error` with a 200; a failed request
				// keeps the last status on screen.
			}
			return .none

		case let .executionToggled(index):
			if state.expandedExecutions.remove(index) == nil {
				state.expandedExecutions.insert(index)
			}
			return syncWorkflow(&state)

		case .liveWorkflowToggled:
			state.isLiveWorkflowExpanded.toggle()
			return syncWorkflow(&state)

		case let .relatedRunsLoaded(processId, result):
			guard processId == state.processId else {
				return .none
			}
			switch result {
			case let .success(page):
				state.relatedRuns = page
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				// A failed read keeps the last list, as the console keeps its last answer.
			}
			return .none

		case let .messagesLoaded(processId, result):
			guard processId == state.processId else {
				return .none
			}
			switch result {
			case let .success(messages):
				state.messages = messages
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				// A failed read keeps the last list; the next poll asks again.
			}
			return .none

		case .sendMessageTapped:
			let text = state.messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
			guard state.canSendMessage, !state.isSendingMessage, !text.isEmpty else {
				return .none
			}
			state.isSendingMessage = true
			state.messageError = nil
			return .run { [baseURL = state.baseURL, processId = state.processId] send in
				await send(.messageSent(processId: processId, Result {
					try await client.sendRunMessage(baseURL, processId, text)
				}))
			}

		case let .messageSent(processId, result):
			guard processId == state.processId else {
				return .none
			}
			state.isSendingMessage = false
			switch result {
			case let .success(message):
				state.messageDraft = ""
				// Shown at once as queued; the poll follows it to delivered.
				if state.messages?.contains(where: { $0.id == message.id }) == false {
					state.messages?.append(message)
				}
				return .none
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				state.messageError = error.localizedDescription
				// A 409 means the run ended: the next answer shows it, and the box goes.
				return state.isShown ? poll(state) : .none
			}

		case .resumeSegmentsToggled:
			state.showsResumeSegments.toggle()
			return .none

		case let .viewOutputTapped(executionIndex, stream):
			guard let process = state.process else {
				return .none
			}
			let commandIndex = process.commandIndex(at: executionIndex)
			let paths: [HomerOutputStream: String]
			let isLive: Bool
			let kind: String?
			var accounting: HomerLLMAccounting?
			if process.executions.indices.contains(executionIndex) {
				let execution = process.executions[executionIndex]
				paths = [.stdout: execution.stdOut, .stderr: execution.stdErr].compactMapValues { $0 }
				isLive = false
				kind = execution.kind
				accounting = execution.llmAccounting
			}
			else {
				// The running command's files, which no execution names yet.
				paths = Dictionary(uniqueKeysWithValues: HomerOutputStream.allCases.map {
					($0, HomerArtifactPath.liveOutput(commandIndex: commandIndex, stream: $0))
				})
				isLive = true
				kind = process.currentCommandKind
			}
			state.output = HomerProcessOutputReducer.State(
				baseURL: state.baseURL,
				processId: state.processId,
				commandIndex: commandIndex,
				paths: paths,
				stream: stream,
				harness: HomerLLMHarness(kind: kind),
				isLiveCommand: isLive,
				commandStart: isLive ? process.currentCommandStart : nil,
				llmAccounting: accounting
			)
			return .none

		case let .downloadTapped(path):
			guard state.downloadingPaths.insert(path).inserted else {
				return .none
			}
			return .run { [baseURL = state.baseURL, processId = state.processId] send in
				await send(.downloadFinished(path: path, Result {
					try await client.downloadArtifact(baseURL, processId, path)
				}))
			}

		case let .downloadFinished(path, result):
			state.downloadingPaths.remove(path)
			if case let .failure(error) = result {
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				state.alert = Self.failureAlert(
					title: "Could Not Download \(HomerArtifactPath.fileName(path))",
					error: error
				)
			}
			return .none

		case .browseArtifactsTapped:
			state.artifacts = HomerArtifactsReducer.State(
				baseURL: state.baseURL,
				processId: state.processId,
				retainArtifacts: state.process?.retainArtifacts ?? []
			)
			return .none

		case .killTapped:
			guard state.canKill else {
				return .none
			}
			state.alert = AlertState {
				TextState("Kill process #\(state.processId)?")
			} actions: {
				ButtonState(role: .destructive, action: .killConfirmed) {
					TextState("Kill Process")
				}
				ButtonState(role: .cancel) {
					TextState("Cancel")
				}
			} message: {
				TextState("This cannot be undone.")
			}
			return .none

		case .alert(.presented(.killConfirmed)):
			return perform(.kill, &state)

		case .retryTapped:
			guard state.canRetry else {
				return .none
			}
			return perform(.retry, &state)

		case .resumeTapped:
			guard state.canResume else {
				return .none
			}
			return perform(.resume, &state)

		case let .actionFinished(processId, action, result):
			guard processId == state.processId, state.actionInFlight == action else {
				return .none
			}
			state.actionInFlight = nil
			switch result {
			case let .success(newProcessId?):
				// The console takes you to the new run.
				return .send(.processLinkTapped(processId: newProcessId))
			case .success(nil):
				return state.isShown ? poll(state) : .none
			case let .failure(error):
				if error as? HomerAPIError == .unauthorized {
					return .send(.delegate(.unauthorized))
				}
				let verb = switch action {
				case .kill: "Kill"
				case .retry: "Retry"
				case .resume: "Resume"
				}
				state.alert = Self.failureAlert(title: "Could Not \(verb) #\(processId)", error: error)
				return .none
			}

		case let .processLinkTapped(processId):
			guard processId != state.processId else {
				return .none
			}
			state.backStack.append(state.processId)
			return show(processId, &state)

		case .backTapped:
			guard let previous = state.backStack.popLast() else {
				return .send(.delegate(.back))
			}
			return show(previous, &state)

		case .openInWebConsoleTapped:
			state.webPage = HomerWebPage(
				baseURL: state.baseURL,
				path: "processes/\(state.processId)",
				title: "Process #\(state.processId)",
				cookies: homerClient.sessionCookies(state.baseURL)
			)
			return .none

		case .output(.presented(.delegate(.unauthorized))),
		     .artifacts(.presented(.delegate(.unauthorized))):
			state.output = nil
			state.artifacts = nil
			return .send(.delegate(.unauthorized))

		case .output, .artifacts, .alert, .delegate:
			return .none
		}
	}

	private static func failureAlert(title: String, error: any Error) -> AlertState<Action.Alert> {
		AlertState {
			TextState(title)
		} actions: {
			ButtonState(role: .cancel) {
				TextState("OK")
			}
		} message: {
			TextState(error.localizedDescription)
		}
	}

	private func perform(_ action: Action.ProcessAction, _ state: inout State) -> Effect<Action> {
		guard state.actionInFlight == nil else {
			return .none
		}
		state.actionInFlight = action
		return .run { [baseURL = state.baseURL, processId = state.processId] send in
			await send(.actionFinished(processId: processId, action, Result {
				switch action {
				case .kill:
					try await homerClient.killProcess(baseURL, processId)
					return nil
				case .retry:
					return try await homerClient.retryProcess(baseURL, processId)
				case .resume:
					return try await client.resumeProcess(baseURL, processId)
				}
			}))
		}
	}

	/// Puts another run on the page, from scratch.
	private func show(_ processId: Int, _ state: inout State) -> Effect<Action> {
		state.processId = processId
		state.process = nil
		state.loadError = nil
		state.expandedExecutions = []
		state.isLiveWorkflowExpanded = false
		state.langGraphProbe = .unknown
		state.workflow = nil
		state.isPollingWorkflow = false
		state.relatedRuns = nil
		state.showsResumeSegments = false
		state.messages = nil
		state.messageDraft = ""
		state.isSendingMessage = false
		state.messageError = nil
		state.actionInFlight = nil
		state.downloadingPaths = []
		state.output = nil
		state.artifacts = nil
		state.alert = nil
		state.webPage = nil
		return .merge(
			.cancel(id: CancelID.probe),
			.cancel(id: CancelID.workflowPolling),
			state.isShown ? poll(state) : .none
		)
	}

	/// Fetches the run right away, then every `pollInterval`, and after each answer the runs
	/// around it — which runs those are depends on the answer — and its inbox until that can
	/// change no more. Restarting it replaces the loop.
	private func poll(_ state: State) -> Effect<Action> {
		.run { [baseURL = state.baseURL, processId = state.processId] send in
			var messagesSettled = false
			while true {
				let result = await Result { try await client.process(baseURL, processId) }
				await send(.processLoaded(processId: processId, result))
				if case let .success(process) = result {
					let query = Self.relatedRunsQuery(for: process)
					await send(.relatedRunsLoaded(processId: processId, Result {
						try await homerClient.processes(baseURL, query)
					}))
					if !messagesSettled {
						let messages = await Result { try await client.runMessages(baseURL, processId) }
						await send(.messagesLoaded(processId: processId, messages))
						if case let .success(list) = messages {
							messagesSettled = Self.inboxIsSettled(list, run: process)
						}
					}
				}
				try await clock.sleep(for: Self.pollInterval)
			}
		}
		.cancellable(id: CancelID.processPolling, cancelInFlight: true)
	}

	/// An ended run's inbox changes no more once nothing waits in it: the server marks what the
	/// run never took `UNDELIVERED` when it ends, so one read after that is the last. A server
	/// without an inbox (nil) never gets one.
	static func inboxIsSettled(_ messages: [HomerRunMessage]?, run: HomerProcess) -> Bool {
		guard let messages else {
			return true
		}
		return !run.isKillable && !messages.contains { $0.status == .queued }
	}

	/// What the page lists under the run (`RelatedRuns` in `page.tsx`): every run of its flow
	/// for a root — it holds no descendants of its own — else its direct children, oldest first.
	static func relatedRunsQuery(for process: HomerProcess) -> HomerProcessQuery {
		if process.rootProcessId == nil {
			HomerProcessQuery(rootProcessId: process.id, oldestFirst: true, limit: relatedRunsLimit)
		}
		else {
			HomerProcessQuery(parentProcessId: process.id, oldestFirst: true, limit: relatedRunsLimit)
		}
	}

	/// Asks the probe when its answer is needed, and polls the workflow's node states exactly
	/// while they are on screen.
	private func syncWorkflow(_ state: inout State) -> Effect<Action> {
		var effects: [Effect<Action>] = []
		if state.needsProbe {
			let currentCommand = state.process?.currentCommand
			state.langGraphProbe = .probing
			effects.append(
				.run { [baseURL = state.baseURL, processId = state.processId] send in
					await send(.langGraphProbed(
						processId: processId,
						currentCommand: currentCommand,
						Result { try await client.langGraphStatus(baseURL, processId, false) }
					))
				}
				.cancellable(id: CancelID.probe, cancelInFlight: true)
			)
		}
		let pollsWorkflow = state.isShown && state.showsWorkflow
		if pollsWorkflow != state.isPollingWorkflow {
			state.isPollingWorkflow = pollsWorkflow
			if state.isPollingWorkflow {
				// Polled whatever the run's status: a parked segment is FINISHED while its thread
				// moves on in later runs, so the node states still change.
				effects.append(
					.run { [baseURL = state.baseURL, processId = state.processId] send in
						while true {
							await send(.workflowLoaded(processId: processId, Result {
								try await client.langGraphStatus(baseURL, processId, true)
							}))
							try await clock.sleep(for: Self.workflowPollInterval)
						}
					}
					.cancellable(id: CancelID.workflowPolling, cancelInFlight: true)
				)
			}
			else {
				effects.append(.cancel(id: CancelID.workflowPolling))
			}
		}
		return .merge(effects)
	}
}
