import QtQuick
import Quickshell.Io

QtObject {
    id: batteryManager

    property bool present: false
    property int percentage: 0
    // "Charging", "Discharging", "Full", "Not charging", "Unknown"
    property string state: "Unknown"
    readonly property bool isCharging: state === "Charging" || state === "Full"

    readonly property var warnThresholds: [20, 10, 5]
    // The threshold already warned at, so a 10s poll does not repeat it. 0 re-arms.
    property int warnedAt: 0

    function _applyWarnings() {
        if (!present || isCharging) {
            warnedAt = 0
            return
        }
        if (warnedAt > 0 && percentage > warnedAt) warnedAt = 0
        let hit = 0
        for (const t of warnThresholds) if (percentage <= t) hit = t
        if (hit === 0 || (warnedAt !== 0 && hit >= warnedAt)) return
        warnedAt = hit
        if (warnProcess.running) return
        warnProcess.command = [
            "notify-send", "-a", "mugen-shell",
            "-u", hit <= 5 ? "critical" : "normal",
            hit <= 5 ? "Battery critically low" : "Battery low",
            percentage + "% remaining"
        ]
        warnProcess.running = true
    }

    function refresh() {
        if (!readProcess.running) {
            readProcess.running = true
        }
    }

    property Timer pollTimer: Timer {
        interval: 10000
        repeat: true
        running: true
        triggeredOnStart: true
        onTriggered: batteryManager.refresh()
    }

    readonly property var statePriority: ["Discharging", "Charging", "Not charging", "Full"]

    function _applyPacks(rows) {
        if (rows.length === 0) {
            present = false
            warnedAt = 0
            return
        }
        present = true
        const sumOf = key => rows.reduce((acc, r) => acc + r[key], 0)
        const weighable = key => rows.every(r => r[key + "Full"] > 0 && !isNaN(r[key + "Now"]))
        let pct = NaN
        if (rows.length === 1) pct = rows[0].capacity
        else if (weighable("energy")) pct = Math.round(100 * sumOf("energyNow") / sumOf("energyFull"))
        else if (weighable("charge")) pct = Math.round(100 * sumOf("chargeNow") / sumOf("chargeFull"))
        else pct = Math.round(rows.reduce((acc, r) => acc + r.capacity, 0) / rows.length)
        if (!isNaN(pct)) percentage = pct
        const states = rows.map(r => r.status)
        state = statePriority.find(s => states.includes(s)) || states[0] || "Unknown"
        _applyWarnings()
    }

    property Process readProcess: Process {
        command: ["bash", "-c",
            "for d in /sys/class/power_supply/BAT*; do [ -d \"$d\" ] || continue; r=(); " +
            "for f in capacity status energy_now energy_full charge_now charge_full; do r+=(\"$(cat \"$d/$f\" 2>/dev/null)\"); done; " +
            "(IFS=$'\\t'; echo \"${r[*]}\"); done"]
        running: false
        property var rows: []

        stdout: SplitParser {
            onRead: data => {
                const f = data.split("\t")
                if (f.length < 6) return
                readProcess.rows.push({
                    capacity: parseInt(f[0]), status: f[1].trim(),
                    energyNow: parseInt(f[2]), energyFull: parseInt(f[3]),
                    chargeNow: parseInt(f[4]), chargeFull: parseInt(f[5])
                })
            }
        }

        onExited: () => {
            const rows = readProcess.rows
            readProcess.rows = []
            batteryManager._applyPacks(rows)
        }
    }

    property Process warnProcess: Process {
        command: []
        running: false
    }
}
