import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import "../../common" as Common
import "../../../lib" as Theme

Rectangle {
    id: section

    required property var theme
    required property var modeManager

    signal editConfig()

    width: parent ? parent.width : 420
    height: contentColumn.implicitHeight + 24
    color: theme ? theme.surfaceInsetSubtle : Qt.rgba(0, 0, 0, 0.25)
    radius: 20
    border.width: 1
    border.color: theme ? Qt.rgba(theme.accent.r, theme.accent.g, theme.accent.b, 0.2) : Qt.rgba(0.65, 0.55, 0.85, 0.2)

    Theme.AiBackend { id: aiBackend }

    readonly property string configPath: {
        let x = Quickshell.env("XDG_CONFIG_HOME")
        if (!x || x === "") x = Quickshell.env("HOME") + "/.config"
        return x + "/mugen-ai/config.toml"
    }
    readonly property string auditPath: {
        let x = Quickshell.env("XDG_STATE_HOME")
        if (!x || x === "") x = Quickshell.env("HOME") + "/.local/state"
        return x + "/mugen-ai/audit.log"
    }
    // The folder always has a registered handler (the file manager); the file itself may not.
    readonly property string auditDir: {
        let x = Quickshell.env("XDG_STATE_HOME")
        if (!x || x === "") x = Quickshell.env("HOME") + "/.local/state"
        return x + "/mugen-ai"
    }

    property string qsConfig: ""
    property bool loaded: false
    property bool auditEnabled: true
    property bool auditBusy: false
    property bool auditTarget: true
    property string auditStatus: ""
    property string restartStatus: ""

    function bump() {
        if (modeManager && modeManager.isMode("settings")) modeManager.bump()
    }

    Component.onCompleted: configProc.running = true

    Process {
        id: configProc
        running: false
        property string buf: ""
        command: ["curl", ...aiBackend.transportArgs, "-fsS", "--max-time", "3", aiBackend.baseUrl + "/config"]
        stdout: SplitParser { onRead: data => configProc.buf += data }
        onRunningChanged: { if (running) buf = "" }
        onExited: (exitCode) => {
            if (exitCode !== 0) { section.auditStatus = "load failed"; loadRetry.restart(); return }
            try {
                let c = JSON.parse(configProc.buf)
                section.qsConfig = (c.config && c.config.shell && c.config.shell.qs_config) || ""
                // Missing [logging] (older backend) means the auditor is always on.
                let lg = c.config && c.config.logging
                section.auditEnabled = !(lg && lg.audit === false)
                section.loaded = true
                if (section.auditStatus === "load failed") section.auditStatus = ""
            } catch (e) {
                section.auditStatus = "parse failed"
            }
        }
    }

    Timer {
        id: loadRetry
        interval: 3000
        onTriggered: if (!section.loaded) configProc.running = true
    }

    // PUT /config merges, so one field is enough and nothing edited elsewhere gets clobbered.
    function toggleAudit() {
        if (!section.loaded || auditSaveProc.running) return
        section.auditBusy = true
        section.auditTarget = !section.auditEnabled
        section.auditStatus = "saving…"
        auditSaveProc.payload = JSON.stringify({ logging: { audit: section.auditTarget } })
        auditSaveProc.running = true
        section.bump()
    }

    AiConfigPut {
        id: auditSaveProc
        backend: aiBackend
        onSavedOk: {
            section.auditEnabled = section.auditTarget
            section.auditStatus = "saved, applying…"
            auditRestartProc.running = true
        }
        onSaveFailed: {
            section.auditBusy = false
            section.auditStatus = "save failed"
        }
    }

    Process {
        id: auditRestartProc
        running: false
        command: ["curl", ...aiBackend.transportArgs, "-fsS", "--max-time", "3",
                  "-X", "POST", aiBackend.baseUrl + "/config/restart"]
        onExited: (exitCode) => {
            section.auditBusy = false
            section.auditStatus = exitCode === 0 ? "applied" : "applied (restart pending)"
        }
    }

    YuraServiceRestart {
        id: serviceRestartProc
        onResult: ok => section.restartStatus = ok ? "restarted" : "restart failed"
    }

    function restartService() {
        if (serviceRestartProc.running) return
        section.restartStatus = "restarting mugen-ai…"
        serviceRestartProc.running = true
    }

    Process { id: openProc; running: false }

    function openPath(path) {
        openProc.running = false
        openProc.command = ["xdg-open", path]
        openProc.running = true
    }

    component InfoRow: RowLayout {
        property string title: ""
        property string value: ""
        Layout.fillWidth: true
        spacing: 12

        Text {
            Layout.preferredWidth: 128
            text: parent.title
            color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.90)
            font.pixelSize: 12
            font.family: "M PLUS 2"
            font.letterSpacing: 0.5
        }

        Text {
            Layout.fillWidth: true
            text: parent.value
            color: section.theme ? section.theme.textPrimary : Qt.rgba(0.92, 0.92, 0.96, 0.90)
            font.pixelSize: 11
            font.family: "M PLUS 2"
            elide: Text.ElideMiddle
            horizontalAlignment: Text.AlignRight
        }
    }

    ColumnLayout {
        id: contentColumn
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 12
        spacing: 12

        Text {
            text: "Advanced"
            color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.90)
            font.pixelSize: 12
            font.family: "M PLUS 2"
            font.letterSpacing: 0.5
        }

        InfoRow { title: "Backend socket"; value: aiBackend.socketPath || "—" }
        InfoRow { title: "Quickshell config"; value: section.qsConfig || "—" }

        RowLayout {
            Layout.fillWidth: true
            spacing: 12

            Text {
                Layout.preferredWidth: 128
                text: "Config file"
                color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.90)
                font.pixelSize: 12
                font.family: "M PLUS 2"
                font.letterSpacing: 0.5
            }

            Text {
                Layout.fillWidth: true
                text: section.configPath
                color: section.theme ? section.theme.textFaint : Qt.rgba(0.62, 0.62, 0.72, 0.65)
                font.pixelSize: 10
                font.family: "M PLUS 2"
                elide: Text.ElideMiddle
                horizontalAlignment: Text.AlignRight
            }

            Common.ActionButton {
                theme: section.theme
                label: "Open folder"
                onClicked: { section.editConfig(); section.bump() }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 12

            Text {
                Layout.preferredWidth: 128
                text: "Audit log"
                color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.90)
                font.pixelSize: 12
                font.family: "M PLUS 2"
                font.letterSpacing: 0.5
            }

            Text {
                Layout.fillWidth: true
                text: section.auditPath
                color: section.theme ? section.theme.textFaint : Qt.rgba(0.62, 0.62, 0.72, 0.65)
                font.pixelSize: 10
                font.family: "M PLUS 2"
                elide: Text.ElideMiddle
                horizontalAlignment: Text.AlignRight
            }

            Common.ActionButton {
                theme: section.theme
                label: "Open folder"
                onClicked: { section.openPath(section.auditDir); section.bump() }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 12

            ColumnLayout {
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                spacing: 2

                Text {
                    Layout.fillWidth: true
                    text: "Audit logging"
                    color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.90)
                    font.pixelSize: 12
                    font.family: "M PLUS 2"
                    font.letterSpacing: 0.5
                    elide: Text.ElideRight
                }

                Text {
                    Layout.fillWidth: true
                    text: section.auditStatus !== ""
                        ? section.auditStatus
                        : "Record every tool call (with arguments) to audit.log"
                    color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.60)
                    font.pixelSize: 10
                    font.family: "M PLUS 2"
                    opacity: 0.6
                    elide: Text.ElideRight
                }
            }

            Common.Switch {
                Layout.alignment: Qt.AlignVCenter
                checked: section.auditEnabled
                theme: section.theme
                enabled: section.loaded && !section.auditBusy
                opacity: enabled ? 1.0 : 0.5

                onToggled: section.toggleAudit()
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 12

            Text {
                Layout.fillWidth: true
                text: section.restartStatus !== ""
                    ? section.restartStatus
                    : "Restart the mugen-ai service to apply config changes"
                color: section.theme ? section.theme.textSecondary : Qt.rgba(0.72, 0.72, 0.82, 0.60)
                font.pixelSize: 10
                font.family: "M PLUS 2"
                opacity: 0.6
                wrapMode: Text.WordWrap
            }

            Common.ActionButton {
                theme: section.theme
                label: "Restart AI"
                tint: Qt.rgba(0.90, 0.45, 0.55, 0.30)
                tintHover: Qt.rgba(0.90, 0.45, 0.55, 0.45)
                onClicked: { section.restartService(); section.bump() }
            }
        }
    }
}
