#!/usr/bin/env bash
# Usage: idle_inhibitor.sh [on|off|toggle]  (on keeps the screen awake by stopping hypridle)

set -uo pipefail

case "${1:-toggle}" in
    on)
        systemctl --user stop hypridle.service
        ;;
    off)
        systemctl --user start hypridle.service
        ;;
    toggle)
        if systemctl --user is-active --quiet hypridle.service; then
            systemctl --user stop hypridle.service
        else
            systemctl --user start hypridle.service
        fi
        ;;
    *)
        echo "usage: $0 [on|off|toggle]" >&2
        exit 2
        ;;
esac
