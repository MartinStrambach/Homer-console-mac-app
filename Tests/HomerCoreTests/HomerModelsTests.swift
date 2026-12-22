import Foundation
@testable import HomerCore
import Testing

@Suite("Homer API models")
struct HomerModelsTests {
	/// Trimmed from a real `/api/v1/status/all` answer, with fields the app does not read left in
	/// to show they are ignored.
	private let processPageJSON = """
		{
		  "processes": [
		    {
		      "id": 12345,
		      "status": "WORKING",
		      "agentName": "factory",
		      "group": "platform",
		      "owner": "admin",
		      "history": [
		        { "timestamp": 1700000000, "status": "CREATED" },
		        { "timestamp": 1700000100, "status": "WORKING" }
		      ],
		      "executions": [
		        { "label": "checkout", "start": 1700000050, "end": 1700000090, "resultCode": 0,
		          "stdOut": null, "stdErr": null, "errMsg": null, "kind": "cmd" }
		      ],
		      "currentCommand": "develop",
		      "currentCommandStart": 1700000095,
		      "purgeAt": null,
		      "runner": { "alias": null, "type": "kubernetes", "podPhase": "RUNNING" },
		      "openQuestions": 1,
		      "costUsd": 0.4211,
		      "costSource": "cli",
		      "parentProcessId": null,
		      "rootProcessId": null,
		      "tags": ["ticket:MOB-1234"]
		    },
		    {
		      "id": 12344,
		      "status": "PAUSED_BY_A_NEWER_SERVER",
		      "agentName": "factory-notify",
		      "failureReason": "Skipped: run #12340 holds the lock",
		      "history": [],
		      "executions": [],
		      "currentCommand": null,
		      "currentCommandStart": null,
		      "purgeAt": 1700009999
		    }
		  ],
		  "total": 150,
		  "offset": 0,
		  "limit": 50
		}
		"""

	@Test("a process page decodes, unknown fields and statuses included")
	func decodesProcessPage() throws {
		let page = try JSONDecoder().decode(HomerProcessPage.self, from: Data(processPageJSON.utf8))

		#expect(page.total == 150)
		#expect(page.processes.map(\.id) == [12345, 12344])
		let first = try #require(page.processes.first)
		#expect(first.status == .working)
		#expect(first.openQuestions == 1)
		#expect(first.tags == ["ticket:MOB-1234"])
		#expect(first.group == "platform")
		#expect(page.processes.last?.status == .unknown)
		#expect(page.processes.last?.group == nil)
		#expect(first.failureReason == nil)
		#expect(page.processes.last?.failureReason == "Skipped: run #12340 holds the lock")
	}

	@Test("a working process reports its running command")
	func runningCommand() {
		let process = HomerProcess(id: 1, status: .working, agentName: "a", currentCommand: "build")

		#expect(process.lastCommand?.outcome == .running)
		#expect(process.lastCommand?.label == "build")
	}

	@Test("a finished process reports its last execution's outcome")
	func lastExecution() {
		var process = HomerProcess(
			id: 1,
			status: .failed,
			agentName: "a",
			executions: [.init(label: "build", resultCode: 0), .init(label: "test", resultCode: 2)]
		)
		#expect(process.lastCommand?.outcome == .failed)
		#expect(process.lastCommand?.label == "test")

		process.executions = []
		#expect(process.lastCommand == nil)
	}

	@Test("commands skipped by their when: are passed over")
	func skippedExecutions() {
		var process = HomerProcess(
			id: 1,
			status: .finished,
			agentName: "a",
			executions: [
				.init(label: "build", resultCode: 0),
				.init(label: "notify", resultCode: 0, skipped: true),
				.init(label: "cleanup", resultCode: 0, skipped: true),
			]
		)
		#expect(process.lastCommand?.outcome == .succeeded)
		#expect(process.lastCommand?.label == "build")

		process.executions = [.init(label: "notify", resultCode: 0, skipped: true)]
		#expect(process.lastCommand == nil)
	}

