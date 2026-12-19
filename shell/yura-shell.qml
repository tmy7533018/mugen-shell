//@ pragma UseQApplication

import QtQuick
import Quickshell
import Quickshell.Io
import "./lib" as Theme
import "./components/yura" as Yura

ShellRoot {
    id: root

    Theme.Colors { id: themeColors; settings: settingsManager }
    Theme.IconProvider { id: icons }
    Theme.AiBackend { id: aiBackend }
    Theme.SettingsManager { id: settingsManager }

    // Every launch path (exec-once, install.sh, the monitor Restart) starts here, so this is the one gate.
    Connections {
        target: settingsManager
        function onYuraEnabledChanged() { if (!settingsManager.yuraEnabled) Qt.quit() }
    }

    Theme.YuraState {
        id: yuraState
        settingsManager: settingsManager
        panelSide: settingsManager.yuraPanelSide
        panelWidth: Math.min(settingsManager.yuraPanelWidth, yuraState.screenWidth - 2 * yuraState.panelMargin)
        panelHeight: Math.min(settingsManager.yuraPanelHeight, yuraState.screenHeight - 2 * yuraState.panelMargin)
    }

    Yura.YuraChatPanel {
        id: chatPanel
        yuraState: yuraState
        theme: themeColors
        icons: icons
        aiBackend: aiBackend
        settingsManager: settingsManager
    }

    IpcHandler {
        target: "yura"
        function toggle() { yuraState.toggle() }
        function open()   { yuraState.open() }
        function close()  { yuraState.close() }
        // Called by the bar spotlight orb with its screen position, so the panel orb can fly in.
        function toggleFrom(x: int, y: int, size: int, conv_id: int) {
            yuraState.toggleFrom(x, y, size)
            // toggleFrom is a toggle, so neither a conversation nor a draft may follow the closing half.
            if (!yuraState.expanded) return
            if (conv_id > 0) chatPanel.showConversation(conv_id)
            chatPanel.takeBarDraft()
        }
    }
}
