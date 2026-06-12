import SwiftUI
import Foundation
import NucleicCore

/// The home dashboard shown when no chat is selected: a greeting, rollup stats,
/// and a GitHub-style activity grid of usage over the last several weeks.
struct HomeView: View {
    @Environment(AppStore.self) private var store

    private var firstName: String {
        if let first = NSFullUserName().split(separator: " ").first, !first.isEmpty {
            return String(first)
        }
        let login = NSUserName()
        return login.isEmpty ? "there" : login
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hi, \(firstName)")
                        .font(.system(size: 36, weight: .bold))
                    Text(subtitle).foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    StatCard(value: store.dashboard.projects, label: "Projects", icon: "folder")
                    StatCard(value: store.dashboard.chats, label: "Chats", icon: "bubble.left.and.bubble.right")
                    StatCard(value: store.dashboard.activeChats, label: "Active", icon: "bolt")
                    StatCard(value: store.dashboard.messages, label: "Messages", icon: "paperplane")
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Activity").font(.headline)
                    ActivityGrid(activityByDay: store.activityByDay)
                    HStack(spacing: 5) {
                        Text("Less").font(.caption2).foregroundStyle(.secondary)
                        ForEach(0..<4, id: \.self) { level in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(ActivityGrid.color(level: level))
                                .frame(width: 11, height: 11)
                        }
                        Text("More").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await store.loadDashboard() }
    }

    private var subtitle: String {
        let stats = store.dashboard
        if stats.chats == 0 {
            return "No chats yet — pick a project in the sidebar and press + to start one."
        }
        let projectWord = stats.projects == 1 ? "project" : "projects"
        return "\(stats.activeChats) active of \(stats.chats) chats across \(stats.projects) \(projectWord)."
    }
}

private struct StatCard: View {
    let value: Int
    let label: String
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text("\(value)").font(.system(size: 30, weight: .semibold).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(minWidth: 96, alignment: .leading)
        .padding(16)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }
}

/// Squares for the last `weeks` weeks, columns = weeks (old → new), rows = Sun…Sat,
/// shaded by that day's message count.
struct ActivityGrid: View {
    let activityByDay: [Date: Int]
    private let weeks = 16
    private let cell: CGFloat = 13
    private let gap: CGFloat = 3

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekday = calendar.component(.weekday, from: today)  // 1 = Sun … 7 = Sat
        let startOfThisWeek = calendar.date(byAdding: .day, value: -(weekday - 1), to: today)!
        let gridStart = calendar.date(byAdding: .day, value: -7 * (weeks - 1), to: startOfThisWeek)!

        HStack(alignment: .top, spacing: gap) {
            ForEach(0..<weeks, id: \.self) { column in
                VStack(spacing: gap) {
                    ForEach(0..<7, id: \.self) { row in
                        let date = calendar.date(byAdding: .day, value: column * 7 + row, to: gridStart)!
                        cellView(date: date, today: today)
                    }
                }
            }
        }
    }

    private func cellView(date: Date, today: Date) -> some View {
        let isFuture = date > today
        let count = activityByDay[date] ?? 0
        return RoundedRectangle(cornerRadius: 2)
            .fill(isFuture ? Color.clear : Self.color(level: Self.level(count)))
            .frame(width: cell, height: cell)
            .help(isFuture ? "" : "\(count) message\(count == 1 ? "" : "s") · \(Self.dayLabel(date))")
    }

    static func level(_ count: Int) -> Int {
        switch count {
        case 0: return 0
        case 1...2: return 1
        case 3...5: return 2
        default: return 3
        }
    }

    static func color(level: Int) -> Color {
        switch level {
        case 0: return Color.secondary.opacity(0.15)
        case 1: return Color.green.opacity(0.4)
        case 2: return Color.green.opacity(0.7)
        default: return Color.green
        }
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return formatter
    }()
    static func dayLabel(_ date: Date) -> String { formatter.string(from: date) }
}
