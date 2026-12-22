import ComposableArchitecture
import HomerAgents
import HomerContinuations
import HomerCore
import HomerCosts
import HomerProcessDetail
import HomerRunners
import HomerSignIn
import HomerUI
import SwiftUI

/// The Homer console. `leading` heads it, before the page picker — the host's section switcher
/// in Bridge Commander, the console's title in the standalone app; the instance menu at the
/// other end switches between the instances (⌘1…⌘9 too), each of which stays signed in.
///
/// The host sends the store `start` once at launch (open questions are polled from then on, so
/// a badge can show them before the console is ever on screen) and sets the text size with
/// `homerUIFontScale(_:)`.
public struct HomerConsoleView<Leading: View>: View {
	@Bindable
	private var store: StoreOf<HomerConsoleReducer>
	private let leading: Leading

	public init(store: StoreOf<HomerConsoleReducer>, @ViewBuilder leading: () -> Leading) {
		self.store = store
		self.leading = leading()
	}

	public var body: some View {
		VStack(spacing: 0) {
			headerView
			Divider()
			content
		}
		.onAppear { store.send(.appeared) }
		.onDisappear { store.send(.disappeared) }
	}

	private var selectedInstanceStore: StoreOf<HomerInstanceReducer>? {
		let id = store.selectedInstanceID
		return store.scope(\.instances[id: id], action: \.instances[id: id])
	}

	/// The selected instance's lists, as opposed to a sign-in form or a progress spinner.
	private var showsConsole: Bool {
		store.addInstance == nil && store.selectedInstance?.user != nil
	}

	@ViewBuilder
	private var content: some View {
		if let addInstanceStore = store.scope(\.addInstance, action: \.addInstance) {
			HomerLoginView(store: addInstanceStore)
		}
		else if let instanceStore = selectedInstanceStore {
			HomerInstanceView(store: instanceStore, tab: store.tab)
				// A fresh view per instance: the table's selection and the form's focus are its own.
				.id(store.selectedInstanceID)
		}
	}

	// MARK: - Header

	private var headerView: some View {
		HStack(spacing: 12) {
			leading

			// The widest layout that fits: first the instance menu drops its name, then the
			// page picker turns from segments into a pop-up — otherwise a narrow window cuts
			// the header off at its trailing edge.
			ViewThatFits(in: .horizontal) {
				headerControls(pagePicker: .segmented, namesInstance: true)
				headerControls(pagePicker: .segmented, namesInstance: false)
				headerControls(pagePicker: .popUp, namesInstance: false)
			}
		}
		// The height its 30 pt buttons give it, signed out too (there are none then), so the
		// leading view does not move — in Bridge Commander that also matches the repository
		// header's, so the section switcher stays put when the section changes.
		.frame(minHeight: 30)
		.padding()
		.windowTitleBarArea()
		.background { instanceShortcuts }
	}

	private enum PagePickerStyle {
		case segmented
		case popUp
	}

	/// The page picker and the controls at the trailing end, in one of the header's layouts.
	private func headerControls(pagePicker: PagePickerStyle, namesInstance: Bool) -> some View {
		HStack(spacing: 12) {
			if showsConsole {
				switch pagePicker {
				case .segmented:
					pagePickerView
						.pickerStyle(.segmented)
						.fixedSize()
						.overlay { openQuestionsDot }
				case .popUp:
					pagePickerView
						.pickerStyle(.menu)
						.fixedSize()
						.overlay(alignment: .topTrailing) { popUpOpenQuestionsDot }
				}
			}

			Spacer(minLength: 0)

			// One container, so the glass pieces sample each other and blend where they meet.
			GlassEffectContainer(spacing: 8) {
				HStack(spacing: 8) {
					if !store.instances.isEmpty {
						instanceMenu(showsName: namesInstance)
					}

					if showsConsole, let instance = store.selectedInstance, let user = instance.user {
						HeaderButton(
							icon: "arrow.clockwise",
							tooltip: "Refresh (⌘R)",
							action: { store.send(.refreshTapped) }
						)
						// A host with a ⌘R of its own disables it while the console is shown (Bridge
						// Commander's `RootRepositoryView` does), so this one has the key to itself.
						.keyboardShortcut("r", modifiers: .command)

						HeaderButton(
							icon: "safari",
							tooltip: "Open this page of the web console",
							action: openCurrentPageInWebConsole
						)

						accountMenu(user: user, instance: instance)
					}
				}
			}
			// The instance menu's badge is drawn over the container, not as the menu's overlay:
			// inside it, the container's glass draws over the badge.
			.overlayPreferenceValue(InstanceMenuBoundsKey.self) { anchor in
				GeometryReader { proxy in
					if let anchor {
						let bounds = proxy[anchor]
						OtherInstancesQuestionBadge(count: store.otherInstancesOpenQuestionCount)
							.position(x: bounds.maxX - 3, y: bounds.minY + 3)
							.allowsHitTesting(false)
					}
				}
			}
		}
	}

