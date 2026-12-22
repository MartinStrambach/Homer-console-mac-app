import ComposableArchitecture
import Foundation
import HomerCore

/// The agent calls of the Agents and Schedules pages, addressed by the instance's base URL.
/// Errors are `HomerAPIError`s.
@DependencyClient
public struct HomerAgentsClient: Sendable {
	/// The agents the user holds any grant on, in the server's order.
	public var agents: @Sendable (_ baseURL: String) async throws -> [HomerAgent]
	/// Re-reads every agent definition from disk. Admins only.
	public var reload: @Sendable (_ baseURL: String) async throws -> HomerAgentReloadResult
	/// What the last scan of the definitions could not load; nil from a server before Homer 1.44.
	/// Admins only: anyone else gets the same nil.
	public var loadErrors: @Sendable (_ baseURL: String) async throws -> HomerAgentLoadErrors?
	/// Starts a run and returns its process id.
	public var run: @Sendable (_ baseURL: String, _ agentName: String, _ request: HomerAgentRunRequest) async throws -> Int
	/// Starts the agent now as its cron would. Admins only. Returns before the run exists, and
	/// a fire the scheduler refuses starts nothing without failing.
	public var fireCron: @Sendable (_ baseURL: String, _ agentName: String) async throws -> Void
	/// Creates an agent directory with a minimal definition and returns the agent's name. Needs
	/// an `edit` grant on the name.
	public var create: @Sendable (_ baseURL: String, _ name: String) async throws -> String
	/// The workflow graph of each of the agent's LangGraph commands; empty when it has none.
	public var workflowGraphs: @Sendable (_ baseURL: String, _ agentName: String) async throws -> [HomerAgentWorkflowGraph]
}

extension HomerAgentsClient: DependencyKey {
	public static let liveValue = HomerAgentsClient(
		agents: { try await HomerAPI.agents(baseURL: $0) },
		reload: { try await HomerAPI.reloadAgents(baseURL: $0) },
		loadErrors: { try await HomerAPI.agentLoadErrors(baseURL: $0) },
		run: { try await HomerAPI.runAgent(baseURL: $0, name: $1, request: $2) },
		fireCron: { try await HomerAPI.fireAgentCron(baseURL: $0, name: $1) },
		create: { try await HomerAPI.createAgent(baseURL: $0, name: $1) },
		workflowGraphs: { try await HomerAPI.agentWorkflowGraphs(baseURL: $0, name: $1) }
	)
}

extension HomerAgentsClient: TestDependencyKey {
	public static let testValue = HomerAgentsClient()
}

extension HomerAPI {
	static func agents(baseURL: String) async throws -> [HomerAgent] {
		try await decode(HomerAgentListResponse.self, from: send("GET", "/api/v1/agents", baseURL: baseURL)).agents
	}

	static func reloadAgents(baseURL: String) async throws -> HomerAgentReloadResult {
		try await decode(HomerAgentReloadResult.self, from: send("POST", "/api/v1/agents/reload", baseURL: baseURL))
	}

	static func agentLoadErrors(baseURL: String) async throws -> HomerAgentLoadErrors? {
		do {
			return try await decode(HomerAgentLoadErrors.self, from: send("GET", "/api/v1/agents/load-errors", baseURL: baseURL))
		}
		catch HomerAPIError.server(status: 404, _) {
			return nil
		}
	}

	/// The inputs may include request headers, and the run's refusals (409 another run still
	/// active, 429 a cost cap, cooldown or parallel-run limit) are told in the server's words.
	static func runAgent(baseURL: String, name: String, request: HomerAgentRunRequest) async throws -> Int {
		let data = try await send(
			"POST",
			HomerAgentRunRequest.path(agentName: name),
			baseURL: baseURL,
			percentEncodedQueryItems: request.percentEncodedQueryItems,
			headers: request.headers.map { (name: $0.name, value: $0.value) },
			body: request.bodyJSON,
			refusalsInServerWords: true
		)
		return try decode(HomerAgentRunResponse.self, from: data).processId
	}

	/// `POST /api/v1/agents/{name}/cron-run` (Homer 1.31, ADR-0080): source `cron`, owner
	/// `system:cron`, no inputs, the cron tick's own preflights. Answers 204 with no body even
	/// when the cost cap or the cooldown starts nothing — that is only logged, as on a tick; a
	/// lock, parallel-run or queued-runs refusal starts a run that ends FAILED (as the console
	/// says since Homer 1.34) — and 404 to a non-admin as for an unknown agent. The run's id
	/// shows up later as the agent's `cron.lastRunProcessId`.
	static func fireAgentCron(baseURL: String, name: String) async throws {
		_ = try await send(
			"POST",
			"/api/v1/agents/" + HomerAgent.encodeURIComponent(name) + "/cron-run",
			baseURL: baseURL,
			refusalsInServerWords: true
		)
	}

	/// `POST /api/v1/agents {name}` (`createAgent`): 201 with the name; a name the server
	/// refuses is a 400 and one already taken a 409, both told in the server's words.
	static func createAgent(baseURL: String, name: String) async throws -> String {
		let data = try await send(
			"POST",
			"/api/v1/agents",
			baseURL: baseURL,
			body: JSONEncoder().encode(["name": name]),
			refusalsInServerWords: true
		)
		return try decode(HomerCreatedAgent.self, from: data).name
	}

	/// `GET /api/v1/agents/{name}/langgraph`: the server runs `homer_langgraph inspect` over the
	/// agent's LangGraph commands on every call, so it is asked only when the graph is opened.
	static func agentWorkflowGraphs(baseURL: String, name: String) async throws -> [HomerAgentWorkflowGraph] {
		let path = "/api/v1/agents/" + HomerAgent.encodeURIComponent(name) + "/langgraph"
		return try await decode([HomerAgentWorkflowGraph].self, from: send("GET", path, baseURL: baseURL))
	}
}

nonisolated struct HomerCreatedAgent: Decodable {
	var name: String
}
