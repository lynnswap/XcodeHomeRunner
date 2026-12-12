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

struct RunsView: View {
    let pairing: PairedMacs
    let host: PairedMac
    private var jobs: DashboardJobs { pairing.dashboardJobs }
    private struct Draft: Identifiable {
        let id = UUID()
        let plan: RunPlan
    }
    @State private var draft: Draft?

    private func present(_ plan: RunPlan) { draft = Draft(plan: plan) }

    private var pending: [DashboardJob] {
        jobs.jobs.filter { job in
            job.id.dashboard == host.id && report?.runs.contains { $0.id == job.id } != true
        }
    }

    @State private var report: RunReport?
    @State private var failure: String?
    @State private var refresh = 0
    @State private var search = ""
    @State private var filter = Filter.all
    @State private var selection: HostRun.ID?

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

    private var filtered: [HostRun] {
        (report?.runs ?? []).filter { run in
            filter.includes(run) && (search.isEmpty || [run.title, run.project, run.dashboard, run.runner ?? ""]
                .contains { $0.localizedStandardContains(search) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if selection != nil {
                    Button("All Runs", systemImage: "chevron.left") { selection = nil }
                } else {
                    Text("Runs").font(.title.bold())
                }
                Spacer()
                Label(host.name, systemImage: "desktopcomputer").foregroundStyle(.secondary).lineLimit(1)
                Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }
                    .labelStyle(.iconOnly).help("Refresh runs")
                Button("New Run", systemImage: "plus") { present(RunPlan()) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("n", modifiers: .command)
            }
            .padding()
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
                }.frame(maxHeight: 160)
            }
            if let warning = failure ?? report?.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom)
            }
            if let run = report?.runs.first(where: { $0.id == selection }) {
                detail(run).id(run.id)
            } else if let report {
                if report.runs.isEmpty {
                    ContentUnavailableView("No runs yet", systemImage: "play.rectangle", description:
                        Text("Choose New Run to start a build, test or workflow from this Mac. You can also use xcode-runner in Terminal."))
                } else {
                    HStack {
                        TextField("Search projects, schemes or Macs", text: $search)
                            .textFieldStyle(.roundedBorder)
                        Picker("Status", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                        }.labelsHidden().fixedSize()
                    }.padding(.horizontal).padding(.bottom)
                    Divider()
                    TimelineView(.periodic(from: .now, by: 1)) { time in
                        List(filtered) { run in
                            Button { selection = run.id } label: {
                                row(run, now: time.date).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .listStyle(.inset)
                        .overlay {
                            if filtered.isEmpty { ContentUnavailableView.search(text: search) }
                        }
                    }
                }
            } else if failure == nil {
                ProgressView("Loading runs…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("History unavailable", systemImage: "network.slash", description:
                    Text("Check the host connection and update XcodeHomeRunner on both Macs."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(item: $draft) { item in
            NewRunView(host: host, submit: { plan in
                guard !pairing.isShuttingDown, pairing.dashboardHost?.id == host.id else { return }
                jobs.submit(plan, to: host)
                selection = nil
                search = ""
                filter = .all
                refresh += 1
            }, plan: item.plan)
        }
        .task { await pairing.watchSettings(of: host.id) }
        .onChange(of: pairing.endpoint(for: host)) { refresh += 1 }
        .task(id: refresh) {
            if report == nil, pairing.endpoint(for: host) == nil {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            while !Task.isCancelled {
                do {
                    guard case .runs(let response) = try await pairing.dashboardReply(.runs, from: host) else {
                        throw HostLinkError.unexpectedReply
                    }
                    try Task.checkCancellation()
                    report = response
                    jobs.trimCompleted(for: host, report: response)
                    failure = nil
                    if let selection, !response.runs.contains(where: { $0.id == selection }) { self.selection = nil }
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = error.localizedDescription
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
                    Text(run.title).font(.headline)
                    Text(run.project)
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
                           refresh: refresh, rerun: present)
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
