#!/usr/bin/env bash
# Sourced by toggle-*.sh: one lock per window makes the open check and the launch a single step.

window_lock() {
    local lock_file="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/mugen-shell/$1.lock"
    mkdir -p "$(dirname "$lock_file")"
    exec 9>"$lock_file"
    flock 9
}

window_unlock() {
    exec 9>&-
}

window_pattern() {
    printf 'quickshell[^ ]* -p .*/%s' "$1"
}

window_is_open() {
    pgrep -u "$(id -u)" -f "$(window_pattern "$1")" >/dev/null 2>&1
}

window_close() {
    pkill -u "$(id -u)" -f "$(window_pattern "$1")"
}

# Returns once the child has exec'd: until then it carries this script's argv and pgrep cannot see it.
window_launch() {
    local shell_path=$1 pid argv deadline=$((SECONDS + 5))
    setsid nohup quickshell -p "$shell_path" -d >/dev/null 2>&1 9>&- &
    pid=$!
    disown 2>/dev/null || true
    while ((SECONDS < deadline)); do
        [[ -d /proc/$pid ]] || return 0
        argv=$(tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline")
        [[ "$argv" == *"$shell_path"* ]] && return 0
        [[ -z "$argv" && "$(sed 's/.*) //; s/ .*//' "/proc/$pid/stat" 2>/dev/null)" == Z ]] && return 0
        sleep 0.02
    done
}
