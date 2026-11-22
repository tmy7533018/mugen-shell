import QtQuick
import "../../lib" as Theme

// One ShaderEffect quad per layer; the edge is evaluated in assets/shaders/blob.frag.
// pointCount is accepted but ignored, so callers that still set it keep working.
Item {
    id: root

    property color blobColor: Qt.rgba(0.65, 0.55, 0.85, 0.9)
    property int layers: 3
    property real waveAmplitude: 3.0
    property real baseOpacity: 0.85
    property real animationSpeed: 0.08
    property int pointCount: 16
    property bool running: true
    property bool ambient: true
    property real edgeAlpha: 0.0

    // Shared clock in seconds, gated on visibility so hidden blobs stop churning uniforms.
    property real time: 0
    NumberAnimation on time {
        id: clock
        running: root.running && root.visible
        // Qt rejects paused on a stopped animation and does not re-apply it on restart, hence the clock.running term.
        paused: clock.running && root.ambient && !Theme.Motion.ambient
        loops: Animation.Infinite
        from: 0
        to: root.clockSpan
        duration: root.clockSpan * 1000
    }
    readonly property int clockSpan: 20 * 86400

    Repeater {
        model: root.layers

        ShaderEffect {
            anchors.fill: parent
            opacity: root.baseOpacity - index * 0.12
            blending: true

            readonly property real sizePx: Math.min(width, height)
            readonly property real ampPx: root.waveAmplitude + index * 3.0

            property color blobColor: root.blobColor
            readonly property real blobFragPhaseLoop: 20 * Math.PI
            property real time: speed > 0 ? (root.time * speed) % blobFragPhaseLoop / speed : 0
            // Floor is proportional so blobs under ~34px don't overflow.
            property real baseRadius: sizePx > 0 ? Math.max(sizePx * 0.25, sizePx / 2 - ampPx * 2) / sizePx : 0.25
            property real amplitude: sizePx > 0 ? ampPx / sizePx : 0.02
            property real centerAlpha: 0.9 - index * 0.12
            property real edgeAlpha: root.edgeAlpha
            // 13.33 rad/s per animationSpeed unit; inner layers drift faster.
            property real speed: (root.animationSpeed + index * 0.15) * 13.33
            // Random per-instance phases so no two blobs ripple in sync.
            property real phase1: Math.random() * 6.2832
            property real phase2: Math.random() * 6.2832
            property real phase3: Math.random() * 6.2832
            property real aa: sizePx > 0 ? 1.5 / sizePx : 0.01

            fragmentShader: Qt.resolvedUrl("../../assets/shaders/blob.frag.qsb")
        }
    }
}
