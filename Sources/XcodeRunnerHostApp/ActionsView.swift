import Foundation
import SwiftUI
import XcodeRunnerHostSupport

struct ActionRun: Codable, Identifiable, Sendable {
    let id: Int64
    let name: String?
    let displayTitle: String?
    let runNumber: Int
    let runAttempt: Int?
    let event: String
    let headBranch: String?
    let headSha: String
    let status: String?
    let conclusion: String?
    let createdAt: Date
    let htmlUrl: URL
}

struct ActionJob: Codable, Identifiable, Sendable {
    struct Step: Codable, Sendable {
        let name: String
        let number: Int
        let status: String
        let conclusion: String?
    }
    let id: Int64
    let name: String
    let status: String
    let conclusion: String?
    let htmlUrl: URL?
    let steps: [Step]?
}

struct ActionAttempt: Codable, Hashable, Sendable {
    let run: Int64
    let number: Int?
}

private struct ActionStatus: View {
    let status: String
    let conclusion: String?

    private var state: HostRun.State? {
        switch conclusion ?? status {
        case "success": .succeeded
        case "failure", "timed_out", "action_required", "startup_failure": .failed
        case "in_progress": .running
        case "cancelled", "skipped", "neutral", "stale", "completed": .interrupted
        case "queued", "waiting", "pending", "requested": .queued
        default: nil
        }
    }

    var body: some View {
        Label((conclusion ?? status).replacingOccurrences(of: "_", with: " ").capitalized, systemImage: state?.symbol ?? "questionmark.circle")
            .foregroundStyle(state?.tint ?? .secondary)
            .help(conclusion ?? status)
    }
}

struct ActionsView: View {
    let pairing: PairedMacs
    let host: PairedMac
    let settings: () -> Void
    @State private var selected: Int?
    @State private var refresh = 0
    @State private var runs: [ActionRun] = []
    @State private var selectedRun: ActionRun?
    @State private var jobs: [ActionJob] = []
    @State private var loading = false
    @State private var failure: String?

    private var report: GitHubReport? { pairing.answer(of: host.id)?.github }
    private var repositories: [GitHubRepository] {
        guard let report, report.managerName == nil, report.accountLogin != nil else { return [] }
        return report.selectableRepositories.filter { report.savedRepositoryIDs.contains($0.id) }
    }

    private struct Query: Equatable {
        var repository: Int?
        var login: String?
        var attempt: ActionAttempt?
        var refresh: Int
    }