	private var pagePickerView: some View {
		Picker("Homer page", selection: $store.tab) {
			ForEach(availableTabs, id: \.self) { tab in
				Text(title(of: tab)).tag(tab)
			}
		}
		.labelsHidden()
	}

	/// The pages the signed-in user may see: the admin-only ones only for an admin, as in the
	/// console's sidebar. The page on screen stays listed, so the picker never loses its
	/// selection — the page itself says it is not available.
	private var availableTabs: [HomerConsoleReducer.Tab] {
		let isAdmin = store.selectedInstance?.user?.isAdmin == true
		return HomerConsoleReducer.Tab.allCases.filter { !$0.isAdminOnly || isAdmin || $0 == store.tab }
	}

	/// The questions and pending continuations count themselves, as the console's sidebar
	/// badges do.
	private func title(of tab: HomerConsoleReducer.Tab) -> String {
		let count = switch tab {
		case .questions:
			store.selectedInstance?.openQuestionCount ?? 0
		case .continuations:
			store.selectedInstance?.pendingContinuationCount ?? 0
		default:
			0
		}
		return count > 0 ? "\(tab.title) (\(count))" : tab.title
	}

	/// An orange dot on the Questions segment's corner while the instance has open questions.
	/// A segmented picker cannot color one segment (its `NSSegmentedControl` keeps only a plain
	/// label), so the dot is drawn over it — placed by the control's own layout, which gives
	/// every segment an equal share of its width (`fillEqually`).
	@ViewBuilder
	private var openQuestionsDot: some View {
		let tabs = availableTabs
		if (store.selectedInstance?.openQuestionCount ?? 0) > 0, let index = tabs.firstIndex(of: .questions) {
			GeometryReader { proxy in
				let segmentWidth = proxy.size.width / CGFloat(tabs.count)
				Circle()
					.fill(.orange)
					.frame(width: 8, height: 8)
					.position(x: segmentWidth * CGFloat(index + 1) - 7, y: 5)
			}
			.allowsHitTesting(false)
		}
	}

	/// The pop-up picker shows only the page on screen, so the dot goes on its corner while
	/// the instance has open questions and another page is shown (the Questions item counts
	/// them in the menu).
	@ViewBuilder
	private var popUpOpenQuestionsDot: some View {
		if (store.selectedInstance?.openQuestionCount ?? 0) > 0, store.tab != .questions {
			Circle()
				.fill(.orange)
				.frame(width: 8, height: 8)
				.offset(x: 2, y: -2)
				.allowsHitTesting(false)
		}
	}

	// MARK: - Instances

	/// Without its name (a narrow window), the menu is the server icon alone; its help still
	/// says what it does, and its items name every instance.
	private func instanceMenu(showsName: Bool) -> some View {
		Menu {
			ForEach(Array(store.instances.enumerated()), id: \.element.id) { index, instance in
				Toggle(isOn: Binding(
					get: { store.addInstance == nil && instance.id == store.selectedInstanceID },
					set: { _ in store.send(.instanceSelected(instance.id)) }
				)) {
					Text(Self.menuTitle(of: instance))
				}
				.keyboardShortcut(Self.shortcutKey(index: index).map { KeyboardShortcut($0, modifiers: .command) })
			}
			Divider()
			Button {
				store.send(.addInstanceTapped)
			} label: {
				Label("Add Instance…", systemImage: "plus")
			}
			if store.addInstance == nil, let instance = store.selectedInstance {
				Button(role: .destructive) {
					store.send(.removeInstanceTapped(instance.id))
				} label: {
					Label(
						"Remove \(HomerEndpoint.displayName(of: instance.baseURL))",
						systemImage: "minus.circle"
					)
				}
			}
		} label: {
			if showsName {
				Label(menuLabel, systemImage: "server.rack")
			}
			else {
				Image(systemName: "server.rack")
					.accessibilityLabel(menuLabel)
			}
		}
		.labelStyle(.titleAndIcon)
		.menuStyle(.borderlessButton)
		.fixedSize()
		.padding(.horizontal, 12)
		.frame(height: 30)
		.glassEffect(.regular.interactive(), in: .capsule)
		.help(instanceMenuHelp)
		.anchorPreference(key: InstanceMenuBoundsKey.self, value: .bounds) { $0 }
	}