	@Test("a dot per command that ran, then the running one; skipped commands get none")
	func commandDots() {
		var process = HomerProcess(
			id: 1,
			status: .working,
			agentName: "a",
			executions: [
				.init(label: "build", resultCode: 0),
				.init(label: "notify", resultCode: 0, skipped: true),
				.init(label: "test", resultCode: 1),
			],
			currentCommand: "deploy"
		)
		#expect(process.commandDots == [
			.init(label: "build", outcome: .succeeded),
			.init(label: "test", outcome: .failed),
			.init(label: "deploy", outcome: .running),
		])

		// The running command is a working run's only.
		process.status = .killed
		#expect(process.commandDots.map(\.label) == ["build", "test"])
		#expect(process.lastCommand?.label == "test")
	}

	@Test("a command's square knows how long it took, unless its times are missing or reversed")
	func commandDotDurations() {
		let process = HomerProcess(
			id: 1,
			status: .finished,
			agentName: "a",
			executions: [
				.init(label: "build", resultCode: 0, start: 100, end: 225),
				.init(label: "test", resultCode: 0, start: 300, end: 200),
				.init(label: "deploy", resultCode: 0, start: 300),
			]
		)
		#expect(process.commandDots.map(\.duration) == [125, nil, nil])
	}

	@Test("a graceful stop, a pod's end and the commands' indexes decode; an older server sends none")
	func decodesStopAndTermination() throws {
		let json = """
			{
			  "id": 9, "status": "FAILED", "agentName": "deploy",
			  "executions": [
			    { "label": "build", "resultCode": 137, "stoppedBy": "step_timeout", "onStop": false, "commandIndex": 0 },
			    { "label": "report", "resultCode": 0, "stoppedBy": null, "onStop": true, "commandIndex": 4 }
			  ],
			  "currentCommandIndex": 5,
			  "runner": {
			    "alias": null, "type": "kubernetes",
			    "termination": {
			      "reason": "ExecChannelLost", "message": "The channel closed", "launched": false,
			      "execLoss": {
			        "kind": "failure_status_no_exit", "closeCode": 1006, "closeReason": "",
			        "status": { "status": "Failure", "reason": "InternalError", "message": "", "causes": [] }
			      }
			    }
			  },
			  "stop": { "reason": "step_timeout", "stepIndex": 0, "stepLabel": "build", "at": 1700000000, "stopSteps": "finished" }
			}
			"""
		let process = try JSONDecoder().decode(HomerProcess.self, from: Data(json.utf8))

		#expect(process.stop == .init(
			reason: .stepTimeout,
			stepIndex: 0,
			stepLabel: "build",
			at: 1_700_000_000,
			stopSteps: .finished
		))
		#expect(process.executions.map(\.stoppedBy) == [.stepTimeout, nil])
		#expect(process.executions.map(\.onStop) == [false, true])
		let termination = try #require(process.runner?.termination)
		#expect(termination.title == "Lost the connection to the pod")
		#expect(termination.launchedSentence == "The command had not started.")
		#expect(termination.execLossDetail == "Close code 1006 · InternalError")

		let older = try JSONDecoder().decode(
			HomerProcess.self,
			from: Data(#"{ "id": 1, "status": "FAILED", "agentName": "a", "executions": [{ "label": "x", "resultCode": 1 }] }"#.utf8)
		)
		#expect(older.stop == nil)
		#expect(older.endReason == nil)
	}

	@Test("a newer server's stop reason does not break the run")
	func decodesUnknownStop() throws {
		let json = #"{ "reason": "asked", "stepIndex": 1, "stepLabel": "build", "at": 1, "stopSteps": "partly" }"#
		let stop = try JSONDecoder().decode(HomerProcess.Stop.self, from: Data(json.utf8))
		#expect(stop.reason == .unknown)
		#expect(stop.stopSteps == .unknown)
		#expect(stop.stopStepsSentence == nil)
	}

	@Test("the streams' command index is the server's, else the row's position")
	func commandIndex() {
		var process = HomerProcess(
			id: 1,
			status: .working,
			agentName: "a",
			executions: [
				.init(label: "build", resultCode: 1, commandIndex: 0),
				.init(label: "report", resultCode: 0, onStop: true, commandIndex: 4),
			],
			currentCommand: "notify",
			currentCommandIndex: 5
		)
		#expect((0 ... 2).map(process.commandIndex(at:)) == [0, 4, 5])

		process.executions[1].commandIndex = nil
		process.currentCommandIndex = nil
		#expect((0 ... 2).map(process.commandIndex(at:)) == [0, 1, 2])
	}

	@Test("a row says why a run failed: before it started, stopped, or its pod's end — a finished one nothing")
	func endReason() {
		var process = HomerProcess(
			id: 1,
			status: .failed,
			agentName: "a",
			runner: .init(termination: .init(reason: "OOMKilled"))
		)
		#expect(process.endReason == "Out of memory")
		process.stop = .init(reason: .runDeadline, stepIndex: 1, stepLabel: "build", at: 1, stopSteps: .none)
		#expect(process.endReason == "Stopped: run time limit")
		process.failureReason = "The queue is full"
		#expect(process.endReason == "The queue is full")

		process.failureReason = nil
		process.status = .finished
		#expect(process.endReason == nil)
	}

	@Test("a run's duration runs to now while it is active, else to its last status change")
	func duration() {
		let now = Date(timeIntervalSince1970: 1_000_500)
		var process = HomerProcess(
			id: 1,
			status: .working,
			agentName: "a",
			history: [.init(timestamp: 1_000_000, status: .created), .init(timestamp: 1_000_100, status: .working)]
		)
		#expect(process.duration(now: now) == 500)

		process.status = .finished
		process.history.append(.init(timestamp: 1_000_300, status: .finished))
		#expect(process.duration(now: now) == 300)

		process.history = []
		#expect(process.duration(now: now) == nil)

		// A clock behind the server's says nothing rather than a negative time.
		process = HomerProcess(id: 1, status: .created, agentName: "a", history: [.init(timestamp: 1_000_600, status: .created)])
		#expect(process.duration(now: now) == nil)
	}

	@Test("health decodes maintenance mode, unknown to a server that predates it")
	func decodesHealth() throws {
		let json = """
		{"status":"ok","runners":[{"alias":"local","type":"local"}],"sweep":null,"maintenance":true}
		"""
		let health = try JSONDecoder().decode(HomerHealth.self, from: Data(json.utf8))
		#expect(health.maintenance == true)
		#expect(health.runners == [HomerHealth.Runner(alias: "local", type: "local")])

		let older = try JSONDecoder().decode(HomerHealth.self, from: Data(#"{"status":"ok","runners":[]}"#.utf8))
		#expect(older.maintenance == nil)
		#expect(older.sweep == nil)
	}

	@Test("questions decode with their options and dispatch")
	func decodesQuestions() throws {
		let json = """
			{ "questions": [
			  { "id": "q-1", "processId": 7, "agentName": "factory", "text": "Ship **MOB-1**?",
			    "options": ["Yes", "No"], "status": "OPEN", "answer": null,
			    "createdAt": 1700000000, "answeredAt": null,
			    "dispatch": { "id": 3, "agentName": "factory-developer", "status": "PENDING" } }
			] }
			"""

		let page = try JSONDecoder().decode(HomerQuestionPage.self, from: Data(json.utf8))
		let questions = page.questions

		// A server before Homer 1.34 sends every question and no total.
		#expect(page.total == 1)
		#expect(questions == [
			HomerQuestion(
				id: "q-1",
				processId: 7,
				agentName: "factory",
				text: "Ship **MOB-1**?",
				options: ["Yes", "No"],
				createdAt: 1_700_000_000,
				dispatch: .init(id: 3, agentName: "factory-developer", status: "PENDING")
			),
		])
	}

	@Test("an answered question decodes its answer and what its dispatch started or why it failed")
	func decodesAnsweredQuestions() throws {
		let json = """
			{ "questions": [
			  { "id": "q-1", "processId": 7, "agentName": "factory", "text": "Ship?", "options": [],
			    "status": "ANSWERED", "answer": "Yes", "createdAt": 1700000000, "answeredAt": 1700000060,
			    "dispatch": { "id": 3, "agentName": "factory-developer", "status": "DISPATCHED",
			                  "dispatchedProcessId": 99, "error": null } },
			  { "id": "q-2", "processId": 7, "agentName": "factory", "text": "Deploy?", "options": [],
			    "status": "ANSWERED", "answer": "No", "createdAt": 1700000000, "answeredAt": 1700000090,
			    "dispatch": { "id": 4, "agentName": "deployer", "status": "FAILED", "error": "Cost cap reached" } }
			] }
			"""

		let questions = try JSONDecoder().decode(HomerQuestionPage.self, from: Data(json.utf8)).questions

		#expect(questions.map(\.status) == [.answered, .answered])
		#expect(questions.map(\.answeredAt) == [1_700_000_060, 1_700_000_090])
		#expect(questions.map(\.dispatch?.startedProcessId) == [99, nil])
		#expect(questions.map(\.dispatch?.hasFailed) == [false, true])
		#expect(questions[1].dispatch?.error == "Cost cap reached")
	}

	@Test("since Homer 1.34 the questions are a page whose total counts past it")
	func decodesQuestionPage() throws {
		let json = """
			{ "questions": [
			  { "id": "q-1", "processId": 7, "agentName": "factory", "text": "Ship?", "options": [],
			    "status": "OPEN", "createdAt": 1700000000 }
			], "total": 140, "offset": 0, "limit": 100 }
			"""

		let page = try JSONDecoder().decode(HomerQuestionPage.self, from: Data(json.utf8))

		#expect(page.questions.map(\.id) == ["q-1"])
		#expect(page.total == 140)
	}

	@Test("the run that blocked a run is read from the reason's suffix, or from its own field")
	func blockingRun() throws {
		let json = """
			{ "id": 9, "status": "FAILED", "agentName": "deploy", "history": [], "executions": [],
			  "failureReason": "Skipped: another run held the workspace lock (run #4596)" }
			"""
		let process = try JSONDecoder().decode(HomerProcess.self, from: Data(json.utf8))

		#expect(process.blockingRunId == 4596)
		#expect(process.failureReasonSentence == "Skipped: another run held the workspace lock")

		// Withheld from someone who may not open that run: the sentence alone.
		let hidden = HomerProcess(id: 9, status: .failed, agentName: "deploy", failureReason: "Skipped: another run held the workspace lock")
		#expect(hidden.blockingRunId == nil)
		#expect(hidden.failureReasonSentence == "Skipped: another run held the workspace lock")

		// A run number elsewhere in the sentence is not the suffix.
		let inside = HomerProcess(id: 9, status: .failed, agentName: "deploy", failureReason: "Claim timed out (run #3 waited) after 300 s")
		#expect(inside.blockingRunId == nil)

		let field = HomerProcess(id: 9, status: .failed, agentName: "deploy", failureReason: "Skipped", failureReasonRunId: 12)
		#expect(field.blockingRunId == 12)
		#expect(HomerProcess(id: 9, status: .failed, agentName: "deploy").failureReasonSentence == nil)
	}

	@Test("retained artifacts and truncated output decode when the server sends them, and are absent otherwise")
	func retentionAndTruncation() throws {
		let json = """
			{ "id": 9, "status": "FINISHED", "agentName": "deploy", "history": [],
			  "retainArtifacts": ["reports/**", "*.json"], "retainedTruncated": true,
			  "executions": [
			    { "label": "build", "start": 1, "end": 2, "resultCode": 137, "outputTruncated": true },
			    { "label": "test", "start": 2, "end": 3, "resultCode": 0 }
			  ] }
			"""
		let process = try JSONDecoder().decode(HomerProcess.self, from: Data(json.utf8))

		#expect(process.retainArtifacts == ["reports/**", "*.json"])
		#expect(process.retainedTruncated == true)
		#expect(process.executions.map(\.outputTruncated) == [true, nil])
	}
}
