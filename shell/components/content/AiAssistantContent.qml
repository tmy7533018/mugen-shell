import Quickshell
import QtQuick
import QtQuick.Layouts
import Qt5Compat.GraphicalEffects
import Quickshell.Io
import "../../lib" as Theme
import "../common" as Common
import "./ai" as Ai

FocusScope {
    id: root

    required property var modeManager
    property var theme
    property var icons
    property var settingsManager
    property var aiBackend: localBackend
    property bool isStandalone: false

    Theme.AiBackend { id: localBackend }
    readonly property string _baseUrl: aiBackend.baseUrl
    readonly property var _transportArgs: aiBackend.transportArgs

    readonly property var requiredBarSize: ({
        "height": modeManager.scale(60),
        "leftMargin": modeManager.sideMargin(620),
        "rightMargin": modeManager.sideMargin(620),
        "topMargin": modeManager.normalBarSize.topMargin,
        "bottomMargin": modeManager.normalBarSize.bottomMargin
    })

    property bool streaming: false
    property bool stopRequested: false
    // Bar.qml blocks its auto-close timer on this, so closing never eats unsent text.
    readonly property bool hasDraft: (inputField.text.trim().length > 0 || inputField.preeditText.length > 0) && !displayingResponse
    property bool aiAvailable: false
    property bool hasModel: false
    property bool healthChecked: false
    // /health status verbatim: "ok", "no_model" (nothing configured) or
    // "provider_unavailable" (a model is set but its backend did not answer).
    property string healthStatus: ""
    property int currentConvId: 0
    property bool sentToNewConv: false
    property bool replyStarted: false
    // The backend drops the conversation an unanswered first turn opened, and a stopped stream never hears so.
    readonly property bool droppedFirstTurn: stoppedUnanswered && sentToNewConv

    property string sentText: ""
    readonly property bool stoppedUnanswered: stopRequested && !replyStarted
    property string draftForYura: ""

    IpcHandler {
        target: "ai"
        // Pulled by Yura after toggleFrom: an argument would show in the world-readable /proc/<pid>/cmdline.
        function take_draft(): string {
            const draft = root.draftForYura
            root.draftForYura = ""
            return JSON.stringify(draft)
        }
    }

    // A finished reply parks in its own layer: a read-only field would turn the input method off for the first key.
    property string responseDisplay: ""
    property bool displayingResponse: false

    // Set from a tool_confirm SSE event. Shape: { confirm_id, name, arguments }.
    property var pendingConfirm: null

    readonly property string idlePlaceholder: {
        if (!healthChecked) return "Ask anything…"
        if (!aiAvailable) return "mugen-ai is not running"
        if (healthStatus === "provider_unavailable") return "Model provider unreachable"
        if (!hasModel) return "No model — Settings → Yura → Model"
        return "Ask anything…"
    }
    readonly property bool isThinking: streaming && responseDisplay.length === 0

    readonly property string activePlaceholder: {
        if (isThinking) return "thinking"
        if (responseDisplay.length > 0) {
            return Theme.ChatText.mdFlat(responseDisplay)
        }
        return idlePlaceholder
    }

    // Returns false when nothing was sent and the caller still holds the text.
    function sendMessage(text) {
        if (!text || streaming || chatProcess.running) return false
        if (!aiAvailable || !hasModel) return false
        responseDisplay = ""
        displayingResponse = false
        stopRequested = false
        sentText = text
        sentToNewConv = currentConvId === 0
        replyStarted = false
        streaming = true
        // Empty string falls back to the backend's registry default.
        let modelChoice = (settingsManager && settingsManager.barAiModel) ? settingsManager.barAiModel : ""
        let thinking = settingsManager ? settingsManager.barThinking : false
        chatProcess.payload = JSON.stringify({
            message: text,
            conversation_id: currentConvId,
            model: modelChoice,
            thinking: thinking
        })
        chatProcess.running = true
        return true
    }

    function stopStreaming() {
        if (!streaming) return
        stopRequested = true
        chatProcess.signal(15) // SIGTERM
        streaming = false
        // The backend reads the disconnect as a denial, so the strip goes too.
        pendingConfirm = null
    }

    function finishStream(exitCode) {
        streaming = false
        // A timed-out stream can leave the strip up on a prompt the backend already abandoned.
        pendingConfirm = null
        // A stop is a SIGTERM, so curl's non-zero exit says nothing about the connection.
        if (exitCode !== 0 && !stopRequested) {
            responseDisplay = responseDisplay.length === 0
                ? "[connection failed]"
                : responseDisplay + " [connection failed]"
        }
        if (droppedFirstTurn) currentConvId = 0
        stopRequested = false
        const typedMeanwhile = inputField.text.length > 0 || inputField.preeditText.length > 0
        if (responseDisplay.length > 0 && !typedMeanwhile) {
            parkedReply.text = Theme.ChatText.mdFlat(responseDisplay)
            parkedReply.deselect()
            // The tail is where the streamed line left off.
            parkedReply.cursorPosition = parkedReply.length
            displayingResponse = true
            inputField.forceActiveFocus()
        }
    }

    // Fire-and-forget: a lapsed prompt just 404s harmlessly.
    function resolveConfirm(approved) {
        if (!pendingConfirm) return
        confirmProcess.payload = JSON.stringify({
            confirm_id: pendingConfirm.confirm_id,
            approved: approved
        })
        confirmProcess.running = true
        pendingConfirm = null
    }

    function dismissParked() {
        if (!displayingResponse) return
        displayingResponse = false
        responseDisplay = ""
        parkedReply.text = ""
    }

    function copyParked() {
        if (parkedReply.selectedText.length > 0) parkedReply.copy()
        else Quickshell.clipboardText = parkedReply.text
    }

    function newChat() {
        if (streaming) stopStreaming()
        currentConvId = 0
        responseDisplay = ""
        displayingResponse = false
        inputField.text = ""
        // Backend auto-creates a conversation on the first user message.
    }

    Connections {
        target: modeManager
        function onCurrentModeChanged() {
            if (modeManager.isMode("ai")) {
                // Bar = quick-question entry; long chats live in the float.
                root.newChat()
                healthProcess.running = true
                focusTimer.restart()
            } else {
                if (streaming) stopStreaming()
            }
        }
    }

    Timer {
        id: focusTimer
        interval: 200
        repeat: false
        onTriggered: {
            if (root.aiAvailable && modeManager.isMode("ai")) inputField.forceActiveFocus()
        }
    }

    // The input stays disabled until /health answers, which can land after the open's focus attempt.
    onAiAvailableChanged: if (aiAvailable && hasModel && modeManager.isMode("ai")) focusTimer.restart()
    onHasModelChanged: if (aiAvailable && hasModel && modeManager.isMode("ai")) focusTimer.restart()


    MouseArea {
        anchors.fill: parent
        z: 1.5
        enabled: modeManager.isMode("ai") && !root.isStandalone
        visible: enabled
        hoverEnabled: true
        onClicked: modeManager.closeAllModes()
        onPositionChanged: {
            if (modeManager.isMode("ai")) modeManager.bump()
        }
    }

    Item {
        id: panel
        anchors.fill: parent
        // Sit inside the rounded bar surface (requiredBarSize.leftMargin + 20).
        anchors.leftMargin: modeManager.sideMargin(640)
        anchors.rightMargin: modeManager.sideMargin(640)
        z: 3
        opacity: 0
        visible: true

        states: State {
            name: "visible"
            when: modeManager.isMode("ai")
            PropertyChanges { target: panel; opacity: 1.0 }
        }

        transitions: [
            Transition {
                from: ""
                to: "visible"
                SequentialAnimation {
                    PauseAnimation { duration: Theme.Motion.fast }
                    NumberAnimation { property: "opacity"; duration: Theme.Motion.standard; easing.type: Easing.InOutCubic }
                }
            },
            Transition {
                from: "visible"
                to: ""
                NumberAnimation { property: "opacity"; duration: Theme.Motion.fast; easing.type: Easing.OutCubic }
            }
        ]

        RowLayout {
            anchors.fill: parent
            anchors.topMargin: modeManager.scale(8)
            anchors.bottomMargin: modeManager.scale(8)
            spacing: modeManager.scale(12)

            Item {
                id: orbSlot
                Layout.preferredWidth: modeManager.scale(36)
                Layout.preferredHeight: modeManager.scale(36)
                Layout.alignment: Qt.AlignVCenter

                Ai.AmbientOrb {
                    anchors.fill: parent
                    orbColor: root.theme ? root.theme.glowTertiary : Qt.rgba(0.95, 0.72, 0.74, 0.9)
                    streaming: root.streaming
                    breathEnabled: root.settingsManager ? root.settingsManager.yuraIdleBreath : true
                    haloScale: 1.25
                    haloOpacity: orbHover.containsMouse ? 0.75 : 0.5
                    corePointCount: 48
                    coreWaveAmplitude: 0.5
                    haloPointCount: 32
                    haloWaveAmplitude: 1.0
                    idleBreathPeak: 1.14
                    idleBreathDuration: 950

                    Behavior on haloOpacity { NumberAnimation { duration: Theme.Motion.fast } }
                }

                MouseArea {
                    id: orbHover
                    anchors.fill: parent
                    anchors.margins: -modeManager.scale(4)
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    enabled: !root.isStandalone
                    onClicked: {
                        // Must read coords before closeAllModes shrinks the bar.
                        const p = orbSlot.mapToItem(null, 0, 0)
                        modeManager.closeAllModes()
                        root.draftForYura = root.stoppedUnanswered ? root.sentText : ""
                        Theme.Hypr.exec("qs -p " + Quickshell.shellDir + "/yura-shell.qml ipc call yura toggleFrom "
                            + Math.round(p.x) + " " + Math.round(p.y) + " " + Math.round(orbSlot.width)
                            + " " + (root.droppedFirstTurn ? 0 : root.currentConvId))
                    }
                }
            }

            Rectangle {
                id: inputPill
                Layout.fillWidth: true
                Layout.preferredHeight: modeManager.scale(40)
                Layout.alignment: Qt.AlignVCenter
                radius: height / 2
                color: Qt.rgba(0.04, 0.03, 0.10, 0.55)
                border.color: inputField.activeFocus
                    ? (root.theme ? Qt.rgba(root.theme.glowPrimary.r, root.theme.glowPrimary.g, root.theme.glowPrimary.b, 0.55) : Qt.rgba(0.65, 0.55, 0.85, 0.55))
                    : Qt.rgba(0.55, 0.55, 0.75, 0.18)
                border.width: 1

                Behavior on border.color { ColorAnimation { duration: Theme.Motion.fast } }

                TextInput {
                    id: inputField
                    anchors.left: parent.left
                    anchors.right: sendIcon.left
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: modeManager.scale(20)
                    anchors.rightMargin: modeManager.scale(8)
                    color: root.theme ? root.theme.textPrimary : Qt.rgba(0.95, 0.93, 0.98, 0.95)
                    font.pixelSize: modeManager.scale(14)
                    font.family: "M PLUS 2"
                    font.letterSpacing: 0.3
                    selectByMouse: true
                    clip: true
                    verticalAlignment: TextInput.AlignVCenter
                    inputMethodHints: Qt.ImhNone
                    enabled: root.aiAvailable && root.hasModel && !root.streaming
                    cursorVisible: true
                    // Its cursor would blink under the parked reply.
                    opacity: root.displayingResponse ? 0 : 1

                    onTextChanged: if (text.length > 0) root.dismissParked()
                    onPreeditTextChanged: if (preeditText.length > 0) root.dismissParked()

                    // Single-char arrow moves rarely scroll the 1-row view.
                    readonly property int navStep: 25

                    Keys.onPressed: (event) => {
                        if (event.key === Qt.Key_Escape) {
                            modeManager.closeAllModes()
                            event.accepted = true
                            return
                        }

                        if (root.displayingResponse) {
                            // Scrolling a parked reply is reading, so auto-close must not fire.
                            modeManager.bump()
                            let pos = parkedReply.cursorPosition
                            let len = parkedReply.length
                            if (event.key === Qt.Key_Left) {
                                parkedReply.cursorPosition = Math.max(0, pos - inputField.navStep)
                                event.accepted = true
                                return
                            }
                            if (event.key === Qt.Key_Right) {
                                parkedReply.cursorPosition = Math.min(len, pos + inputField.navStep)
                                event.accepted = true
                                return
                            }
                            if (event.key === Qt.Key_Home || event.key === Qt.Key_PageUp) {
                                parkedReply.cursorPosition = 0
                                event.accepted = true
                                return
                            }
                            if (event.key === Qt.Key_End || event.key === Qt.Key_PageDown) {
                                parkedReply.cursorPosition = len
                                event.accepted = true
                                return
                            }
                            if (event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
                                event.accepted = true
                                return
                            }
                            if (event.modifiers & Qt.ControlModifier) {
                                if (event.key === Qt.Key_C) {
                                    root.copyParked()
                                    event.accepted = true
                                    return
                                }
                                if (event.key === Qt.Key_A) {
                                    parkedReply.selectAll()
                                    event.accepted = true
                                    return
                                }
                            }
                            const typed = event.text.length > 0
                            const printable = typed && !/[\u0000-\u001f\u007f]/.test(event.text)
                            if (printable) return
                            if (typed) root.dismissParked()
                            event.accepted = true
                            return
                        }

                        if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            let txt = inputField.text.trim()
                            if (txt.length > 0 && !root.streaming) {
                                if (root.sendMessage(txt)) inputField.text = ""
                            }
                            event.accepted = true
                        }
                    }

                    Common.GlowText {
                        id: placeholderText
                        anchors.fill: parent
                        verticalAlignment: Text.AlignVCenter
                        text: root.activePlaceholder
                        color: root.responseDisplay.length > 0 || root.streaming
                            ? (root.theme ? root.theme.textPrimary : Qt.rgba(0.95, 0.93, 0.98, 0.92))
                            : (root.theme ? root.theme.textFaint : Qt.rgba(0.62, 0.62, 0.72, 0.6))
                        font.pixelSize: root.isThinking
                            ? modeManager.scale(15)
                            : parent.font.pixelSize
                        font.family: "M PLUS 2"
                        font.weight: Font.Light
                        font.letterSpacing: root.isThinking ? 1.2 : 0.3
                        font.italic: !(root.responseDisplay.length > 0 && !root.isThinking)
                        // Streaming: ElideLeft keeps the latest chunk visible.
                        elide: root.streaming && root.responseDisplay.length > 0
                            ? Text.ElideLeft
                            : Text.ElideRight
                        // Hide during IME preedit, otherwise it overlaps half-typed CJK.
                        visible: parent.text.length === 0
                            && parent.preeditText.length === 0
                            && !parent.inputMethodComposing
                            && !root.displayingResponse

                        enableGlow: root.isThinking
                        glowColor: root.theme ? Qt.rgba(root.theme.glowPrimary.r, root.theme.glowPrimary.g, root.theme.glowPrimary.b, 0.55) : Qt.rgba(0.65, 0.55, 0.85, 0.55)
                        glowSamples: 18
                        glowRadius: 8
                        glowSpread: 0.35

                        Behavior on color { ColorAnimation { duration: Theme.Motion.fast } }
                        Behavior on font.letterSpacing { NumberAnimation { duration: Theme.Motion.fast; easing.type: Easing.OutCubic } }

                        SequentialAnimation on opacity {
                            id: breathAnim
                            loops: Animation.Infinite
                            running: root.isThinking && Theme.Motion.ambient
                            NumberAnimation { to: 0.45; duration: 900; easing.type: Easing.InOutSine }
                            NumberAnimation { to: 1.0; duration: 900; easing.type: Easing.InOutSine }
                        }
                        Connections {
                            target: breathAnim
                            function onRunningChanged() {
                                if (!breathAnim.running) placeholderText.opacity = 1.0
                            }
                        }
                    }
                }

                TextInput {
                    id: parkedReply
                    anchors.fill: inputField
                    visible: root.displayingResponse
                    enabled: inputField.enabled
                    readOnly: true
                    activeFocusOnPress: false
                    color: root.theme ? root.theme.textPrimary : Qt.rgba(0.95, 0.93, 0.98, 0.92)
                    font: inputField.font
                    selectByMouse: true
                    clip: true
                    verticalAlignment: TextInput.AlignVCenter
                }

                Item {
                    id: sendIcon
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.rightMargin: modeManager.scale(6)
                    width: modeManager.scale(28)
                    height: modeManager.scale(28)
                    opacity: root.displayingResponse
                        ? 0.0
                        : ((root.streaming || inputField.text.trim().length > 0) ? 1.0 : 0.4)
                    visible: opacity > 0

                    Behavior on opacity { NumberAnimation { duration: Theme.Motion.fast } }

                    Rectangle {
                        anchors.fill: parent
                        radius: width / 2
                        color: sendMouse.containsMouse
                            ? (root.theme ? Qt.rgba(root.theme.glowPrimary.r, root.theme.glowPrimary.g, root.theme.glowPrimary.b, 0.4) : Qt.rgba(0.65, 0.55, 0.85, 0.4))
                            : (root.theme ? Qt.rgba(root.theme.glowPrimary.r, root.theme.glowPrimary.g, root.theme.glowPrimary.b, 0.22) : Qt.rgba(0.65, 0.55, 0.85, 0.22))

                        Behavior on color { ColorAnimation { duration: Theme.Motion.fast } }
                    }

                    Text {
                        anchors.centerIn: parent
                        text: root.streaming ? "■" : "→"
                        color: root.theme ? root.theme.textPrimary : Qt.rgba(0.95, 0.93, 0.98, 0.95)
                        font.pixelSize: modeManager.scale(root.streaming ? 11 : 14)
                        font.family: "M PLUS 2"
                    }

                    MouseArea {
                        id: sendMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (root.displayingResponse) return
                            if (root.streaming) {
                                root.stopStreaming()
                            } else {
                                let txt = inputField.text.trim()
                                if (txt.length > 0) {
                                    if (root.sendMessage(txt)) inputField.text = ""
                                }
                            }
                        }
                    }
                }

                Ai.ConfirmStrip {
                    anchors.fill: parent
                    radius: parent.radius
                    modeManager: root.modeManager
                    theme: root.theme
                    pendingConfirm: root.pendingConfirm
                    onResolved: approved => root.resolveConfirm(approved)
                }
            }

        }
    }

    Process {
        id: confirmProcess
        property string payload: ""
        running: false
        command: ["curl", ...root._transportArgs, "-sS", "--max-time", "5", "-X", "POST",
                  root._baseUrl + "/chat/confirm",
                  "-H", "Content-Type: application/json",
                  "-d", payload]
    }

    Process {
        id: chatProcess
        property string payload: ""
        running: false
        command: ["curl", ...root._transportArgs, "-sS", "-N", "-X", "POST",
                  root._baseUrl + "/chat",
                  "-H", "Content-Type: application/json",
                  "-d", payload]

        stdout: SplitParser {
            onRead: data => {
                if (!data) return
                let line = data.trim()
                // /chat streams only data: lines, so anything else is the body of a rejected request.
                if (!line.startsWith("data:")) {
                    if (line !== "") root.responseDisplay = "[error: " + line + "]"
                    return
                }
                let jsonStr = line.substring(5).trim()
                if (!jsonStr) return
                try {
                    let obj = JSON.parse(jsonStr)
                    if (obj.conversation_id !== undefined) {
                        root.currentConvId = obj.conversation_id
                        return
                    }
                    if (obj.error) {
                        root.responseDisplay = "[error: " + obj.error + "]"
                        return
                    }
                    if (obj.tool_confirm) {
                        root.pendingConfirm = obj.tool_confirm
                        return
                    }
                    if (obj.tool_calls) root.replyStarted = true
                    if (obj.tool_result) root.pendingConfirm = null
                    // Dropped on purpose: this bar is one line and the reply already narrates the action.
                    if (obj.tool_calls || obj.tool_result) {
                        return
                    }
                    if (obj.content) {
                        root.replyStarted = true
                        root.responseDisplay += obj.content
                    }
                } catch (e) {}
            }
        }

        onExited: (exitCode) => root.finishStream(exitCode)
        // Quickshell reports a launch failure only by dropping running; exited never fires.
        onRunningChanged: { if (!chatProcess.running && root.streaming) root.finishStream(-1) }
    }

    Process {
        id: healthProcess
        running: false
        property string buf: ""
        command: ["curl", ...root._transportArgs, "-sSf", "--max-time", "2", root._baseUrl + "/health"]

        stdout: SplitParser { onRead: data => { healthProcess.buf += data } }
        onRunningChanged: { if (running) buf = "" }

        onExited: (exitCode) => {
            root.aiAvailable = (exitCode === 0)
            root.healthChecked = true
            root.healthStatus = ""
            if (exitCode === 0) {
                try {
                    let obj = JSON.parse(buf)
                    root.healthStatus = obj.status || ""
                    root.hasModel = obj.status === "ok"
                } catch (e) {}
            }
        }
    }

    Component.onCompleted: {
        if (modeManager) {
            modeManager.registerMode("ai", root)
            if (modeManager.isMode("ai")) {
                healthProcess.running = true
                focusTimer.restart()
            }
        }
    }
}
