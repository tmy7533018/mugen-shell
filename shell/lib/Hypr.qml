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

    function _unquote(word) {
        return word.replace(/\\(.)|"((?:[^"\\]|\\.)*)"|'([^']*)'/g, (match, escaped, inDouble, inSingle) => {
            if (escaped !== undefined) return escaped
            return inDouble !== undefined ? inDouble.replace(/\\(["\\$`])/g, "$1") : inSingle
        })
    }

    function _expandHome(word) {
        let home = Quickshell.env("HOME")
        return home ? word.replace(/^([^=]*=)?(~|\$HOME|\$\{HOME\})(?=\/)/, (match, option) => (option || "") + home) : word
    }

    function _terminalWords(terminalCmd) {
        let text = String(terminalCmd || root.defaultTerminal).trim()
        let quotesBalance = /^(?:[^"'\\]|\\.|"(?:[^"\\]|\\.)*"|'[^']*')*$/.test(text)
        let words = quotesBalance
            ? (text.match(/(?:[^\s"'\\]|\\.|"(?:[^"\\]|\\.)*"|'[^']*')+/g) || [""]).map(root._unquote)
            : text.split(/\s+/)
        return words.map(root._expandHome)
    }

    function _terminalBin(terminalCmd) {
        return root._terminalWords(terminalCmd)[0]
    }

    function _terminalExtraArgs(terminalCmd) {
        let extras = root._terminalWords(terminalCmd).slice(1)
        let execAt = extras.findIndex(word => ["-e", "--", "-x"].indexOf(word) !== -1)
        return execAt === -1 ? extras : extras.slice(0, execAt)
    }

    // wezterm rejects -n, --skip-config, --config and --config-file after the subcommand.
    function _weztermGlobalCount(extras) {
        let count = 0
        while (count < extras.length) {
            if (/^(-n|--skip-config|--config(-file)?=.*)$/.test(extras[count])) count += 1
            else if (/^--config(-file)?$/.test(extras[count])) count += 2
            else break
        }
        return count
    }

    function _weztermLaunchArgs(extras) {
        let globalCount = root._weztermGlobalCount(extras)
        let globals = extras.slice(0, globalCount)
        let startArgs = extras.slice(globalCount)
        if (startArgs[0] === "start") startArgs.shift()
        let beforeLast = startArgs[startArgs.length - 2]
        let lastIsOptionValue = /^-[^=]*$/.test(beforeLast)
        if (beforeLast !== undefined && startArgs[startArgs.length - 1] === "start" && !lastIsOptionValue) startArgs.pop()
        return globals.concat(["start"], startArgs, ["--"])
    }

    function _terminalLaunchArgs(terminalCmd) {
        let extras = root._terminalExtraArgs(terminalCmd)
        let flag = root._terminalFlag(terminalCmd)
        if (flag === "start --") return root._weztermLaunchArgs(extras)
        return flag.length > 0 ? extras.concat([flag]) : extras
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
        let chosenInSettings = bin !== root.defaultTerminal || root._terminalExtraArgs(terminalCmd).length > 0
        if (root.hasXdgTerminalExec && !chosenInSettings)
            return "xdg-terminal-exec sh -c " + quoted
        let program = /^[\w.\/+-]+$/.test(bin) ? bin : root._shellQuote(bin)
        let words = root._terminalLaunchArgs(terminalCmd).map(w => /^[\w.\/+=:,@%-]+$/.test(w) ? w : root._shellQuote(w))
        let launch = [program].concat(words, ["sh", "-c", quoted]).join(" ")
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
        if (root.hasXdgTerminalExec && bin === root.defaultTerminal && root._terminalExtraArgs(terminalCmd).length === 0) return ["xdg-terminal-exec"]
        let launch = [bin].concat(root._terminalLaunchArgs(terminalCmd))
        let guard = "command -v \"$1\" >/dev/null 2>&1 || { command -v notify-send >/dev/null 2>&1 && notify-send -a mugen-shell Launcher \"Terminal not found: $1\"; exit 1; }; exec \"$@\""
        return ["sh", "-c", guard, "sh"].concat(launch)
    }
}
