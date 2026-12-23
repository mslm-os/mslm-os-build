import QtQuick
import QtQuick.Controls

// MSLM OS login (black). Centered column: logo, avatar, user, password, sign in.
// RTL: when the selected keyboard layout is Arabic the whole layout mirrors via LayoutMirroring.
// Qt 6 / SDDM 0.20+. No SddmComponents import is needed.
// Note: Rectangle has no font property, so the font family is a plain property
// on the root and is set on every Text, TextField and Button below.
Rectangle {
    id: root
    color: config.backgroundColor
    property bool rtl: keyboard && keyboard.layouts && keyboard.layouts[keyboard.currentLayout] && keyboard.layouts[keyboard.currentLayout].shortName === "ara"
    property string fam: rtl ? config.fontFamilyArabic : config.fontFamily
    LayoutMirroring.enabled: rtl
    LayoutMirroring.childrenInherit: true

    // On a fresh install lastUser is empty, so fall back to the first user in the list.
    property string firstUser: ""
    property string firstReal: ""
    property string picked: ""
    readonly property string user: picked.length > 0 ? picked : ((userModel.lastUser && userModel.lastUser.length > 0) ? userModel.lastUser : firstUser)
    readonly property int layoutCount: (keyboard && keyboard.layouts) ? keyboard.layouts.length : 0
    readonly property string layoutLabel: {
        if (layoutCount < 1) return ""
        var n = keyboard.layouts[keyboard.currentLayout].shortName
        return n === "ara" ? "\u0639" : ((n === "us" || n === "gb") ? "EN" : n.toUpperCase())
    }
    function nextLayout() { if (layoutCount > 1) keyboard.currentLayout = (keyboard.currentLayout + 1) % layoutCount }
    Repeater {
        model: userModel
        delegate: Item {
            Component.onCompleted: if (index === 0) { root.firstUser = model.name; root.firstReal = model.realName ? model.realName : "" }
        }
    }

    function doLogin() { sddm.login(root.user, pw.text, sessionModel.lastIndex) }

    Image { anchors.fill: parent; source: config.background; fillMode: Image.PreserveAspectCrop }

    Image { id: logo; source: config.logo; width: 120; height: 120
             anchors.horizontalCenter: parent.horizontalCenter; y: Math.round(root.height * 0.12) }
    Text { text: "MSLM OS"; color: config.mutedColor; font.family: root.fam; font.pixelSize: 22; font.letterSpacing: 10
            anchors.horizontalCenter: parent.horizontalCenter; y: logo.y + logo.height + 12 }

    Column {
        anchors.horizontalCenter: parent.horizontalCenter; y: Math.round(root.height * 0.35); spacing: 16
        Rectangle { width: 96; height: 96; radius: 48; color: config.surfaceColor; anchors.horizontalCenter: parent.horizontalCenter
            Text { anchors.centerIn: parent; text: root.user.length > 0 ? root.user.charAt(0).toUpperCase() : ""; color: config.accentColor; font.family: root.fam; font.pixelSize: 40 } }
        Text { visible: userModel.count <= 1; text: root.user; color: config.accentColor; font.family: root.fam; font.pixelSize: 28; anchors.horizontalCenter: parent.horizontalCenter }
        ComboBox { id: picker; visible: userModel.count > 1; width: 360; height: 48; model: userModel; textRole: "name"
            font.family: root.fam; font.pixelSize: 22
            anchors.horizontalCenter: parent.horizontalCenter
            Component.onCompleted: { for (var i = 0; i < count; i++) if (textAt(i) === root.user) { currentIndex = i; break } }
            onActivated: { root.picked = textAt(index); pw.text = ""; pw.forceActiveFocus() }
            contentItem: Text { text: picker.displayText; color: config.accentColor; font.family: root.fam; font.pixelSize: 22
                verticalAlignment: Text.AlignVCenter; horizontalAlignment: Text.AlignHCenter; elide: Text.ElideRight }
            indicator: Text { text: "\u25BE"; color: config.mutedColor; font.pixelSize: 18; anchors.verticalCenter: parent.verticalCenter
                x: root.rtl ? 14 : picker.width - width - 14 }
            background: Rectangle { radius: 12; color: "transparent"; border.color: config.surfaceColor; border.width: 2 }
            delegate: ItemDelegate { width: picker.width; height: 44
                contentItem: Text { text: model.name; color: config.accentColor; font.family: root.fam; font.pixelSize: 20; verticalAlignment: Text.AlignVCenter; horizontalAlignment: Text.AlignHCenter }
                background: Rectangle { color: highlighted || hovered ? config.surfaceColor : config.backgroundColor } }
            popup.background: Rectangle { radius: 12; color: config.backgroundColor; border.color: config.surfaceColor; border.width: 2 } }
        TextField { id: pw; width: 360; height: 52; echoMode: TextInput.Password; placeholderText: qsTr("Password")
            color: config.accentColor; placeholderTextColor: config.mutedColor; font.family: root.fam; font.pixelSize: 20
            horizontalAlignment: root.rtl ? TextInput.AlignRight : TextInput.AlignLeft
            background: Rectangle { radius: 12; color: "transparent"; border.color: pw.activeFocus ? config.accentColor : config.surfaceColor; border.width: 2 }
            Keys.onReturnPressed: root.doLogin()
            Keys.onEnterPressed: root.doLogin()
            focus: true }
        Button { id: signIn; width: 360; height: 52; text: qsTr("Sign in"); font.family: root.fam
            contentItem: Text { text: signIn.text; color: config.onAccentColor; font.family: root.fam; font.pixelSize: 20; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter }
            background: Rectangle { radius: 12; color: config.accentColor }
            onClicked: root.doLogin() }
    }
    // Keyboard layout switch (top corner, follows reading direction). Click to cycle, e.g. EN <-> ع.
    Button { id: layoutBtn; visible: root.layoutCount > 1; width: 64; height: 40; text: root.layoutLabel; font.family: root.fam
        anchors.top: parent.top; anchors.topMargin: 24
        anchors.right: parent.right; anchors.rightMargin: 24   // LayoutMirroring moves it to the left in RTL
        contentItem: Text { text: layoutBtn.text; color: config.accentColor; font.family: root.fam; font.pixelSize: 18; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter }
        background: Rectangle { radius: 12; color: "transparent"; border.color: config.surfaceColor; border.width: 2 }
        onClicked: { root.nextLayout(); pw.forceActiveFocus() } }
    Connections { target: sddm; function onLoginFailed() { pw.text = ""; pw.placeholderText = qsTr("Wrong password") } }
}
