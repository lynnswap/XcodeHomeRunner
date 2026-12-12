import SwiftUI

extension HostRun.State {
    var symbol: String {
        switch self {
        case .queued: "clock"
        case .running: "play.circle.fill"
        case .transferring: "arrow.up.circle"
        case .collecting: "arrow.down.circle"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .interrupted: "stop.circle"
        }
    }

    var tint: Color {
        switch self {
        case .succeeded: .green
        case .failed: .red
        case .queued: .orange
        case .interrupted: .secondary
        default: .accentColor
        }
    }
}

@MainActor @Observable
final class RunBrowser {
    var report: RunReport?
    var failure: String?
    var search = ""
    var filter = Filter.all

    enum Filter: String, CaseIterable {
        case all = "All", active = "In progress", failed = "Failed", succeeded = "Succeeded"

        func includes(_ run: HostRun) -> Bool {
            switch self {
            case .all: true
            case .active: run.finishedAt == nil
            case .failed: run.state == .failed || run.state == .interrupted
            case .succeeded: run.state == .succeeded && !run.skipped
            }
        }
    }

    var filtered: [HostRun] {
        (report?.runs ?? []).filter { run in
            filter.includes(run) && (search.isEmpty || [run.title, run.project, run.dashboard, run.runner ?? ""]
                .contains { $0.localizedStandardContains(search) })
        }
    }
}

struct RunsView: View {
    let model: DashboardWindowModel
    let host: PairedMac
    let browser: RunBrowser
    let selection: HostRun.ID?
    let showRun: (HostRun) -> Void
    let present: (RunPlan) -> Void
    private var pairing: PairedMacs { model.pairing }
    private var jobs: DashboardJobs { pairing.dashboardJobs }
    private var report: RunReport? { browser.report }

    private var pending: [DashboardJob] {
        jobs.jobs.filter { job in
            job.id.dashboard == host.id && report?.runs.contains { $0.id == job.id } != true
        }
    }