	/// The badge passes clicks to the menu under it, so the menu's help speaks for it too.
	private var instanceMenuHelp: String {
		let elsewhere = store.otherInstancesOpenQuestionCount
		let help = "Switch Homer instance (⌘1–⌘9), or add one"
		guard elsewhere > 0 else {
			return help
		}
		return "\(help) — \(elsewhere) open \(elsewhere == 1 ? "question" : "questions") on your other instances"
	}

	private var menuLabel: String {
		guard store.addInstance == nil, let instance = store.selectedInstance else {
			return "New Instance"
		}
		return HomerEndpoint.displayName(of: instance.baseURL)
	}

	/// ⌘1…⌘9, the menu's order. The menu items carry the same shortcuts, but a closed menu does
	/// not answer them reliably; selecting the instance on screen again does nothing, so the
	/// two never fight.
	private var instanceShortcuts: some View {
		ForEach(Array(store.instances.ids.prefix(HomerConsoleReducer.shortcutInstanceLimit).enumerated()), id: \.element) { index, id in
			if let key = Self.shortcutKey(index: index) {
				Button("") { store.send(.instanceSelected(id)) }
					.keyboardShortcut(key, modifiers: .command)
					.hidden()
			}
		}
	}

	private static func shortcutKey(index: Int) -> KeyEquivalent? {
		index < HomerConsoleReducer.shortcutInstanceLimit ? KeyEquivalent(Character(String(index + 1))) : nil
	}

	/// An instance as the menu lists it: its name, who is signed in, and its open questions.
	static func menuTitle(of instance: HomerInstanceReducer.State) -> String {
		let name = HomerEndpoint.displayName(of: instance.baseURL)
		switch instance.session {
		case .checking:
			return "\(name) — connecting…"
		case .signedOut:
			return instance.signIn.sessionExpired ? "\(name) — session expired" : "\(name) — signed out"
		case let .signedIn(user):
			let count = instance.openQuestionCount
			guard count > 0 else {
				return "\(name) — \(user.username)"
			}
			return "\(name) — \(user.username) · \(count) open \(count == 1 ? "question" : "questions")"
		}
	}

	/// Who is signed in, the server's version (the console's corner badge), an admin's server
	/// uptime and maintenance-mode toggle, and Sign Out.
	private func accountMenu(user: HomerUser, instance: HomerInstanceReducer.State) -> some View {
		Menu {
			Text("Signed in as \(user.username)")
			if let version = instance.homerVersion {
				Text("Homer \(version)")
			}
			// An admin's only: `/status` answers no one else.
			if user.isAdmin, let status = instance.serverStatus, let uptime = instance.serverUptime(at: .now) {
				Text("\(HomerServerStatus.uptimeText(uptime)) · started \(HomerFormat.timestamp(status.startTime))")
				if let lastProcessId = status.lastProcessId {
					Text("Newest run #\(lastProcessId)")
				}
			}
			// Only once `/health` has said the server has the mode (Homer 1.36).
			if user.isAdmin, let isOn = instance.maintenance {
				Divider()
				Button {
					store.send(.instances(.element(id: instance.id, action: .maintenanceToggleTapped)))
				} label: {
					Label(
						isOn ? "Turn Off Maintenance Mode…" : "Turn On Maintenance Mode…",
						systemImage: "wrench.and.screwdriver"
					)
				}
				.disabled(instance.isSettingMaintenance)
			}
			Divider()
			Button {
				store.send(.instances(.element(id: instance.id, action: .signOutTapped)))
			} label: {
				Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
			}
		} label: {
			Image(systemName: "person.crop.circle")
				.font(.system(size: 16))
		}
		.labelStyle(.titleAndIcon)
		.menuStyle(.borderlessButton)
		.menuIndicator(.hidden)
		.fixedSize()
		.frame(width: 30, height: 30)
		.glassEffect(.regular.interactive(), in: .circle)
		.help("Signed in as \(user.username)")
	}

	private func openCurrentPageInWebConsole() {
		store.send(.openWebConsoleTapped(path: store.tab.webConsolePath, title: store.tab.title))
	}
}

/// The selected instance: its sign-in form while signed out, otherwise the page the header's
/// picker chose.
struct HomerInstanceView: View {
	@Bindable
	var store: StoreOf<HomerInstanceReducer>
	let tab: HomerConsoleReducer.Tab

	var body: some View {
		Group {
			switch store.session {
			case .checking:
				ProgressView("Connecting to \(HomerEndpoint.displayName(of: store.baseURL))…")
					.frame(maxWidth: .infinity, maxHeight: .infinity)

			case .signedOut:
				HomerLoginView(store: store.scope(\.signIn, action: \.signIn))

			case let .signedIn(user):
				VStack(spacing: 0) {
					if store.maintenance == true {
						HomerMaintenanceBanner(
							detail: store.maintenanceDetail,
							isAdmin: user.isAdmin,
							isTurningOff: store.isSettingMaintenance
						) {
							store.send(.maintenanceToggleTapped)
						}
					}
					page(for: user)
				}
			}
		}
		// The instance's confirmations and failures, whatever the page: the account menu's
		// maintenance toggle is in the header.
		.alert($store.scope(\.$alert, action: \.alert))
		.sheet(item: $store.webPage) { page in
			HomerWebPageView(page: page)
		}
	}

