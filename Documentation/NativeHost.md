# Set up and manage an XcodeHomeRunner host

The **dashboard** is the menu bar app on the Mac where you work. A **host**
accepts its requests and assigns each job to a **runner**. One Mac can be both
host and runner. A dashboard Mac can submit jobs without running any itself.

Use an Apple silicon runner with macOS 26 or later and Xcode 27.1 or later.
Keep the runner account logged in. Jobs execute with that user’s access to files
and settings, including when a dashboard submits a checkout. Run builds, tests
and workflows from sources you trust.

For a first setup, [install the app](#install), then [pair the dashboard
Mac](#show-a-host-on-another-mac). To run jobs triggered by GitHub, also
[connect the host to GitHub](#connect-github). You can [add a runner
Mac](#pair-other-macs) when you need more capacity.

## Install

Build the app from a checkout on a Mac whose Xcode is signed in to your Apple
Developer account (**Xcode > Settings > Accounts**) and has your Developer ID
Application certificate. Replace `TEAM_ID` with your team identifier.

```sh
bash Scripts/build-runner-host.sh TEAM_ID .build/RunnerHost
```

Copy `.build/RunnerHost/XcodeHomeRunner.app` to the Mac that will host jobs.
On that Mac, run the installer from the directory containing the copied app.

```sh
bash XcodeHomeRunner.app/Contents/Resources/HostSetup/install-runner-host.sh \
  XcodeHomeRunner.app /path/to/JobData
```

Replace `/path/to/JobData` with the folder for checkouts, build output, and the
compiler cache. Omit that argument to use
`~/Library/Application Support/XcodeRunnerKit/Storage`.

The installer puts the app in `~/Applications`, starts a user LaunchAgent,
and links `~/Library/Application Support/XcodeRunnerKit/bin/xcode-runner` to
the embedded CLI. The host stays awake while the runner account is logged in.
Use the following command to set up Xcode on the runners.

## Install the same Xcode on several runner Macs

From the Mac that has the Xcode app, pass its path and the SSH destinations for
the runner accounts. Each account needs Remote Login access, `python3` on its
SSH path, and permission to write to `/Applications`. This example uses a dashboard app in `/Applications`.
On an installer-managed Mac, use `"$HOME/Library/Application Support/XcodeRunnerKit/bin/xcode-runner"`.

```sh
runner=/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" host install-xcode /Applications/Xcode_27.3.app runner@mac-mini.local runner@mac-studio.local \
  --authorize-first-launch --platform iOS
```

This installs Xcode and the iOS Simulator runtime matching its iOS SDK. Each Mac
saves **Xcode for jobs** once the selected runtimes are available. Repeat
`--platform` for watchOS, tvOS, or visionOS. Omit it to install just Xcode.
If the runner cannot reach Apple’s simulator catalog, it uses its cached
mappings or CoreSimulator’s selection. If neither identifies the installed
build, reconnect and rerun the command to verify it before switching Xcode.

To use `--authorize-first-launch`, [enroll the helper](#authorize-xcode-setup-on-a-runner)
once per runner. Run the command in a terminal on the source Mac. If a runner needs first-launch
setup, its `sudo` can prompt for the runner account’s password there. That account
needs administrator access. Setup installs Apple’s components and accepts the
Xcode license. It uses a private, signature-verified copy of Xcode for the
privileged operation. `--run-first-launch` runs setup as the runner account
without requesting administrator access.

Managed GitHub runners pick up the new developer directory when their managing
host next synchronizes registrations.
The command reuses an installed copy with the same build. If a different
build already occupies that path, give the source app a distinct name.
A failure on one Mac is reported and the command continues with the others.

### Authorize Xcode setup on a runner

During trusted provisioning on the runner, install the helper from your
verified XcodeHomeRunner distribution. From a trusted source checkout, run:

```sh
sudo /bin/mkdir -p /Library/PrivilegedHelperTools
sudo /usr/bin/install -S -o root -g wheel -m 0755 Scripts/authorize-first-launch.sh \
  /Library/PrivilegedHelperTools/lynnpd.xcodehomerunner.first-launch
```

The app also ships the same file in `Contents/Resources/HostSetup`. Use
its path in place of `Scripts/authorize-first-launch.sh` when installing
from the app. Repeat the install command to update the helper.
The helper runs on demand. The runner's existing sudo policy controls
authorization. Use an SSH account and login environment you trust for
administrator prompts.

## Verify a rollout

On the dashboard, use the CLI from the updated app. Compare its build with the
managing host and each runner. Get the runner IDs from `host runners`.

```sh
runner=/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" --version
"$runner" host status | jq .buildProvenance
"$runner" host status --mac RUNNER_ID | jq '{status, readAt, buildProvenance}'
```

`build-runner-host.sh` records the same source commit and UTC build start time in
the signed app and the CLI. `sourceCommit` is the full Git SHA and `builtAt` is an
ISO 8601 timestamp. If `hasUncommittedChanges` is true, the build started with
changes in the checkout, so the SHA alone does not identify its source. When
building from a source archive, the script records the time and leaves the Git
fields absent.

`--version` identifies the local CLI. `host status` identifies the running app on
the selected Mac. A `null` value for `buildProvenance` means the build is unknown.
This includes older apps and apps built directly in Xcode. For a managed runner,
check that `status` is online and that `readAt` is current before using the result
to confirm an update. Update the dashboard and managing host to versions with
this feature so the dashboard can show each runner's provenance.

See [Host status JSON](#host-status-json) for the fields scripts can read from
either command.

## Show a host on another Mac

Copy the signed app to the dashboard Mac’s Applications folder and open it.
The installer is for a Mac that will host runners. Both Macs must be reachable
on the local network and allow XcodeHomeRunner to use Bonjour.

1. On the host, open **Settings…** and choose **Allow Dashboard…** under
   **Dashboards**. The host waits five minutes for a dashboard.
2. On the dashboard Mac, open XcodeHomeRunner and choose **File > Add Mac >
   Pair Host…**. An empty dashboard also has a **Pair Host…**
   button. Select the host and choose **Continue**. Both Macs show a six-digit code.
3. If the codes match, choose **Pair** on the dashboard and **Allow** on the
   host. A different code means that another device answered, so choose
   **Don't Allow**.

The dashboard connects to one host. Its menu bar shows that host’s status. Open **Settings…** to manage GitHub and
repositories, or select a runner in the sidebar for its jobs, CPU load, memory
pressure, storage and Xcode settings. **Open dashboard at login** controls
automatic launch on this Mac. To change hosts, remove the current pairing before pairing again.
If an older dashboard has several pairings, use **Disconnect Host…** to remove the extra
pairings. The remaining host becomes the dashboard’s destination. A Mac that is also a managed
runner opens its dashboard from **Open Dashboard…** in the menu bar.

## Set build defaults for a host

Select the host’s **Settings** in the sidebar. Under **Build Settings** or
**Environment Variables**, use **+** to add a name and value, then choose
**Save**. Uncheck a row to stop using it and keep it for later.

For example, add `SWIFT_ENABLE_BATCH_MODE` with the value `NO` under
**Build Settings** to disable Swift batch compilation. Environment variables
go into the `xcodebuild` process. A job can override either value with
`--setting NAME=VALUE` or `--environment NAME=VALUE` on its
`xcode-runner` build or test command.

Dashboard submissions and GitHub Actions steps that invoke `xcode-runner`
in the host environment use these defaults. A standalone terminal command
with `--local` uses its own settings. An existing GitHub runner uses its last
synchronized values until the next successful host check, including after
reconnecting. The host also synchronizes before it forwards a dashboard job
or registers a new GitHub runner.

## Build or test on a host from another Mac

Run the embedded CLI from the Git checkout on the dashboard.

```sh
runner=/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" test --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17' -- '-only-testing:AppTests/ParserTests'
```

The host dispatches `build`, `build-for-testing` and `test` to a Mac with a
matching Xcode and destination. If all eligible slots are busy, the command
waits. Run `"$runner" host runners` to see that host’s runner Macs and free slots,
including when the dashboard Mac is itself a managed runner.

The default transfer includes tracked edits and unignored new files present
when the job is accepted, including those in submodules. See the CLI guide for
[sending ignored build inputs](CLI.md#send-generated-inputs) and
[passing a revision or version](CLI.md#pass-a-revision-or-version-to-the-build).
Name the project, workspace or package relative to the current directory. The runner copies the log and
result bundle back to `XcodeRunnerOutput` on the dashboard. Pass
`--output-directory` to change that location. Interrupt the CLI to cancel.

Builds, tests, and workflows submitted from a dashboard stay attached to the
CLI that submitted them. If the connection closes, the runner stops the job.
With keepalive support on all Macs in the connection, the runner also stops
after 60 seconds without a message from the client. Brief interruptions can
recover on the same connection. Closing the dashboard window leaves a separate
CLI invocation running, as does quitting the dashboard GUI.

The executing Mac records `dashboardOperationStopped` and its reason in
`github-job-timeline.jsonl`. The reason `keepaliveExpired` means the operation
stopped receiving messages from the client. Cancellation also stops child
processes that the runner observed, including those that changed process
groups. The runner releases the slot after stopping the command and can
remove its files in the background. Services launched independently by macOS
can outlive the operation.

The executing Mac supplies the Xcode, build service, pool and compiler cache.
It keeps Swift package working copies for repeat builds when the submitted project has the same `Package.resolved` pins.
The first successful build with clean dependency checkouts supplies a seed. New concurrent builds get separate
writable copies, which use copy-on-write on APFS. Later builds reuse an idle
copy. When pins change, the runner removes old copies after their jobs release them. Passing `-clonedSourcePackagesDirPath` to xcodebuild selects your own
location. Xcode restores expanded binary artifacts for each job. Build scripts can still find checkouts under `DerivedData/SourcePackages`. The build database, products, logs and result bundle belong to each job.
For a local DerivedData directory or `test-without-building`, run the CLI
locally. Direct submissions work independently of GitHub runner registration.

## Run a workflow from a dashboard

On each Mac that will execute workflow files, open a checkout of XcodeHomeRunner
and install its patched [act](https://github.com/nektos/act) engine.

```sh
bash Scripts/install-workflow-engine.sh
```

From a dashboard checkout with an `origin` remote, run the workflow by path.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner workflow run \
  .github/workflows/native-ci.yml --event pull_request --base main --json
```

The default event is `workflow_dispatch`. Choose an event the YAML declares.
For `pull_request`, the base defaults to the remote’s default branch. The
simulated event uses the submitted checkout. For a test of GitHub’s proposed
merge tree, check out that tree before running the workflow.

The host reserves one slot. Jobs run serially on that Mac using its runner
labels, installed tools and selected Xcode. Local reusable workflows need a
literal `./.github/workflows/<file>` reference. A label that depends on a
previous job’s output may only be known once that job finishes. Each invocation
has its own artifact store. Workflows that require repository secrets, GitHub’s
full webhook payload or cross-run concurrency need GitHub Actions.

Start with the exit status and compact result. It lists up to twelve jobs,
failures first, with log locations for failed steps. Under
`XcodeRunnerOutput/<run ID>/` on the dashboard, `summary.json` lists every
job, `workflow.log` contains the transcript, and `artifacts/` holds uploads.
Use `--verbose` when you need to watch each step.

## Connect GitHub

Connect a host to GitHub to let workflows on GitHub use its runners. For
public repositories, set **Settings > Actions > General > Require approval for
all external contributors**. For private repositories, disable fork PR
workflows or require approval. Review the code before approving a run.
Workflows such as `pull_request_target` also need to restrict the code they
execute. The host checks the fork settings before registering new runners.
Existing services can still take jobs.

Open **Settings…** on the host or its paired dashboard.

1. Under **GitHub**, choose **Connect GitHub…**. GitHub's device page opens,
   and the pane shows a code. Enter the code on that page and authorize the app.
2. For a personal account, choose **Add Repositories on GitHub…** under
   **Actions Repositories** to install the app or change its repository selection.
   For a new organization, choose **Add Organization…** under **GitHub**,
   select the organization and its repositories, and install the app or
   request installation from an organization owner.
3. Once the installation is approved and complete, return to the window and
   choose the reload button beside **Actions Repositories**.
4. Switch on the repositories whose Actions jobs the runners should accept
   and choose **Save** in the toolbar.

Enter the device code shown by your own app. Runner management requires
repository administration access and the [XcodeHomeRunner GitHub
App](https://github.com/apps/xcodehomerunner) installation. The host keeps
sign-in tokens in Keychain. Disconnecting lets accepted jobs finish. New GitHub
jobs stay queued until the managing host reconnects. Direct builds and tests
still use the Mac's available slots.

### Set a concurrency limit

In the runner’s pane, set **Simulator jobs**, **macOS builds and tests**, and
**Short checks**, then choose **Save**. Each limit applies across all repositories
on that Mac. Set a limit to zero to stop taking new jobs of that kind. Running
jobs finish, including post-job cleanup. The existing limit becomes the
Simulator limit on upgrade. Both macOS limits start at zero.

A direct build or test for `platform=macOS` uses the macOS build queue. Managed
Simulators and other destinations use the Simulator queue. In GitHub Actions,
select a queue per job with a `runs-on` label:

| Label | Jobs |
| --- | --- |
| `xcode-runnerkit-simulator` | Simulator builds and tests. The existing `xcode-runnerkit` label also routes here. |
| `xcode-runnerkit-macos` | Native macOS builds and tests |
| `xcode-runnerkit-checks` | Short macOS checks selected by the workflow author |

Use the workload label with any OS, architecture or tool version the job requires. When its queue is full, a
GitHub job waits on GitHub. Each accepted job holds its slot through cleanup.

With **Actions: read** access to the repository, the managing host reads queued
jobs and shares their labels and timestamps with its runners. Each Mac offers its
free slots to the oldest matching workflow attempts and dashboard requests.
A job released by a dependency keeps its attempt's age. The dashboard retains
its submission time on retries. The dashboard holds a connection to its host,
and the host holds a connection to each worker it tries. These connections
keep the request in the queue while the next attempt is being prepared. GitHub chooses the job a
runner picks up within a scale set and can requeue an expired assignment.

For private repositories the GitHub App owner must request read access to
Actions, and the installation owner must approve it. **Settings > Actions
Repositories** shows which repositories the host cannot read. The host retries
denied reads every 15 minutes while monitoring the repositories. When 10% of the
shared REST quota remains, discovery waits for the reset so the host can still
authorize workers. Until a queue can be read,
the host rotates free slots among listeners. Under local load one listener at a
time gets a turn to discover work. An older managing host also uses this path
with an updated runner. Update the managing host first, then each runner and the
dashboards that submit work. Existing scale sets and runner registrations carry
over.

Each managed registration has a GitHub runner scale set with its routing
labels. The host starts a one-job runner for an accepted job. It uses the
registration’s work folder and has a stable job runner name, recorded in
`.xcode-home-runner-job.json` along with the repository ID and routing labels. The host keeps using the same
folder if GitHub expires the offline bootstrap registration. A workflow that keys its own cache by `RUNNER_NAME` creates a new cache on its first run
after the upgrade. Run workflow steps with `"$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner"`.
A separately installed CLI from before job reservations requests a second slot
and can wait for its own job on a one-slot Mac. Update that CLI before switching hosts.

Lowering the limit lets running operations finish. Extra registrations may
remain. Deselecting a repository removes its managed runners after active jobs
finish and the host can reach both GitHub and the Mac. The limit also caps the
runner’s [managed Simulators](CLI.md#ios-simulators).

### Pause a Mac

Turn off **Take new jobs** in the runner pane to drain that Mac. Existing
operations finish, including post-job cleanup. Turn the setting back on to
accept queued jobs again.

## Pair other Macs

To add execution capacity, install a runner on the additional Mac and pair it
with the managing host. Upgrade the managing host first, then its runner Macs.
An upgraded runner Mac waits for its manager to supply the repository and labels
before it can take GitHub jobs. Direct submissions can continue during the upgrade.

1. On the Mac to add, open **Settings…** and turn off **Host** under **Roles**.
   The Mac waits five minutes for a host.
2. On the managing host, choose **Add Mac…** in **Settings**, select
   the Mac, and choose **Continue**. Both Macs show a six-digit code.
3. If the codes match, choose **Pair** on the managing Mac and **Allow** on the
   added Mac. A different code means that another device answered, so choose
   **Don't Allow**.

The host can forward work to the added Mac and register GitHub runners on it
for the selected repositories. It sends short-lived registration tokens.
Dashboards reach that Mac through the host. **Remove Mac…** ends the pairing
and leaves existing registrations on that Mac.

## Configure a workflow

A workflow can run on any available Mac that matches all its `runs-on` labels.
During GitHub synchronization, each Mac detects its macOS version, Xcode installations,
and Simulator runtimes available to the selected Xcode. A GitHub runner that
advertises a selected-Xcode or Simulator runtime label starts jobs with the
developer directory detected for those labels. If that Xcode or runtime becomes
unavailable, the runner withdraws the affected labels before accepting more jobs
through that scale set. If the old set still has an assignment, jobs through
that set wait for GitHub to clear it. Synchronization adds labels for newly
available software.
A workflow can still set its developer directory explicitly. The dashboard uses
these labels for local workflows.

| Example label | Requirement |
| --- | --- |
| `macos-27` | A Mac running macOS 27 |
| `xcode-27.2` | Xcode 27.2 selected for builds |
| `xcode-installed-26.6` | Xcode 26.6 installed for workflows that select their own developer directory |
| `ios-simulator-27.2` | A Simulator slot with an available iOS 27.2 runtime |

For a device-specific runtime, a workflow can also request the installed Apple runtime identifier, such as `com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4`.
Versions can be specified at major, minor or patch precision when reported by the tool.
For example, an iOS 27.2 test can use `[self-hosted, macOS, ARM64, xcode-runnerkit-simulator, ios-simulator-27.2]`.
Use **Additional labels** for requirements that the host cannot detect.

```yaml
jobs:
  test:
    runs-on: [self-hosted, macOS, ARM64, xcode-runnerkit]
    defaults:
      run:
        shell: 'bash --noprofile --norc -e -o pipefail "{0}"'
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: Test
        run: |
          exec "$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner" test \
            --package "$GITHUB_WORKSPACE" --scheme PackageName \
            --destination 'platform=macOS,arch=arm64'
```

Use `exec` in shell wrappers so cancellation reaches the CLI. The host supplies
the pool, output directory and repository-scoped compiler cache. See
[shared compilation cache](CLI.md#shared-compilation-cache) for reuse
across checkout paths. The runner’s **Xcode** settings select the developer
directory and optional build service for subsequent jobs. An explicit
`--developer-directory` or `DEVELOPER_DIR` takes precedence over the saved
Xcode. **System selection** uses `xcode-select`.

### Obsolete compilation cache generations

Before starting `xcodebuild` for a hosted GitHub Actions or dashboard job,
the CLI moves obsolete generations out of that job’s `builtin` cache.
This pre-build move applies to the cache location the runner selects and
passes to `xcodebuild`. A location set by overriding
`COMPILATION_CACHE_CAS_PATH` in the build settings is outside this step’s scope.
The CLI retries busy cache locks for up to one second before starting
the build. The host watches the entire cache tree for changes and scans all
namespaces every 30 seconds. It keeps the two newest `v1` generations in each cache
and stages older `v1` generations and recognized `corrupt.*` generations.
If native pruning already opened a directory during a build, the pruner
can continue scanning its remaining entries after the move.

Staged directories have UUID names under
`CompilationCache/<repository ID or remote namespace>/.obsolete-generations`.
The host's deletion helper removes them with throttled disk I/O independently
of the job pool. It picks up directories already in the queue after a restart.
Moves or deletions that fail are reported and retried by later passes.
An explicit `--compilation-cache` location outside host storage is managed
by Xcode as usual.

Inspect the queue under the active storage folder and check the host Mac’s
unified log for staged and deleted counts, errors, and removals that take
more than five minutes.

```sh
log show --last 1h --predicate 'subsystem == "lynnpd.xcodehomerunner" AND category == "Compilation cache"'
```

### Private SwiftPM dependencies

1. Install the XcodeHomeRunner GitHub App on the dependency repositories and grant **Contents: read**.
2. [Sign in to GitHub on the managing host](#connect-github) with an account that can read those repositories.
3. Use the dependency’s HTTPS URL in your project. GitHub Actions jobs and dashboard builds, tests, and workflows can now fetch it on the host or a paired runner.

Jobs can read every private repository that both the installation and the signed-in account can read.
To narrow that scope, choose **Only select repositories** in the GitHub App installation settings.
Add new dependencies to that selection on GitHub. With **All repositories**, the installation also
covers new repositories under that owner. The next fetch uses the current permissions without a host
refresh. **Actions Repositories** selects the repositories that can submit Actions jobs. A dependency
can be fetched without registering an Actions runner for it.

Public dependencies download directly from GitHub on the executing Mac. When GitHub requires
authentication and the job cannot read the repository directly, Git retries through the host’s
read-only relay. A paired runner can also use its managing host if it cannot connect to GitHub
during discovery. The host keeps the GitHub credential and returns Git discovery and upload-pack
data. Changing access on GitHub affects subsequent reads through the relay. Jobs can still use copies they already downloaded.

When upgrading from a version with per-repository grants, update the managing host first, then
its runners. An older runner still uses its last saved routes. An older managing host still enforces
its saved grants. Updated installations leave the old grant and routing files on disk and ignore
them. The generated Git helpers stay on disk so an in-flight job can finish after sign-out.

## Commands for the host

The following commands in the bundled CLI address the dashboard’s paired host, including on a Mac that also runs jobs.
On an installed Mac without a dashboard pairing they address the local host. Use `--mac` with a managed runner’s
ID from `host runners` to address that runner. For maintenance on this Mac’s own runner service,
use `--local`, for example `xcode-runner host restart --local`. The pairing commands and the local settings commands below
operate on the Mac where you run them.

```sh
xcode-runner host runners         # runner Macs and free Xcode slots, including the host itself
xcode-runner host status          # state, jobs, runner services, labels, and settings
xcode-runner host pause           # take no new jobs
xcode-runner host resume
xcode-runner host labels fast gpu # replace the runner labels; --none removes them
xcode-runner host restart         # stop the host and start it again
```

`configure` changes what a Mac's pane saves with **Save**:

```sh
xcode-runner host configure --simulator-jobs 3 --macos-jobs 1 --check-jobs 3
xcode-runner host configure --maximum-jobs 2 --simulator-retention 20   # legacy Simulator limit option
xcode-runner host configure --xcode /Applications/Xcode.app/Contents/Developer   # or system
xcode-runner host configure --build-service /path/to/SWBBuildServiceBundle   # or none
xcode-runner host configure --storage /path/to/JobData
xcode-runner host configure --repositories 101 102   # IDs from github status; --no-repositories selects none
```

When using `host configure --local --repositories`, get the local repository IDs from
`xcode-runner host settings get --scope githubRepositories`.

`host restart` normally requires an idle Mac. Use `host github --help` for
sign-in and repository commands, `host pairing --help` for dashboard pairing,
and `host macs --help` to manage other runner Macs. For CLI pairing, exchange
the six-digit codes between the two trusted Macs and confirm the code shown
by the other Mac on each side.

### Host status JSON

`host status` and `host status --mac RUNNER_ID` return the selected Mac's
report as one JSON object. Use the same top-level paths for either target,
including `.hostState`, `.isPaused`, `.runners`, `.runnerSlots`, storage and
Xcode settings, and `.buildProvenance`.

`host macs status` reports the latest samples in `.runnerMacs[].slots`.
`host runners` requests a fresh sample from each reachable Mac. The slot
report includes the total `limit`, `active` jobs, `waiting` jobs, and slots
`available` for new work after accounting for waiters in each workload.
Counts can be absent when the pool cannot be read or when a Mac runs an older version.

`--mac` also returns `.id`, `.name`, and `.status` for the pairing. An online
Mac has `"status": {"online": {}}`. When the host has read a report, `.readAt`
is its last read time in ISO 8601. The host can return its last report when the
Mac is offline. Check `.status` and `.readAt` before treating those fields as
current. If the host has no report, the command returns the pairing fields
and `"buildProvenance": null`. Report fields such as `.hostState` and `.runners`
are absent, as is `.readAt`. A missing `.runners` means the count is unknown.
An empty array means the Mac reported no runner services. An unknown Mac ID
or failure to reach the managing host still exits with an error.

Scripts that read an older `--mac` result can use `(.settings // .)` in jq to
read either report layout. The CLI omits the former `.packageRouting` field
(including `.applied.repositories` and `.failed.message`). `host github status`
also omits `.packageAccess` and `.packageDeliveryErrors`. Use `.accountLogin`
to check the host sign-in, and the GitHub App installation settings to check
private repository access. In `host macs status`, read runner notices from
`.message` and drop any use of `.generalNotices`.

## Settings from CLI and MCP

`host settings get` reads settings on the Mac where you run the command.
See [Inspect storage](CLI.md#inspect-storage) for local and paired storage checks.

```sh
xcode-runner host settings get
xcode-runner host settings update '{"scope":"pool","maximumConcurrentJobs":2}'
```

The catalog gives the current values, available choices and when each setting
takes effect. Updates change only the supplied fields in one scope. The
`githubRepositories`, `runnerLabels` and `paused` scopes require the running
app. A `savedWithErrors` result means the setting was saved and a subsequent
operation needs attention. Inspect `errors` for the failed operation.

The stdio server `xcode-runner mcp` exposes `get_settings` and
`update_settings`. To reach a remote host, configure the client to launch:

```sh
ssh -T ci-host 'exec "$HOME/Library/Application Support/XcodeRunnerKit/bin/xcode-runner" mcp'
```

## Storage

The job data folder you select at installation holds these directories.

| Directory | Contents |
| --- | --- |
| `Work/<runner-name>` | Checkouts and temporary job files |
| `CompilationCache/<repository-ID>` | Compiler cache shared by GitHub Actions and dashboard jobs of that repository |
| `CompilationCache/remote-<key>` | Compiler cache for dashboard checkouts the host cannot match to a GitHub repository |
| `RemotePackages/<key>` | Swift package seed and writable copies for a dashboard project. Rebuilt after moving storage. |
| `Build/<operation-UUID>` | DerivedData, logs, and result bundles |
| `Runners/<runner-name>` | GitHub runner installations, with their registrations and credentials |

Older hosts put dashboard jobs in `CompilationCache/remote`. Once this Mac
and its dashboard jobs are using the new cache locations and all jobs from
the old version have finished, you can remove that old directory to reclaim
space. Rollback to an older host can recreate the directory as needed.

Tools and service logs live under `~/Library/Application Support/XcodeRunnerKit`.
The official runner cannot run from a path that contains whitespace, so when
the job data folder's path contains whitespace, including the default folder
in Application Support, runner installations stay in
`~/Library/XcodeRunnerKit/runners`.

To move job data, choose the new folder in the runner’s **Storage** settings
and save. Drain jobs, stop other tools using these files, then choose **Restart
to Apply…**. The host copies existing data and keeps the original files.
Runner installations are not copied: the host registers new runners in the new
folder. The destination must be free of `Work`, `CompilationCache` and `Build`. If a
volume is missing at login the host waits for it to mount. For **Needs
attention**, inspect the storage error and restore access before restarting.

## Updates and troubleshooting

Drain queued and running jobs before updating an installed host. Repeat the
[installation](#install) with a build signed by the same team. The installer
keeps `XcodeHomeRunner.previous.app`. To update a dashboard, replace its app.
When a pane reports **Runs another version**, update the named Mac.

```sh
launchctl print "gui/$(id -u)/lynnpd.xcodehomerunner"
```

Check `logs/runner-host.stderr.log` and `logs/runner-host.stdout.log` under
the support directory for startup errors. Per-service output is in
`logs/runners/<runner-name>.log`. GitHub diagnostics live in the runner
installation’s `_diag` folder.

### Trace a GitHub job that waited to start

The execution Mac records GitHub scale-set activity in
`logs/github-job-timeline.jsonl`. Each line is a JSON object with a UTC
timestamp. The host keeps up to 16 MiB in the current file and a second
16 MiB file, `github-job-timeline.previous.jsonl`, in the same directory.
Read the previous file first when the wait crosses a rotation. Copy the logs
if you need to archive them while the host is writing.

To measure REST queue discovery, count `queueRead` entries on the managing
host. Each records one request with a `queueReadResult` of `fetched`,
`unchanged`, or `failed`. Authenticated `304` responses (`unchanged`) are
exempt from the primary rate limit. Failed entries with no `httpStatus` did
not receive an HTTP response.

1. Start with GitHub's job creation and start times, the requested labels, and
   the workflow run ID. Find the run's `offerReceived`, `assignmentReceived`,
   `jobStarted`, or `admissionQueued` entries by `workflowRunID` when GitHub
   includes it. Use
   `repositoryID`, `listener.scaleSetID`, and a nonzero `runnerRequestID` to
   follow the request across sessions. If the request ID is zero or missing,
   use `jobID`, when available, to match the offer or assignment to
   `admissionQueued`. When the host admits work from an aggregate assignment
   count, the admission record has no job ID. Use its `pollID`, when present,
   to inspect the messages returned with that count. Follow `listener.sessionID`
   to the JIT `runnerID` on `runnerLaunched` and match it to the runner on
   `jobStarted`. The runner can pick up a different job from the one that
   triggered admission. Several jobs can
   share a workflow run ID. The scale-set request ID and job UUID are separate
   from the job ID in the Actions REST API.
2. Before the first offer or assignment, check `listener.labels` or the
   scale-set `listener.name` used in `runs-on`, and look for `pollSent` records
   with positive `capacity`. Connection attempts include `listener.name` even
   if the host cannot open a GitHub session.
   Match `pollResponded` by `pollID` for a successful HTTP response. A cancelled,
   failed, or outstanding poll leaves delivery uncertain. For zero capacity,
   `capacityReason` distinguishes a label refresh from a scale set the pool did
   not select. For the latter, check nearby `poolSample` entries for the same
   workload. They report slots in use, waiting operations, and the slots eligible
   for GitHub. Waiting operations include dashboard requests, GitHub candidates
   and turns to discover work. If eligible slots are already offered to other sets, the listener
   can wait for its turn. Positive capacity marked `holdingSlot` belongs to a
   job awaiting pickup. Once the host confirms that the worker has started,
   `workerRunning` advertises zero until that session ends.
3. A `queueObserved` record gives the creation time and numeric Actions job ID
   for a queued job seen in a repository snapshot. Match that ID with the job
   in Actions history, including when GitHub starts a different job from the
   one the host selected. A `capacityOffered` record identifies the REST candidate by
   `candidateJobID`, its job creation time by `queueTime`, and the workflow attempt's request time by
   `requestedAt`. The queue uses `priorityAt` when it retries an unmatched
   candidate behind work already waiting. A `queueUnavailable` record means that Mac
   could not read a repository's backlog. `discoveryTurn` and `idleDiscovery`
   identify offers made without a known candidate. Compare the candidate with
   the actual `jobStarted` record and the Actions job history on both Macs.
4. Compare `admissionQueued` and `slotAcquired` for local admission wait.
   Their `prioritySource` identifies a matched workflow run, the advertised
   candidate for an unidentified assignment, a GitHub queue time, a discovery
   turn, or the first local observation. A missing `queueTime` means the
   actual job's queue time was unavailable. Dashboard admissions carry a
   `submissionID`. Each workload pool also writes `slot-admissions.jsonl`
   with request and slot timestamps for waiting processes, including local CLI
   jobs. The previous file is retained on rotation at 1 MiB. GitHub
   can redeliver a message if a capacity change made the listener reissue its
   poll before starting admission. For an offer the host also records the
   acquire request and whether GitHub granted it. `runnerLaunched` marks the
   start of the local runner supervisor.
   `workerObserved` or `jobStarted`, when present, records when the host first
   observed the worker or received GitHub's start message. GitHub's timestamps,
   such as `runnerAssignTime` and `finishTime`, appear separately when provided
   so messages delivered together can still show different server-side times.

The pool is sampled, so short changes can fall between samples. Its counts
include direct builds and other operations using the same pool, which the
timeline may be unable to identify individually. Before an offer, matching
labels and a successful poll establish what the host exchanged with GitHub,
while GitHub's scheduling decisions remain unobserved. Missing records can
also reflect downtime, a log write failure, or rotation. The updated execution
host starts recording when it starts. In Console, look for write failures
in the `lynnpd.xcodehomerunner` subsystem and `GitHub job timeline` category.

## Existing GitHub Apps and runners

When migrating from XcodeRunnerHost or a per-host GitHub App, install the
current app, sign in again and grant its shared GitHub App access to the same
repositories. The installer preserves runner registrations and job data.

For manual registration, download the official
[macOS ARM64 runner v2.338.0](https://github.com/actions/runner/releases/tag/v2.338.0)
and run from the checkout on the CI Mac with `gh` authenticated:

```sh
gh api --hostname github.com -X POST repos/OWNER/REPO/actions/runners/registration-token --jq .token |
  bash Scripts/install-github-runner.sh OWNER/REPO runner-name /path/to/runner.tar.gz
```

The optional fourth argument sets custom labels; the fifth sets the SHA-256
digest when using a different official release.

To move an existing runner from its individual service to the host, first drain
its jobs. Its work folder must already be the physical
`<job-data>/Work/<runner-name>` path, and the runner must be installed in the
host's runners folder, the `runnersRoot` that `xcode-runner host storage status
--json` reports. Then run:

```sh
bash Scripts/enable-hosted-runner.sh "<runnersRoot>/runner-name"
```

This transfers the service to the host and keeps its registration and credentials.
Sign in on the managing host and select the repository to accept jobs.