    var body: some View {
        let refresh = model.isNavigating ? nil : model.refresh
        VStack(spacing: 0) {
            if !pending.isEmpty {
                ScrollView {
                    ForEach(pending) { job in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(job.plan.source?.lastPathComponent ?? job.plan.action.rawValue).font(.headline)
                                Spacer()
                                if job.task == nil {
                                    Button("Run Again…") { present(job.plan) }
                                    Button("Dismiss") { jobs.dismiss(job) }
                                }
                            }
                            JobStatusView(job: job)
                            if job.task == nil {
                                PendingResults(job: job)
                            }
                        }.padding(.horizontal).padding(.bottom)
                    }
                }.frame(maxHeight: 160).padding(.top)
            }
            if let warning = browser.failure ?? report?.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            if let selection {
                if let run = report?.runs.first(where: { $0.id == selection }) {
                    detail(run)
                } else {
                    ContentUnavailableView("Run no longer in history", systemImage: "clock")
                }
            } else if let report {
                if report.runs.isEmpty {
                    ContentUnavailableView("No runs yet", systemImage: "play.rectangle", description:
                        Text("Click + in the toolbar or press ⌘N to start a build, test or workflow from this Mac."))
                } else {
                    let filtered = browser.filtered
                    TimelineView(.periodic(from: .now, by: 1)) { time in
                        List(filtered) { run in
                            Button { showRun(run) } label: {
                                row(run, now: time.date).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .listStyle(.inset)
                        .overlay {
                            if filtered.isEmpty {
                                if browser.search.isEmpty {
                                    ContentUnavailableView("No matching runs", systemImage: "line.3.horizontal.decrease.circle",
                                                           description: Text("Choose All in the status filter to see every run."))
                                } else {
                                    ContentUnavailableView.search(text: browser.search)
                                }
                            }
                        }
                    }
                }
            } else if browser.failure == nil {
                ProgressView("Loading runs…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("History unavailable", systemImage: "network.slash", description:
                    Text("Check the host connection and update XcodeHomeRunner on both Macs."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: model.isNavigating) {
            if refresh != nil { await pairing.watchSettings(of: host.id) }
        }
        .onChange(of: pairing.endpoint(for: host)) { model.refresh += 1 }
        .task(id: refresh) {
            guard refresh != nil else { return }
            if report == nil, pairing.endpoint(for: host) == nil {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            while !Task.isCancelled {
                do {
                    guard case .runs(let response) = try await pairing.dashboardReply(.runs, from: host) else {
                        throw HostLinkError.unexpectedReply
                    }
                    try Task.checkCancellation()
                    browser.report = response
                    jobs.trimCompleted(for: host, report: response)
                    browser.failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    browser.failure = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private func row(_ run: HostRun, now: Date) -> some View {
        HStack(spacing: 12) {
            Image(systemName: run.skipped ? "forward.end.circle" : run.state.symbol).foregroundStyle(run.skipped ? Color.secondary : run.state.tint).font(.title2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(run.title).font(.headline)
                if let issue = jobs.jobs.first(where: { $0.id == run.id })?.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).help(issue)
                } else {
                    Text(run.project)
                }
                Text([run.dashboard, run.runner].compactMap { $0 }.joined(separator: " → "))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let cache = run.compilationCache {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(cache.percent).fontWeight(.medium).monospacedDigit()
                    Text("Cache hits").foregroundStyle(.secondary)
                }
                .font(.callout).help("\(cache.hits) hits in \(cache.cacheableTasks) cacheable tasks")
                .accessibilityElement(children: .combine)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text(run.outcome.capitalized).fontWeight(.medium)
                Text(run.requestedAt, format: .relative(presentation: .numeric)).foregroundStyle(.secondary)
                Text(Duration.seconds(max(0, (run.finishedAt ?? now).timeIntervalSince(run.requestedAt))), format: .time(pattern: .minuteSecond))
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.callout)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }.lineLimit(1).padding(.vertical, 6)
    }

    private func detail(_ run: HostRun) -> some View {
        Form {
            Section {
                LabeledContent {
                    Label(run.outcome.capitalized, systemImage: run.skipped ? "forward.end.circle" : run.state.symbol).foregroundStyle(run.skipped ? Color.secondary : run.state.tint)
                } label: {
                    Text(run.project).font(.headline)
                }
                LabeledContent("Submitted by", value: run.dashboard)
                if let runner = run.runner { LabeledContent("Runner", value: runner) }
                if let cache = run.compilationCache {
                    LabeledContent("Compilation cache hits", value: cache.summary).monospacedDigit()
                } else if run.finishedAt != nil {
                    LabeledContent("Compilation cache hits", value: "Not reported")
                }
                if let code = run.exitCode { LabeledContent("Exit code", value: String(code)) }
                if run.cleanupWarning == true {
                    Label("Check the submitting Mac for a cleanup warning.", systemImage: "exclamationmark.triangle")
                }
            }
            Section("Timeline") {
                LabeledContent("Submitted", value: run.requestedAt.formatted(date: .abbreviated, time: .standard))
                if let start = run.startedAt {
                    LabeledContent("Started", value: start.formatted(date: .abbreviated, time: .standard))
                }
                if let end = run.finishedAt {
                    LabeledContent("Finished", value: end.formatted(date: .abbreviated, time: .standard))
                }
            }
            let job = jobs.jobs.first { $0.id == run.id }
            RunResultsView(run: run, host: host, job: job, indexRevision: job == nil ? jobs.indexRevision : 0,
                           refresh: model.refresh, rerun: present)
        }.formStyle(.grouped).textSelection(.enabled)
    }
}

/// A run can return files before this dashboard receives its first history report.
private struct PendingResults: View {
    let job: DashboardJob
    @State private var folders: [URL] = []
    @State private var failure: String?

    var body: some View {
        DisclosureGroup("Local Results") {
            if let failure { Text(failure) }
            ForEach(folders, id: \.self) { folder in
                ResultFolderView(folder: folder, failed: job.exitCode != 0)
            }
        }
        .task {
            do {
                folders = try LocalRun.read(job.id)?.folders ?? []
                if folders.isEmpty { failure = "No local results indexed." }
            } catch { failure = error.localizedDescription }
        }
    }
}
