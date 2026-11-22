import QtQuick
import Quickshell
import Quickshell.Io

QtObject {
    id: palette

    readonly property string cacheDir: {
        let xdg = Quickshell.env("XDG_CACHE_HOME")
        if (!xdg || xdg === "") xdg = Quickshell.env("HOME") + "/.cache"
        return xdg + "/mugen-shell"
    }

    property string colorsJsonFile: cacheDir + "/colors.json"
    property string themeModeFile: Paths.stateDir + "/theme-mode"

    property string themeMode: "dark"
    property bool themeSaveQueued: false
    property bool themePropagateQueued: false

    function toggleThemeMode() {
        themeMode = (themeMode === "dark") ? "light" : "dark"
        saveThemeMode()
    }

    function saveThemeMode() {
        // running = true on an already-running Process is a no-op, so a second toggle would vanish.
        if (saveThemeModeProcess.running) {
            themeSaveQueued = true
            return
        }
        _writeThemeMode()
    }

    function _writeThemeMode() {
        saveThemeModeProcess.command =
            JsonStore.atomicWriteArgv(Paths.stateDir, themeModeFile, themeMode)
        saveThemeModeProcess.running = true
    }

    // Only the process that wrote the file propagates; the rest follow through themeModeWatcher.
    function _propagateThemeMode() {
        if (propagateThemeModeProcess.running) {
            themePropagateQueued = true
            return
        }
        propagateThemeModeProcess.command =
            ["bash", Quickshell.shellDir + "/scripts/apply-theme-mode.sh", themeMode]
        propagateThemeModeProcess.running = true
    }
    
    function loadThemeMode() {
        readThemeModeProcess.running = true
    }

    // Read synchronously, or every colour drags through the 3s Behavior from the literals.
    property FileView colorsSeed: FileView {
        path: palette.colorsJsonFile
        blockLoading: true
        watchChanges: true
        printErrors: false

        onFileChanged: colorsSeed.reload()

        // reload() is asynchronous: text() right after it still returns the previous contents.
        onLoaded: palette.applyColors(colorsSeed.text())
    }

    function applyColors(raw) {
        try {
            const colors = JSON.parse(String(raw).trim()).colors
            if (!colors) return
            if (colors.primary && colors.primary.hex) palette.primaryHex = colors.primary.hex
            if (colors.secondary && colors.secondary.hex) palette.secondaryHex = colors.secondary.hex
            if (colors.tertiary && colors.tertiary.hex) palette.tertiaryHex = colors.tertiary.hex
        } catch (e) {
        }
    }

    function seedHex(name, fallback) {
        try {
            let colors = JSON.parse(palette.colorsSeed.text()).colors
            if (colors && colors[name] && colors[name].hex) return colors[name].hex
        } catch (e) {
        }
        return fallback
    }

    property string primaryHex: palette.seedHex("primary", "#a68cd9")
    property string secondaryHex: palette.seedHex("secondary", "#b8a5e0")
    property string tertiaryHex: palette.seedHex("tertiary", "#c9b8e8")
    
    property FileView themeModeWatcher: FileView {
        path: palette.themeModeFile
        watchChanges: true
        preload: false
        printErrors: false

        onFileChanged: {
            palette.loadThemeMode()
        }
    }

    property Process readThemeModeProcess: Process {
        command: ["cat", palette.themeModeFile]
        running: false
        property string output: ""
        
        stdout: SplitParser {
            onRead: data => { readThemeModeProcess.output += data }
        }
        
        onExited: (exitCode) => {
            // Until our own write lands the file still holds the previous mode, undoing a newer toggle.
            const ourWritePending = palette.saveThemeModeProcess.running || palette.themeSaveQueued
            if (!ourWritePending && exitCode === 0 && readThemeModeProcess.output.trim().length > 0) {
                let mode = readThemeModeProcess.output.trim()
                if (mode === "light" || mode === "dark") {
                    palette.themeMode = mode
                }
            }
            readThemeModeProcess.output = ""
        }
    }
    
    property Process saveThemeModeProcess: Process {
        id: themeModeWriter
        command: []
        running: false
        property bool failed: false

        stderr: SplitParser { onRead: data => console.warn("Colors: saving", palette.themeModeFile, "failed:", data) }
        onExited: exitCode => themeModeWriter.failed = exitCode !== 0

        onRunningChanged: {
            if (running) return
            if (palette.themeSaveQueued) {
                palette.themeSaveQueued = false
                palette._writeThemeMode()
                return
            }
            if (!themeModeWriter.failed) palette._propagateThemeMode()
        }
    }

    property Process propagateThemeModeProcess: Process {
        command: []
        running: false

        onRunningChanged: {
            if (running || !palette.themePropagateQueued) return
            palette.themePropagateQueued = false
            palette._propagateThemeMode()
        }
    }
    
    Component.onCompleted: {
        loadThemeMode()
    }
    
    property color _glowPrimary: Qt.rgba(
        parseInt(primaryHex.substring(1, 3), 16) / 255,
        parseInt(primaryHex.substring(3, 5), 16) / 255,
        parseInt(primaryHex.substring(5, 7), 16) / 255,
        0.85
    )
    
    property color _glowSecondary: Qt.rgba(
        parseInt(secondaryHex.substring(1, 3), 16) / 255,
        parseInt(secondaryHex.substring(3, 5), 16) / 255,
        parseInt(secondaryHex.substring(5, 7), 16) / 255,
        0.85
    )
    
    property color _glowTertiary: Qt.rgba(
        parseInt(tertiaryHex.substring(1, 3), 16) / 255,
        parseInt(tertiaryHex.substring(3, 5), 16) / 255,
        parseInt(tertiaryHex.substring(5, 7), 16) / 255,
        0.85
    )
    
    property color _chipActiveBg: Qt.rgba(
        parseInt(primaryHex.substring(1, 3), 16) / 255,
        parseInt(primaryHex.substring(3, 5), 16) / 255,
        parseInt(primaryHex.substring(5, 7), 16) / 255,
        0.25
    )
    
    property color _chipActiveBorder: Qt.rgba(
        parseInt(primaryHex.substring(1, 3), 16) / 255,
        parseInt(primaryHex.substring(3, 5), 16) / 255,
        parseInt(primaryHex.substring(5, 7), 16) / 255,
        0.40
    )
    
    property color _accent: Qt.rgba(
        parseInt(primaryHex.substring(1, 3), 16) / 255,
        parseInt(primaryHex.substring(3, 5), 16) / 255,
        parseInt(primaryHex.substring(5, 7), 16) / 255,
        0.85
    )
    
    onPrimaryHexChanged: {
        let newColor = Qt.rgba(
            parseInt(primaryHex.substring(1, 3), 16) / 255,
            parseInt(primaryHex.substring(3, 5), 16) / 255,
            parseInt(primaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        let newBgColor = Qt.rgba(
            parseInt(primaryHex.substring(1, 3), 16) / 255,
            parseInt(primaryHex.substring(3, 5), 16) / 255,
            parseInt(primaryHex.substring(5, 7), 16) / 255,
            0.25
        )
        let newBorderColor = Qt.rgba(
            parseInt(primaryHex.substring(1, 3), 16) / 255,
            parseInt(primaryHex.substring(3, 5), 16) / 255,
            parseInt(primaryHex.substring(5, 7), 16) / 255,
            0.40
        )
        _glowPrimary = newColor
        _chipActiveBg = newBgColor
        _chipActiveBorder = newBorderColor
        _accent = newColor
        colorAnimator.animatedGlowPrimary = newColor
        colorAnimator.animatedChipActiveBg = newBgColor
        colorAnimator.animatedChipActiveBorder = newBorderColor
        colorAnimator.animatedAccent = newColor
    }
    
    onSecondaryHexChanged: {
        let newColor = Qt.rgba(
            parseInt(secondaryHex.substring(1, 3), 16) / 255,
            parseInt(secondaryHex.substring(3, 5), 16) / 255,
            parseInt(secondaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        _glowSecondary = newColor
        colorAnimator.animatedGlowSecondary = newColor
    }
    
    onTertiaryHexChanged: {
        let newColor = Qt.rgba(
            parseInt(tertiaryHex.substring(1, 3), 16) / 255,
            parseInt(tertiaryHex.substring(3, 5), 16) / 255,
            parseInt(tertiaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        _glowTertiary = newColor
        colorAnimator.animatedGlowTertiary = newColor
    }
    
    property Item colorAnimator: Item {
        property color animatedGlowPrimary: Qt.rgba(
            parseInt(palette.primaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.primaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.primaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        property color animatedGlowSecondary: Qt.rgba(
            parseInt(palette.secondaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.secondaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.secondaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        property color animatedGlowTertiary: Qt.rgba(
            parseInt(palette.tertiaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.tertiaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.tertiaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        property color animatedChipActiveBg: Qt.rgba(
            parseInt(palette.primaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.primaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.primaryHex.substring(5, 7), 16) / 255,
            0.25
        )
        property color animatedChipActiveBorder: Qt.rgba(
            parseInt(palette.primaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.primaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.primaryHex.substring(5, 7), 16) / 255,
            0.40
        )
        property color animatedAccent: Qt.rgba(
            parseInt(palette.primaryHex.substring(1, 3), 16) / 255,
            parseInt(palette.primaryHex.substring(3, 5), 16) / 255,
            parseInt(palette.primaryHex.substring(5, 7), 16) / 255,
            0.85
        )
        
        Behavior on animatedGlowPrimary {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
        
        Behavior on animatedGlowSecondary {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
        
        Behavior on animatedGlowTertiary {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
        
        Behavior on animatedChipActiveBg {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
        
        Behavior on animatedChipActiveBorder {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
        
        Behavior on animatedAccent {
            ColorAnimation {
                duration: 3000
                easing.type: Easing.InOutCubic
            }
        }
    }
    
    // Same reason as accent: the pastel glow is invisible on a light face.
    property color glowPrimary: {
        const animated = colorAnimator.animatedGlowPrimary
        return onLightSurface ? onLightVariant(animated) : animated
    }
    property color glowSecondary: {
        const animated = colorAnimator.animatedGlowSecondary
        return onLightSurface ? onLightVariant(animated) : animated
    }
    property color glowTertiary: {
        const animated = colorAnimator.animatedGlowTertiary
        return onLightSurface ? onLightVariant(animated) : animated
    }
    
    // The bar / Yura panel / lock face base fill. MugenSurface reads these.
    property var settings: null
    readonly property real glassOpacityDark: settings && isFinite(settings.glassOpacityDark) ? settings.glassOpacityDark : 0.82
    readonly property real glassOpacityLight: settings && isFinite(settings.glassOpacityLight) ? settings.glassOpacityLight : 0.65
    readonly property color surfaceBaseDark: Qt.rgba(20 / 255, 22 / 255, 26 / 255, glassOpacityDark)
    readonly property color surfaceBaseLight: Qt.rgba(0.50, 0.48, 0.58, glassOpacityLight)

    // Window shells set this to the bar's colour; unset leaves the glass tokens alone.
    property color windowTint: "transparent"
    readonly property bool hasWindowTint: windowTint.a > 0

    // A low alpha lets the unknown backdrop dominate, so weight the tint against a mid-dark guess.
    readonly property real _assumedBackdropLuma: 0.35
    readonly property bool onLightSurface: {
        if (!hasWindowTint) return false
        const tint = 0.299 * windowTint.r + 0.587 * windowTint.g + 0.114 * windowTint.b
        return tint * windowTint.a + _assumedBackdropLuma * (1 - windowTint.a) > 0.5
    }

    readonly property real surfaceLightness: hasWindowTint ? windowTint.hslLightness : 0

    readonly property real surfaceLuma:
        0.299 * windowTint.r + 0.587 * windowTint.g + 0.114 * windowTint.b

    // Qt.darker() scales RGB down and muddies a pastel, so keep the hue and darken instead. The target is
    // perceived luminance, not HSL lightness: yellows stay bright at a lightness that already darkens blues.
    readonly property real _onLightTargetLuma: Math.max(0.20, surfaceLuma - 0.42)
    // Callers sitting in a row of near-black icons pass a lower target than decorative fills want.
    function onLightVariant(c, targetLuma) {
        const target = targetLuma === undefined ? _onLightTargetLuma : targetLuma
        const grey = c.hslHue < 0 || c.hslSaturation < 0.08
        // Full saturation: BlobEffect roughly halves the chroma of whatever colour it is handed.
        const build = l => grey ? Qt.hsla(0, 0, l, c.a) : Qt.hsla(c.hslHue, 1.0, l, c.a)

        let l = Math.min(c.hslLightness, 0.72)
        let out = build(l)
        for (let i = 0; i < 4; i++) {
            const luma = 0.299 * out.r + 0.587 * out.g + 0.114 * out.b
            if (luma <= target) break
            l *= target / luma
            out = build(l)
        }
        return out
    }

    readonly property color onLightTextPrimary: Qt.rgba(0.10, 0.10, 0.14, 0.92)
    readonly property color onLightTextSecondary: Qt.rgba(0.26, 0.26, 0.33, 0.90)
    readonly property color onLightTextFaint: Qt.rgba(0.42, 0.42, 0.50, 0.85)

    // Destructive-action red. The dark value is the literal the settings tree used before.
    readonly property color dangerOnDark: Qt.rgba(0.95, 0.55, 0.65, 1.0)
    readonly property color dangerOnLight: Qt.rgba(0.62, 0.10, 0.20, 1.0)
    property color danger: onLightSurface ? dangerOnLight : dangerOnDark

    readonly property color darkSurfaceBorder: Qt.rgba(0.70, 0.65, 0.90, 0.3)
    readonly property color darkSurfaceGlass: Qt.rgba(0.08, 0.05, 0.15, 0.32)
    readonly property color darkTextPrimary: Qt.rgba(0.92, 0.92, 0.96, 0.90)
    readonly property color darkTextSecondary: Qt.rgba(0.72, 0.72, 0.82, 0.90)
    readonly property color darkTextFaint: Qt.rgba(0.62, 0.62, 0.72, 0.90)
    readonly property color darkChipInactiveBg: Qt.rgba(0.45, 0.45, 0.60, 0.10)
    readonly property color darkChipInactiveBorder: Qt.rgba(0.55, 0.55, 0.68, 0.15)
    readonly property color darkSurfaceInsetSubtle: Qt.rgba(0, 0, 0, 0.25)
    readonly property color darkSurfaceInsetCard: Qt.rgba(0, 0, 0, 0.65)
    readonly property color darkSurfaceInsetCardHover: Qt.rgba(0, 0, 0, 0.75)

    // Light mode is clear glass, not a white theme: the wallpaper bleeds through and text stays white.
    readonly property color lightSurfaceBorder: Qt.rgba(1.0, 1.0, 1.0, 0.35)
    readonly property color lightSurfaceGlass: Qt.rgba(1.0, 1.0, 1.0, 0.15)
    readonly property color lightTextPrimary: Qt.rgba(0.92, 0.92, 0.96, 0.90)
    readonly property color lightTextSecondary: Qt.rgba(0.72, 0.72, 0.82, 0.90)
    readonly property color lightTextFaint: Qt.rgba(0.62, 0.62, 0.72, 0.90)
    readonly property color lightChipInactiveBg: Qt.rgba(1.0, 1.0, 1.0, 0.12)
    readonly property color lightChipInactiveBorder: Qt.rgba(1.0, 1.0, 1.0, 0.20)
    readonly property color lightSurfaceInsetSubtle: Qt.rgba(0, 0, 0, 0.18)
    readonly property color lightSurfaceInsetCard: Qt.rgba(0, 0, 0, 0.40)
    readonly property color lightSurfaceInsetCardHover: Qt.rgba(0, 0, 0, 0.55)

    property color surfaceBorder: themeMode === "light" ? lightSurfaceBorder : darkSurfaceBorder
    property color surfaceGlass: themeMode === "light" ? lightSurfaceGlass : darkSurfaceGlass
    property color textPrimary: onLightSurface ? onLightTextPrimary
        : (themeMode === "light" ? lightTextPrimary : darkTextPrimary)
    // Text renders darker than icons at the same colour, so bar text uses this to sit level.
    property color textPrimaryBright: Qt.rgba(
        Math.min(1.0, textPrimary.r * 1.05),
        Math.min(1.0, textPrimary.g * 1.05),
        Math.min(1.0, textPrimary.b * 1.05),
        textPrimary.a)
    property color textSecondary: onLightSurface ? onLightTextSecondary
        : (themeMode === "light" ? lightTextSecondary : darkTextSecondary)
    property color textFaint: onLightSurface ? onLightTextFaint
        : (themeMode === "light" ? lightTextFaint : darkTextFaint)
    property color chipInactiveBg: themeMode === "light" ? lightChipInactiveBg : darkChipInactiveBg
    property color chipInactiveBorder: themeMode === "light" ? lightChipInactiveBorder : darkChipInactiveBorder
    property color surfaceInsetSubtle: themeMode === "light" ? lightSurfaceInsetSubtle : darkSurfaceInsetSubtle
    property color surfaceInsetCard: hasWindowTint ? windowTint
        : (themeMode === "light" ? lightSurfaceInsetCard : darkSurfaceInsetCard)
    property color surfaceInsetCardHover: themeMode === "light" ? lightSurfaceInsetCardHover : darkSurfaceInsetCardHover

    property color chipActiveBg: colorAnimator.animatedChipActiveBg
    property color chipActiveBorder: colorAnimator.animatedChipActiveBorder
    // The palette is pinned to the dark ramp, so its pastel accent vanishes on a light surface.
    property color accent: {
        const animated = colorAnimator.animatedAccent
        return onLightSurface ? onLightVariant(animated) : animated
    }

    // Menus and the group panel sit over unblurred app icons, so they stay dark in light mode too; only the hue follows the wallpaper.
    readonly property color popupFace: themeMode === "light"
        ? Qt.hsla(Math.max(0, accent.hslHue), accent.hslSaturation * 0.3, 0.14, 0.72)
        : Qt.hsla(Math.max(0, accent.hslHue), accent.hslSaturation * 0.55, 0.12, 0.92)

    Behavior on surfaceBorder { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on surfaceGlass { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on textPrimary { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on textSecondary { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on textFaint { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on chipInactiveBg { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on chipInactiveBorder { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on surfaceInsetSubtle { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on surfaceInsetCard { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
    Behavior on surfaceInsetCardHover { ColorAnimation { duration: 400; easing.type: Easing.InOutCubic } }
}
