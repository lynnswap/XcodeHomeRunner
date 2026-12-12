# Set up and manage a host

The dashboard runs on the Mac where you work. The host receives jobs and runs them itself or assigns them to paired runners. Runners need Apple silicon, macOS 26 or later, and Xcode 27.1 or later. Keep the runner account logged in and use trusted checkouts. Jobs have that account’s access to files and settings.

## Install

Copy the signed XcodeHomeRunner.app to the host. In the folder containing the app, run its installer as the runner account.

```sh
bash XcodeHomeRunner.app/Contents/Resources/HostSetup/install-runner-host.sh XcodeHomeRunner.app
```

The installer places the app in `~/Applications` and starts the host at login. Job data defaults to `~/Library/Application Support/XcodeRunnerKit/Storage`. To choose another folder on first install, pass its path as the last argument. On an existing host, use [Storage settings](HostOperations.md#move-storage).

## Show a host on another Mac

Put XcodeHomeRunner.app in `/Applications` on your dashboard Mac and open it. Both Macs need local network access for Bonjour.

1. On the host, open **Settings → Dashboards → Allow Dashboard…**.
2. Within five minutes, choose **File → Add Mac → Pair Host…** on the dashboard. Select the host and click **Continue**.
3. Compare the six-digit codes. If they match, choose **Pair** on the dashboard and **Allow** on the host.

A dashboard pairs with one host. To change hosts, disconnect the current one first. [Run a build or test](CLI.md#run-a-build-or-test) from your project checkout.

## Review GitHub Actions

Select **GitHub Actions** in the dashboard and choose a repository saved in **Settings → GitHub**. The managing host fetches the 30 most recent runs for the first repository when you open the page. Select another repository or refresh to load its latest runs. Select a run to inspect its attempt, jobs and steps. **View job log** opens the job on GitHub.

The host needs access to the repository with **Actions: Read**. Its GitHub token stays on the host. Jobs submitted through **New Run** use the current checkout and appear in **Runs**.

## Start a run from the dashboard

1. Select **Runs**. Click **+** in the toolbar or press **⌘N**, then choose **Build**, **Test** or **Workflow**.
2. Choose a workspace, project, `Package.swift` or workflow YAML file in a Git checkout on this Mac. Confirm the shared scheme and destination, or choose a workflow event.
3. Start the run. The dashboard sends uncommitted changes and unignored new files along with tracked sources. Closing the window keeps the job running. Quitting the app stops active dashboard jobs. It gives unfinished result transfers up to a minute and waits for downloaded archives to finish unpacking.

Press **⌘F** to search runs by project, scheme or Mac. Use the status filter next to the search field to narrow the list. In **Runs** and **GitHub Actions**, use the toolbar arrows or **⌘[** and **⌘]** to move between the list and a run. Press **⌘R** to refresh the current page.

Open a run to follow its progress. On the Mac that started a dashboard job, choose **Stop** to cancel it or **Run Again…** to review the options and submit the current contents of the checkout. Once the command exits, **Cancel Transfer…** discards an incomplete download after confirmation. Other paired Macs can see the status and timing. Logs, test results and workflow artifacts stay on the submitting Mac.

A workflow in which every job was skipped appears as **Skipped** when the runner and managing host both report workflow outcomes. Check the local workflow summary for results from older hosts.

The dashboard saves files under `XcodeRunnerOutput` at the checkout root. The CLI uses the output folder you specify. Both index returned files in the submitting Mac’s caches. If the cache is cleared, use Finder to open the original output.


## Pair other Macs

Install the app and its host service on each additional runner. In the runner’s **Settings → Roles**, turn off **Host**. Within five minutes, choose **Add Mac…** in the managing host’s settings, select the runner and click **Continue**. If the codes match, choose **Pair** on the managing host and **Allow** on the runner.

## Install the same Xcode on several runner Macs

### Authorize Xcode setup on a runner

To approve first-launch setup from your terminal, enroll the helper once per runner. During trusted provisioning, run these commands in the folder containing your verified XcodeHomeRunner.app.

```sh
setup=XcodeHomeRunner.app/Contents/Resources/HostSetup
sudo /bin/mkdir -p /Library/PrivilegedHelperTools
sudo /usr/bin/install -S -o root -g wheel -m 0755 "$setup/authorize-first-launch.sh" \
  /Library/PrivilegedHelperTools/lynnpd.xcodehomerunner.first-launch
```

### Distribute Xcode

From the Mac with the Xcode app, run the bundled CLI with the runners’ SSH destinations. Each account needs Remote Login, `python3` on its SSH path, and write access to `/Applications`.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner host install-xcode \
  /Applications/Xcode_27.3.app runner@mini.local runner@studio.local \
  --authorize-first-launch --platform iOS
```

If setup is pending, `sudo` prompts in this terminal. Approval installs Apple’s first-launch components and accepts the Xcode license. Each Mac saves **Xcode for jobs** after the requested runtimes are available. Repeat `--platform` for watchOS, tvOS or visionOS, or omit it for Xcode alone.

Rerun the command after a failure. It reuses the same build and continues with the remaining Macs. If another build has the same filename, rename the source app before retrying.

## Run a workflow from a dashboard

Each Mac that runs workflows needs the [matching workflow engine](Development.md#install-the-workflow-engine). From your project checkout, pass a workflow file it contains and an event it declares. The CLI uses `origin` for the GitHub repository name.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner workflow run \
  .github/workflows/ci.yml --event pull_request --base main --json
```

Jobs run serially on one Mac against the submitted checkout. Use GitHub Actions for workflows requiring repository secrets, a full GitHub webhook payload or cross-run concurrency. Results are in `XcodeRunnerOutput/<run ID>/`, including `summary.json`, `workflow.log` and uploaded artifacts.

## Connect GitHub

Only private repositories can run Actions jobs directly on a Mac. Disable fork PR workflows or require approval and review the code before approving a run. Restrict `pull_request_target` jobs to trusted code. Public repositories remain available in the Actions browser. They require an isolated VM for self-hosted execution.

Upgrade the manager and its managed runners together. Native listeners cannot accept work through a peer that predates the private-repository check. Stop any separately installed runner services before making a repository public.

1. In the host or paired dashboard’s **Settings → GitHub**, choose **Connect GitHub…**. Enter the code from the app on GitHub’s device page.
2. Choose **Add Repositories on GitHub…** for a personal account or **Add Organization…** for an organization. Install the [XcodeHomeRunner GitHub App](https://github.com/apps/xcodehomerunner) and select the repositories. An organization owner may need to approve the installation.
3. Reload **Actions Repositories**, enable the repositories whose jobs the runners should accept, and choose **Save**. Managing runners requires repository administration access.

### Configure a workflow

Set **Simulator jobs**, **macOS builds and tests**, and **Short checks** in each runner’s settings. Limits apply across repositories. Zero stops new jobs in that queue. Turn off **Take new jobs** to drain all queues on a Mac.

| Job | `runs-on` workload label |
| --- | --- |
| Simulator build or test | `xcode-runnerkit-simulator` (also `xcode-runnerkit`) |
| Native macOS build or test | `xcode-runnerkit-macos` |
| Short macOS check | `xcode-runnerkit-checks` |

For example, use `runs-on: [self-hosted, macOS, ARM64, xcode-runnerkit-simulator, ios-simulator-27.3]`. Use `xcode-27.3` to require the selected Xcode, or `xcode-installed-27.3` for a job that selects its own developer directory. Labels update when the managing host synchronizes. In workflow steps, invoke `exec "$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner" …` to use the reserved slot and forward cancellation.

### Private SwiftPM dependencies

Grant the GitHub App **Contents: read** on the dependency repositories, sign in on the managing host with an account that can read them, and use HTTPS package URLs. Jobs can fetch any repository both grants cover. Select **Only select repositories** in the GitHub App installation to limit access.

## Manage a runner

Open **Runners** on the dashboard to see available slots and waiting jobs for each Mac. A disabled queue has a limit of zero. Choose **Runner Settings…** on that Mac to change its Xcode, storage, labels or job limits. To run your first macOS build, give **macOS builds and tests** at least one slot and save the change. Set shared **Build Settings** and **Environment Variables** on the managing host. Hosted `xcode-runner` commands use these defaults. Override them with `--setting` or `--environment`. Use `--developer-directory` or `DEVELOPER_DIR` to override the runner’s Xcode for a job.

Use `host runners --text` for a workload summary. The default `host runners` output is JSON with names, IDs, free slots and workload counts when the runner reports them. Use `"$runner" host status --mac NAME` for one managed runner, or omit `--mac` for the paired host. Use `--local` for the service on the current Mac.

[Update a host, move storage or diagnose a queued job](HostOperations.md).
