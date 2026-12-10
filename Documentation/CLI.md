# Using xcode-runner

## Run a build or test

On the dashboard Mac, use the CLI bundled with the app. The examples below assume XcodeHomeRunner.app is in `/Applications` and you have [paired a host](NativeHost.md#show-a-host-on-another-mac).

For a macOS test, set **macOS builds and tests** to at least 1 on a runner and choose **Save**. From your checkout, pass the relative path to your workspace, project or package.

```sh
runner=/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" test --workspace App.xcworkspace --scheme App --destination 'platform=macOS' \
  -- '-only-testing:AppTests/ParserTests'
```

Use `--project App.xcodeproj` for a project or `--package .` for a package. Omit the filter after `--` to run the scheme’s tests. For a build, use `build` and omit the test filter. The host waits for a free slot on a Mac with a matching Xcode and destination. The CLI streams output and returns the command’s exit status. Control-C cancels the job.

The dashboard receives `xcodebuild.log` and any `Results.xcresult` in `XcodeRunnerOutput`. Set `--output-directory` to choose another location. A submitted job stays attached to the CLI connection. Closing the dashboard window leaves the CLI running.

### Send generated inputs

The dashboard sends tracked edits and unignored new files, including submodule contents. If a build needs an ignored path, generate it first and pass `--include-path Generated/LocalPackage`. Repeat for additional paths inside the checkout. Directory selections include ignored descendants and exclude Git metadata. To send the contents behind a symlink, specify the target path.

### Pass a revision or version to the build

A direct build or test on a runner has no Git metadata. If a build script reads a revision from an environment variable, supply it from the dashboard with `--environment "BUILD_REVISION=$(git rev-parse HEAD)"`. Use `--setting NAME=VALUE` for an Xcode build setting.

### Run locally

Add `--local` to use Xcode on the current Mac. To reuse compiled tests, run `build-for-testing` and `test-without-building` locally with the same `--derived-data` directory. A test run removes DerivedData it created and keeps the log and result bundle.

## iOS Simulators

Use `--destination` for an existing device, or let the runner lease a Simulator.

```sh
"$runner" test --workspace App.xcworkspace --scheme App \
  --simulator-runtime com.apple.CoreSimulator.SimRuntime.iOS-27-3 \
  --simulator-device-type com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro
```

Find supported identifiers on the executing Mac with `xcrun simctl list runtimes --json`. The runner can download a missing runtime. Use `--fresh-simulator` for tests that change system data.

### Manage a runner’s Simulator runtimes

In the runner’s **Xcode → Simulator Runtimes** settings, choose **Add Runtime**, select a release and click **Install**. To do the same from the dashboard, run the following commands.

```sh
"$runner" host runtimes list --available --mac mini
"$runner" host runtimes install iOS 27.3 --mac mini
```

Use a name or ID from `host runners`. Omit `--mac` for the paired host or use `--local` for this Mac’s service. Installation continues if the client disconnects. Use `host runtimes list` to check progress. To install a runtime together with a new Xcode, use [Xcode distribution](NativeHost.md#install-the-same-xcode-on-several-runner-macs).

## Shared execution limit

On a configured host, local builds use the pool for their destination. To share a separate local pool across processes, run `"$runner" pool configure --pool-directory /path/to/pool --maximum-concurrent-jobs 4` and pass that directory to each build. Use `pool status` to inspect slots and `pool clean-simulators` to remove idle managed devices. Idle devices expire after 20 minutes by default.

## Shared compilation cache

On each runner, dashboard and GitHub Actions jobs for the same recognized repository share compiler output across checkouts. Use `--cache-diagnostics` to see hits and misses.

Source mapping changes the paths in debug information, coverage, `#filePath` and `__FILE__`. For a test that opens a source fixture, pass `--test-source-root-variable MY_SOURCE_ROOT` and read that variable in the test. To preserve real paths, use `--no-map-source-directory` and omit explicit prefix mappings. For a standalone local operation, select a cache with `--compilation-cache <directory>`.

## Inspect storage

`"$runner" host storage status --json` reads storage on **this Mac**. For another Mac, read `.activeStorageDirectory` from `host status` (paired host) or `host status --mac NAME` (managed runner). See [host status and storage](HostOperations.md#host-status-json) for freshness and migration.

## Install the agent skill

Run `"$runner" init --client claude` or `"$runner" init --client agents`. Use `--dest "$HOME/.codex/skills"` for Codex, or `--print` to inspect the bundled skill.
