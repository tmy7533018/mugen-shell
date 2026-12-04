//@ pragma UseQApplication

pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.Pam
import "./lib" as Theme
import "./components/lock" as Lock
import "./components/managers" as Managers

ShellRoot {
    id: root

    // ext-session-lock holds the lock even if this process dies.
    readonly property var pamServices: {
        const override = Quickshell.env("MUGEN_LOCK_PAM_SERVICE")
        return override && override !== ""
            ? [override]
            : ["mugen-lock", "hyprlock", "swaylock"]
    }
    property int pamService: 0

    property bool lockEngaged: false
    property bool refusedToLock: false
    property bool armed: false
    property bool authenticating: false
    property bool pamPrompted: false
    property bool unlocking: false
    property bool pamFaulted: false
    property string pamNotice: ""
    property string pendingPamNotice: ""
    property double pamStartedAt: 0
    // A module that waits before the prompt (fprintd, u2f) would disarm the field on every refresh.
    property bool pamNoticeRefreshable: false

    // xray shows the desktop until the face is opaque, and sleep does not wait for the fade.
    readonly property bool instantEntry: Quickshell.env("MUGEN_LOCK_INSTANT") === "1"

    function engageLock() {
        if (lockEngaged) return
        if (instantEntry) beginEntry()
        lockEngaged = true
    }

    property string password: ""

    signal keystroke
    signal authFailed

    readonly property string readyFile:
        Theme.Paths.runtimeDir === ""
            ? "" : Theme.Paths.runtimeDir + "/mugen-shell/lock.secure"

    property bool barPresent: false
    property bool barRectValid: false
    property string barScreen: ""
    property real barX: 0
    property real barY: 0
    property real barW: 0
    property real barH: 0
    property real barRadiusPx: 0
    property real barOpacity: 0.85
    property color barSurfaceColor: "transparent"
    property bool barSurfaceBorder: true

    property real barExitX: 0
    property real barExitY: 0
    property real barExitW: 0
    property real barExitH: 0
    property real barExitRadius: 0

    function largestScreenName() {
        let best = ""
        let bestArea = -1
        for (const screen of Quickshell.screens) {
            const area = screen.width * screen.height
            if (area <= bestArea) continue
            bestArea = area
            best = screen.name
        }
        return best
    }

    // Re-checked against live screens, or unplugging the bar's monitor leaves every surface blank.
    readonly property string uiScreen: {
        if (barScreen !== "") {
            for (const screen of Quickshell.screens)
                if (screen.name === barScreen) return barScreen
        }
        return largestScreenName()
    }

    property bool rectHandled: false
    property bool hideSent: false
    property bool restoreSent: false
    property int surfacesReady: 0

    // Latched: a late reply must not rewrite geometry under a running animation.
    property bool entryStarted: false
    property bool entryMorph: false
    property string entryScreen: ""

    // Held so the unlock reads on the orb before the geometry moves.
    readonly property int unlockGrace: morphDuration === 0 ? 0 : 260

    readonly property int morphDuration:
        settingsManager.reduceMotion ? 0 : Theme.Motion.sweep

    property string timeText: ""
    property date today: new Date()

    property var calendarEvents: []
    property string pendingCalendarDay: ""
    property string calendarDay: ""
    property real calendarAttemptMinute: -1

    // The lock can outlast midnight, so the grid reloads off the clock tick.
    function reloadCalendar() {
        if (!settingsManager.lockShowEvents) return
        const key = Qt.formatDate(today, "yyyy-MM-dd")
        if (key === calendarDay || calendarProcess.running) return
        const minute = Math.floor(today.getTime() / 60000)
        if (minute === calendarAttemptMinute) return
        calendarAttemptMinute = minute
        pendingCalendarDay = key

        calendarProcess.command =
            Theme.CalendarCli.rangeArgv(today.getFullYear(), today.getMonth())
        calendarProcess.running = true
        calendarKillTimer.restart()
    }

    function applyCalendar(parsed) {
        if (!Array.isArray(parsed.events)) return
        calendarEvents = parsed.events
        // Latched only on a real answer; the clock tick retries a failed fetch at most once a minute.
        calendarDay = pendingCalendarDay
    }

    readonly property string weatherHighLow: {
        const day = weatherManager.daily && weatherManager.daily.length > 0
            ? weatherManager.daily[0] : null
        if (!day) return ""
        return "H" + Math.round(day.tempMax) + "°  L" + Math.round(day.tempMin) + "°"
    }

    // An index in the power tile model, not a systemd verb.
    readonly property var powerCommands: [
        ["systemctl", "poweroff"],
        ["systemctl", "suspend"],
        ["systemctl", "reboot"],
        // hypridle is a user unit, so it hands the lock no XDG_SESSION_ID to terminate.
        ["bash", "-c",
         "sid=${XDG_SESSION_ID:-$(loginctl show-user \"$USER\" --value -p Display)};"
         + " [ -n \"$sid\" ] && exec loginctl terminate-session \"$sid\""]
    ]

    function runPowerAction(action) {
        if (action < 0 || action >= powerCommands.length) return
        Quickshell.execDetached(powerCommands[action])
    }

    function refreshClock() {
        const now = new Date()
        timeText = Theme.Format.clockTime(now, settingsManager.clockShow24Hour,
                                          settingsManager.clockShowSeconds)
        today = now
        reloadCalendar()
    }

    function scheduleClockTick() {
        const period = settingsManager.clockShowSeconds ? 1000 : 60000
        clockTimer.interval = Math.max(50, period - (Date.now() % period))
        clockTimer.restart()
    }

    function typeCharacter(text) {
        if (unlocking || authenticating || !armed) return
        password += text
        keystroke()
    }

    function eraseCharacter() {
        if (unlocking || authenticating || password === "") return
        password = password.slice(0, -1)
    }

    function clearPassword() {
        if (unlocking || authenticating) return
        password = ""
    }

    function submit() {
        if (unlocking || authenticating || !armed || password === "") return
        authenticating = true
        pam.respond(password)
        password = ""
    }

    function startPam() {
        pamPrompted = false
        pendingPamNotice = ""
        pamStartedAt = Date.now()
        pam.config = pamServices[pamService]
        if (!pam.start()) nextPamService()
    }

    function nextPamService() {
        if (pamService + 1 < pamServices.length) {
            pamService += 1
            startPam()
            return
        }
        if (lockEngaged) {
            pamService = 0
            // A notification would only surface after the unlock it is warning about.
            pamFaulted = true
            pamRetryTimer.restart()
            console.warn("lock: no usable PAM service, retrying")
            return
        }
        refusedToLock = true
        setLockBlur(false)
        restoreDesktopBlur()
        console.warn("lock: no usable PAM service among " + pamServices.join(", ")
            + " - refusing to lock")
        Quickshell.execDetached([
            "notify-send", "-u", "critical", "mugen-shell",
            "Lock screen has no usable PAM service; the session was not locked."
        ])
        // Qt.exit() is a no-op here; the arm deadline would then lock for good.
        Qt.quit()
    }

    function applyBarRect(text) {
        if (rectHandled) return
        rectHandled = true
        rectKillTimer.stop()

        let r = null
        try { r = JSON.parse(String(text).trim()) } catch (e) {}
        // No answer at all is a bar that is not there; a hidden one still wants restoring.
        if (!r) {
            maybeSendHide()
            return
        }
        barPresent = true
        if (!entryStarted && typeof r.screen === "string") barScreen = r.screen

        const nums = [r.x, r.y, r.w, r.h, r.radius, r.opacity,
                      r.exitX, r.exitY, r.exitW, r.exitH, r.exitRadius]
        if (typeof r.screen !== "string" || nums.some(n => !Number.isFinite(n))
            || r.w <= 0 || r.h <= 0 || r.exitW <= 0 || r.exitH <= 0) {
            maybeSendHide()
            return
        }

        if (!entryStarted) {
            barX = r.x
            barY = r.y
            barW = r.w
            barH = r.h
            barRadiusPx = r.radius
            barOpacity = r.opacity
            barExitX = r.exitX
            barExitY = r.exitY
            barExitW = r.exitW
            barExitH = r.exitH
            barExitRadius = r.exitRadius
            colors.themeMode = r.themeMode === "light" ? "light" : "dark"
            // Qt drops the alpha pair from String(color) once the colour is opaque.
            if (/^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$/.test(String(r.surfaceColor)))
                barSurfaceColor = r.surfaceColor
            barSurfaceBorder = r.surfaceBorder !== false
            barRectValid = true
        }
        maybeSendHide()
    }

    function maybeSendHide() {
        if (hideSent || !barPresent || surfacesReady < 1) return
        hideSent = true
        barHideProcess.command = ["bash", Quickshell.shellDir + "/scripts/qs-ipc.sh",
                                  "bar", "hide", String(Quickshell.processId)]
        barHideProcess.running = true
        hideDeadline.restart()
    }

    function sendBarRestore() {
        if (!hideSent || restoreSent) return
        restoreSent = true
        Quickshell.execDetached(["bash", Quickshell.shellDir + "/scripts/qs-ipc.sh",
                                 "bar", "restore"])
    }

    // Raised before the surface exists: the step lands where windows vanish.
    function setLockBlur(on) {
        Quickshell.execDetached(["hyprctl", "eval",
            "hl.config({ misc = { session_lock_blur = "
                + (on ? "true" : "false") + " } })"])
    }

    // mugen-lock.sh softened the global radius and handed back the values.
    function restoreDesktopBlur() {
        const parts = String(Quickshell.env("MUGEN_LOCK_BLUR_RESTORE"))
            .trim().split(/\s+/)
        if (parts.length !== 2 || !/^\d+$/.test(parts[0]) || !/^\d+$/.test(parts[1]))
            return
        Quickshell.execDetached(["hyprctl", "eval",
            "hl.config({ decoration = { blur = { size = " + parts[0]
                + ", passes = " + parts[1] + " } } })"])
    }

    function beginEntry() {
        if (entryStarted) return
        // Both descriptors before the flag the surfaces watch.
        entryMorph = barRectValid
        entryScreen = barRectValid ? barScreen : ""
        entryStarted = true
    }

    function releaseBlur() {
        setLockBlur(false)
        restoreDesktopBlur()
    }

    // Lingering after a refusal would poison lock.pid.
    function abandonRefusedLock() {
        if (refusedToLock) return
        refusedToLock = true
        console.warn("lock: the compositor refused the session lock - releasing")
        releaseBlur()
        sendBarRestore()
        Qt.quit()
    }

    function beginUnlock() {
        unlocking = true
        // Dropped with the fold, or the step shows with nothing to carry it.
        if (unlockGrace > 0) blurReleaseTimer.start()
        else releaseBlur()
        barRestoreTimer.start()
        unlockTimer.start()
    }

    Theme.SettingsManager { id: settingsManager }
    Theme.Typography { id: typography }
    Theme.Colors { id: colors; settings: settingsManager }

    // Colors resolves the mode via a subprocess; the face would open dark.
    FileView {
        id: themeModeSeed
        path: colors.themeModeFile
        blockLoading: true
        printErrors: false
    }

    function seedThemeMode() {
        const mode = String(themeModeSeed.text()).trim()
        if (mode === "light" || mode === "dark") colors.themeMode = mode
    }

    Timer {
        id: blurReleaseTimer
        interval: root.unlockGrace
        onTriggered: root.releaseBlur()
    }

    Timer {
        id: unlockTimer
        interval: root.unlockGrace + root.morphDuration + 40
        onTriggered: {
            root.lockEngaged = false
            quitTimer.start()
        }
    }

    Process {
        id: barRectProcess
        command: ["bash", Quickshell.shellDir + "/scripts/qs-ipc.sh", "bar", "rect"]

        stdout: StdioCollector {
            onStreamFinished: root.applyBarRect(this.text)
        }
    }

    Timer {
        id: rectKillTimer
        interval: 1500
        running: true
        onTriggered: {
            if (barRectProcess.running) barRectProcess.signal(15)
            root.applyBarRect("")
        }
    }

    Process {
        id: calendarProcess

        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.applyCalendar(JSON.parse(this.text))
                } catch (e) {}
            }
        }
    }

    Timer {
        id: calendarKillTimer
        interval: 15000
        onTriggered: if (calendarProcess.running) calendarProcess.signal(9)
    }

    Process {
        id: barHideProcess
        stdout: StdioCollector { onStreamFinished: root.beginEntry() }
    }

    Timer {
        id: hideDeadline
        interval: 250
        onTriggered: root.beginEntry()
    }

    Timer {
        id: entryGrace
        interval: 350
        running: root.surfacesReady > 0 && !root.entryStarted
        onTriggered: root.beginEntry()
    }

    readonly property int barFadeInMs: Theme.Motion.standard

    Timer {
        id: barRestoreTimer
        // Not earlier: a bar under a still-larger face reads as two.
        interval: root.unlockGrace
            + Math.max(0, root.morphDuration - root.barFadeInMs)
        onTriggered: root.sendBarRestore()
    }

    Managers.WeatherManager {
        id: weatherManager
        enabled: settingsManager._settingsLoaded && settingsManager.weatherEnabled
        locationOverride: settingsManager.weatherLocation
        unit: settingsManager.weatherUnit
    }

    Managers.MusicPlayerManager { id: musicPlayerManager }
    Managers.CavaManager {
        id: cava

        // It spawns nothing until asked, and the visualiser sits at its floor while silent.
        isActive: musicPlayerManager.isPlaying
    }
    Theme.IconProvider { id: icons }

    PamContext {
        id: pam

        onResponseRequiredChanged: {
            if (!responseRequired) return
            // Ahead of armed, so the hint never sees a prompt before its notice.
            root.pamNoticeRefreshable = Date.now() - root.pamStartedAt < 1000
            root.pamNotice = root.pendingPamNotice
            root.pamPrompted = true
            root.pamFaulted = false
            root.armed = true
            root.engageLock()
        }

        // A second prompt leaves responseRequired true, so only this fires for it.
        onPamMessage: {
            if (!responseRequired) {
                root.pendingPamNotice = root.pendingPamNotice === ""
                    ? message : root.pendingPamNotice + " " + message
                return
            }
            root.pamNotice = root.pendingPamNotice
            root.pamPrompted = true
            root.pamFaulted = false
            root.authenticating = false
            root.armed = true
        }

        onCompleted: result => {
            root.authenticating = false
            root.password = ""

            if (result === PamResult.Success) {
                root.beginUnlock()
                return
            }

            root.armed = false
            // error() arrives first and has already scheduled the retry for this one.
            if (result === PamResult.Error) return

            if (root.pamPrompted) root.authFailed()
            // A spent or prompt-less service never lets us back in, so move off it.
            if (result === PamResult.MaxTries || !root.pamPrompted) {
                root.nextPamService()
                return
            }
            root.startPam()
        }

        onError: error => {
            root.authenticating = false
            if (error === PamError.StartFailed) {
                root.nextPamService()
                return
            }
            console.warn("lock: PAM error - " + PamError.toString(error))
            root.pamFaulted = true
            pamRetryTimer.restart()
        }
    }

    Timer {
        id: pamRetryTimer
        interval: 2000
        onTriggered: root.startPam()
    }

    // pam_faillock judges a lockout once per conversation, so only a new one counts down or lifts it.
    Timer {
        interval: 10000
        repeat: true
        running: root.pamNotice !== "" && root.pamNoticeRefreshable
            && root.armed && !root.unlocking
        onTriggered: {
            if (root.authenticating || root.password !== "") return
            root.armed = false
            pam.abort()
            root.startPam()
        }
    }

    Timer {
        id: armDeadline
        interval: 3000
        running: true
        onTriggered: {
            if (root.lockEngaged || root.unlocking || root.refusedToLock) return
            console.warn("lock: PAM did not prompt within "
                + interval + "ms - locking anyway")
            root.engageLock()
        }
    }

    Timer {
        id: clockTimer
        onTriggered: {
            root.refreshClock()
            root.scheduleClockTick()
        }
    }

    // The first tick runs before SettingsManager has read the clock format.
    Connections {
        target: settingsManager
        function onSettingsChanged() {
            root.refreshClock()
            root.scheduleClockTick()
        }
    }

    property bool quitRequested: false

    // Exit kills a running rm, and a lock.secure left behind makes the watcher lock again.
    function quitAfterStamp() {
        quitRequested = true
        if (!readyStamp.running) Qt.quit()
    }

    Timer {
        id: quitTimer
        interval: 300
        onTriggered: root.quitAfterStamp()
    }

    Timer {
        id: quitDeadline
        interval: 2000
        running: root.quitRequested
        onTriggered: Qt.quit()
    }

    Process {
        id: readyStamp
        onRunningChanged: if (!running && root.quitRequested) Qt.quit()
    }

    WlSessionLock {
        id: sessionLock
        locked: root.lockEngaged

        // Quickshell 0.3.0 and 0.3.1 report a refusal as locked dropping on its own.
        onLockStateChanged: {
            if (locked || !root.lockEngaged || root.unlocking) return
            root.abandonRefusedLock()
        }

        // Quickshell 0.3.2 drops locked without lockStateChanged, so a refusal shows only here.
        onSecureStateChanged: {
            if (!secure && root.lockEngaged && !root.unlocking) {
                root.abandonRefusedLock()
                return
            }
            // The softened radius was only for the lock surface's first frame.
            if (secure) root.restoreDesktopBlur()
            if (root.readyFile === "") return
            readyStamp.command = secure
                ? ["sh", "-c", "mkdir -p \"$(dirname \"$1\")\" && : > \"$1\"",
                   "sh", root.readyFile]
                : ["rm", "-f", root.readyFile]
            readyStamp.running = true
        }

        WlSessionLockSurface {
            id: lockWindow
            color: "transparent"

            Lock.LockSurface {
                id: lockSurface
                anchors.fill: parent

                typo: typography
                themeRef: colors

                screenName: lockWindow.screen ? lockWindow.screen.name : ""
                uiVisible: screenName !== "" && screenName === root.uiScreen
                entryStarted: root.entryStarted
                entryMorph: root.entryMorph
                entryScreen: root.entryScreen
                morphDuration: root.morphDuration

                sourceX: root.barX
                sourceY: root.barY
                sourceWidth: root.barW
                sourceHeight: root.barH
                sourceRadius: root.barRadiusPx
                sourceOpacity: root.barOpacity
                sourceColor: root.barSurfaceColor
                sourceBorder: root.barSurfaceBorder

                exitX: root.barExitX
                exitY: root.barExitY
                exitWidth: root.barExitW
                exitHeight: root.barExitH
                exitRadius: root.barExitRadius

                marginBase: settingsManager.barMarginV
                radiusBase: settingsManager.barRadius

                timeText: root.timeText
                today: root.today
                calendarWeekStart: settingsManager.calendarWeekStart
                calendarEvents: root.calendarEvents
                showEvents: settingsManager.lockShowEvents

                passwordLength: root.password.length
                awaitingPassword: root.armed
                faultText: root.pamFaulted
                    ? "Authentication is unavailable — retrying" : ""
                noticeText: root.pamNotice
                authenticating: root.authenticating
                unlocking: root.unlocking
                unlockGrace: root.unlockGrace
                reduceMotion: settingsManager.reduceMotion

                iconsBase: Quickshell.shellDir + "/assets/icons"
                texturesBase: Quickshell.shellDir + "/assets/textures"
                cavaManager: cava

                weatherPalette: weatherManager.ready
                    ? icons.weatherPalette(icons.weatherType(
                        weatherManager.weatherCode, weatherManager.isDay))
                    : null
                weatherIconSource: weatherManager.ready
                    ? icons.weatherIcon(weatherManager.weatherCode, weatherManager.isDay)
                    : ""
                weatherText: weatherManager.ready
                    ? Math.round(weatherManager.temperature) + "°" : ""
                weatherHighLow: root.weatherHighLow
                weatherCondition: weatherManager.ready
                    ? icons.weatherText(weatherManager.weatherCode) : ""
                weatherLocation: weatherManager.ready && settingsManager.lockShowLocation
                    ? weatherManager.locationName : ""
                weatherParticleType: weatherManager.ready
                    ? icons.weatherType(weatherManager.weatherCode, weatherManager.isDay)
                    : "clouds"
                weatherWind: weatherManager.wind

                mediaIsPlaying: musicPlayerManager.isPlaying
                mediaTitle: musicPlayerManager.title
                mediaArtist: musicPlayerManager.artist
                mediaArtUrl: musicPlayerManager.artUrl
                mediaPosition: musicPlayerManager.position
                mediaDuration: musicPlayerManager.duration
                mediaAccent: musicPlayerManager.accentColor

                onPreviousRequested: musicPlayerManager.previous()
                onPlayPauseRequested: musicPlayerManager.playPause()
                onNextRequested: musicPlayerManager.next()
                onPowerActionRequested: action => root.runPowerAction(action)

                Component.onCompleted: {
                    if (root.entryStarted) lockSurface.skipEntry()
                    root.surfacesReady += 1
                    root.maybeSendHide()
                }
                Component.onDestruction: root.surfacesReady -= 1

                Connections {
                    target: root
                    function onKeystroke() { lockSurface.bumpOrb() }
                    function onAuthFailed() { lockSurface.shakeOrb() }
                }
            }

            Item {
                anchors.fill: parent
                focus: true

                Keys.onPressed: event => {
                    event.accepted = true
                    switch (event.key) {
                    case Qt.Key_Return:
                    case Qt.Key_Enter:
                        root.submit()
                        return
                    case Qt.Key_Backspace:
                        if (event.modifiers & Qt.ControlModifier) root.clearPassword()
                        else root.eraseCharacter()
                        return
                    case Qt.Key_Escape:
                        root.clearPassword()
                        return
                    }
                    if (event.modifiers & Qt.ControlModifier) {
                        if (event.key === Qt.Key_U || event.key === Qt.Key_W)
                            root.clearPassword()
                        return
                    }
                    if (event.text.length > 0 && event.text.charCodeAt(0) >= 0x20
                        && event.text.charCodeAt(0) !== 0x7f)
                        root.typeCharacter(event.text)
                }

                Component.onCompleted: forceActiveFocus()
            }
        }
    }

    Component.onCompleted: {
        seedThemeMode()
        setLockBlur(true)
        refreshClock()
        scheduleClockTick()
        barRectProcess.running = true
        startPam()
    }
}
