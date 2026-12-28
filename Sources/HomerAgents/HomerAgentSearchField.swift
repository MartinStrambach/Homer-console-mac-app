import SwiftUI

/// The search box of the Agents and Schedules pages: ⌘F focuses it, Esc or its ✕ clears it.
struct HomerAgentSearchField: View {
	let prompt: String
	@Binding
	var text: String
	let help: String

	@FocusState
	private var isFocused: Bool

	var body: some View {
		HStack(spacing: 6) {
			Image(systemName: "magnifyingglass")
				.foregroundStyle(.secondary)
			TextField(prompt, text: $text)
				.textFieldStyle(.plain)
				.focused($isFocused)
				.onExitCommand { text = "" }
			if !text.isEmpty {
				Button {
					text = ""
				} label: {
					Image(systemName: "xmark.circle.fill")
						.foregroundStyle(.secondary)
				}
				.buttonStyle(.plain)
				.help("Clear the search")
			}
		}
		.padding(.horizontal, 10)
		.padding(.vertical, 6)
		.background(.fill.tertiary, in: Capsule())
		.frame(maxWidth: 360)
		.help(help)
		.background {
			// Only while the page's cards are on screen: an agent's page and the editor have their
			// own ⌘F.
			Button("") { isFocused = true }
				.keyboardShortcut("f", modifiers: .command)
				.hidden()
		}
	}
}
