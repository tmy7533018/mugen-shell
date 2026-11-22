import QtQuick
import QtQuick.Layouts
import Qt5Compat.GraphicalEffects
import "../ui" as UI
import "../common" as Common
import "../../lib" as Theme

Item {
    id: root

    required property var modeManager
    required property var weatherManager
    property var theme
    property var icons
    property bool reduceMotion: false

    readonly property bool showWeather: !!weatherManager && weatherManager.enabled && weatherManager.ready
    readonly property var shownDaily: showWeather ? weatherManager.daily : []
    readonly property var shownHourly: showWeather ? weatherManager.hourly : []

    readonly property var requiredBarSize: ({
        "height": modeManager.scale(478),
        "leftMargin": modeManager.sideMargin(576),
        "rightMargin": modeManager.sideMargin(576),
        "topMargin": modeManager.normalBarSize.topMargin,
        "bottomMargin": modeManager.normalBarSize.bottomMargin
    })

    function scaled(v) { return modeManager ? modeManager.scale(v) : v }

    readonly property Component surfaceBackground: Component {
        Common.ModuleBackdrop {
            readonly property var bgPal: moduleContext ? moduleContext.pal : null


            baseTop: bgPal ? bgPal.bg1 : "#20232e"
            baseBottom: bgPal ? bgPal.bg3 : "#0e1015"
            colorA: bgPal ? bgPal.bg2 : "#2b2f3d"
            colorB: bgPal ? Qt.darker(bgPal.accent, 2.1) : "#2b2f3d"
            colorC: bgPal ? bgPal.bg3 : "#0e1015"
            colorD: bgPal ? Qt.darker(bgPal.accent2, 2.6) : "#20232e"
        }
    }

    Component.onCompleted: {
        modeManager.registerMode("weather", root)
        if (modeManager.isMode("weather") && root.weatherManager) root.weatherManager.refresh()
    }

    Connections {
        target: modeManager
        function onCurrentModeChanged() {
            if (modeManager.isMode("weather") && root.weatherManager) root.weatherManager.refresh()
        }
    }


    readonly property string wtype: (icons && weatherManager) ? icons.weatherType(weatherManager.weatherCode, weatherManager.isDay) : "clouds"
    readonly property var pal: icons ? icons.weatherPalette(wtype) : null
    readonly property color cAccent: pal ? pal.accent : Qt.rgba(0.74, 0.78, 0.90, 1)
    readonly property color cAccent2: pal ? pal.accent2 : Qt.rgba(0.58, 0.63, 0.78, 1)
    readonly property color cGlow: pal ? pal.glow : Qt.rgba(0.74, 0.78, 0.90, 0.4)
    readonly property color cFg: pal ? pal.fg : Qt.rgba(0.93, 0.95, 0.98, 1)
    readonly property color cDim: pal ? pal.dim : Qt.rgba(0.86, 0.89, 0.96, 0.58)

    readonly property real weekMin: {
        let d = shownDaily
        if (!d || d.length === 0) return 0
        let m = d[0].tempMin
        for (let i = 0; i < d.length; i++) m = Math.min(m, d[i].tempMin)
        return m
    }
    readonly property real weekMax: {
        let d = shownDaily
        if (!d || d.length === 0) return 1
        let m = d[0].tempMax
        for (let i = 0; i < d.length; i++) m = Math.max(m, d[i].tempMax)
        return m
    }

    function isHourDay(t) {
        let h = new Date(t).getHours()
        return h >= 6 && h < 19
    }

    // A binding reads Date.now() once, and the panel can stay open across the hour.
    property real clockNow: Date.now()
    readonly property string nowHour: {
        let off = weatherManager ? weatherManager.utcOffsetSeconds : null
        if (typeof off !== "number") off = -new Date().getTimezoneOffset() * 60
        return new Date(clockNow + off * 1000).toISOString().substring(0, 13)
    }

    Timer {
        interval: 60000
        repeat: true
        running: true
        onTriggered: root.clockNow = Date.now()
    }

    function hourlyStart() {
        let h = shownHourly
        if (!h || h.length === 0) return 0
        for (let i = 0; i < h.length; i++) {
            if (h[i].time.substring(0, 13) >= nowHour) return i
        }
        return 0
    }
    readonly property var hourlySlice: {
        let h = shownHourly
        return h.slice(hourlyStart(), hourlyStart() + 24)
    }

    MouseArea {
        anchors.fill: parent
        z: 1.5
        enabled: modeManager.isMode("weather")
        visible: enabled
        hoverEnabled: true
        onClicked: modeManager.closeAllModes()
        onPositionChanged: { if (modeManager.isMode("weather")) modeManager.bump() }
    }

    MouseArea {
        anchors.fill: parent
        anchors.topMargin: root.requiredBarSize.topMargin
        anchors.bottomMargin: root.requiredBarSize.bottomMargin
        anchors.leftMargin: root.requiredBarSize.leftMargin
        anchors.rightMargin: root.requiredBarSize.rightMargin
        z: 1.8
        enabled: root.modeManager.isMode("weather")
        visible: enabled
        hoverEnabled: true
        onClicked: root.modeManager.bump()
        onPositionChanged: root.modeManager.bump()
    }

    FocusScope {
        id: contentScope
        anchors.fill: parent
        anchors.topMargin: root.requiredBarSize.topMargin + root.scaled(16)
        anchors.bottomMargin: root.requiredBarSize.bottomMargin + root.scaled(16)
        anchors.leftMargin: root.requiredBarSize.leftMargin + root.scaled(22)
        anchors.rightMargin: root.requiredBarSize.rightMargin + root.scaled(22)
        z: 3
        focus: modeManager.isMode("weather")

        opacity: 0

        states: [
            State {
                name: "visible"
                when: modeManager.isMode("weather")
                PropertyChanges { target: contentScope; opacity: 1.0 }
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
        Keys.onPressed: (event) => {
            if (event.key === Qt.Key_Escape) { modeManager.closeAllModes(); event.accepted = true }
        }

        Item {
            id: panelBody
            anchors.fill: parent
            clip: true

            // Absorbs body clicks so they can't fall through to the outer close-on-click area.
            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                onClicked: modeManager.bump()
                onPositionChanged: { if (modeManager.isMode("weather")) modeManager.bump() }
            }

            WeatherParticles {
                anchors.fill: parent
                wtype: root.wtype
                windKmh: root.weatherManager ? root.weatherManager.wind : 0
                tint: root.cAccent
                active: !root.reduceMotion
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: root.scaled(22)
                spacing: root.scaled(14)

                RowLayout {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    spacing: root.scaled(14)

                    Rectangle {
                        Layout.preferredWidth: root.scaled(226)
                        Layout.fillHeight: true
                        radius: root.scaled(20)
                        color: Qt.rgba(1, 1, 1, 0.06)
                        border.width: 1
                        border.color: Qt.rgba(1, 1, 1, 0.12)

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: root.scaled(18)
                            spacing: root.scaled(2)

                            Text {
                                Layout.alignment: Qt.AlignLeft
                                text: !root.weatherManager || !root.weatherManager.enabled ? ""
                                    : root.weatherManager.ready && root.weatherManager.errorText !== "" ? root.weatherManager.errorText
                                    : root.weatherManager.locationName
                                textFormat: Text.PlainText
                                font.family: "M PLUS 2"; font.pixelSize: root.scaled(10.5)
                                font.letterSpacing: 2.5
                                font.capitalization: Font.AllUppercase
                                color: root.cDim
                            }

                            Item { Layout.fillHeight: true }

                            ColumnLayout {
                                Layout.alignment: Qt.AlignHCenter
                                spacing: root.scaled(2)

                                RowLayout {
                                    spacing: root.scaled(10)
                                    Text {
                                        id: bigTemp
                                        Layout.preferredHeight: root.scaled(62)
                                        verticalAlignment: Text.AlignVCenter
                                        text: root.showWeather ? Math.round(root.weatherManager.temperature) + "°" : "—"
                                        font.family: "M PLUS 2"; font.pixelSize: root.scaled(58); font.weight: Font.Light
                                        color: root.cFg
                                        layer.enabled: true
                                        layer.effect: Glow { color: root.cGlow; radius: 14; samples: 25; spread: 0.2; transparentBorder: true }
                                    }
                                    UI.SvgIcon {
                                        Layout.alignment: Qt.AlignVCenter
                                        visible: root.showWeather
                                        Layout.preferredWidth: root.scaled(58)
                                        Layout.preferredHeight: root.scaled(58)
                                        source: (root.icons && root.weatherManager) ? root.icons.weatherIcon(root.weatherManager.weatherCode, root.weatherManager.isDay) : ""
                                        color: root.cAccent
                                        layer.enabled: true
                                        layer.effect: Glow { color: root.cGlow; radius: 10; samples: 21; spread: 0.3; transparentBorder: true }
                                    }
                                }
                                Text {
                                    Layout.topMargin: root.scaled(5)
                                    text: !root.weatherManager ? ""
                                        : !root.weatherManager.enabled ? "Weather is turned off"
                                        : root.weatherManager.ready ? (root.icons ? root.icons.weatherText(root.weatherManager.weatherCode) : "")
                                        : root.weatherManager.errorText
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(15)
                                    color: root.cDim
                                }
                                Text {
                                    Layout.topMargin: root.scaled(12)
                                    visible: root.showWeather
                                    text: root.weatherManager ? ("Feels " + Math.round(root.weatherManager.feelsLike) + "°   ·   Humidity " + root.weatherManager.humidity + "%") : ""
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(11.5); color: root.cDim
                                }
                                Text {
                                    visible: root.showWeather
                                    text: root.weatherManager ? "Wind " + Math.round(root.weatherManager.wind) + " km/h" : ""
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(11.5); color: root.cDim
                                }
                            }

                            Item { Layout.fillHeight: true }
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        radius: root.scaled(20)
                        color: Qt.rgba(1, 1, 1, 0.05)
                        border.width: 1
                        border.color: Qt.rgba(1, 1, 1, 0.1)

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: root.scaled(16)
                            spacing: root.scaled(8)

                            Text {
                                text: "24 HOURS"
                                font.family: "M PLUS 2"; font.pixelSize: root.scaled(10)
                                font.letterSpacing: 2.5
                                color: root.cDim
                            }
                            ListView {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                orientation: ListView.Horizontal
                                spacing: root.scaled(8)
                                clip: true
                                boundsBehavior: Flickable.StopAtBounds
                                model: root.hourlySlice

                                delegate: Rectangle {
                                    width: (ListView.view.width - 6 * ListView.view.spacing) / 7
                                    height: ListView.view.height
                                    radius: root.scaled(15)
                                    color: Qt.rgba(1, 1, 1, 0.06)
                                    border.width: 1
                                    border.color: Qt.rgba(1, 1, 1, 0.1)

                                    ColumnLayout {
                                        anchors.fill: parent
                                        anchors.topMargin: root.scaled(14)
                                        anchors.bottomMargin: root.scaled(14)
                                        spacing: root.scaled(7)
                                        Text {
                                            Layout.alignment: Qt.AlignHCenter
                                            text: index === 0 ? "Now" : Qt.formatDateTime(new Date(modelData.time), "H")
                                            font.family: "M PLUS 2"; font.pixelSize: root.scaled(11); color: root.cDim
                                        }
                                        Item { Layout.fillHeight: true }
                                        UI.SvgIcon {
                                            Layout.alignment: Qt.AlignHCenter
                                            source: root.icons ? root.icons.weatherIcon(modelData.code, root.isHourDay(modelData.time)) : ""
                                            color: root.cAccent
                                            width: root.scaled(20); height: root.scaled(20)
                                        }
                                        Text {
                                            Layout.alignment: Qt.AlignHCenter
                                            text: modelData.precip > 0 ? modelData.precip + "%" : ""
                                            font.family: "M PLUS 2"; font.pixelSize: root.scaled(11); font.weight: Font.Medium; color: root.cAccent2
                                        }
                                        Item { Layout.fillHeight: true }
                                        Text {
                                            Layout.alignment: Qt.AlignHCenter
                                            text: Math.round(modelData.temp) + "°"
                                            font.family: "M PLUS 2"; font.pixelSize: root.scaled(14); font.weight: Font.Medium; color: root.cFg
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: root.scaled(190)
                    radius: root.scaled(20)
                    color: Qt.rgba(1, 1, 1, 0.07)
                    border.width: 1
                    border.color: Qt.rgba(1, 1, 1, 0.13)

                    RowLayout {
                        id: dailyRow
                        anchors.fill: parent
                        anchors.margins: root.scaled(14)
                        spacing: root.scaled(4)

                        Repeater {
                            model: root.shownDaily

                            ColumnLayout {
                                Layout.preferredWidth: (dailyRow.width - 6 * dailyRow.spacing) / 7
                                Layout.fillHeight: true
                                spacing: root.scaled(5)

                                Text {
                                    Layout.alignment: Qt.AlignHCenter
                                    text: {
                                        if (index === 0) return "Today"
                                        let ymd = modelData.date.split("-")
                                        // Noon local: a date-only ISO string parses as UTC, and local midnight can fall in a DST gap.
                                        return Qt.formatDateTime(new Date(Number(ymd[0]), Number(ymd[1]) - 1, Number(ymd[2]), 12), "ddd")
                                    }
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(12.5); color: root.cDim
                                }
                                UI.SvgIcon {
                                    Layout.alignment: Qt.AlignHCenter
                                    source: root.icons ? root.icons.weatherIcon(modelData.code, true) : ""
                                    color: root.cAccent
                                    width: root.scaled(20); height: root.scaled(20)
                                }
                                Text {
                                    Layout.alignment: Qt.AlignHCenter
                                    text: modelData.precipProb > 0 ? modelData.precipProb + "%" : ""
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(11); font.weight: Font.Medium; color: root.cAccent2
                                }
                                Text {
                                    Layout.alignment: Qt.AlignHCenter
                                    text: Math.round(modelData.tempMax) + "°"
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(14); font.weight: Font.Medium; color: root.cFg
                                }
                                Item {
                                    Layout.alignment: Qt.AlignHCenter
                                    Layout.fillHeight: true
                                    width: root.scaled(6)
                                    Rectangle {
                                        anchors.horizontalCenter: parent.horizontalCenter
                                        width: root.scaled(6); height: parent.height
                                        radius: width / 2
                                        color: Qt.rgba(1, 1, 1, 0.08)
                                    }
                                    Rectangle {
                                        property real span: Math.max(1, root.weekMax - root.weekMin)
                                        anchors.horizontalCenter: parent.horizontalCenter
                                        width: root.scaled(6)
                                        y: parent.height * (root.weekMax - modelData.tempMax) / span
                                        height: parent.height * (modelData.tempMax - modelData.tempMin) / span
                                        radius: width / 2
                                        gradient: Gradient {
                                            GradientStop { position: 0.0; color: root.cAccent }
                                            GradientStop { position: 1.0; color: root.cAccent2 }
                                        }
                                    }
                                }
                                Text {
                                    Layout.alignment: Qt.AlignHCenter
                                    text: Math.round(modelData.tempMin) + "°"
                                    font.family: "M PLUS 2"; font.pixelSize: root.scaled(12); color: root.cDim
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
