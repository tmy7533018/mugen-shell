pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland

// Every Hyprland dispatch must route through here: under a Lua config Hyprland evaluates
// the argument as Lua, so the legacy string form is rejected and hl.dsp.* is required.
Item {
    id: root

    // Only children Hyprland spawns inherit this; the bar comes from systemd, so the probe is what settles it.
    property bool isLua: Quickshell.env("HYPR_CONFIG_LUA") === "1"
    property bool probed: false
    readonly property bool settled: root.isLua || root.probed
    property var deferred: []

    function whenSettled(fn) {
        if (root.settled) fn()
        else root.deferred.push(fn)
    }

    function _settle() {
        root.probed = true
        const queued = root.deferred
        root.deferred = []
        for (const dispatch of queued) dispatch()
    }

    function esc(s) {
        return String(s).replace(/\\/g, "\\\\").replace(/"/g, "\\\"").replace(/\n/g, "\\n").replace(/\r/g, "\\r")
    }

    function exec(cmd) {
        root.whenSettled(() => root.isLua
            ? Hyprland.dispatch("hl.dsp.exec_cmd(\"" + root.esc(cmd) + "\")")
            : Hyprland.dispatch("exec " + cmd))
    }

    // Reads isLua now; callers own the Process, so build the argv inside whenSettled.
    function execArgv(cmd) {
        if (root.isLua) return ["hyprctl", "dispatch", "hl.dsp.exec_cmd(\"" + root.esc(cmd) + "\")"]
        return ["hyprctl", "dispatch", "exec", cmd]
    }

    function workspace(id) {
        root.whenSettled(() => root.isLua
            ? Hyprland.dispatch("hl.dsp.focus({ workspace = " + id + " })")
            : Hyprland.dispatch("workspace " + id))
    }

    function exit() {
        root.whenSettled(() => root.isLua
            ? Hyprland.dispatch("hl.dsp.exit()")
            : Hyprland.dispatch("exit"))
    }

    Process {
        id: probe
        command: ["hyprctl", "systeminfo"]
        running: true
        stdout: SplitParser {
            onRead: line => {
                if (line.indexOf("configProvider:") !== -1 && line.split(":")[1].trim() === "lua") {
                    root.isLua = true
                    root._settle()
                }
            }
        }
        onExited: root._settle()
    }

    // ai/internal/hypr/focus.go gives the same probe 3s; past that Hyprland is wedged and queueing helps nobody.
    Timer {
        interval: 3000
        running: !root.settled
        onTriggered: root._settle()
    }

    // Probed once at startup like isLua: starts false and only ever upgrades to true.
    property bool hasXdgTerminalExec: false
    property bool terminalProbed: false
    property var terminalDeferred: []

    Process {
        id: xdgTerminalExecProbe
        command: ["sh", "-c", "command -v xdg-terminal-exec"]
        running: true
        onExited: (code) => {
            if (code === 0) root.hasXdgTerminalExec = true
            root.terminalProbed = true
            const queued = root.terminalDeferred
            root.terminalDeferred = []
            for (const launch of queued) launch()
        }
    }

    readonly property var _terminalExecFlags: ({
        "kitty": "",
        "foot": "",
        "wezterm": "start --",
        "gnome-terminal": "--",
        "konsole": "-e",
        "xterm": "-e",
        "alacritty": "-e"
    })

    readonly property string defaultTerminal: "kitty"

    function _terminalBin(terminalCmd) {
        let bin = String(terminalCmd || root.defaultTerminal).trim().split(/\s+/)[0]
        let home = Quickshell.env("HOME")
        return home ? bin.replace(/^(~|\$HOME|\$\{HOME\})(?=\/)/, () => home) : bin
    }

    function _terminalFlag(terminalCmd) {
        let name = root._terminalBin(terminalCmd).split("/").pop()
        return root._terminalExecFlags.hasOwnProperty(name) ? root._terminalExecFlags[name] : "-e"
    }

    function _shellQuote(text) {
        return "'" + String(text).replace(/'/g, "'\\''") + "'"
    }

    function terminalCommand(terminalCmd, cmd) {
        let quoted = root._shellQuote(cmd)
        let bin = root._terminalBin(terminalCmd)
        let chosenInSettings = bin !== root.defaultTerminal
        if (root.hasXdgTerminalExec && !chosenInSettings)
            return "xdg-terminal-exec sh -c " + quoted
        let flag = root._terminalFlag(terminalCmd)
        let program = /^[\w.\/+-]+$/.test(bin) ? bin : root._shellQuote(bin)
        let launch = flag.length > 0 ? (program + " " + flag + " sh -c " + quoted) : (program + " sh -c " + quoted)
        let missing = root._shellQuote("Terminal not found: " + bin)
        return "sh -c " + root._shellQuote("command -v " + root._shellQuote(bin) + " >/dev/null 2>&1 || { "
            + "command -v notify-send >/dev/null 2>&1 && notify-send -a mugen-shell Launcher " + missing + "; exit 1; }; exec " + launch)
    }

    // Runs cmd in the user's terminal for a Terminal=true .desktop entry.
    function execInTerminal(terminalCmd, cmd) {
        if (!root.terminalProbed) {
            root.terminalDeferred.push(() => root.execInTerminal(terminalCmd, cmd))
            return
        }
        root.exec(root.terminalCommand(terminalCmd, cmd))
    }

    // Argv prefix for callers building their own execDetached argv with positional args.
    function terminalArgvPrefix(terminalCmd) {
        let bin = root._terminalBin(terminalCmd)
        if (root.hasXdgTerminalExec && bin === root.defaultTerminal) return ["xdg-terminal-exec"]
        let flag = root._terminalFlag(terminalCmd)
        let launch = flag.length > 0 ? [bin].concat(flag.split(/\s+/)) : [bin]
        let guard = "command -v \"$1\" >/dev/null 2>&1 || { command -v notify-send >/dev/null 2>&1 && notify-send -a mugen-shell Launcher \"Terminal not found: $1\"; exit 1; }; exec \"$@\""
        return ["sh", "-c", guard, "sh"].concat(launch)
    }
}
