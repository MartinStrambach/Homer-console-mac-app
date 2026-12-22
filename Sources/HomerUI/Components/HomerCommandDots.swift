import HomerCore
import SwiftUI

/// One small square per command, colored by how it went — the newest last
/// (`workflow-dots.ts`): a workflow's sub runs and, since Homer 1.39, a run's row on the process
/// list. `states` are the console's names: `ok`, `failed`, `running`, anything else muted.
package struct HomerCommandDots: View {
	let states: [String]
	let labels: [String]?
	/// How long each command took, in seconds, for its tooltip (Homer 1.40).
	private var durations: [TimeInterval?] = []

	/// Beyond this the oldest are dropped: the newest and the running ones say the most.
	private static let limit = 40

	package init(states: [String], labels: [String]? = nil) {
		self.states = states
		self.labels = labels
	}

	/// A run's commands as the process list's row shows them (`commandDots`).
	package init(_ dots: [HomerProcess.CommandDot]) {
		self.init(states: dots.map(\.state), labels: dots.map(\.label))
		durations = dots.map(\.duration)
	}

	package var body: some View {
		let shown = Array(states.enumerated().suffix(Self.limit))
		HStack(spacing: 2) {
			ForEach(shown, id: \.offset) { index, state in
				RoundedRectangle(cornerRadius: 1.5)
					.fill(Self.color(state))
					.frame(width: 7, height: 7)
					.opacity(state == "running" ? 0.6 : 1)
					.help(tooltip(index: index, state: state))
			}
		}
	}

	/// `build: ok (2m 5s)`, or as much of it as is known.
	private func tooltip(index: Int, state: String) -> String {
		let name = labels.map { "\($0[index]): \(state)" } ?? state
		guard durations.indices.contains(index), let duration = durations[index] else {
			return name
		}
		return "\(name) (\(HomerFormat.duration(from: 0, to: duration)))"
	}

	package static func color(_ state: String) -> Color {
		switch state {
		case "ok":
			.green
		case "failed":
			.red
		case "running":
			.blue
		default:
			.gray
		}
	}
}

private extension HomerProcess.CommandDot {
	/// The console's name for the dot's state.
	var state: String {
		switch outcome {
		case .succeeded:
			"ok"
		case .failed:
			"failed"
		case .running:
			"running"
		}
	}
}
