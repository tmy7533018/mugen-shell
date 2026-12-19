import QtQuick

TextInput {
    id: root

    signal typed(string committed)
    signal eraseRequested
    signal clearRequested
    signal submitRequested

    width: 0
    height: 0
    opacity: 0
    focus: true
    // The invisible caret would still repaint the lock on every blink.
    cursorDelegate: Item {}
    // Password echo strips ImhHiddenText, and fcitx5 only steps aside for a field that keeps it.
    echoMode: TextInput.NoEcho
    inputMethodHints: Qt.ImhHiddenText | Qt.ImhSensitiveData | Qt.ImhNoPredictiveText

    // A key or compose sequence commits one character; anything longer is a paste or fcitx5's clipboard history.
    function isOneCharacter(s) {
        return /^(?:[\uD800-\uDBFF][\uDC00-\uDFFF]|[\s\S])$/.test(s.normalize("NFC"))
    }

    onTextEdited: {
        const committed = text.replace(/[\x00-\x1f\x7f]/g, "")
        remove(0, length)
        if (isOneCharacter(committed)) typed(committed)
    }

    Keys.onPressed: event => {
        event.accepted = true
        if (event.matches(StandardKey.Paste)) return
        switch (event.key) {
        case Qt.Key_Return:
        case Qt.Key_Enter:
            root.submitRequested()
            return
        case Qt.Key_Backspace:
            if (event.modifiers & Qt.ControlModifier) root.clearRequested()
            else root.eraseRequested()
            return
        case Qt.Key_Escape:
            root.clearRequested()
            return
        case Qt.Key_Insert:
            return
        }
        if (event.modifiers & Qt.ControlModifier) {
            if (event.key === Qt.Key_U || event.key === Qt.Key_W)
                root.clearRequested()
            return
        }
        event.accepted = false
    }

    Component.onCompleted: forceActiveFocus()
}
