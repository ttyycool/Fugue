#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ "${1:-}" = --dev ]; then
    shift
    if [ "${1:-}" = --new-instance ]; then
        printf 'Fugue Dev runs as one instance: its state directory and control socket are pinned.\nQuit it and run again to pick up a new build.\n' >&2
        exit 2
    fi
    dev_app="$repo_dir/.cache/dev/FugueDev.app"
    if [ ! -x "$dev_app/Contents/MacOS/FugueDev" ]; then
        sh "$repo_dir/scripts/build.sh" --dev
    fi
    # Launch through LaunchServices: Fugue Dev is then its own process for macOS privacy prompts and
    # does not inherit this shell's FUGUE_* variables. Its state directory is pinned in Info.plist.
    exec open "$dev_app" --args --cwd "$repo_dir" "$@"
fi
new_instance=false
force=false
while :; do
    case "${1:-}" in
        --new-instance) new_instance=true; shift ;;
        --force) force=true; shift ;;
        *) break ;;
    esac
done
# dist/Fugue.app has the installed app's identity (local.fugue.terminal). While another copy runs, such as
# /Applications/Fugue.app, `open` only brings that copy to the front, and --new-instance starts a second
# process sharing its preferences, /tmp/fugue-<uid> registry, agent hooks and Feishu bot. Checked before
# building, so nothing is compiled for a launch that would not happen.
if [ "$force" = false ]; then
    dist_app="$(cd "$repo_dir" && pwd -P)/dist/Fugue.app"
    for asn in $(lsappinfo find bundleid=local.fugue.terminal 2>/dev/null | grep -Eo 'ASN:0x[0-9a-fA-F]+-0x[0-9a-fA-F]+' || true); do
        running=$(lsappinfo info -only bundlepath "$asn" 2>/dev/null | sed -n 's/.*bundle path="\(.*\)".*/\1/p')
        [ -n "$running" ] || continue
        if [ "$(cd "$running" 2>/dev/null && pwd -P || printf '%s' "$running")" != "$dist_app" ]; then
            printf 'Another Fugue with the same identity (local.fugue.terminal) is running from %s.\n' "$running" >&2
            printf 'Launching dist/Fugue.app would only bring it to the front, or with --new-instance share\n' >&2
            printf 'its preferences, instance registry, agent hooks and Feishu bot.\n' >&2
            printf 'Use `sh scripts/run.sh --dev` for local builds, or add --force to launch dist/Fugue.app anyway.\n' >&2
            exit 2
        fi
    done
fi
if [ ! -x "$repo_dir/dist/Fugue.app/Contents/MacOS/Fugue" ]; then
    sh "$repo_dir/scripts/build.sh"
fi
if [ "$new_instance" = true ]; then
    open -n "$repo_dir/dist/Fugue.app" --args --cwd "$repo_dir" "$@"
else
    open "$repo_dir/dist/Fugue.app" --args --cwd "$repo_dir" "$@"
fi
