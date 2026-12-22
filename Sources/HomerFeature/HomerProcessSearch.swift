import Foundation
import HomerCore

/// The process list's search box. `/status/all` has no text search, so it narrows the loaded
/// rows, as hiding scheduled runs does: every word must be in one of what a row shows — its ID,
/// agent, group, tags, last command, failure reason — or its owner (`session:<user>`,
/// `system:cron`). A word `#123` means run 123 itself rather than any field containing 123.
nonisolated struct HomerProcessSearch: Equatable, Sendable {
	let terms: [String]

	init(_ text: String) {
		terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
	}

	var isEmpty: Bool {
		terms.isEmpty
	}

	func matches(_ process: HomerProcess) -> Bool {
		guard !terms.isEmpty else {
			return true
		}
		let fields = [
			String(process.id),
			process.agentName,
			process.group,
			process.owner,
			process.lastCommand?.label,
			process.failureReason,
		]
		.compactMap(\.self) + (process.tags ?? [])
		return terms.allSatisfy { term in
			if term.hasPrefix("#"), let id = Int(term.dropFirst()) {
				return process.id == id
			}
			return fields.contains { $0.localizedStandardContains(term) }
		}
	}
}
