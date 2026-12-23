import QtQuick
import Qt5Compat.GraphicalEffects
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import "../../lib" as Theme
import "../content" as Content
import "../content/ai" as Ai
import "../ui" as UI

PanelWindow {
    id: chatWindow

    required property var yuraState
    required property var theme
    required property var icons
    required property var aiBackend
    required property var settingsManager

    property int pendingConversation: 0

    // The content loader is asynchronous, so the first hand-off lands before there is an item.
    function showConversation(convId) {
        if (contentLoader.item) contentLoader.item.showConversation(convId)
        else pendingConversation = convId
    }

    property string pendingDraft: ""

    function showDraft(text) {
        const content = contentLoader.item as Content.AiAssistantFloatingContent
        if (content) content.restoreDraft(text, [])
        else pendingDraft = text
    }

    function takeBarDraft() { barDraftProcess.running = true }

    Process {
        id: barDraftProcess
        command: ["bash", Quickshell.shellDir + "/scripts/qs-ipc.sh", "ai", "take_draft"]
        stdout: StdioCollector {
            onStreamFinished: {
                let draft = ""
                // qs prints its own warnings and errors to stdout too, ahead of the answer or instead of it.
                try { draft = JSON.parse(this.text.trim().split("\n").pop()) } catch (e) {}
                if (draft) chatWindow.showDraft(draft)
            }
        }
    }

    color: "transparent"

    visible: false
    screen: chatWindow.screenByName(chatWindow.settingsManager ? chatWindow.settingsManager.initialDisplayMonitor : "")
    // Quickshell never re-creates a layer surface the compositor closed because its output went away.
    onScreenChanged: Qt.callLater(chatWindow.restoreClosedSurface)
    function restoreClosedSurface() {
        if (chatWindow.visible || !chatWindow.yuraState.expanded || !Quickshell.screens.some(s => s === chatWindow.screen && s.name !== "")) return
        chatWindow.visible = false
        chatWindow.visible = true
    }

    function screenByName(name) {
        if (!name || name === "") return Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
        for (let i = 0; i < Quickshell.screens.length; i++) {
            if (Quickshell.screens[i].name === name) return Quickshell.screens[i]
        }
        return Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
    }

    Connections {
        target: yuraState
        function onExpandedChanged() {
            if (yuraState.expanded) {
                chatWindow.visible = true
                chatHideTimer.stop()
                chatWindow.keysWanted = true
                chatWindow.setBarPanelOpen(true)
                if (chatWindow.yuraState.flyFromX < 0) chatWindow.askOrbHome("launch")
            } else {
                chatHideTimer.restart()
                chatWindow.keysWanted = false
                const content = contentLoader.item as Content.AiAssistantFloatingContent
                if (content) content.modelDropdownOpen = false
            }
        }
    }

    function hideWhenLanded() {
        // Hiding while the orb is still flying home eats it mid-air; the round trip can outlast the timer.
        if (flying) {
            chatHideTimer.restart()
            return
        }
        visible = false
    }

    Timer {
        id: chatHideTimer
        interval: 1300
        onTriggered: chatWindow.hideWhenLanded()
    }

    anchors {
        top: true
        bottom: true
        left: true
        right: true
    }

    // Ignore, not zero: the window must start at the true screen origin for bar-relative fly coords.
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.layer: WlrLayer.Top
    // Exclusive holds the keys against follow_mouse; dropping to OnDemand hands them to the window under the pointer.
    WlrLayershell.keyboardFocus: !yuraState.expanded
        ? WlrKeyboardFocus.None
        : (chatWindow.keysWanted ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.OnDemand)

    property bool keysWanted: false

    property bool flying: false

    // mugen-shell.lua posts this for every press, non-consuming, since the panel no longer sees presses that miss it.
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "custom" && event.data === "mugen-shell:pointer-press" && !chatHover.hovered)
                chatWindow.keysWanted = false
        }
    }

    mask: Region {
        x: chatBox.x
        y: chatBox.y
        width: chatBox.width
        height: chatBox.height
    }

    property bool _sizeReady: false

    readonly property int autoCollapseMin:
        chatWindow.settingsManager ? chatWindow.settingsManager.yuraAutoCollapseMin : 0
    readonly property bool autoCollapseArmed: yuraState.expanded
        && chatWindow.autoCollapseMin > 0
        && !(contentLoader.item && contentLoader.item.streaming)

    // restart() severs a running: binding for good, so the timer is driven from here alone.
    function noteActivity() {
        if (chatWindow.autoCollapseArmed) idleCollapse.restart()
    }

    onAutoCollapseArmedChanged: {
        if (chatWindow.autoCollapseArmed) idleCollapse.restart()
        else idleCollapse.stop()
    }

    // A fresh yura-shell can't be mid-stream, so clear a glow left by a process that died streaming.
    Component.onCompleted: {
        Theme.Hypr.exec("bash " + Quickshell.shellDir + "/scripts/qs-ipc.sh yura set_thinking false")
        chatWindow.setBarPanelOpen(false)
        chatWindow.noteActivity()
    }

    function setBarPanelOpen(on) {
        Theme.Hypr.exec("bash " + Quickshell.shellDir + "/scripts/qs-ipc.sh yura set_panel_open " + (on ? "true" : "false"))
    }

    property string orbHomePurpose: ""

    function askOrbHome(purpose) {
        chatWindow.orbHomePurpose = purpose
        if (!orbHomeProcess.running) orbHomeProcess.running = true
    }

    Process {
        id: orbHomeProcess
        command: ["bash", Quickshell.shellDir + "/scripts/qs-ipc.sh", "yura", "orb_home"]
        stdout: StdioCollector {
            onStreamFinished: {
                const state = chatWindow.yuraState
                const wantsReturn = chatWindow.orbHomePurpose === "return"
                const parts = this.text.trim().split(/\s+/)
                const x = parts.length === 3 ? parseFloat(parts[0]) : NaN
                const y = parts.length === 3 ? parseFloat(parts[1]) : NaN
                const s = parts.length === 3 ? parseFloat(parts[2]) : NaN
                if (isNaN(x) || isNaN(y) || isNaN(s) || s <= 0) {
                    if (wantsReturn) chatWindow.setBarPanelOpen(false)
                    return
                }
                state.homeX = x
                state.homeY = y
                state.homeSize = s
                if (wantsReturn) chatWindow.startReturnFlight()
                else chatWindow.startLaunchFlight()
            }
        }
    }

    function beginFlight(returning) {
        flyAnim.stop()
        returnAnim.stop()
        flyOrb.returning = returning
        flyOrb.px = 0
        flyOrb.py = 0
        flyOrb.opacity = 1
        flyOrb.shown = true
        chatWindow.flying = true
        if (returning) returnAnim.restart()
        else flyAnim.restart()
    }

    function cancelFlight() {
        flyAnim.stop()
        returnAnim.stop()
        flyOrb.shown = false
        flyOrb.opacity = 1
        flyOrb.returning = false
        chatWindow.flying = false
    }

    function startReturnFlight() {
        if (chatWindow.yuraState.expanded) return
        chatWindow.beginFlight(true)
    }

    function startLaunchFlight() {
        const state = chatWindow.yuraState
        if (!state.expanded) return
        state.flyFromX = state.homeX
        state.flyFromY = state.homeY
        state.flyFromSize = state.homeSize
        chatWindow.beginFlight(false)
    }

    function syncScreenSize() {
        if (chatWindow.width <= 0 || chatWindow.height <= 0) return
        yuraState.screenWidth = chatWindow.width
        yuraState.screenHeight = chatWindow.height
        if (!chatWindow._sizeReady) {
            chatWindow._sizeReady = true
            if (yuraState.expanded) chatWindow.runOpenAnim()
        }
    }

    function runOpenAnim() {
        panelSlideIn.restart()
        panelFadeIn.restart()
    }

    onWidthChanged: syncScreenSize()
    onHeightChanged: syncScreenSize()

    QtObject {
        id: stubModeManager
        property string currentMode: "ai"
        function scale(v) { return v }
        function bump() {}
        function isMode(name) { return name === "ai" }
        function closeAllModes() { yuraState.close() }
        function registerMode(name, instance) {}
    }

    Item {
        id: chatBox

        y: yuraState.panelRestY
        width: yuraState.panelWidth
        height: yuraState.panelHeight
        opacity: 0
        visible: opacity > 0.01

        Component.onCompleted: x = yuraState.panelHiddenX

        // Passive, so re-taking the keyboard still lets taps reach the input field underneath.
        TapHandler {
            onPressedChanged: if (pressed) {
                chatWindow.keysWanted = true
                chatWindow.noteActivity()
            }
        }

        NumberAnimation {
            id: panelSlideIn
            target: chatBox
            property: "x"
            to: yuraState.panelRestX
            duration: Theme.Motion.drift
            easing.type: Easing.InOutCubic
            // A running animation keeps the 'to' it started with, so a width or side change mid-slide lands here.
            onFinished: chatBox.x = chatWindow.yuraState.panelRestX
        }
        NumberAnimation {
            id: panelSlideOut
            target: chatBox
            property: "x"
            to: yuraState.panelHiddenX
            duration: Theme.Motion.drift
            easing.type: Easing.InOutCubic
            onFinished: chatBox.x = chatWindow.yuraState.panelHiddenX
        }
        NumberAnimation {
            id: panelFadeIn
            target: chatBox
            property: "opacity"
            to: 1.0
            duration: Theme.Motion.slow
            easing.type: Easing.InOutCubic
        }
        NumberAnimation {
            id: panelFadeOut
            target: chatBox
            property: "opacity"
            to: 0
            duration: Theme.Motion.slow
            easing.type: Easing.InOutCubic
        }

        Connections {
            target: yuraState
            function onExpandedChanged() {
                if (yuraState.expanded) {
                    panelSlideOut.stop()
                    panelFadeOut.stop()
                    if (chatWindow._sizeReady) chatWindow.runOpenAnim()
                } else {
                    panelSlideIn.stop()
                    panelFadeIn.stop()
                    panelSlideOut.restart()
                    panelFadeOut.restart()
                }
            }
            function onPanelRestXChanged() {
                if (chatWindow.yuraState.expanded && chatWindow._sizeReady && !panelSlideIn.running && !panelSlideOut.running)
                    chatBox.x = chatWindow.yuraState.panelRestX
            }
            function onPanelHiddenXChanged() {
                if (!chatWindow.yuraState.expanded && !panelSlideOut.running) chatBox.x = chatWindow.yuraState.panelHiddenX
            }
        }

        readonly property int panelRadius: 24

        layer.enabled: true
        layer.smooth: true
        layer.effect: OpacityMask {
            maskSource: Rectangle {
                width: chatBox.width
                height: chatBox.height
                radius: chatBox.panelRadius
            }
        }

        UI.MugenSurface {
            anchors.fill: parent
            theme: chatWindow.theme
            radius: chatBox.panelRadius
        }

        Loader {
            id: contentLoader
            anchors.fill: parent
            anchors.margins: 1
            asynchronous: true

            property bool everLoaded: false
            active: yuraState.expanded || everLoaded
            onLoaded: {
                everLoaded = true
                if (chatWindow.pendingConversation > 0) {
                    const convId = chatWindow.pendingConversation
                    chatWindow.pendingConversation = 0
                    chatWindow.showConversation(convId)
                }
                if (chatWindow.pendingDraft !== "") {
                    const draft = chatWindow.pendingDraft
                    chatWindow.pendingDraft = ""
                    chatWindow.showDraft(draft)
                }
            }

            sourceComponent: Content.AiAssistantFloatingContent {
                id: aiContent
                anchors.fill: parent
                modeManager: stubModeManager
                theme: chatWindow.theme
                icons: chatWindow.icons
                aiBackend: chatWindow.aiBackend
                settingsManager: chatWindow.settingsManager
                showInternalOrb: false
                orbEmptyScale: 0.48
                orbEmptyYRatio: 0.10

                onUserActivity: chatWindow.noteActivity()

                Component.onCompleted: {
                    if (chatWindow.settingsManager) {
                        sidebarCollapsed = chatWindow.settingsManager.yuraSidebarCollapsed
                    }
                    yuraState.sidebarCollapsed = sidebarCollapsed
                }

                onSidebarCollapsedChanged: {
                    const collapsed = sidebarCollapsed
                    const settings = chatWindow.settingsManager
                    yuraState.sidebarCollapsed = collapsed
                    if (settings && settings.yuraSidebarCollapsed !== collapsed) {
                        settings.yuraSidebarCollapsed = collapsed
                        settings.saveSettings()
                    }
                }
            }
        }

        Binding {
            target: yuraState
            property: "aiOrbX"
            when: contentLoader.item !== null
            value: contentLoader.item ? contentLoader.item.orbExternalX : -1
        }
        Binding {
            target: yuraState
            property: "aiOrbY"
            when: contentLoader.item !== null
            value: contentLoader.item ? contentLoader.item.orbExternalY : -1
        }
        Binding {
            target: yuraState
            property: "aiOrbSize"
            when: contentLoader.item !== null
            value: contentLoader.item ? contentLoader.item.orbExternalSize : -1
        }
        Binding {
            target: yuraState
            property: "aiDropdownOpen"
            when: contentLoader.item !== null
            value: contentLoader.item ? contentLoader.item.modelDropdownOpen : false
        }

        PanelOrb {
            id: orb
            yuraState: chatWindow.yuraState
            theme: chatWindow.theme
            settingsManager: chatWindow.settingsManager
            flying: chatWindow.flying
        }

        // Not a full-fill hoverEnabled MouseArea: it would swallow hover and leave row states dead.
        HoverHandler {
            id: chatHover
            onPointChanged: chatWindow.noteActivity()
        }

        PanelResizeHandle {
            yuraState: chatWindow.yuraState
            settingsManager: chatWindow.settingsManager
            mapTarget: chatWindow.contentItem
        }

        // With two Exclusive layers Hyprland refocuses nothing when one lets go, so yield to whoever took the keys.
        Window.onActiveChanged: if (!Window.active) chatWindow.keysWanted = false

        Keys.onPressed: (event) => {
            if (event.key === Qt.Key_Escape) {
                yuraState.close()
                event.accepted = true
            }
        }
    }

    Timer {
        id: idleCollapse
        interval: chatWindow.autoCollapseMin * 60 * 1000
        onTriggered: yuraState.close()
    }

    // Progress-driven bindings, not captured coords, so the target stays live while the loader settles.
    Item {
        id: flyOrb

        property bool shown: false
        property bool returning: false
        property real px: 0
        property real py: 0

        readonly property real targetX: yuraState.panelRestX + yuraState.orbX
        readonly property real targetY: yuraState.panelRestY + yuraState.orbY

        readonly property real originX: returning ? targetX : chatWindow.yuraState.flyFromX
        readonly property real originY: returning ? targetY : chatWindow.yuraState.flyFromY
        readonly property real originSize: returning ? chatWindow.yuraState.orbSize : chatWindow.yuraState.flyFromSize
        readonly property real destX: returning ? chatWindow.yuraState.homeX : targetX
        readonly property real destY: returning ? chatWindow.yuraState.homeY : targetY
        readonly property real destSize: returning ? chatWindow.yuraState.homeSize : chatWindow.yuraState.orbSize

        x: originX + (destX - originX) * px
        y: originY + (destY - originY) * py
        width: originSize + (destSize - originSize) * px
        height: width
        visible: shown
        z: 10

        Ai.AmbientOrb {
            anchors.fill: parent
            orbColor: chatWindow.theme ? chatWindow.theme.glowTertiary : Qt.rgba(0.95, 0.72, 0.74, 0.9)
            showHalo: false
            coreOpacity: 0.6
            corePointCount: 48
            coreWaveAmplitude: 0.5
            active: flyOrb.shown
        }
    }

    SequentialAnimation {
        id: flyAnim

        // x and y easings differ on purpose: it bends the flight path.
        ParallelAnimation {
            NumberAnimation { target: flyOrb; property: "px"; from: 0; to: 1; duration: Theme.Motion.drift; easing.type: Easing.InOutCubic }
            NumberAnimation { target: flyOrb; property: "py"; from: 0; to: 1; duration: Theme.Motion.drift; easing.type: Easing.InOutSine }
        }
        // Reveal the real orb before the stand-in fades, so its opacity Behavior runs underneath.
        ScriptAction { script: chatWindow.flying = false }
        NumberAnimation { target: flyOrb; property: "opacity"; from: 1; to: 0; duration: Theme.Motion.standard; easing.type: Easing.InOutCubic }
        ScriptAction { script: { flyOrb.shown = false; flyOrb.opacity = 1 } }
    }

    SequentialAnimation {
        id: returnAnim

        ParallelAnimation {
            NumberAnimation { target: flyOrb; property: "px"; from: 0; to: 1; duration: Theme.Motion.drift; easing.type: Easing.InOutCubic }
            NumberAnimation { target: flyOrb; property: "py"; from: 0; to: 1; duration: Theme.Motion.drift; easing.type: Easing.InOutSine }
        }
        ScriptAction { script: chatWindow.setBarPanelOpen(false) }
        NumberAnimation { target: flyOrb; property: "opacity"; from: 1; to: 0; duration: Theme.Motion.standard; easing.type: Easing.InOutCubic }
        ScriptAction { script: { flyOrb.shown = false; flyOrb.opacity = 1; flyOrb.returning = false; chatWindow.flying = false } }
    }

    Connections {
        target: yuraState
        function onFlyRequested() {
            chatWindow.beginFlight(false)
        }
        function onExpandedChanged() {
            if (yuraState.expanded) {
                // Left to land, the return flight would tell the bar the panel closed while it is open again.
                if (returnAnim.running) chatWindow.cancelFlight()
                return
            }
            if (chatWindow.flying) {
                chatWindow.cancelFlight()
                chatWindow.setBarPanelOpen(false)
                return
            }
            chatWindow.askOrbHome("return")
        }
    }

    // The bar is a separate process, so its assistant icon only learns about streaming over IPC.
    Connections {
        target: contentLoader.item
        ignoreUnknownSignals: true
        function onStreamingChanged() {
            Theme.Hypr.exec("bash " + Quickshell.shellDir + "/scripts/qs-ipc.sh yura set_thinking "
                + (contentLoader.item.streaming ? "true" : "false"))
        }
    }
}
