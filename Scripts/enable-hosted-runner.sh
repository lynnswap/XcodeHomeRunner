#!/bin/bash
set -euo pipefail
umask 077

enable_hosted_runner() {
    directory=${1:?Usage: enable-hosted-runner.sh RUNNER_DIRECTORY; drain its jobs before migrating}
    script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cd "$directory"
    test -f .runner
    layout=$("$HOME/Library/Application Support/XcodeRunnerKit/bin/xcode-runner" host storage configure --json)
    python3 - "$layout" <<'PY'
import json, os, sys
with open('.runner', encoding='utf-8-sig') as file:
    registered = json.load(file).get('workFolder')
expected = os.path.realpath(os.path.join(json.loads(sys.argv[1])['workDirectory'], os.path.basename(os.getcwd())))
if not isinstance(registered, str) or not os.path.isabs(registered) or os.path.realpath(registered) != expected:
    raise SystemExit(f"Runner work folder does not match the current host storage. Reconfigure this runner with --work '{expected}' before enabling it.")
PY
    # The host starts runners in its runners folder, and moves those in the legacy folder there when it starts.
    runners_root=$(python3 -c 'import json, os, sys; print(os.path.realpath(json.load(sys.stdin)["runnersRoot"]))' <<< "$layout")
    legacy_root=$(cd "$HOME/Library/XcodeRunnerKit/runners" 2>/dev/null && pwd -P || true)
    parent=$(cd .. && pwd -P)
    if [[ "$parent" != "$runners_root" && "$parent" != "$legacy_root" ]]; then
        echo "The host only starts runners in $runners_root. Install this runner there before enabling it." >&2
        exit 1
    fi
    if [[ "$parent" != "$runners_root" && -e "$runners_root/$(basename "$PWD")" ]]; then
        echo "$runners_root already has a runner named $(basename "$PWD"), so the host cannot move this one there." >&2
        exit 1
    fi
    install -m 755 bin/runsvc.sh runsvc.sh.new
    trap 'rm -f runsvc.sh.new' EXIT
    if [[ -f .service ]]; then
        plist=$(cat .service)
        label=$(python3 - "$plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["Label"])
PY
    )
        cp -p .service .service.before-host
        cp -p "$plist" "$plist.before-host"
        service="gui/$(id -u)/$label"
        python3 "$script_directory/stop-runner-service.py" "$service" --runner-directory "$PWD"
        rm "$plist" .service
    fi
    mv runsvc.sh.new runsvc.sh
    touch .xcode-runner-host
    if [[ "$parent" == "$runners_root" ]]; then
        printf 'Opted in %s; the common host discovers it within two seconds.\n' "$PWD"
    else
        printf 'Opted in %s; restart the host to move it to %s and start it.\n' "$PWD" "$runners_root"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    exec python3 "$(dirname "$0")/lock-host-storage.py" "$0" enable_hosted_runner "$@"
fi