    private var query: Query {
        Query(repository: repositories.first(where: { $0.id == selected })?.id, login: report?.accountLogin,
              attempt: selectedRun.map { ActionAttempt(run: $0.id, number: $0.runAttempt) }, refresh: refresh)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if selectedRun != nil {
                    Button("Workflow Runs", systemImage: "chevron.left") { selectedRun = nil }
                } else {
                    Text("GitHub Actions").font(.title2.bold()).fixedSize()
                }
                Spacer()
                if !repositories.isEmpty {
                    Picker("Repository", selection: $selected) {
                        ForEach(repositories) { repository in Text(repository.fullName).tag(Optional(repository.id)) }
                    }.labelsHidden().lineLimit(1).disabled(selectedRun != nil)
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }
                        .labelStyle(.iconOnly).disabled(query.repository == nil || loading).help("Refresh from GitHub")
                }
            }.padding()
            Divider()
            if report == nil {
                ContentUnavailableView("Host unavailable", systemImage: "network.slash",
                                       description: Text("Waiting for \(host.name) to share its GitHub settings."))
            } else if let manager = report?.managerName {
                ContentUnavailableView("GitHub is managed by \(manager)", systemImage: "desktopcomputer",
                                       description: Text("Pair your dashboard with \(manager) to view GitHub Actions."))
            } else if report?.accountLogin == nil || repositories.isEmpty {
                ContentUnavailableView {
                    Label("Connect a repository", systemImage: "arrow.triangle.branch")
                } description: {
                    Text("Connect GitHub in Settings and save the repositories you want to follow.")
                } actions: { Button("Open Settings", action: settings) }
            } else if query.repository == nil {
                ContentUnavailableView("Select a repository", systemImage: "arrow.triangle.branch",
                                       description: Text("Choose a repository to see its 30 most recent workflow runs."))
            } else if let failure {
                ContentUnavailableView {
                    Label("Couldn’t load GitHub Actions", systemImage: "exclamationmark.triangle")
                } description: { Text(failure) } actions: { Button("Try Again") { refresh += 1 } }
            } else if loading {
                ProgressView("Reading GitHub Actions…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let run = selectedRun {
                detail(run)
            } else if runs.isEmpty {
                ContentUnavailableView("No workflow runs", systemImage: "play.rectangle")
            } else {
                List(runs) { run in
                    Button { selectedRun = run } label: {
                        HStack(spacing: 12) {
                            ActionStatus(status: run.status ?? "unknown", conclusion: run.conclusion).labelStyle(.iconOnly).font(.title2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(run.displayTitle ?? run.name ?? "Workflow").font(.headline)
                                Text("\(run.name ?? "Workflow") #\(run.runNumber) · \(run.event)")
                                Text("\(run.headBranch ?? "Detached") · \(run.headSha.prefix(7))").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(run.createdAt, format: .relative(presentation: .numeric)).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }.lineLimit(1).padding(.vertical, 6).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await pairing.watchSettings(of: host.id) }
        .onChange(of: report?.accountLogin) {
            selectedRun = nil
            selected = repositories.first?.id
        }
        .onChange(of: repositories.map(\.id), initial: true) {
            if query.repository == nil {
                selectedRun = nil
                selected = repositories.first?.id
            }
        }
        .task(id: query) { [query] in await load(query) }
    }

    private func load(_ request: Query) async {
        failure = nil
        runs = []
        jobs = []
        guard let repository = request.repository, request.login != nil else { loading = false; return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let answer = try await pairing.dashboardReply(.actions(repository: repository, attempt: request.attempt), from: host)
            guard !Task.isCancelled, query == request else { return }
            switch answer {
            case .actionRuns(let list): runs = list
            case .actionJobs(let list): jobs = list
            default: throw HostLinkError.unexpectedReply
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case HostLinkError.incompatible = error { failure = "Update XcodeHomeRunner on both Macs to see GitHub Actions." }
            else { failure = error.localizedDescription }
        }
    }

    @ViewBuilder private func githubLink(_ title: String, _ url: URL?) -> some View {
        if let url, url.scheme == "https", url.host == "github.com" {
            Link(destination: url) { Label(title, systemImage: "arrow.up.forward.square") }
        }
    }

    private func detail(_ run: ActionRun) -> some View {
        List {
            Section {
                Text(run.displayTitle ?? run.name ?? "Workflow").font(.title3.bold())
                let attempt = run.runAttempt.map { "Attempt \($0)" } ?? "Latest attempt"
                Text("Run #\(run.runNumber) · \(attempt) · \(run.headBranch ?? String(run.headSha.prefix(7)))")
                githubLink("Open run on GitHub", run.htmlUrl)
            }
            Section("Jobs") {
                if jobs.isEmpty { Text("No jobs for this attempt yet.").foregroundStyle(.secondary) }
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(job.name).font(.headline)
                            Spacer()
                            ActionStatus(status: job.status, conclusion: job.conclusion)
                        }
                        ForEach(job.steps ?? [], id: \.number) { step in
                            HStack {
                                ActionStatus(status: step.status, conclusion: step.conclusion).labelStyle(.iconOnly)
                                Text(step.name)
                            }.padding(.leading)
                        }
                        githubLink("View job log", job.htmlUrl)
                    }.padding(.vertical, 6)
                }
            }
        }
    }
}
