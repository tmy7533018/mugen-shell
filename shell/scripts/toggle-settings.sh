#!/usr/bin/env bash
# Toggle the floating settings window; a category switches an open one over ipc, and --open raises an open one instead of closing it.

set -uo pipefail

# Resolved from this script's own location, so it cannot disagree with whoever launched it.
SHELL_PATH="$(dirname "$0")/../settings-shell.qml"
source "$(dirname "$0")/detached-window.sh"
open_only=0
if [[ "${1:-}" == "--open" ]]; then
    open_only=1
    shift
fi
category="${1:-}"

window_lock toggle-settings

if window_is_open 'settings-shell\.qml'; then
    window_unlock
    if [[ -n "$category" ]]; then
        qs -p "$SHELL_PATH" ipc call settings openCategory "$category"
        "$(dirname "$0")/raise-window.sh" "Mugen Settings"
    elif [[ $open_only -eq 1 ]]; then
        "$(dirname "$0")/raise-window.sh" "Mugen Settings"
    else
        window_close 'settings-shell\.qml'
    fi
    exit 0
fi

if [[ -n "$category" ]]; then
    MUGEN_SETTINGS_CATEGORY="$category" window_launch "$SHELL_PATH"
else
    window_launch "$SHELL_PATH"
fi
