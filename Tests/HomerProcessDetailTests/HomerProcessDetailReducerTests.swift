import ComposableArchitecture
import DependenciesTestSupport
import Foundation
@testable import HomerCore
@testable import HomerProcessDetail
@testable import HomerWorkflowGraph
import Testing

@MainActor
@Suite("Homer process page", .dependencies)
struct HomerProcessDetailReducerTests {
	private nonisolated static let baseURL = "https://homer.example.com"
	private let admin = HomerUser(username: "admin", role: "admin")

	private func state(_ process: HomerProcess? = nil, user: HomerUser? = nil) -> HomerProcessDetailReducer.State {
		var state = HomerProcessDetailReducer.State(baseURL: Self.baseURL, processId: process?.id ?? 7, user: user ?? admin)
		state.process = process
		return state
	}

	@Test("the page polls its run every 5 s, and the runs around it after each answer")
	func polls() async {
		let clock = TestClock()
		let finished = HomerProcess(id: 7, status: .finished, agentName: "factory")
		let flow = HomerProcessPage(processes: [HomerProcess(id: 8, status: .working, agentName: "builder", parentProcessId: 7, rootProcessId: 7)], total: 1)
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerProcessDetailClient.self].process = { baseURL, id in
				#expect(baseURL == Self.baseURL)
				#expect(id == 7)
				return finished
			}
			$0[HomerClient.self].processes = { baseURL, query in
				#expect(baseURL == Self.baseURL)
				// A root's page lists its whole flow, oldest first.
				#expect(query == HomerProcessQuery(rootProcessId: 7, oldestFirst: true, limit: 500))
				return flow
			}
			$0[HomerProcessDetailClient.self].runMessages = { _, id in
				#expect(id == 7)
				return []
			}
		}

		await store.send(.shown) {
			$0.isShown = true
		}
		await store.receive(\.processLoaded) {
			$0.process = finished
		}
		await store.receive(\.relatedRunsLoaded) {
			$0.relatedRuns = flow
		}
		await store.receive(\.messagesLoaded) {
			$0.messages = []
		}
		// An ended run's empty inbox is read once.
		await clock.advance(by: .seconds(5))
		await store.receive(\.processLoaded)
		await store.receive(\.relatedRunsLoaded)
		await store.skipInFlightEffects()
	}

	@Test("a sub run's page lists its direct children; a failed read keeps the last list")
	func childRuns() async {
		let clock = TestClock()
		let sub = HomerProcess(id: 8, status: .working, agentName: "builder", parentProcessId: 7, rootProcessId: 7)
		let children = HomerProcessPage(processes: [HomerProcess(id: 9, status: .finished, agentName: "tester", parentProcessId: 8, rootProcessId: 7)], total: 1)
		let reads = LockIsolated(0)
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerProcessDetailClient.self].process = { _, _ in sub }
			$0[HomerClient.self].processes = { _, query in
				#expect(query == HomerProcessQuery(parentProcessId: 8, oldestFirst: true, limit: 500))
				let read = reads.withValue { $0 += 1; return $0 }
				if read > 1 {
					throw HomerAPIError.server(status: 500, message: "down")
				}
				return children
			}
			$0[HomerProcessDetailClient.self].runMessages = { _, _ in [] }
		}

		await store.send(.shown) {
			$0.isShown = true
		}
		await store.receive(\.processLoaded) {
			$0.process = sub
		}
		await store.receive(\.relatedRunsLoaded) {
			$0.relatedRuns = children
		}
		await store.receive(\.messagesLoaded) {
			$0.messages = []
		}
		#expect(!store.state.isFlowRoot)
		// A working run's inbox is read on every poll.
		await clock.advance(by: .seconds(5))
		await store.receive(\.processLoaded)
		await store.receive(\.relatedRunsLoaded)
		await store.receive(\.messagesLoaded)
		#expect(store.state.relatedRuns == children)
		await store.skipInFlightEffects()
	}

	@Test("a root's Flow hides the orchestrator's own resume segments until asked, and another run clears it")
	func resumeSegments() async {
		let root = HomerProcess(id: 7, status: .failed, agentName: "factory")
		let builder = HomerProcess(id: 8, status: .finished, agentName: "builder", parentProcessId: 7, rootProcessId: 7)
		// A resume of the root: its parent is the run it replays, its agent the root's.
		let segment = HomerProcess(id: 9, status: .working, agentName: "factory", parentProcessId: 8, rootProcessId: 7)
		var initialState = state(root)
		initialState.langGraphProbe = .none(currentCommand: nil)
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		}

		await store.send(.relatedRunsLoaded(processId: 7, .success(HomerProcessPage(processes: [builder, segment], total: 2)))) {
			$0.relatedRuns = HomerProcessPage(processes: [builder, segment], total: 2)
		}
		#expect(store.state.isFlowRoot)
		#expect(store.state.hasResumeSegments)
		#expect(store.state.visibleFlowRuns == [builder])
		await store.send(.resumeSegmentsToggled) {
			$0.showsResumeSegments = true
		}
		#expect(store.state.visibleFlowRuns == [builder, segment])

		// A list read for a run no longer on the page is dropped.
		await store.send(.relatedRunsLoaded(processId: 6, .success(HomerProcessPage(processes: [], total: 0))))

		await store.send(.processLinkTapped(processId: 8)) {
			$0.backStack = [7]
			$0.processId = 8
			$0.process = nil
			$0.langGraphProbe = .unknown
			$0.relatedRuns = nil
			$0.showsResumeSegments = false
		}
	}

	@Test("the page stops polling while the page it covers is off screen, and Refresh waits for it")
	func hiddenStopsPolling() async {
		let clock = TestClock()
		let finished = HomerProcess(id: 7, status: .finished, agentName: "factory")
		var initialState = state(finished)
		initialState.isShown = true
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerProcessDetailClient.self].process = { _, _ in finished }
		}

		await store.send(.hidden) {
			$0.isShown = false
		}
		await store.send(.refreshTapped)
		await clock.advance(by: .seconds(10))
	}

	@Test("Back on the first run shown goes back to the page that opened it")
	func backToOpeningPage() async {
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		}

		await store.send(.backTapped)
		await store.receive(\.delegate)
	}

	@Test("a failed run is asked whether it has a workflow, and Resume is offered when it does")
	func resumeNeedsWorkflow() async {
		let failed = HomerProcess(id: 7, status: .failed, agentName: "factory")
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = ImmediateClock()
			$0[HomerProcessDetailClient.self].process = { _, _ in failed }
			$0[HomerProcessDetailClient.self].langGraphStatus = { _, _, graph in
				#expect(!graph)
				return HomerLangGraphStatus(label: "workflow", threadId: "t-1")
			}
		}

		await store.send(.processLoaded(processId: 7, .success(failed))) {
			$0.process = failed
			$0.langGraphProbe = .probing
		}
		#expect(!store.state.canResume)
		await store.receive(\.langGraphProbed) {
			$0.langGraphProbe = .found(label: "workflow")
		}
		#expect(store.state.canResume)
		#expect(!store.state.canKill)
		#expect(store.state.canRetry)
	}

	@Test("a run with no workflow is asked again once a command runs that the answer did not see")
	func probeAgainForNewCommand() async {
		var running = HomerProcess(id: 7, status: .working, agentName: "factory", currentCommand: "checkout")
		var initialState = state(running)
		initialState.langGraphProbe = .none(currentCommand: "checkout")
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].langGraphStatus = { _, _, _ in
				HomerLangGraphStatus(label: "workflow", threadId: "t-1")
			}
		}

		await store.send(.processLoaded(processId: 7, .success(running)))
		running.currentCommand = "workflow"
		await store.send(.processLoaded(processId: 7, .success(running))) {
			$0.process = running
			$0.langGraphProbe = .probing
		}
		await store.receive(\.langGraphProbed) {
			$0.langGraphProbe = .found(label: "workflow")
		}
		#expect(store.state.liveCommandIsWorkflow)
	}

	@Test("opening the workflow's execution polls its node states; closing it stops")
	func workflowPolledWhileShown() async {
		let clock = TestClock()
		let process = HomerProcess(
			id: 7,
			status: .finished,
			agentName: "factory",
			executions: [.init(label: "checkout", resultCode: 0), .init(label: "workflow", resultCode: 0)]
		)
		let status = HomerLangGraphStatus(label: "workflow", threadId: "t-1", nodeStates: ["plan": "done"])
		var initialState = state(process)
		initialState.langGraphProbe = .found(label: "workflow")
		initialState.isShown = true
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerProcessDetailClient.self].langGraphStatus = { _, _, graph in
				#expect(graph)
				return status
			}
		}

		// Not the workflow's command: nothing to poll.
		await store.send(.executionToggled(index: 0)) {
			$0.expandedExecutions = [0]
		}
		await store.send(.executionToggled(index: 1)) {
			$0.expandedExecutions = [0, 1]
			$0.isPollingWorkflow = true
		}
		await store.receive(\.workflowLoaded) {
			$0.workflow = status
		}
		await clock.advance(by: .seconds(5))
		await store.receive(\.workflowLoaded)
		await store.send(.executionToggled(index: 1)) {
			$0.expandedExecutions = [0]
			$0.isPollingWorkflow = false
		}
		await clock.advance(by: .seconds(30))
	}

	@Test("a retry opens the new run on the page, and Back returns")
	func retryOpensNewRun() async {
		let clock = TestClock()
		let finished = HomerProcess(id: 7, status: .finished, agentName: "factory")
		let retried = HomerProcess(id: 8, status: .working, agentName: "factory")
		var initialState = state(finished)
		initialState.isShown = true
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].retryProcess = { _, id in
				#expect(id == 7)
				return 8
			}
			$0[HomerProcessDetailClient.self].process = { _, id in id == 8 ? retried : finished }
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
			$0[HomerProcessDetailClient.self].runMessages = { _, _ in [] }
		}

		await store.send(.retryTapped) {
			$0.actionInFlight = .retry
		}
		await store.receive(\.actionFinished) {
			$0.actionInFlight = nil
		}
		await store.receive(\.processLinkTapped) {
			$0.backStack = [7]
			$0.processId = 8
			$0.process = nil
		}
		await store.receive(\.processLoaded) {
			$0.process = retried
		}
		await store.receive(\.relatedRunsLoaded) {
			$0.relatedRuns = HomerProcessPage(processes: [], total: 0)
		}
		await store.receive(\.messagesLoaded) {
			$0.messages = []
		}
		await store.send(.backTapped) {
			$0.backStack = []
			$0.processId = 7
			$0.process = nil
			$0.relatedRuns = nil
			$0.messages = nil
		}
		await store.receive(\.processLoaded) {
			$0.process = finished
		}
		await store.receive(\.relatedRunsLoaded) {
			$0.relatedRuns = HomerProcessPage(processes: [], total: 0)
		}
		await store.receive(\.messagesLoaded) {
			$0.messages = []
		}
		await store.skipInFlightEffects()
	}

	@Test("a message to a working run is sent trimmed and shows queued at once")
	func sendsMessage() async {
		let running = HomerProcess(id: 7, status: .working, agentName: "factory")
		let queued = HomerRunMessage(id: "m1", processId: 7, text: "use the staging DB", status: .queued, sender: "session:admin", createdAt: 1_700_000_000)
		var initialState = state(running)
		initialState.messages = []
		initialState.messageDraft = "  use the staging DB\n"
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].sendRunMessage = { baseURL, id, text in
				#expect(baseURL == Self.baseURL)
				#expect(id == 7)
				#expect(text == "use the staging DB")
				return queued
			}
		}

		#expect(store.state.canSendMessage)
		await store.send(.sendMessageTapped) {
			$0.isSendingMessage = true
		}
		await store.receive(\.messageSent) {
			$0.isSendingMessage = false
			$0.messageDraft = ""
			$0.messages = [queued]
		}
		// A blank draft sends nothing.
		await store.send(.sendMessageTapped)
	}

	@Test("a refused message keeps its draft and says why in the server's words")
	func refusedMessage() async {
		let running = HomerProcess(id: 7, status: .working, agentName: "factory")
		var initialState = state(running)
		initialState.messages = []
		initialState.messageDraft = "stop"
		let store = TestStore(initialState: initialState) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].sendRunMessage = { _, _, _ in
				throw HomerAPIError.server(status: 409, message: "Process 7 has already ended")
			}
		}

		await store.send(.sendMessageTapped) {
			$0.isSendingMessage = true
		}
		await store.receive(\.messageSent) {
			$0.isSendingMessage = false
			$0.messageError = "Process 7 has already ended"
		}
	}

	@Test("the box is offered to who may control a run that has not ended, on a server with an inbox")
	func messageBoxOffered() {
		let running = HomerProcess(id: 7, status: .working, agentName: "factory", owner: "cron")
		var page = state(running)
		// A server without an inbox: no section at all.
		#expect(!page.canSendMessage)
		#expect(!page.showsMessages)

		page.messages = []
		#expect(page.canSendMessage)
		#expect(page.showsMessages)

		let viewer = HomerUser(username: "viewer", grants: [.init(agents: ["*"], actions: ["read"])])
		var viewersPage = state(running, user: viewer)
		viewersPage.messages = []
		#expect(!viewersPage.canSendMessage)
		#expect(!viewersPage.showsMessages)
		viewersPage.messages = [HomerRunMessage(id: "m1", processId: 7, text: "hi", status: .delivered, createdAt: 1)]
		#expect(viewersPage.showsMessages)

		var ended = state(HomerProcess(id: 7, status: .finished, agentName: "factory"))
		ended.messages = []
		#expect(!ended.canSendMessage)
		#expect(!ended.showsMessages)
	}

	@Test("the inbox is read until the run has ended and nothing waits in it")
	func inboxSettles() {
		let working = HomerProcess(id: 7, status: .working, agentName: "factory")
		let finished = HomerProcess(id: 7, status: .finished, agentName: "factory")
		let queued = HomerRunMessage(id: "m1", processId: 7, text: "hi", status: .queued, createdAt: 1)
		let undelivered = HomerRunMessage(id: "m1", processId: 7, text: "hi", status: .undelivered, createdAt: 1)

		#expect(!HomerProcessDetailReducer.inboxIsSettled([], run: working))
		#expect(!HomerProcessDetailReducer.inboxIsSettled([queued], run: finished))
		#expect(HomerProcessDetailReducer.inboxIsSettled([undelivered], run: finished))
		#expect(HomerProcessDetailReducer.inboxIsSettled(nil, run: working))
	}

	@Test("an answer for a run no longer on the page is dropped")
	func staleAnswerDropped() async {
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		}

		await store.send(.processLoaded(processId: 6, .success(HomerProcess(id: 6, status: .finished, agentName: "old"))))
	}

	@Test("kill asks first, and is offered only to who may kill")
	func killConfirms() async {
		let running = HomerProcess(id: 7, status: .working, agentName: "factory", owner: "cron")
		let killed = LockIsolated<[Int]>([])
		let store = TestStore(initialState: state(running)) {
			HomerProcessDetailReducer()
		} withDependencies: {
			$0.continuousClock = ImmediateClock()
			$0[HomerClient.self].killProcess = { _, id in killed.withValue { $0.append(id) } }
			$0[HomerProcessDetailClient.self].process = { _, _ in running }
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
		}
		store.exhaustivity = .off

		await store.send(.killTapped)
		#expect(store.state.alert != nil)
		await store.send(.alert(.presented(.killConfirmed))) {
			$0.actionInFlight = .kill
		}
		await store.receive(\.actionFinished)
		#expect(killed.value == [7])

		let viewer = HomerUser(username: "viewer", grants: [.init(agents: ["*"], actions: ["read"])])
		#expect(!state(running, user: viewer).canKill)
	}

	@Test("a 401 asks the instance to sign out")
	func unauthorized() async {
		let store = TestStore(initialState: state()) {
			HomerProcessDetailReducer()
		}

		await store.send(.processLoaded(processId: 7, .failure(HomerAPIError.unauthorized)))
		await store.receive(\.delegate, .unauthorized)
	}

	@Test("a change in the run's open questions tells the instance")
	func questionsChanged() async {
		var process = HomerProcess(id: 7, status: .working, agentName: "factory", openQuestions: 0)
		let store = TestStore(initialState: state(process)) {
			HomerProcessDetailReducer()
		}

		process.openQuestions = 1
		await store.send(.processLoaded(processId: 7, .success(process))) {
			$0.process = process
		}
		await store.receive(\.delegate, .questionsChanged)
	}

	@Test("the running command's output opens on its live files, with the harness its kind names")
	func liveOutput() async {
		let running = HomerProcess(
			id: 7,
			status: .working,
			agentName: "factory",
			executions: [.init(label: "checkout", resultCode: 0, stdOut: "/runs/7/cmd_0.out", kind: "script")],
			currentCommand: "develop",
			currentCommandStart: 1_700_000_000,
			currentCommandKind: "opencode"
		)
		let store = TestStore(initialState: state(running)) {
			HomerProcessDetailReducer()
		}

		await store.send(.viewOutputTapped(executionIndex: 1, stream: .stdout)) {
			$0.output = HomerProcessOutputReducer.State(
				baseURL: Self.baseURL,
				processId: 7,
				commandIndex: 1,
				paths: [.stdout: "cmd_1.out", .stderr: "cmd_1.err"],
				stream: .stdout,
				harness: .opencode,
				isLiveCommand: true,
				commandStart: 1_700_000_000
			)
		}
		// A finished command's own kind decides: a script has no conversation.
		await store.send(.viewOutputTapped(executionIndex: 0, stream: .stdout)) {
			$0.output = HomerProcessOutputReducer.State(
				baseURL: Self.baseURL,
				processId: 7,
				commandIndex: 0,
				paths: [.stdout: "/runs/7/cmd_0.out"],
				stream: .stdout
			)
		}
	}

	@Test("output is asked for by the command's own index: a debug run's one row is not command 0")
	func outputOfDebugRun() async {
		var run = HomerProcess(
			id: 7,
			status: .working,
			agentName: "factory",
			currentCommand: "develop",
			currentCommandIndex: 2
		)
		let store = TestStore(initialState: state(run)) {
			HomerProcessDetailReducer()
		}

		await store.send(.viewOutputTapped(executionIndex: 0, stream: .stdout)) {
			$0.output = HomerProcessOutputReducer.State(
				baseURL: Self.baseURL,
				processId: 7,
				commandIndex: 2,
				paths: [.stdout: "cmd_2.out", .stderr: "cmd_2.err"],
				stream: .stdout,
				isLiveCommand: true
			)
		}

		run.currentCommand = nil
		run.currentCommandIndex = nil
		run.executions = [.init(label: "develop", resultCode: 0, stdOut: "/runs/7/cmd_2.out", commandIndex: 2)]
		await store.send(.processLoaded(processId: 7, .success(run))) {
			$0.process = run
		}
		await store.send(.viewOutputTapped(executionIndex: 0, stream: .stdout)) {
			$0.output = HomerProcessOutputReducer.State(
				baseURL: Self.baseURL,
				processId: 7,
				commandIndex: 2,
				paths: [.stdout: "/runs/7/cmd_2.out"],
				stream: .stdout
			)
		}
	}
}

