#!/usr/bin/env bash
# Toggle the Yura settings window; --open raises an open one instead of closing it.

set -uo pipefail

# Resolved from this script's own location, so it cannot disagree with whoever launched it.
SHELL_PATH="$(dirname "$0")/../yura-settings-shell.qml"
source "$(dirname "$0")/detached-window.sh"
open_only=0
if [[ "${1:-}" == "--open" ]]; then
    open_only=1
fi

window_lock toggle-yura-settings

if window_is_open 'yura-settings-shell\.qml'; then
    window_unlock
    if [[ $open_only -eq 1 ]]; then
        "$(dirname "$0")/raise-window.sh" "Yura Settings"
    else
        window_close 'yura-settings-shell\.qml'
    fi
    exit 0
fi

window_launch "$SHELL_PATH"