	/// The page the header's picker chose, or the run's page shown in its place.
	@ViewBuilder
	private func page(for user: HomerUser) -> some View {
		if tab.isAdminOnly, !user.isAdmin {
			ContentUnavailableView(
				"Admins Only",
				systemImage: "lock",
				description: Text("You don’t have access to this page.")
			)
		}
		else if store.showsProcessDetail,
		        let detailStore = store.scope(\.processDetail, action: \.processDetail.presented)
		{
			HomerProcessDetailView(store: detailStore, backTitle: processDetailBackTitle) { processId in
				HomerRunQuestionsView(store: store, processId: processId)
			}
		}
		else {
			switch tab {
			case .processes:
				HomerProcessListView(store: store)
			case .questions:
				HomerQuestionListView(store: store)
			case .continuations:
				HomerContinuationsView(store: store.scope(\.continuations, action: \.continuations))
			case .schedules:
				HomerSchedulesView(store: store.scope(\.agents, action: \.agents), user: user)
			case .agents:
				HomerAgentsView(store: store.scope(\.agents, action: \.agents), user: user)
			case .costs:
				HomerCostsView(store: store.scope(\.costs, action: \.costs))
			case .runners:
				HomerRunnersView(store: store.scope(\.runners, action: \.runners), homerVersion: store.homerVersion)
			}
		}
	}

	/// What the run's page goes back to: the page under it — an agent's page or editor, when one
	/// shows in place of Agents or Schedules.
	private var processDetailBackTitle: String {
		let agentsPage: HomerAgentsReducer.Page? = switch tab {
		case .agents: .agents
		case .schedules: .schedules
		default: nil
		}
		if let agentsPage {
			if let editor = store.agents.editor, editor.openedFrom == agentsPage {
				return editor.agentName
			}
			if let detail = store.agents.detail, detail.openedFrom == agentsPage {
				return detail.agentName
			}
		}
		return tab.title
	}
}

/// Where the instance menu is, for its badge.
private struct InstanceMenuBoundsKey: PreferenceKey {
	static let defaultValue: Anchor<CGRect>? = nil

	static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
		value = value ?? nextValue()
	}
}

/// The other instances' open questions, as a count on the instance menu's corner — a Dock-style
/// badge: white on orange, round for one digit and a capsule past that.
private struct OtherInstancesQuestionBadge: View {
	let count: Int

	var body: some View {
		if count > 0 {
			Text(count > 99 ? "99+" : "\(count)")
				.scaledFont(.caption2)
				.fontWeight(.bold)
				.monospacedDigit()
				.foregroundStyle(.white)
				.padding(.horizontal, 4)
				.frame(minWidth: 16, minHeight: 16)
				.background(.orange, in: Capsule())
				.shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
		}
	}
}

/// The server's maintenance mode (the console's `maintenance-banner.tsx`, Homer 1.36), above
/// every page while it is on: cron fires are skipped and new starts wait on the server, so a Run
/// that seems to hang, or a schedule that never fires, has an explanation on screen. An admin
/// also sees since when and how many starts wait, and can turn it off from here.
struct HomerMaintenanceBanner: View {
	let detail: HomerMaintenance?
	let isAdmin: Bool
	let isTurningOff: Bool
	let turnOff: () -> Void

	var body: some View {
		HomerBanner(tint: .red, systemImage: "wrench.and.screwdriver.fill") {
			HStack(alignment: .firstTextBaseline) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Maintenance mode is on. Scheduled runs are skipped and new runs wait in a queue until an admin turns it off.")
						.fontWeight(.medium)
					if let summary {
						Text(summary)
							.foregroundStyle(.secondary)
					}
				}
				Spacer(minLength: 8)
				if isAdmin {
					Button("Turn Off…", action: turnOff)
						.buttonStyle(.scaledBordered)
						.disabled(isTurningOff)
				}
			}
		}
	}

	/// "On since 27.10.26 14:02:11 · 3 runs waiting", from what an admin's `/maintenance` read.
	private var summary: String? {
		guard let detail else {
			return nil
		}
		var parts: [String] = []
		if let since = detail.since {
			parts.append("On since \(HomerFormat.timestamp(since))")
		}
		parts.append(detail.queued == 1 ? "1 run waiting" : "\(detail.queued) runs waiting")
		return parts.joined(separator: " · ")
	}
}