@MainActor
@Suite("Homer command output", .dependencies)
struct HomerProcessOutputReducerTests {
	private nonisolated static let baseURL = "https://homer.example.com"

	private func state(isLive: Bool = false, harness: HomerLLMHarness? = nil) -> HomerProcessOutputReducer.State {
		HomerProcessOutputReducer.State(
			baseURL: Self.baseURL,
			processId: 7,
			commandIndex: 1,
			paths: [.stdout: "cmd_1.out", .stderr: "cmd_1.err"],
			stream: .stdout,
			harness: harness,
			isLiveCommand: isLive
		)
	}

	private nonisolated static func cursor(_ id: String) -> HomerLLMCursor {
		HomerLLMCursor(id)!
	}

	@Test("a harness's stdout opens on its conversation, read from the server's events, not the file")
	func conversationFromEvents() async {
		let message = HomerLLMEvent.assistantMessage(messageID: "m1", text: "Done.")
		let store = TestStore(initialState: state(harness: .codex)) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].llmEvents = { baseURL, processId, index, lastEventID in
				#expect(baseURL == Self.baseURL)
				#expect(processId == 7)
				#expect(index == 1)
				#expect(lastEventID == nil)
				return AsyncThrowingStream { continuation in
					continuation.yield(.event(message, cursor: Self.cursor("1:0:0:0")))
					continuation.yield(.end)
					continuation.finish()
				}
			}
		}

		#expect(store.state.offersConversation)
		#expect(store.state.showsConversation)
		await store.send(.task) {
			$0.conversation.hasStarted = true
			$0.conversation.isStreaming = true
		}
		await store.receive(\.llmEvent) {
			$0.conversation.cursor = Self.cursor("1:0:0:0")
			$0.conversation.hasEvents = true
			$0.conversation.conversation = HomerLLMConversation([message])
		}
		await store.receive(\.llmEvent) {
			$0.conversation.hasEnded = true
			$0.conversation.isStreaming = false
		}
	}

	@Test("a dropped stream resumes after the last event; replays are dropped, a new attempt starts over")
	func conversationResumes() async {
		let clock = TestClock()
		let calls = LockIsolated<[String?]>([])
		let first = HomerLLMEvent.assistantMessage(messageID: "m1", text: "Trying.")
		let retried = HomerLLMEvent.assistantMessage(messageID: "m2", text: "Again.")
		let store = TestStore(initialState: state(harness: .claude)) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerProcessDetailClient.self].llmEvents = { _, _, _, lastEventID in
				let call = calls.withValue { $0.append(lastEventID); return $0.count }
				return AsyncThrowingStream { continuation in
					if call == 1 {
						continuation.yield(.event(first, cursor: Self.cursor("1:0:10:0")))
						continuation.finish(throwing: HomerAPIError.unreachable("reset"))
					}
					else {
						continuation.yield(.event(first, cursor: Self.cursor("1:0:10:0")))
						continuation.yield(.event(retried, cursor: Self.cursor("1:1:0:0")))
						continuation.yield(.end)
						continuation.finish()
					}
				}
			}
		}

		await store.send(.task) {
			$0.conversation.hasStarted = true
			$0.conversation.isStreaming = true
		}
		await store.receive(\.llmEvent) {
			$0.conversation.cursor = Self.cursor("1:0:10:0")
			$0.conversation.hasEvents = true
			$0.conversation.conversation = HomerLLMConversation([first])
		}
		await clock.advance(by: .seconds(2))
		// The server replays from before the resume point: already shown.
		await store.receive(\.llmEvent)
		await store.receive(\.llmEvent) {
			$0.conversation.cursor = Self.cursor("1:1:0:0")
			$0.conversation.conversation = HomerLLMConversation([retried])
		}
		await store.receive(\.llmEvent) {
			$0.conversation.hasEnded = true
			$0.conversation.isStreaming = false
		}
		#expect(calls.value == [nil, "1:0:10:0"])
	}

	@Test("a server without a conversation for the command falls back to the raw file")
	func conversationUnavailable() async {
		let store = TestStore(initialState: state(harness: .claude)) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].llmEvents = { _, _, _, _ in
				AsyncThrowingStream { $0.finish(throwing: HomerAPIError.server(status: 404, message: nil)) }
			}
			$0[HomerProcessDetailClient.self].artifactContent = { _, _, _ in
				HomerArtifactContent(text: "raw\n", byteCount: 4, isComplete: true)
			}
		}

		await store.send(.task) {
			$0.conversation.hasStarted = true
			$0.conversation.isStreaming = true
		}
		await store.receive(\.conversationStopped) {
			$0.conversation.isStreaming = false
			$0.conversation.isUnavailable = true
			$0.outputs[.stdout] = .init()
			$0.outputs[.stdout]?.isLoading = true
		}
		await store.receive(\.loaded) {
			$0.outputs[.stdout]?.text = "raw\n"
			$0.outputs[.stdout]?.byteCount = 4
			$0.outputs[.stdout]?.isLoading = false
			$0.outputs[.stdout]?.hasLoaded = true
		}
		#expect(!store.state.offersConversation)
		#expect(store.state.effectiveMode == .raw)
	}

	@Test("Raw reads the file only once asked; another command's stdout is raw from the start")
	func rawOnRequest() async {
		var initialState = state(harness: .opencode)
		initialState.conversation.hasStarted = true
		initialState.conversation.hasEnded = true
		let store = TestStore(initialState: initialState) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].artifactContent = { _, _, _ in
				HomerArtifactContent(text: "{}\n", byteCount: 3, isComplete: true)
			}
		}
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.binding(.set(\.mode, .raw))) {
			$0.mode = .raw
		}
		await store.receive(\.loaded)
		#expect(store.state.output.hasLoaded)
		// Back to the conversation: it ended, so nothing is read again.
		await store.send(.binding(.set(\.mode, .conversation)))

		#expect(!state(harness: nil).offersConversation)
		var stderr = state(harness: .claude)
		stderr.stream = .stderr
		#expect(!stderr.offersConversation)
	}

	@Test("a finished file is read once")
	func completeFile() async {
		let store = TestStore(initialState: state()) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].artifactContent = { _, processId, path in
				#expect(processId == 7)
				#expect(path == "cmd_1.out")
				return HomerArtifactContent(text: "done\n", byteCount: 5, isComplete: true)
			}
		}

		await store.send(.task) {
			$0.outputs[.stdout] = .init()
			$0.outputs[.stdout]?.isLoading = true
		}
		await store.receive(\.loaded) {
			var output = HomerProcessOutputReducer.Output()
			output.text = "done\n"
			output.byteCount = 5
			output.hasLoaded = true
			$0.outputs[.stdout] = output
		}
		#expect(store.state.effectiveMode == .raw)
	}

	@Test("a file still being written is tailed from where the read ended")
	func tailsFromReadEnd() async {
		let offsets = LockIsolated<[Int]>([])
		let store = TestStore(initialState: state(isLive: true)) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].artifactContent = { _, _, _ in
				HomerArtifactContent(text: "one\n", byteCount: 4, isComplete: false)
			}
			$0[HomerProcessDetailClient.self].logEvents = { _, _, index, stream, offset in
				#expect(index == 1)
				#expect(stream == .stdout)
				offsets.withValue { $0.append(offset) }
				return AsyncThrowingStream { continuation in
					continuation.yield(.chunk(text: "two\n", endOffset: 8))
					continuation.yield(.end)
					continuation.finish()
				}
			}
		}
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.task)
		await store.receive(\.loaded)
		#expect(store.state.output.isTailing)
		await store.receive(\.logEvent)
		await store.receive(\.logEvent)

		#expect(offsets.value == [4])
		#expect(store.state.output.text == "one\ntwo\n")
		#expect(store.state.output.isComplete)
		#expect(!store.state.output.isTailing)
	}

	@Test("bytes the tail already delivered are not added twice")
	func duplicateChunkDropped() async {
		var initialState = state()
		var output = HomerProcessOutputReducer.Output()
		output.text = "one\n"
		output.byteCount = 4
		output.isComplete = false
		output.hasLoaded = true
		initialState.outputs[.stdout] = output
		let store = TestStore(initialState: initialState) {
			HomerProcessOutputReducer()
		}

		await store.send(.logEvent(.stdout, .chunk(text: "one\n", endOffset: 4)))
	}

	@Test("a running command's file that does not exist yet is waited for")
	func liveFileNotYetWritten() async {
		let store = TestStore(initialState: state(isLive: true)) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].artifactContent = { _, _, _ in
				throw HomerAPIError.server(status: 404, message: "Artifact file not found: cmd_1.out")
			}
			$0[HomerProcessDetailClient.self].logEvents = { _, _, _, _, offset in
				#expect(offset == 0)
				return AsyncThrowingStream { $0.yield(.end); $0.finish() }
			}
		}
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.task)
		await store.receive(\.loaded)
		await store.receive(\.logEvent)
		#expect(store.state.output.hasLoaded)
		#expect(store.state.output.error == nil)
		#expect(store.state.output.isComplete)
	}

	@Test("switching streams loads the other one and lets it pick its own view")
	func switchStream() async {
		var initialState = state()
		initialState.mode = .raw
		let store = TestStore(initialState: initialState) {
			HomerProcessOutputReducer()
		} withDependencies: {
			$0[HomerProcessDetailClient.self].artifactContent = { _, _, path in
				#expect(path == "cmd_1.err")
				return HomerArtifactContent(text: "", byteCount: 0, isComplete: true)
			}
		}
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.binding(.set(\.stream, .stderr))) {
			$0.stream = .stderr
			$0.mode = nil
		}
		await store.receive(\.loaded)
		#expect(store.state.output.hasLoaded)
	}
}
