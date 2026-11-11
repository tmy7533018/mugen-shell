pragma Singleton
import QtQuick

// The bar sizes every margin against this width, and anything that has to land
// on the bar's grid from another process has to use the same reference.
QtObject {
    readonly property real baseWidth: 1920
    // Below this the panels' text and hit targets get too small to use.
    readonly property real minScale: 0.85

    function scaleTo(value, screenWidth) {
        return Math.round(value * Math.max(screenWidth, baseWidth * minScale) / baseWidth)
    }
}
