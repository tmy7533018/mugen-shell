import QtQuick
import QtQuick.Layouts
import Qt5Compat.GraphicalEffects
import Quickshell.Io
import "../notification" as NotificationComponents
import "../ui" as UI
import "../common" as Common
import "../../lib" as Theme

Item {
    id: root
    
    required property var modeManager
    required property var notificationManager
    property var settingsManager
    property var theme
    property var icons
    
    readonly property var requiredBarSize: ({
        "height": modeManager.scale(420),
        "leftMargin": modeManager.sideMargin(700),
        "rightMargin": modeManager.sideMargin(700),
        "topMargin": modeManager.normalBarSize.topMargin,
        "bottomMargin": modeManager.normalBarSize.bottomMargin
    })
    
    property var notifications: notificationManager.notifications
    property var removingNotifications: ({})
    
    onNotificationsChanged: {
        if (isClearingAll) {
            refreshRows()
        } else {
            syncNotificationsToModel()
        }
    }

    // The sweep owns inserts and removals, but a row left stale until it ends holds actions Quickshell has freed.
    function refreshRows() {
        for (let i = 0; i < notificationListModel.count; i++) {
            const key = notificationListModel.get(i).key
            const entry = notifications.find(n => n.key === key)
            if (entry) notificationListModel.set(i, { "key": entry.key, "modelData": entry })
        }
    }
    
    // Reconciled by key so surviving rows keep their delegates (reuseItems is off).
    function syncNotificationsToModel() {
        const wanted = {}
        for (let i = 0; i < notifications.length; i++) wanted[notifications[i].key] = true
        for (let i = notificationListModel.count - 1; i >= 0; i--) {
            if (!wanted[notificationListModel.get(i).key]) notificationListModel.remove(i)
        }
        for (let i = 0; i < notifications.length; i++) {
            // Own role, so reconciling never converts a row's modelData and the raw action pointers inside it.
            const row = { "key": notifications[i].key, "modelData": notifications[i] }
            if (i < notificationListModel.count && notificationListModel.get(i).key === notifications[i].key) {
                // The relative "x mins ago" label mutates each tick, so delegates freeze without a re-push.
                notificationListModel.set(i, row)
            } else {
                notificationListModel.insert(i, row)
            }
        }
    }

    // Dismissals overlap, so each carries its own deadline.
    property var pendingDismissals: ({})

    // Closing the panel destroys the sweeper mid-flight, so its debt is paid here.
    Component.onDestruction: {
        if (root.isClearingAll) {
            notificationManager.clearArrivedBefore(root.clearAllStartedAt)
            return
        }
        for (const key in root.pendingDismissals) {
            const entry = root.pendingDismissals[key]
            if (entry.dispatched) continue
            entry.dispatched = true
            notificationManager.removeNotification(key)
        }
    }

    readonly property int dismissAnimationMs: Theme.Motion.dur(500)
    readonly property int dismissFlagClearMs: Theme.Motion.dur(950)

    // The swiped card is already hidden, so dropping it at once lets displaced close the whole gap.
    function removeNotificationImmediate(key) {
        if (root.removingNotifications[key] !== undefined) return

        let newRemoving = Object.assign({}, root.removingNotifications)
        newRemoving[key] = Date.now()
        root.removingNotifications = newRemoving

        root.pendingDismissals[key] = { at: Date.now(), dispatched: true }
        dismissSweeper.start()
        root.notificationManager.removeNotification(key)
    }

    function removeNotification(key) {
        if (removingNotifications[key] !== undefined) {
            return
        }

        let newRemoving = Object.assign({}, removingNotifications)
        newRemoving[key] = Date.now()
        removingNotifications = newRemoving

        pendingDismissals[key] = { at: Date.now(), dispatched: false }
        dismissSweeper.start()
    }

    Timer {
        id: dismissSweeper
        interval: 100
        repeat: true
        onTriggered: {
            const now = Date.now()
            let stillRemoving = Object.assign({}, root.removingNotifications)
            let flagsChanged = false

            for (const key in root.pendingDismissals) {
                const entry = root.pendingDismissals[key]
                const age = now - entry.at

                if (age >= root.dismissAnimationMs && !entry.dispatched) {
                    entry.dispatched = true
                    notificationManager.removeNotification(key)
                }

                if (age < root.dismissFlagClearMs) continue

                if (!root.notifications.some(n => n.key === key)) {
                    delete root.pendingDismissals[key]
                    delete stillRemoving[key]
                    flagsChanged = true
                }
            }

            if (flagsChanged) root.removingNotifications = stillRemoving
            if (Object.keys(root.pendingDismissals).length === 0) dismissSweeper.stop()
        }
    }
    
    Process {
        id: launchAppProcess
        running: false

        // hyprctl exits 0 even when a dispatch is rejected, so a broken focus would be invisible.
        property string errorOutput: ""

        stderr: SplitParser {
            onRead: data => {
                launchAppProcess.errorOutput += data
            }
        }

        onRunningChanged: { if (running) errorOutput = "" }

        onExited: (exitCode) => {
            if (exitCode !== 0) {
                console.warn("hypr focus-or-launch failed (" + exitCode + "): "
                             + launchAppProcess.errorOutput.trim())
            }
        }
    }
    
    property bool isClearingAll: false
    property int clearAllCurrentIndex: 0
    property double clearAllStartedAt: 0
    
    function clearAllNotifications() {
        if (isClearingAll || notificationListModel.count === 0) return
        
        clearAllStartedAt = Date.now()
        isClearingAll = true
        clearAllCurrentIndex = 0
        clearAllSequentialTimer.start()
    }
    
    Timer {
        id: clearAllSequentialTimer
        interval: 80
        repeat: true
        onTriggered: {
            if (clearAllCurrentIndex < notificationListModel.count) {
                let key = notificationListModel.get(clearAllCurrentIndex).key
                let newRemoving = Object.assign({}, removingNotifications)
                newRemoving[key] = Date.now()
                removingNotifications = newRemoving
                
                clearAllCurrentIndex++
            } else {
                clearAllSequentialTimer.stop()
                clearAllFinalTimer.start()
            }
        }
    }
    
    // Wait for removal animations to finish before actually deleting
    Timer {
        id: clearAllFinalTimer
        interval: Theme.Motion.dur(500)
        onTriggered: {
            notificationListModel.clear()
            removingNotifications = {}
            pendingDismissals = {}
            dismissSweeper.stop()
            // Cleared before the sweep so survivors reach the model through onNotificationsChanged.
            isClearingAll = false
            clearAllCurrentIndex = 0
            notificationManager.clearArrivedBefore(root.clearAllStartedAt)
        }
    }
    
    Connections {
        target: modeManager
        function onCurrentModeChanged() {
            if (modeManager.isMode("notification")) {
                notificationManager.markAllAsRead()
                notificationList.currentIndex = -1
                focusTimer.restart()
            }
        }
    }

    Timer {
        id: focusTimer
        interval: 100
        running: false
        repeat: false
        onTriggered: {
            if (notificationLayer && modeManager.isMode("notification")) {
                notificationLayer.forceActiveFocus()
            }
        }
    }
    

    
    function resetAutoCloseTimer() {
        if (modeManager.isMode("notification")) modeManager.bump()
    }

    // During the clear-all sweep the rows lag notifications, so only a row's key says which one it shows.
    function rowNotification(idx) {
        if (idx < 0 || idx >= notificationListModel.count) return null
        const key = notificationListModel.get(idx).key
        return notifications.find(n => n.key === key) || null
    }

    function openNotification(notif) {
        if (!notif) return
        let action = notificationManager.defaultAction(notif)
        let invoked = action !== null && typeof action.invoke === "function"
        let keep = action !== null && !notificationManager.invokeAction(notif.key, action)
        // Hyprland's focus_on_activate is off, so the app's own activation only marks it urgent.
        if (notif.desktopEntry && notif.desktopEntry.length > 0) {
            launchAppProcess.command = invoked
                ? ["mugen-ai", "hypr", "focus-or-launch", "--no-launch", "--", notif.desktopEntry]
                : ["mugen-ai", "hypr", "focus-or-launch", "--", notif.desktopEntry]
            launchAppProcess.running = true
        }
        if (!keep) removeNotification(notif.key)
        resetAutoCloseTimer()
    }

    function toggleNotificationsAndPreview() {
        if (!settingsManager) return
        let wasOff = !settingsManager.notificationsEnabled
        settingsManager.notificationsEnabled = !settingsManager.notificationsEnabled
        settingsManager.saveSettings()
        if (wasOff && settingsManager.notificationsEnabled) {
            notificationManager.playSound()
        }
    }


    MouseArea {
        anchors.fill: parent
        z: 1.5
        enabled: modeManager.isMode("notification")
        visible: enabled
        hoverEnabled: true
        
        onClicked: {
            modeManager.closeAllModes()
        }

        onPositionChanged: {
            if (modeManager.isMode("notification")) modeManager.bump()
        }
    }

    MouseArea {
        anchors.fill: parent
        anchors.topMargin: root.requiredBarSize.topMargin
        anchors.bottomMargin: root.requiredBarSize.bottomMargin
        anchors.leftMargin: root.requiredBarSize.leftMargin
        anchors.rightMargin: root.requiredBarSize.rightMargin
        z: 1.8
        enabled: modeManager.isMode("notification")
        visible: enabled
        hoverEnabled: true
        onClicked: modeManager.bump()
        onPositionChanged: modeManager.bump()
    }

    Item {
        id: notificationLayer
        anchors.fill: parent
        anchors.leftMargin: modeManager.scale(32)
        anchors.rightMargin: modeManager.scale(32)
        z: 2
        
        focus: modeManager.isMode("notification")
        Keys.onPressed: (event) => {
            if (modeManager.isMode("notification")) modeManager.bump()
            if (event.key === Qt.Key_Escape) {
                modeManager.closeAllModes()
                event.accepted = true
                return
            }

            if (event.key === Qt.Key_D && !(event.modifiers & Qt.ControlModifier)) {
                root.toggleNotificationsAndPreview()
                event.accepted = true
                return
            }

            if (event.key === Qt.Key_L && (event.modifiers & Qt.ControlModifier)) {
                root.clearAllNotifications()
                event.accepted = true
                return
            }

            let count = notificationListModel.count
            if (count === 0) return

            if (event.key === Qt.Key_Down || event.key === Qt.Key_J) {
                let next = notificationList.currentIndex + 1
                if (next >= count) next = 0
                notificationList.currentIndex = next
                notificationList.positionViewAtIndex(next, ListView.Contain)
                event.accepted = true
            } else if (event.key === Qt.Key_Up || event.key === Qt.Key_K) {
                let prev = notificationList.currentIndex - 1
                if (prev < 0) prev = count - 1
                notificationList.currentIndex = prev
                notificationList.positionViewAtIndex(prev, ListView.Contain)
                event.accepted = true
            } else if (event.key === Qt.Key_Home) {
                notificationList.currentIndex = 0
                notificationList.positionViewAtIndex(0, ListView.Contain)
                event.accepted = true
            } else if (event.key === Qt.Key_End) {
                notificationList.currentIndex = count - 1
                notificationList.positionViewAtIndex(count - 1, ListView.Contain)
                event.accepted = true
            } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                let notif = root.rowNotification(notificationList.currentIndex)
                if (notif) root.openNotification(notif)
                event.accepted = true
            } else if (event.key === Qt.Key_Delete || event.key === Qt.Key_Backspace) {
                let notif = root.rowNotification(notificationList.currentIndex)
                if (notif) root.removeNotification(notif.key)
                event.accepted = true
            }
        }
        
        opacity: 0
        visible: opacity > 0.01
        
        states: [
            State {
                name: "visible"
                when: modeManager.isMode("notification")
                PropertyChanges { target: notificationLayer; opacity: 1.0 }
            }
        ]
        
        transitions: [
            Transition {
                from: "visible"
                to: ""
                NumberAnimation {
                    property: "opacity"
                    duration: Theme.Motion.standard
                    easing.type: Easing.OutCubic
                }
            },
            Transition {
                from: ""
                to: "visible"
                SequentialAnimation {
                    PauseAnimation { duration: Theme.Motion.standard }
                    NumberAnimation {
                        property: "opacity"
                        duration: Theme.Motion.gentle
                        easing.type: Easing.InOutCubic
                    }
                }
            }
        ]
        
        ColumnLayout {
            anchors.centerIn: parent
            spacing: modeManager.scale(10)
            
            RowLayout {
                Layout.alignment: Qt.AlignHCenter
                Layout.preferredWidth: modeManager.scale(420)
                spacing: modeManager.scale(10)
                
                Common.GlowText {
                    text: "Notifications"
                    font.pixelSize: modeManager.scale(20)
                    font.weight: Font.Light
                    font.family: "M PLUS 2"
                    font.letterSpacing: 1.5
                    color: (theme ? theme.textPrimary : Qt.rgba(0.95, 0.93, 0.98, 0.95))
                    
                    enableGlow: true
                    glowColor: theme ? Qt.rgba(theme.glowPrimary.r, theme.glowPrimary.g, theme.glowPrimary.b, 0.6) : Qt.rgba(0.65, 0.55, 0.85, 0.6)
                    glowSamples: 20
                    glowRadius: 12
                    glowSpread: 0.5
                }
                
                Item { Layout.fillWidth: true }

                // The gap lives inside clearAllSlot so it collapses with the button instead of vanishing in one frame.
                Row {
                    Rectangle {
                        id: toggleButton
                        width: 28
                        height: 28
                        color: notificationManager.notificationsEnabled
                            ? Qt.rgba(0.45, 0.75, 0.55, toggleArea.containsMouse ? 0.4 : 0.3)
                            : Qt.rgba(0.75, 0.45, 0.45, toggleArea.containsMouse ? 0.4 : 0.3)
                        radius: height / 2

                        Behavior on color {
                            ColorAnimation {
                                duration: Theme.Motion.standard
                                easing.type: Easing.OutCubic
                            }
                        }

                        UI.SvgIcon {
                            id: toggleIcon
                            anchors.centerIn: parent
                            width: 16
                            height: 16
                            source: root.icons
                                ? (notificationManager.notificationsEnabled
                                    ? root.icons.notificationSvg
                                    : root.icons.notificationOffSvg)
                                : ""
                            color: notificationManager.notificationsEnabled
                                ? Qt.rgba(0.55, 0.95, 0.65, toggleArea.containsMouse ? 1.0 : 0.9)
                                : Qt.rgba(0.95, 0.55, 0.65, toggleArea.containsMouse ? 1.0 : 0.9)
                            opacity: toggleArea.containsMouse ? 1.0 : 0.9
                            scale: toggleArea.containsMouse ? 1.2 : 1.0
                        
                            Behavior on color {
                                ColorAnimation {
                                    duration: Theme.Motion.standard
                                    easing.type: Easing.OutCubic
                                }
                            }
                        
                            Behavior on opacity {
                                NumberAnimation {
                                    duration: Theme.Motion.standard
                                    easing.type: Easing.OutCubic
                                }
                            }

                            Behavior on scale {
                                NumberAnimation {
                                    duration: Theme.Motion.standard
                                    easing.type: Easing.OutCubic
                                }
                            }
                        }
                    
                        MouseArea {
                            id: toggleArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                root.toggleNotificationsAndPreview()
                                root.resetAutoCloseTimer()
                            }
                        }
                    }
                
                    Item {
                        id: clearAllSlot
                        readonly property bool shown: notifications.length > 0 && !root.isClearingAll
                        property real revealWidth: shown ? clearAllButton.width + modeManager.scale(10) : 0
                        width: revealWidth
                        height: 28
                        clip: true
                        visible: revealWidth > 0

                        Behavior on revealWidth {
                            NumberAnimation {
                                duration: Theme.Motion.standard
                                easing.type: Theme.Motion.easeMove
                            }
                        }

                        Rectangle {
                            id: clearAllButton
                            anchors.right: parent.right
                            width: clearAllText.implicitWidth + 24
                            height: 28
                            color: Qt.rgba(0.90, 0.45, 0.55, clearAllArea.containsMouse ? 0.3 : 0.2)
                            radius: height / 2
                            opacity: clearAllSlot.shown ? 1.0 : 0.0

                            Behavior on opacity {
                                NumberAnimation {
                                    duration: Theme.Motion.fast
                                    easing.type: Easing.OutCubic
                                }
                            }

                            Behavior on color {
                                ColorAnimation {
                                    duration: Theme.Motion.standard
                                    easing.type: Easing.OutCubic
                                }
                            }
                    
                            Text {
                                id: clearAllText
                                anchors.centerIn: parent
                                text: "Clear All"
                                color: Qt.rgba(0.95, 0.55, 0.65, clearAllArea.containsMouse ? 1.0 : 0.85)
                                font.pixelSize: 12
                                font.weight: Font.Medium
                                font.family: "M PLUS 2"
                        
                                Behavior on color {
                                    ColorAnimation {
                                        duration: Theme.Motion.standard
                                        easing.type: Easing.OutCubic
                                    }
                                }
                            }
                    
                            MouseArea {
                                id: clearAllArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                enabled: clearAllSlot.shown
                                onClicked: {
                                    root.clearAllNotifications()
                                    root.resetAutoCloseTimer()
                                }
                            }
                        }
                    }
                }
            }
            
            Item {
                Layout.preferredWidth: modeManager.scale(420)
                Layout.preferredHeight: modeManager.scale(280)
                clip: true
                
                Text {
                    anchors.centerIn: parent
                    text: "No notifications"
                    color: (theme ? theme.textFaint : Qt.rgba(0.72, 0.72, 0.82, 0.50))
                    font.pixelSize: 16
                    font.weight: Font.Light
                    font.family: "M PLUS 2"
                    visible: notificationListModel.count === 0
                }
                
                ListView {
                    id: notificationList
                    anchors.fill: parent
                    spacing: 8
                    clip: true
                    visible: notificationListModel.count > 0

                    model: ListModel {
                        id: notificationListModel
                    }

                    // Disable item reuse so removal animations play correctly
                    reuseItems: false

                    cacheBuffer: 200

                    currentIndex: -1

                    property bool hasMoreBelow: !atYEnd && contentHeight > height

                    add: Transition {
                        ParallelAnimation {
                            NumberAnimation {
                                properties: "y"
                                from: -60
                                duration: Theme.Motion.gentle
                                easing.type: Easing.OutCubic
                            }
                            NumberAnimation {
                                properties: "opacity"
                                from: 0.0
                                duration: Theme.Motion.gentle
                                easing.type: Easing.OutCubic
                            }
                            NumberAnimation {
                                properties: "scale"
                                from: 0.95
                                duration: Theme.Motion.gentle
                                easing.type: Easing.OutBack
                            }
                        }
                    }
                    
                    // Minimal duration so contentHeight recalculates smoothly
                    remove: Transition {
                        NumberAnimation {
                            properties: "opacity"
                            from: 1.0
                            to: 0.0
                            duration: 1
                        }
                    }
                    
                    displaced: Transition {
                        NumberAnimation {
                            properties: "y"
                            duration: Theme.Motion.gentle
                            easing.type: Easing.OutCubic
                        }
                    }
                    
                    delegate: NotificationComponents.NotificationItem {
                        modelData: model.modelData
                        theme: root.theme
                        icons: root.icons
                        removingNotifications: root.removingNotifications
                        notifications: root.notifications
                        index: model.index
                        
                        onRemoveRequested: (key) => {
                            root.removeNotification(key)
                            root.resetAutoCloseTimer()
                        }

                        onSwipeRemoved: (key) => {
                            root.removeNotificationImmediate(key)
                            root.resetAutoCloseTimer()
                        }
                        
                        onActionInvoked: (key, action) => {
                            if (root.notificationManager.invokeAction(key, action)) {
                                root.removeNotification(key)
                            }
                            root.resetAutoCloseTimer()
                        }

                        onActionRequested: (notif) => root.openNotification(notif)
                    }
                }
                
                Item {
                    anchors.bottom: parent.bottom
                    anchors.horizontalCenter: parent.horizontalCenter
                    width: parent.width
                    height: 40
                    visible: notificationList.hasMoreBelow
                    opacity: notificationList.hasMoreBelow ? 1.0 : 0.0
                    
                    Behavior on opacity {
                        NumberAnimation {
                            duration: Theme.Motion.standard
                            easing.type: Easing.OutCubic
                        }
                    }
                    
                    Item {
                        id: scrollArrowContainer
                        anchors.centerIn: parent
                        width: 40
                        height: 40
                        
                        property real yOffset: 0
                        y: parent.height / 2 - height / 2 + yOffset
                        
                        Rectangle {
                            anchors.centerIn: parent
                            width: 40
                            height: 40
                            radius: 20
                            color: theme ? theme.surfaceInsetCardHover : Qt.rgba(0, 0, 0, 0.7)
                        }
                        
                        SequentialAnimation on yOffset {
                            id: scrollArrowBounce
                            loops: Animation.Infinite
                            running: notificationList.hasMoreBelow
                            paused: scrollArrowBounce.running && !Theme.Motion.ambient
                            
                            NumberAnimation {
                                from: 0
                                to: 6
                                duration: 800
                                easing.type: Easing.InOutSine
                            }
                            NumberAnimation {
                                from: 6
                                to: 0
                                duration: 850
                                easing.type: Easing.InOutSine
                            }
                        }
                        
                        Image {
                            id: arrowSvg
                            anchors.centerIn: parent
                            width: 24
                            height: 24
                            source: icons ? icons.arrowDownwardSvg : ""
                            visible: false
                        }
                        
                        ColorOverlay {
                            anchors.centerIn: parent
                            width: 24
                            height: 24
                            source: arrowSvg
                            color: theme ? theme.glowPrimary : Qt.rgba(0.65, 0.55, 0.85, 1.0)
                            property real pulseOpacity: 0.6
                            opacity: Theme.Motion.reduced ? 0.6 : pulseOpacity
                            
                            SequentialAnimation on pulseOpacity {
                                id: scrollArrowPulse
                                loops: Animation.Infinite
                                running: notificationList.hasMoreBelow
                                paused: scrollArrowPulse.running && !Theme.Motion.ambient
                                
                                NumberAnimation {
                                    from: 0.6
                                    to: 0.9
                                    duration: 800
                                    easing.type: Easing.InOutSine
                                }
                                NumberAnimation {
                                    from: 0.9
                                    to: 0.6
                                    duration: 850
                                    easing.type: Easing.InOutSine
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    
    Component.onCompleted: {
        syncNotificationsToModel()
        if (modeManager) {
            modeManager.registerMode("notification", root)
            if (modeManager.isMode("notification")) {
                notificationManager.markAllAsRead()
                focusTimer.restart()
            }
        }
    }
}

