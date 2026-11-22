import QtQuick
import Quickshell.Io

QtObject {
    id: manager
    
    property string currentMode: "normal"
    property var modes: ({})
    property var settingsManager

    property real screenWidth: 1920
    readonly property real baseWidth: Metrics.baseWidth
    readonly property bool scaleFloored: screenWidth / baseWidth < Metrics.minScale
    readonly property real scaleFactor: scaleFloored ? Metrics.minScale : screenWidth / baseWidth

    function scale(value) {
        return Math.round(value * scaleFactor)
    }

    // Once the scale is floored, scale(m) no longer centres a design-width panel, so derive the margin from the panel width.
    function sideMargin(value) {
        if (!scaleFloored)
            return scale(value)
        return Math.max(0, Math.round((screenWidth - scale(baseWidth - 2 * value)) / 2))
    }

    readonly property int designBarHeight: 60
    readonly property real barScaleFactor: scaleFactor * (settingsManager ? settingsManager.barHeight : designBarHeight) / designBarHeight

    function barScale(value) {
        return Math.round(value * barScaleFactor)
    }

    readonly property var normalBarSize: ({
        "height": scale(settingsManager ? settingsManager.barHeight : 60),
        "leftMargin": scale(settingsManager ? settingsManager.barMarginH : 10),
        "rightMargin": scale(settingsManager ? settingsManager.barMarginH : 10),
        "topMargin": scale(settingsManager ? settingsManager.barMarginV : 6),
        "bottomMargin": scale(settingsManager ? settingsManager.barMarginV : 6)
    })
    
    property var currentBarSize: {
        if (currentMode === "normal") {
            return normalBarSize
        }
        
        var mode = modes[currentMode]
        if (mode && mode.requiredBarSize) {
            return mode.requiredBarSize
        }
        
        return normalBarSize
    }
    
    readonly property var currentModeInstance: currentMode === "normal" ? null : (modes[currentMode] || null)

    readonly property var currentSurfaceBackground: {
        var mode = currentModeInstance
        return (mode && mode.surfaceBackground) ? mode.surfaceBackground : null
    }

    function registerMode(modeName, moduleInstance) {
        if (!modeName || !moduleInstance) {
            return
        }
        
        var newModes = Object.assign({}, modes)
        newModes[modeName] = moduleInstance
        modes = newModes
    }
    
    function switchMode(newMode) {
        // IPC and the MCP panel_open tool both reach here with a caller-supplied name.
        if (knownModes.indexOf(newMode) < 0) {
            console.warn("mode: refusing unknown mode " + newMode)
            return
        }
        if (newMode === "ai" && currentMode !== "ai" && settingsManager && !settingsManager.yuraEnabled) return
        currentMode = newMode === currentMode ? "normal" : newMode
        interaction()
    }
    
    function closeAllModes() {
        currentMode = "normal"
    }
    
    function isMode(modeName) {
        return currentMode === modeName
    }

    // A notification popup is not a panel: the keyboard stays with the app under it.
    readonly property bool wantsKeyboard: currentMode !== "normal" && currentMode !== "notification-popup"

    // Bar.qml restarts the central autoCloseTimer when this fires.
    signal interaction()

    // Seed or extend app search from desktop keyboard input.
    signal launcherQueryRequested(string text, bool append)

    function bump() {
        interaction()
    }
    
    // Bar.qml's Loaders define these; any other name leaves every panel inactive.
    readonly property var knownModes: [
        "normal", "ai", "bluetooth", "brightness", "clipboard", "launcher", "music",
        "notification", "notification-popup", "powermenu", "screenshot-gallery",
        "screenshot-menu",
        "timer", "volume", "wallpaper", "weather", "wifi"
    ]

    readonly property var panelModes: knownModes.filter(m => m !== "normal" && m !== "notification-popup")
    
    // XDG_RUNTIME_DIR only: a fixed name under shared /tmp is another local user's to claim.
    property string ipcFile: Paths.runtimeDir === "" ? "" : Paths.runtimeDir + "/mugen-shell-ipc"
    // scripts/mugen-shell-ipc.sh appends here; that is how keybinds reach this manager.
    property FileView ipcWatcher: FileView {
        id: ipcFileView
        path: manager.ipcFile
        watchChanges: true
        printErrors: false

        property bool startupDrained: false

        onFileChanged: ipcWatcher.reload()
        onLoadFailed: ipcFileView.startupDrained = true

        // reload() is asynchronous: text() right after it still returns the previous contents.
        onLoaded: {
            const queued = String(ipcWatcher.text()).trim()
            const stale = !ipcFileView.startupDrained
            ipcFileView.startupDrained = true
            if (queued === "") return
            // Cleared before dispatching so the resulting write finds nothing left to replay.
            ipcWatcher.setText("")
            if (stale) return
            for (const line of queued.split("\n")) {
                const command = line.trim()
                if (command) manager.handleIpcCommand(command)
            }
        }
    }

    function handleIpcCommand(command) {
        let parts = command.trim().split(" ")
        let cmd = parts[0]
        if (!cmd || cmd.length === 0) return

        function safeSwitch(modeName) {
            if (!modeName || modeName.length === 0) return
            if (modeName === "normal") {
                closeAllModes()
                return
            }
            switchMode(modeName)
        }

        // Non-toggling, unlike safeSwitch, so repeated volume-key presses don't close the panel.
        function safeOpen(modeName) {
            if (!modeName || modeName.length === 0) return
            if (modeName === "normal") {
                closeAllModes()
                return
            }
            if (isMode(modeName)) { bump(); return }
            switchMode(modeName)
        }

        switch(cmd) {
            case "launcher-query": {
                if (parts.length < 2 || (settingsManager && !settingsManager.launcherTypeToSearch)) break
                const wasOpen = isMode("launcher")
                safeOpen("launcher")
                launcherQueryRequested(parts.slice(1).join(" "), wasOpen)
                break
            }
            case "open":
                if (parts.length > 1) safeOpen(parts[1])
                break
            case "switch":
            case "toggle":
                if (parts.length > 1) safeSwitch(parts[1])
                break
            case "close":
                closeAllModes()
                break
            default:
                safeSwitch(cmd)
                break
        }
    }
    
}
