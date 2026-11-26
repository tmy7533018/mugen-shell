import QtQuick

Text {
    id: dateText

    property var theme
    property var typo
    property var modeManager
    property string format: "ddd M/d"
    property real fontScale: 0.62

    property string dateString: ""

    text: dateString

    onFormatChanged: update()

    color: theme ? theme.textPrimaryBright : Qt.rgba(0.96, 0.96, 1.0, 0.90)

    font.family: typo ? typo.clockStyle.family : "M PLUS 2"
    font.pixelSize: {
        const base = typo ? typo.clockStyle.size : 14
        const scaled = base * fontScale
        return modeManager ? modeManager.barScale(scaled) : scaled
    }
    font.weight: typo ? (typo.clockStyle.weight > Font.Normal ? typo.clockStyle.weight : Font.Medium) : Font.Medium
    font.letterSpacing: typo ? typo.clockStyle.letterSpacing : 0
    font.hintingPreference: typo ? typo.clockStyle.hinting : Font.PreferDefaultHinting
    font.kerning: typo ? typo.clockStyle.kerning : true

    renderType: Text.QtRendering
    smooth: true

    function update() {
        const now = new Date()
        const fmt = format && format.length > 0 ? format : "ddd M/d"
        let result = ""
        try {
            result = Qt.formatDate(now, fmt)
        } catch (e) {
            result = Qt.formatDate(now, "ddd M/d")
        }
        dateString = result
    }

    function msToNextMinute() {
        return 60000 - Date.now() % 60000
    }

    Timer {
        id: minuteTick
        interval: dateText.msToNextMinute()
        repeat: true
        running: dateText.visible
        onRunningChanged: if (running) minuteTick.triggered()
        onTriggered: {
            dateText.update()
            minuteTick.interval = dateText.msToNextMinute()
        }
    }

    Component.onCompleted: update()
}
