import Foundation

/// The web console's text formats (`console/lib/utils/format.ts`), so a value reads the same in
/// the app as in the browser beside it.
public nonisolated enum HomerFormat {
	/// `07.10.26 18:52:55` — the console's timestamp, in local time.
	public static func timestamp(_ epochSeconds: Double, timeZone: TimeZone = .current) -> String {
		format(epochSeconds, as: "dd.MM.yy HH:mm:ss", timeZone: timeZone)
	}

	/// `18:52:55` — the timestamp without its date, in local time.
	public static func timeOfDay(_ epochSeconds: Double, timeZone: TimeZone = .current) -> String {
		format(epochSeconds, as: "HH:mm:ss", timeZone: timeZone)
	}

	private static func format(_ epochSeconds: Double, as dateFormat: String, timeZone: TimeZone) -> String {
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.timeZone = timeZone
		formatter.dateFormat = dateFormat
		return formatter.string(from: Date(timeIntervalSince1970: epochSeconds))
	}

	/// Claude spend in USD. Four decimals: a single run is often well under a cent.
	public static func cost(_ usd: Double) -> String {
		String(format: "$%.4f", usd)
	}

	/// "1h 2m 5s", "2m 5s" or "5s" — how long a command ran (`formatDuration`).
	public static func duration(from start: Double, to end: Double) -> String {
		let seconds = max(0, Int(end) - Int(start))
		let minutes = seconds / 60
		let hours = minutes / 60
		if hours > 0 {
			return "\(hours)h \(minutes % 60)m \(seconds % 60)s"
		}
		if minutes > 0 {
			return "\(minutes)m \(seconds % 60)s"
		}
		return "\(seconds)s"
	}

	/// "in 2d 3h", "in 4h 10m", "in 12m", "in 30s" or "expired" — the Purge column.
	public static func timeUntil(_ epochSeconds: Double, now: Date) -> String {
		let seconds = Int(epochSeconds) - Int(now.timeIntervalSince1970.rounded(.down))
		guard seconds > 0 else {
			return "expired"
		}
		let minutes = seconds / 60
		let hours = minutes / 60
		let days = hours / 24
		if days > 0 {
			return "in \(days)d \(hours % 24)h"
		}
		if hours > 0 {
			return "in \(hours)h \(minutes % 60)m"
		}
		if minutes > 0 {
			return "in \(minutes)m"
		}
		return "in \(seconds)s"
	}

	/// "2h 3m ago", "1d 2h ago", "12m ago", "45s ago" or "just now" — `timeUntil` the other way:
	/// a schedule's last fire, a runner instance's last contact.
	public static func timeSince(_ epochSeconds: Double, now: Date) -> String {
		let seconds = Int(now.timeIntervalSince1970.rounded(.down)) - Int(epochSeconds)
		guard seconds > 0 else {
			return "just now"
		}
		let minutes = seconds / 60
		let hours = minutes / 60
		let days = hours / 24
		if days > 0 {
			return "\(days)d \(hours % 24)h ago"
		}
		if hours > 0 {
			return "\(hours)h \(minutes % 60)m ago"
		}
		if minutes > 0 {
			return "\(minutes)m ago"
		}
		return "\(seconds)s ago"
	}
}
