import ComposableArchitecture
import DependenciesTestSupport
import Foundation
@testable import HomerContinuations
@testable import HomerCore
@testable import HomerCosts
@testable import HomerFeature
@testable import HomerProcessDetail
@testable import HomerSignIn
import Testing

@MainActor
@Suite("Homer instance", .dependencies)
struct HomerInstanceReducerTests {
	private nonisolated static let baseURL = "https://homer.example.com"
	private let admin = HomerUser(username: "admin", role: "admin")
	private let question = HomerQuestion(
		id: "q-1",
		processId: 7,
		agentName: "factory",
		text: "Ship it?",
		options: ["Yes", "No"],
		createdAt: 1_700_000_000
	)

	private func signedOutState() -> HomerInstanceReducer.State {
		var state = HomerInstanceReducer.State(baseURL: Self.baseURL)
		state.session = .signedOut
		return state
	}

	private func signedInState() -> HomerInstanceReducer.State {
		var state = HomerInstanceReducer.State(baseURL: Self.baseURL)
		state.session = .signedIn(admin)
		return state
	}

	@Test("a stored session that is still valid signs straight in and starts polling questions")
	func startWithLiveSession() async {
		let clock = TestClock()
		let store = TestStore(initialState: HomerInstanceReducer.State(baseURL: Self.baseURL)) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].me = { _ in admin }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: [question]) }
		}

		await store.send(.start)
		await store.receive(\.sessionChecked) {
			$0.session = .signedIn(admin)
			$0.signIn.username = "admin"
		}
		await store.receive(\.questionsLoaded) {
			$0.questions = [question]
			$0.questionsTotal = 1
			$0.hasLoadedQuestions = true
		}
		await store.skipInFlightEffects()

		@Shared(.homerUsernames) var usernames
		#expect(usernames == [Self.baseURL: "admin"])
	}

	@Test("the username of an earlier sign-in fills the form after a relaunch")
	func rememberedUsername() {
		@Shared(.homerUsernames) var usernames
		$usernames.withLock { $0 = [Self.baseURL: "admin"] }

		let state = HomerInstanceReducer.State(baseURL: Self.baseURL)

		#expect(state.signIn.username == "admin")
	}

	@Test("an expired cookie at launch shows the form without an error")
	func startWithExpiredCookie() async {
		let store = TestStore(initialState: HomerInstanceReducer.State(baseURL: Self.baseURL)) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].me = { _ in throw HomerAPIError.unauthorized }
		}

		await store.send(.start)
		await store.receive(\.sessionChecked) {
			$0.session = .signedOut
		}
	}

	@Test("an unreachable instance at launch says why on its form")
	func startUnreachable() async {
		let store = TestStore(initialState: HomerInstanceReducer.State(baseURL: Self.baseURL)) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].me = { _ in throw HomerAPIError.unreachable("offline") }
		}

		await store.send(.start)
		await store.receive(\.sessionChecked) {
			$0.session = .signedOut
			$0.signIn.loginError = HomerAPIError.unreachable("offline").localizedDescription
		}
	}

	@Test("the instance's own form signs in to its URL and starts polling")
	func signInFromOwnForm() async {
		let clock = TestClock()
		let loginArguments = LockIsolated<[String]>([])
		var initialState = signedOutState()
		initialState.signIn.username = "admin"
		initialState.signIn.password = "secret"
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].login = { baseURL, username, password in
				loginArguments.setValue([baseURL, username, password])
				return admin
			}
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
		}

		await store.send(.signIn(.signInTapped)) {
			$0.signIn.isSigningIn = true
		}
		await store.receive(\.signIn.signInFinished) {
			$0.signIn.isSigningIn = false
			$0.signIn.password = ""
		}
		await store.receive(\.signIn.delegate.signedIn) {
			$0.session = .signedIn(admin)
		}
		await store.receive(\.questionsLoaded) {
			$0.hasLoadedQuestions = true
		}

		#expect(loginArguments.value == [Self.baseURL, "admin", "secret"])
		await store.skipInFlightEffects()
	}

	@Test("a 401 on a live session goes back to the form, marked expired")
	func sessionExpiresWhilePolling() async {
		var initialState = signedInState()
		initialState.isActive = true
		initialState.questions = [question]
		initialState.questionsTotal = 1
		initialState.hasLoadedQuestions = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = TestClock()
			$0[HomerClient.self].processes = { _, _ in throw HomerAPIError.unauthorized }
		}

		// A filter change re-reads the processes alone, so their 401 is the only answer.
		await store.send(.statusFilterToggled(.failed)) {
			$0.statusFilter = [.failed]
		}
		await store.receive(\.processesLoaded) {
			$0.session = .signedOut
			$0.signIn.sessionExpired = true
			$0.questions = []
			$0.questionsTotal = 0
			$0.hasLoadedQuestions = false
		}
	}

	@Test("an answered question leaves the list and the badge, which counts past the page, and the list is re-read")
	func answerQuestion() async {
		let clock = TestClock()
		let answers = LockIsolated<[String]>([])
		var later = question
		later.id = "q-2"
		var initialState = signedInState()
		// The page holds one question of the three open (Homer 1.34 pages the list).
		initialState.questions = [question]
		initialState.questionsTotal = 3
		initialState.hasLoadedQuestions = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].answerQuestion = { _, id, answer in
				answers.withValue { $0.append("\(id)=\(answer)") }
			}
			$0[HomerClient.self].openQuestions = { [later] _ in HomerQuestionPage(questions: [later], total: 2) }
		}
		#expect(store.state.openQuestionCount == 3)

		await store.send(.answerTapped(questionId: "q-1", answer: " Yes ")) {
			$0.answeringQuestionIDs = ["q-1"]
		}
		await store.receive(\.answerFinished) {
			$0.answeringQuestionIDs = []
			$0.questions = []
			$0.questionsTotal = 2
		}
		await store.receive(\.questionsLoaded) {
			$0.questions = [later]
		}

		#expect(answers.value == ["q-1=Yes"])
		await store.skipInFlightEffects()
	}

	@Test("an answer someone else gave first is reported on the card")
	func answerConflict() async {
		let clock = TestClock()
		var initialState = signedInState()
		initialState.questions = [question]
		initialState.questionsTotal = 1
		initialState.hasLoadedQuestions = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].answerQuestion = { _, _, _ in throw HomerAPIError.conflict }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: [question]) }
		}

		await store.send(.answerTapped(questionId: "q-1", answer: "No")) {
			$0.answeringQuestionIDs = ["q-1"]
		}
		await store.receive(\.answerFinished) {
			$0.answeringQuestionIDs = []
			$0.answerErrors = ["q-1": HomerAPIError.conflict.localizedDescription]
		}
		await store.receive(\.questionsLoaded)
		await store.skipInFlightEffects()
	}

	@Test("cancelling an ask-and-dispatch question asks first, cancels its dispatch and re-reads the questions")
	func cancelQuestion() async {
		let clock = TestClock()
		let cancelled = LockIsolated<[Int]>([])
		var dispatching = question
		dispatching.dispatch = .init(id: 3, agentName: "factory-developer", status: "PENDING")
		var initialState = signedInState()
		initialState.questions = [dispatching]
		initialState.questionsTotal = 1
		initialState.hasLoadedQuestions = true
		initialState.answerDrafts = ["q-1": "Maybe"]
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].cancelDispatch = { _, id in cancelled.withValue { $0.append(id) } }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
		}

		await store.send(.cancelQuestionTapped(questionId: "q-1")) {
			$0.questionToCancel = "q-1"
		}
		await store.send(.cancelQuestionDismissed) {
			$0.questionToCancel = nil
		}
		#expect(cancelled.value.isEmpty)

		await store.send(.cancelQuestionTapped(questionId: "q-1")) {
			$0.questionToCancel = "q-1"
		}
		await store.send(.cancelQuestionConfirmed) {
			$0.questionToCancel = nil
			$0.answeringQuestionIDs = ["q-1"]
		}
		await store.receive(\.cancelQuestionFinished) {
			$0.answeringQuestionIDs = []
			$0.questions = []
			$0.questionsTotal = 0
			$0.answerDrafts = [:]
		}
		await store.receive(\.questionsLoaded)

		#expect(cancelled.value == [3])
		await store.skipInFlightEffects()
	}

	@Test("a question answered or cancelled first can no longer be cancelled, and says so")
	func cancelQuestionConflict() async {
		let clock = TestClock()
		var dispatching = question
		dispatching.dispatch = .init(id: 3, agentName: "factory-developer", status: "PENDING")
		var initialState = signedInState()
		initialState.questions = [dispatching]
		initialState.questionsTotal = 1
		initialState.hasLoadedQuestions = true
		initialState.questionToCancel = "q-1"
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].cancelDispatch = { _, _ in throw HomerAPIError.conflict }
			$0[HomerClient.self].openQuestions = { [dispatching] _ in HomerQuestionPage(questions: [dispatching]) }
		}

		await store.send(.cancelQuestionConfirmed) {
			$0.questionToCancel = nil
			$0.answeringQuestionIDs = ["q-1"]
		}
		await store.receive(\.cancelQuestionFinished) {
			$0.answeringQuestionIDs = []
			$0.answerErrors = ["q-1": "This question can no longer be cancelled — it was already answered or cancelled."]
		}
		await store.receive(\.questionsLoaded)
		await store.skipInFlightEffects()

		#expect(
			HomerInstanceReducer.cancelErrorMessage(HomerAPIError.server(status: 404, message: "Dispatch 3 not found"))
				== "This question can no longer be cancelled — it was already answered or cancelled."
		)
	}

	@Test("health is read while the instance is on screen, whatever its page: the sweep and maintenance mode")
	func healthWhileOnScreen() async {
		let clock = TestClock()
		let reads = LockIsolated(0)
		let sweep = HomerHealth.Sweep(ranAt: 1_700_000_000, scanned: 4, errors: ["pod x: forbidden"])
		let store = TestStore(initialState: signedInState()) {
			HomerInstanceReducer()
		} withDependencies: {
			// An admin's server state; not what this test is about.
			$0[HomerServerStatusClient.self].status = { _ in throw HomerAPIError.forbidden }
			$0.continuousClock = clock
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
			$0[HomerClient.self].agentNames = { _ in [] }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			$0[HomerClient.self].version = { _ in "1.37.1" }
			$0[HomerClient.self].health = { _ in
				reads.withValue { $0 += 1 }
				// The first answer has a Kubernetes runner and maintenance on; the next neither.
				let first = reads.value == 1
				let runners = [HomerHealth.Runner(alias: "local", type: "local")]
					+ (first ? [HomerHealth.Runner(alias: "k8s", type: "kubernetes")] : [])
				return HomerHealth(runners: runners, sweep: sweep, maintenance: first)
			}
			$0[HomerContinuationsClient.self].pendingCount = { _ in 0 }
			$0[HomerContinuationsClient.self].continuations = { _, _ in HomerRecordPage(items: []) }
			$0[HomerMaintenanceClient.self].maintenance = { _ in HomerMaintenance(enabled: true) }
		}
		// The other polls run too; this test is about health.
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.activated)
		await store.receive(\.healthLoaded) {
			$0.sweep = sweep
			$0.maintenance = true
		}
		// Another page reads it on: the maintenance banner shows above every page.
		await store.send(.pageChanged(.continuations))
		await clock.advance(by: HomerInstanceReducer.healthPollInterval)
		await store.receive(\.healthLoaded) {
			$0.sweep = nil
			$0.maintenance = false
		}
		await store.send(.deactivated)
		await clock.advance(by: HomerInstanceReducer.healthPollInterval * 3)
		#expect(reads.value == 2)
		await store.skipInFlightEffects()
	}

	@Test("coming on screen reads the server's version once")
	func versionOnActivation() async {
		let reads = LockIsolated(0)
		let store = TestStore(initialState: signedInState()) {
			HomerInstanceReducer()
		} withDependencies: {
			// An admin's server state; not what this test is about.
			$0[HomerServerStatusClient.self].status = { _ in throw HomerAPIError.forbidden }
			$0.continuousClock = TestClock()
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
			$0[HomerClient.self].agentNames = { _ in [] }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			$0[HomerClient.self].health = { _ in HomerHealth(runners: []) }
			$0[HomerClient.self].version = { _ in
				reads.withValue { $0 += 1 }
				return "1.32.0"
			}
			$0[HomerContinuationsClient.self].pendingCount = { _ in 0 }
		}
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.activated)
		await store.receive(\.versionLoaded) {
			$0.homerVersion = "1.32.0"
		}
		await store.send(.deactivated)
		await store.send(.activated)
		await store.skipInFlightEffects()
		#expect(reads.value == 1)
	}

	@Test("a process opens its page natively, for the signed-in user, with every question the run asked")
	func processOpensDetail() async {
		let clock = TestClock()
		let answered = HomerQuestion(
			id: "q-0",
			processId: 42,
			agentName: "factory",
			text: "Branch?",
			status: .answered,
			answer: "main",
			createdAt: 1_700_000_000,
			answeredAt: 1_700_000_060,
			dispatch: .init(id: 3, agentName: "builder", status: "DISPATCHED", dispatchedProcessId: 43)
		)
		let asked = LockIsolated<[Int]>([])
		var initialState = signedInState()
		initialState.isActive = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			// The run's own poll is the process page's to test.
			$0[HomerProcessDetailClient.self].process = { _, _ in try await Task.never() }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			$0[HomerClient.self].health = { _ in HomerHealth(runners: []) }
			$0[HomerClient.self].runQuestions = { _, processId in
				asked.withValue { $0.append(processId) }
				return HomerQuestionPage(questions: processId == 42 ? [answered] : [])
			}
		}

		await store.send(.processTapped(processId: 42)) {
			$0.processDetail = HomerProcessDetailReducer.State(
				baseURL: Self.baseURL,
				processId: 42,
				user: admin
			)
		}
		await store.receive(\.processDetail.shown) {
			$0.processDetail?.isShown = true
		}
		await store.receive(\.runQuestionsLoaded) {
			$0.runQuestions = HomerRunQuestions(processId: 42, page: HomerQuestionPage(questions: [answered]))
		}
		await clock.advance(by: HomerInstanceReducer.questionPollInterval)
		await store.receive(\.runQuestionsLoaded)

		// Another page covering it stops the poll and keeps the run's questions.
		await store.send(.pageChanged(.questions)) {
			$0.page = .questions
		}
		await store.receive(\.processDetail.hidden) {
			$0.processDetail?.isShown = false
		}
		await store.receive(\.questionsLoaded) {
			$0.hasLoadedQuestions = true
		}
		await clock.advance(by: HomerInstanceReducer.questionPollInterval)
		await store.receive(\.questionsLoaded)
		await store.send(.pageChanged(.processes)) {
			$0.page = .processes
		}
		await store.receive(\.processDetail.shown) {
			$0.processDetail?.isShown = true
		}
		await store.receive(\.runQuestionsLoaded)

		// Closing the page stops the poll and drops the run's questions.
		await store.send(.processDetail(.presented(.backTapped)))
		await store.receive(\.processDetail.delegate) {
			$0.processDetail = nil
			$0.runQuestions = nil
		}
		await clock.advance(by: HomerInstanceReducer.questionPollInterval * 2)
		#expect(asked.value == [42, 42, 42])
		// The instance's questions, and the process list's health now that it is uncovered.
		await store.skipReceivedActions()
		await store.skipInFlightEffects()
	}

	@Test("a run's questions read for a run no longer on screen are dropped")
	func staleRunQuestions() async {
		var initialState = signedInState()
		initialState.processDetail = HomerProcessDetailReducer.State(baseURL: Self.baseURL, processId: 43, user: admin)
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		}

		await store.send(.runQuestionsLoaded(processId: 42, .success(HomerQuestionPage(questions: [question]))))
	}

	@Test("a 401 on the process page signs the instance out and closes the page")
	func processDetailUnauthorized() async {
		var initialState = signedInState()
		initialState.processDetail = HomerProcessDetailReducer.State(baseURL: Self.baseURL, processId: 42, user: admin)
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		}

		await store.send(.processDetail(.presented(.delegate(.unauthorized)))) {
			$0.session = .signedOut
			$0.signIn.sessionExpired = true
			$0.processDetail = nil
		}
	}

	@Test("the process page's question count moving refreshes the instance's questions")
	func processDetailQuestionsChanged() async {
		let clock = TestClock()
		var initialState = signedInState()
		initialState.isActive = true
		initialState.processDetail = HomerProcessDetailReducer.State(baseURL: Self.baseURL, processId: 42, user: admin)
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			// Answers after the open questions, so the two arrive in a known order.
			$0[HomerClient.self].runQuestions = { _, _ in
				try await clock.sleep(for: .seconds(1))
				return HomerQuestionPage(questions: [])
			}
		}

		await store.send(.processDetail(.presented(.delegate(.questionsChanged))))
		await store.receive(\.questionsLoaded) {
			$0.hasLoadedQuestions = true
		}
		await clock.advance(by: .seconds(1))
		await store.receive(\.runQuestionsLoaded) {
			$0.runQuestions = HomerRunQuestions(processId: 42, page: HomerQuestionPage(questions: []))
		}
		await store.skipInFlightEffects()
	}

	@Test("a tag chip filters the list and re-reads it from the top")
	func tagFilter() async {
		let clock = TestClock()
		let queries = LockIsolated<[HomerProcessQuery]>([])
		var initialState = signedInState()
		initialState.isActive = true
		initialState.processLimit = 100
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].processes = { _, query in
				queries.withValue { $0.append(query) }
				return HomerProcessPage(processes: [], total: 0)
			}
		}

		await store.send(.tagTapped("ticket:MOB-1")) {
			$0.tagFilter = ["ticket:MOB-1"]
			$0.processLimit = 50
		}
		await store.receive(\.processesLoaded) {
			$0.hasLoadedProcesses = true
		}
		// The same tag twice adds nothing.
		await store.send(.tagTapped("ticket:MOB-1"))

		#expect(queries.value == [HomerProcessQuery(tags: ["ticket:MOB-1"], limit: 50)])
		await store.skipInFlightEffects()
	}

	@Test("a parent filter turns the root view back into a plain list")
	func parentFilterOverridesRoots() {
		var state = signedInState()
		state.rootsOnly = true
		#expect(state.showsFlowColumn)

		state.parentFilter = 7
		#expect(!state.showsFlowColumn)
		#expect(state.processQuery == HomerProcessQuery(parentProcessId: 7, limit: 50))
	}

	@Test("the root view summarizes each listed root's flow")
	func flowSummaries() async {
		let clock = TestClock()
		let root = HomerProcess(id: 1, status: .working, agentName: "factory")
		let child = HomerProcess(id: 2, status: .working, agentName: "factory-developer", openQuestions: 1, costUsd: 0.5)
		var initialState = signedInState()
		initialState.isActive = true
		initialState.rootsOnly = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			// An admin's server state; not what this test is about.
			$0[HomerServerStatusClient.self].status = { _ in throw HomerAPIError.forbidden }
			$0.continuousClock = clock
			$0[HomerClient.self].processes = { _, query in
				query.rootProcessId == 1
					? HomerProcessPage(processes: [child], total: 1)
					: HomerProcessPage(processes: [root], total: 1)
			}
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			$0[HomerClient.self].health = { _ in HomerHealth(runners: []) }
			$0[HomerContinuationsClient.self].pendingCount = { _ in 0 }
		}

		await store.send(.refreshTapped)
		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.receive(\.processesLoaded) {
			$0.processes = [root]
			$0.flowSummaryRootIDs = [1]
		}
		await store.receive(\.flowSummariesLoaded) {
			$0.flowSummaries = [1: HomerFlowSummary(runCount: 1, costUsd: 0.5, state: .question, isPartial: false)]
		}
		await store.skipInFlightEffects()
	}

	@Test("hiding scheduled runs leaves the cron's rows out of the table, the cost and the Flow cells")
	func hideScheduledRuns() async {
		let clock = TestClock()
		let manual = HomerProcess(id: 2, status: .working, agentName: "factory", owner: "session:admin", costUsd: 1)
		let scheduled = HomerProcess(id: 1, status: .finished, agentName: "nightly", owner: "system:cron", costUsd: 2)
		let queries = LockIsolated<[HomerProcessQuery]>([])
		var initialState = signedInState()
		initialState.isActive = true
		initialState.rootsOnly = true
		initialState.processes = [manual, scheduled]
		initialState.processTotal = 2
		initialState.flowSummaryRootIDs = [2, 1]
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].processes = { _, query in
				queries.withValue { $0.append(query) }
				return HomerProcessPage(processes: [], total: 0)
			}
		}

		await store.send(.binding(.set(\.hidesScheduledRuns, true))) {
			$0.hidesScheduledRuns = true
			$0.flowSummaryRootIDs = [2]
		}
		#expect(store.state.visibleProcesses.map(\.id) == [2])
		#expect(store.state.hiddenScheduledRunCount == 1)
		#expect(store.state.listedCostUsd == 1)
		await store.receive(\.flowSummariesLoaded) {
			$0.flowSummaries = [2: HomerFlowSummary(page: HomerProcessPage(processes: [], total: 0))]
		}
		// The rows are already loaded: only the shown root's Flow cell is read, never the list.
		#expect(queries.value == [HomerProcessQuery(rootProcessId: 2, limit: HomerFlowSummary.fetchLimit)])
		await store.skipInFlightEffects()
	}

	@Test("the search narrows the loaded rows by every word, and reads Flow cells once typing pauses")
	func searchProcesses() async {
		let clock = TestClock()
		let tagged = HomerProcess(id: 3, status: .working, agentName: "factory", costUsd: 1, tags: ["ticket-42"])
		let scheduled = HomerProcess(id: 2, status: .finished, agentName: "nightly", owner: "system:cron", costUsd: 2)
		let failed = HomerProcess(
			id: 1,
			status: .failed,
			agentName: "factory",
			group: "Pipeline",
			costUsd: 4,
			failureReason: "Skipped: the lock is held"
		)
		let queries = LockIsolated<[HomerProcessQuery]>([])
		var initialState = signedInState()
		initialState.isActive = true
		initialState.rootsOnly = true
		initialState.processes = [tagged, scheduled, failed]
		initialState.processTotal = 3
		initialState.flowSummaryRootIDs = [3, 2, 1]
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].processes = { _, query in
				queries.withValue { $0.append(query) }
				return HomerProcessPage(processes: [], total: 0)
			}
		}

		await store.send(.binding(.set(\.searchText, "fact"))) {
			$0.searchText = "fact"
			$0.flowSummaryRootIDs = [3, 1]
		}
		#expect(store.state.isSearching)
		#expect(store.state.visibleProcesses.map(\.id) == [3, 1])
		#expect(store.state.listedCostUsd == 5)
		// Still typing: the cells of the first rows are never read.
		await clock.advance(by: .milliseconds(100))
		await store.send(.binding(.set(\.searchText, "FACTORY ticket"))) {
			$0.searchText = "FACTORY ticket"
			$0.flowSummaryRootIDs = [3]
		}
		await clock.advance(by: HomerInstanceReducer.searchFlowSummaryDelay)
		await store.receive(\.flowSummariesLoaded) {
			$0.flowSummaries = [3: HomerFlowSummary(page: HomerProcessPage(processes: [], total: 0))]
		}
		#expect(queries.value == [HomerProcessQuery(rootProcessId: 3, limit: HomerFlowSummary.fetchLimit)])
		#expect(store.state.hiddenScheduledRunCount == 0)
		await store.skipInFlightEffects()
	}

	@Test("a search word matches the ID, agent, group, tags, owner, last command or failure; #n only that run")
	func processSearchMatching() {
		let process = HomerProcess(
			id: 123,
			status: .working,
			agentName: "code-review",
			group: "Pipeline",
			owner: "session:alice",
			executions: [HomerProcess.Execution(label: "checkout", resultCode: 0)],
			currentCommand: "Run Claude",
			tags: ["MR-7"]
		)
		for text in ["", "  ", "12", "#123", "review", "pipeline", "mr-7", "ALICE", "claude", "code alice"] {
			#expect(HomerProcessSearch(text).matches(process), "\(text)")
		}
		for text in ["#12", "#1234", "checkout", "code bob", "nightly"] {
			#expect(!HomerProcessSearch(text).matches(process), "\(text)")
		}
	}

	@Test("group labels show until turned off, for every instance, and stay off")
	func groupLabelsToggle() async {
		let initialState = signedInState()
		#expect(initialState.showsGroupLabels)
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		}

		await store.send(.groupLabelsToggled) {
			$0.$showsGroupLabels.withLock { $0 = false }
		}
		// Another instance — or the next launch — reads the same preference.
		#expect(!HomerInstanceReducer.State(baseURL: "https://other.example.com").showsGroupLabels)

		await store.send(.groupLabelsToggled) {
			$0.$showsGroupLabels.withLock { $0 = true }
		}
	}

	@Test("killing asks first, then refreshes the list")
	func killConfirms() async {
		let clock = TestClock()
		let killed = LockIsolated<[Int]>([])
		var initialState = signedInState()
		initialState.isActive = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerClient.self].killProcess = { _, id in killed.withValue { $0.append(id) } }
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
		}

		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.send(.killTapped(processId: 5))
		#expect(store.state.alert != nil)
		#expect(killed.value.isEmpty)

		await store.send(.alert(.presented(.killConfirmed(processId: 5)))) {
			$0.alert = nil
			$0.processActionsInFlight = [5]
		}
		await store.receive(\.processActionFinished) {
			$0.processActionsInFlight = []
		}
		await store.receive(\.processesLoaded)

		#expect(killed.value == [5])
		await store.skipInFlightEffects()
	}

	@Test("a retry opens the new run, as the console does")
	func retryOpensNewRun() async {
		var initialState = signedInState()
		initialState.isActive = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = TestClock()
			$0[HomerClient.self].retryProcess = { _, _ in 43 }
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
			$0[HomerClient.self].runQuestions = { _, _ in HomerQuestionPage(questions: []) }
			$0[HomerProcessDetailClient.self].process = { _, _ in try await Task.never() }
		}

		await store.send(.retryTapped(processId: 42)) {
			$0.processActionsInFlight = [42]
		}
		await store.receive(\.processActionFinished) {
			$0.processActionsInFlight = []
		}
		await store.receive(\.processTapped) {
			$0.processDetail = HomerProcessDetailReducer.State(
				baseURL: Self.baseURL,
				processId: 43,
				user: admin
			)
		}
		// The list is refreshed too, on an instance on screen.
		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.receive(\.runQuestionsLoaded) {
			$0.runQuestions = HomerRunQuestions(processId: 43, page: HomerQuestionPage(questions: []))
		}
		await store.skipInFlightEffects()
	}

	@Test("a refused kill says why")
	func killFails() async {
		let initialState = signedInState()
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].killProcess = { _, _ in throw HomerAPIError.forbidden }
		}

		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.send(.killTapped(processId: 5))
		await store.send(.alert(.presented(.killConfirmed(processId: 5))))
		await store.receive(\.processActionFinished)

		#expect(store.state.processActionsInFlight.isEmpty)
		#expect(store.state.alert?.title == TextState("Could Not Kill #5"))
	}

	@Test("Kill All reads every page of the group, asks with the count of the user's own runs, then kills them")
	func killAllConfirms() async {
		let developer = HomerUser(username: "dev")
		let mine = HomerProcess(id: 1, status: .working, agentName: "factory", owner: "session:dev")
		let theirs = HomerProcess(id: 2, status: .created, agentName: "factory", owner: "session:other")
		let mineToo = HomerProcess(id: 3, status: .created, agentName: "factory", owner: "session:dev")
		let queries = LockIsolated<[HomerProcessQuery]>([])
		let killed = LockIsolated<Set<Int>>([])
		var initialState = signedInState()
		initialState.session = .signedIn(developer)
		initialState.isActive = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = TestClock()
			$0[HomerClient.self].processes = { _, query in
				guard !query.statuses.isEmpty else {
					return HomerProcessPage(processes: [], total: 0)
				}
				queries.withValue { $0.append(query) }
				// Two pages: the first answers two of three.
				return query.offset == 0
					? HomerProcessPage(processes: [mine, theirs], total: 3)
					: HomerProcessPage(processes: [mineToo], total: 3)
			}
			$0[HomerClient.self].killProcess = { _, id in killed.withValue { _ = $0.insert(id) } }
		}

		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.send(.killAllTapped(.workingAndCreated)) {
			$0.killingAll = .workingAndCreated
		}
		await store.receive(\.killAllListed) {
			$0.killingAll = nil
		}
		#expect(queries.value.map(\.offset) == [0, 2])
		#expect(queries.value.allSatisfy { $0.statuses == [.working, .created] && $0.oldestFirst })
		#expect(store.state.alert?.title == TextState("Kill 2 working and created runs?"))
		#expect(killed.value.isEmpty)

		await store.send(.alert(.presented(.killAllConfirmed(.workingAndCreated, processIds: [1, 3])))) {
			$0.alert = nil
			$0.killingAll = .workingAndCreated
			$0.processActionsInFlight = [1, 3]
		}
		await store.receive(\.killAllFinished) {
			$0.killingAll = nil
			$0.processActionsInFlight = []
		}
		await store.receive(\.processesLoaded)

		#expect(killed.value == [1, 3])
		#expect(store.state.alert == nil)
		await store.skipInFlightEffects()
	}

	@Test("Kill All with nothing of the user's to kill says so")
	func killAllNothingToKill() async {
		let developer = HomerUser(username: "dev")
		let theirs = HomerProcess(id: 2, status: .working, agentName: "factory", owner: "session:other")
		var initialState = signedInState()
		initialState.session = .signedIn(developer)
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [theirs], total: 1) }
		}

		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.send(.killAllTapped(.working))
		await store.receive(\.killAllListed)

		#expect(store.state.alert?.title == TextState("No Runs to Kill"))
		#expect(store.state.alert?.message == TextState("There are no working runs you may kill. 1 more is not yours to kill."))
	}

	@Test("a Kill All whose kills fail says which runs, and why")
	func killAllFails() async {
		let runs = (1 ... 3).map { HomerProcess(id: $0, status: .created, agentName: "factory") }
		let store = TestStore(initialState: signedInState()) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: runs, total: 3) }
			$0[HomerClient.self].killProcess = { _, id in
				if id == 2 {
					throw HomerAPIError.forbidden
				}
			}
		}

		store.exhaustivity = .off(showSkippedAssertions: false)
		await store.send(.killAllTapped(.created))
		await store.receive(\.killAllListed)
		await store.send(.alert(.presented(.killAllConfirmed(.created, processIds: [1, 2, 3]))))
		await store.receive(\.killAllFinished)

		#expect(store.state.killingAll == nil)
		#expect(store.state.processActionsInFlight.isEmpty)
		#expect(store.state.alert?.title == TextState("Could Not Kill 1 of 3 Runs"))
		#expect(store.state.alert?.message == TextState("#2: \(HomerAPIError.forbidden.localizedDescription)"))
	}

	@Test("coming on screen counts the pending continuations for the page picker")
	func pendingContinuationCountOnActivation() async {
		let store = TestStore(initialState: signedInState()) {
			HomerInstanceReducer()
		} withDependencies: {
			// An admin's server state; not what this test is about.
			$0[HomerServerStatusClient.self].status = { _ in throw HomerAPIError.forbidden }
			$0.continuousClock = TestClock()
			$0[HomerClient.self].processes = { _, _ in HomerProcessPage(processes: [], total: 0) }
			$0[HomerClient.self].agentNames = { _ in [] }
			$0[HomerClient.self].openQuestions = { _ in HomerQuestionPage(questions: []) }
			$0[HomerClient.self].health = { _ in HomerHealth(runners: []) }
			$0[HomerClient.self].version = { _ in "1.32.0" }
			$0[HomerContinuationsClient.self].pendingCount = { baseURL in
				#expect(baseURL == Self.baseURL)
				return 3
			}
		}
		// The processes, questions and agent names load too; this test is about the count.
		store.exhaustivity = .off(showSkippedAssertions: false)

		await store.send(.activated)
		await store.receive(\.pendingContinuationCountLoaded) {
			$0.pendingContinuations = 3
		}
		#expect(store.state.pendingContinuationCount == 3)
		await store.skipInFlightEffects()
	}

	@Test("the pending continuations count polls while on screen, is re-read after a cancel, and keeps its last value on a failure")
	func pendingContinuationCountPolling() async {
		let clock = TestClock()
		let answers = LockIsolated<[Int?]>([2, nil, 1])
		var initialState = signedInState()
		initialState.isActive = true
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0.continuousClock = clock
			$0[HomerContinuationsClient.self].pendingCount = { _ in
				let answer = answers.withValue { $0.removeFirst() }
				guard let answer else {
					throw HomerAPIError.unreachable("offline")
				}
				return answer
			}
		}

		await store.send(.continuations(.delegate(.continuationsChanged)))
		await store.receive(\.pendingContinuationCountLoaded) {
			$0.pendingContinuations = 2
		}
		// The failed poll sends nothing; the count stays.
		await clock.advance(by: HomerContinuationsReducer.pollInterval)
		await clock.advance(by: HomerContinuationsReducer.pollInterval)
		await store.receive(\.pendingContinuationCountLoaded) {
			$0.pendingContinuations = 1
		}

		await store.send(.deactivated) {
			$0.isActive = false
		}
		await clock.advance(by: HomerContinuationsReducer.pollInterval * 3)
		// Off screen, a cancel elsewhere does not start it again.
		await store.send(.continuations(.delegate(.continuationsChanged)))
	}

	@Test("signing out drops the count, and one arriving afterwards is ignored")
	func pendingContinuationCountSignedOut() async {
		var initialState = signedInState()
		initialState.pendingContinuations = 4
		let store = TestStore(initialState: initialState) {
			HomerInstanceReducer()
		} withDependencies: {
			$0[HomerClient.self].logout = { _ in }
		}

		await store.send(.signOutTapped) {
			$0.session = .signedOut
			$0.pendingContinuations = nil
		}
		await store.send(.pendingContinuationCountLoaded(5))
		#expect(store.state.pendingContinuationCount == 0)
	}
}
