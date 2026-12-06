/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import QtQuick 2.5
import QtQuick.Effects
import QtQuick.Layouts 1.14

import Mozilla.Shared 1.0
import Mozilla.VPN 1.0
import components 0.1
import "qrc:/nebula/utils/MZAssetLookup.js" as MZAssetLookup

Item {
    id: box

    function handleConnectionStateChange() {
        // Notify accessibility client of connection state
        if (!logoTitle.Accessible.ignored) {
            let notificationText = (logoTitle.text + '. ');
            if (logoSubtitle.visible)
                notificationText += (logoSubtitle.text + '. ');
            if (connectedStateDescription.visible)
                notificationText += (connectedStateDescription.text + '. ');

            MZAccessibleNotification.notify(logoTitle, notificationText);
        }
    }

    Layout.preferredHeight: 318
    Layout.fillWidth: true
    Layout.leftMargin: MZTheme.theme.listSpacing
    Layout.rightMargin: MZTheme.theme.listSpacing
    Layout.alignment: Qt.AlignHCenter

    Behavior on Layout.preferredWidth  {
        NumberAnimation {
            duration: 1000
            easing.type: Easing.InOutQuad
        }
    }

    Rectangle {
        id: boxBackground

        property var maximumBoxHeight: window.safeContentHeight - MZTheme.theme.windowMargin * 2 - (window.fullscreenRequired() ? box.y + MZTheme.theme.windowMargin : 0);
        color: MZTheme.colors.transparent

        radius: MZTheme.theme.cornerRadius * 2
        antialiasing: true

        border.width: MZTheme.colors.cardBorder !== MZTheme.colors.transparent ? 2 : 0
        border.color: MZTheme.colors.cardBorder

        height: box.height
        width: box.width
    }

    MZDropShadowWithStates {
        anchors.fill: boxBackground
        radius: boxBackground.radius
        z: -1
    }

    states: [
        State {
            name: "stateInitializing"
            when: VPNController.state === VPNController.StateInitializing || VPNController.state === VPNController.StatePermissionRequired

            PropertyChanges {
                target: boxBackground
                color: MZTheme.colors.bgColorStronger
            }

            PropertyChanges {
                target: logoTitle
                //% "VPN is off"
                text: qsTrId("vpn.controller.deactivated")
                color: MZTheme.colors.fontColorDark
            }

            PropertyChanges {
                target: logoSubtitle
                //% "Turn on to protect your privacy"
                text: qsTrId("vpn.controller.activationSloagan")
                color: MZTheme.colors.fontColor
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }

        },
        State {
            name: "stateOff"
            when: VPNController.state === VPNController.StateOff ||
                  VPNController.state === VPNController.StateOnPartial

            PropertyChanges {
                target: boxBackground
                color: MZTheme.colors.bgColorStronger
            }

            PropertyChanges {
                target: logoTitle
                text: qsTrId("vpn.controller.deactivated")
                color: MZTheme.colors.fontColorDark
            }

            PropertyChanges {
                target: logoSubtitle
                text: qsTrId("vpn.controller.activationSloagan")
                color: MZTheme.colors.fontColor
                opacity: 1
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }

        },
        State {
            name: "stateRegeneratingKey"
            when: (VPNController.state === VPNController.StateRegeneratingKey)

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                text: qsTrId("vpn.controller.connectingState")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                text: MZI18n.ControllerRegeneratingKey
                color: MZTheme.colors.fontColorInverted
                opacity: 0.8
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }

        },
        State {
            name: "stateConnecting"
            when: (VPNController.state === VPNController.StateConnecting)

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                //% "Connecting…"
                text: qsTrId("vpn.controller.connectingState")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                //% "Masking connection and location"
                text: qsTrId("vpn.controller.activating")
                color: MZTheme.colors.fontColorInverted
                opacity: 0.8
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }

        },
        State {
            name: "stateConfirming"
            when: VPNController.state === VPNController.StateConfirming

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                text: qsTrId("vpn.controller.connectingState")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                text: VPNController.connectionRetry > 1 ?
                          //% "Attempting to confirm connection"
                          qsTrId("vpn.controller.attemptingToConfirm") :
                          qsTrId("vpn.controller.activating")
                color: MZTheme.colors.fontColorInverted
                opacity: 0.8
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }

        },
        State {
            name: "stateOn"
            when: (VPNController.state === VPNController.StateOn ||
                   VPNController.state === VPNController.StateSilentSwitching)

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                //% "VPN is on"
                text: qsTrId("vpn.controller.activated")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                visible: false
            }

            // logoSubtitleOn is controlled by ConnectionStability for StateOn

            PropertyChanges {
                target: animatedRings
                visible: true
                opacity: 1
                startAnimation: true
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: true // stays at 0 opacity unless obfuscation is actually enabled
            }
        },
        State {
            name: "stateDisconnecting"
            when: VPNController.state === VPNController.StateDisconnecting

            PropertyChanges {
                target: boxBackground
                color: MZTheme.colors.bgColorStronger
            }

            PropertyChanges {
                target: logoTitle
                //% "Disconnecting…"
                text: qsTrId("vpn.controller.disconnecting")
                color: MZTheme.colors.fontColorDark
            }

            PropertyChanges {
                target: logoSubtitle
                //% "Unmasking connection and location"
                text: qsTrId("vpn.controller.deactivating")
                color: MZTheme.colors.fontColor
                opacity: 1
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }
        },
        State {
            name: "stateConnectionError"
            when: (VPNController.state === VPNController.StateConnectionError)

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                //% "VPN is on"
                text: qsTrId("vpn.controller.activated")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                visible: false
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: true
            }

            PropertyChanges {
                target: animatedRings
                visible: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }
        },
        State {
            name: "stateSwitching"
            when: VPNController.state === VPNController.StateSwitching

            PropertyChanges {
                target: boxBackground
                color: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()) ?
                    MZTheme.colors.bgColorStronger :
                    MZTheme.colors.primary
            }

            PropertyChanges {
                target: logoTitle
                //% "Switching…"
                text: qsTrId("vpn.controller.switching")
                color: MZTheme.colors.fontColorInverted
            }

            PropertyChanges {
                target: logoSubtitle
                //% "From %1 to %2"
                //: Switches from location 1 to location 2
                text: qsTrId("vpn.controller.switchingDetail").arg(VPNCurrentServer.localizedPreviousExitCityName).arg(VPNCurrentServer.localizedExitCityName)
                color: MZTheme.colors.fontColorInverted
                opacity: 0.8
                visible: true
            }

            PropertyChanges {
                target: logoSubtitleOn
                visible: false
            }

            PropertyChanges {
                target: connectionStability
                visible: false
            }

            PropertyChanges {
                target: animatedRings
                visible: false
                opacity: 1
                startAnimation: false
            }

            PropertyChanges {
                target: obfuscationEnabled
                visible: false
            }
        }
    ]
    transitions: [
        Transition {
            to: "stateConnecting"

            ColorAnimation {
                target: boxBackground
                property: "color"
                duration: 200
            }

            ColorAnimation {
                target: logoTitle
                property: "color"
                duration: 200
            }

            ColorAnimation {
                target: logoSubtitle
                property: "color"
                duration: 200
            }

        },
        Transition {
            to: "stateDisconnecting"

            ColorAnimation {
                target: boxBackground
                property: "color"
                duration: 200
            }

            ColorAnimation {
                target: logoTitle
                property: "color"
                duration: 200
            }

            ColorAnimation {
                target: logoSubtitle
                property: "color"
                duration: 200
            }

        }
    ]

    MZAnimatedRings {
        id: animatedRings
        // Make sure we only do the render animation when
        // The element is visible &&
        // the application is not minimized
        isCurrentyVisible: stackview.depth === 1 &&
            (Qt.application.state === Qt.ApplicationActive ||
            Qt.application.state === Qt.ApplicationInactive)
    }

    MultiEffect {
        id: animatedRingsDarkEffect
        anchors.fill: animatedRings
        colorization: 1.0
        colorizationColor: MZTheme.colors.fontColor
        opacity: animatedRings.opacity
        source: animatedRings
        visible: animatedRings.visible
            && MZTheme.colors.cardBorder !== MZTheme.colors.transparent
            && !MZTheme.isThemeDark()
    }

    ControllerImage {
        id: logo

        anchors.horizontalCenter: parent.horizontalCenter
        y: 48
        height: 80
        width: 80
    }

    MZIconButton {
        id: ipInfoToggleButton
        objectName: "ipInfoToggleButton"

        property bool ready: visible && !opacityAnimation.running
        property var connectionInfoCloseText: MZI18n.GlobalClose

        anchors {
            right: parent.right
            rightMargin: MZTheme.theme.windowMargin / 2
            top: parent.top
            topMargin: MZTheme.theme.windowMargin / 2
        }
        accessibleName: ipInfoPanel.isOpen
            ? connectionInfoCloseText
            : MZI18n.ConnectionInfoConnectionInformation
        Accessible.ignored: !enabled || !visible
        buttonColorScheme: (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark())
            ? MZTheme.colors.iconButtonLightBackground
            : MZTheme.colors.iconButtonDarkBackground
        enabled: visible && VPNConnectionHealth.stability !== VPNConnectionHealth.NoSignal
        opacity: visible ? 1 : 0
        visible: VPNController.state === VPNController.StateOn || VPNController.state === VPNController.StateSilentSwitching
        z: 1
        onClicked: {
            ipInfoPanel.isOpen = !ipInfoPanel.isOpen;
        }

        Image {
            id: ipInfoToggleIcon
            property int iconSize: ipInfoPanel.isOpen
                ? MZTheme.theme.iconSize
                : MZTheme.theme.iconSize * 1.5

            anchors.centerIn: ipInfoToggleButton
            source: {
                if (ipInfoPanel.isOpen) {
                    return MZAssetLookup.getImageSource("CloseWhite");
                }
                return (MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark())
                    ? MZAssetLookup.getImageSource("InfoIcon")
                    : MZAssetLookup.getImageSource("InfoIconControllerPanel");
            }
            sourceSize {
                height: iconSize
                width: iconSize
            }
            opacity: parent.enabled ? 1 : .6
            visible: !ipInfoToggleIconBlackEffect.visible
        }

        MultiEffect {
            id: ipInfoToggleIconBlackEffect
            anchors.fill: ipInfoToggleIcon
            colorization: 1.0
            colorizationColor: MZTheme.colors.fontColor
            opacity: ipInfoToggleIcon.opacity
            source: ipInfoToggleIcon
            visible: MZTheme.colors.cardBorder !== MZTheme.colors.transparent && !MZTheme.isThemeDark()
        }

        Behavior on opacity {
            NumberAnimation {
                id: opacityAnimation
                duration: 300
            }
        }
    }

    Column {
        id: col

        spacing: 0
        anchors.left: box.left
        anchors.right: box.right
        anchors.top: logo.bottom
        anchors.topMargin: 24
        width: parent.width

        function handleMultilineText() {

            const titleIsWrapped = logoTitle.lineCount > 1;
            const subTitleIsWrapped = (logoSubtitle.visible && logoSubtitle.lineCount > 1 || (connectionStability.visible && connectionStability.gridFlow === Grid.TopToBottom));

            if (titleIsWrapped && subTitleIsWrapped) {
                col.anchors.topMargin = 12
                spacer.height = 6;
                return;
            }

            if (subTitleIsWrapped) {
                col.anchors.topMargin = 24
                spacer.height = 4;
                return;
            }

            if (titleIsWrapped) {
                col.anchors.topMargin = 16
                spacer.height = 12;
                return;
            }
            col.anchors.topMargin = 24
            spacer.height = 16;
        }

        MZHeadline {
            id: logoTitle
            objectName: "controllerTitle"
            lineHeight: MZTheme.theme.labelLineHeight
            font.pixelSize: 22
            Accessible.ignored: ipInfoPanel.isOpen || !visible
            width: parent.width
            onPaintedHeightChanged: if (visible) col.handleMultilineText()
            onTextChanged: handleConnectionStateChange()
        }

        MZVerticalSpacer {
            id: spacer
            height: 16
        }

        MZInterLabel {
            id: logoSubtitle
            objectName: "controllerSubTitle"

            color: MZTheme.colors.fontColorDark
            lineHeight: MZTheme.theme.controllerInterLineHeight
            width: parent.width - MZTheme.theme.windowMargin
            anchors.horizontalCenter: parent.horizontalCenter
            onPaintedHeightChanged: if (visible) col.handleMultilineText()
            onVisibleChanged: if (visible) col.handleMultilineText()
            onTextChanged: handleConnectionStateChange()
        }

        RowLayout {
            // logoSubtitleOn and connectionStability are never shown at same time.
            // However, they must be in a row so that it does not adversely affect the
            // obfuscation text layout in certain situations. (See VPN-7794)
            anchors.horizontalCenter: parent.horizontalCenter

            RowLayout {
              id: logoSubtitleOn
              Layout.alignment: Qt.AlignHCenter

              opacity: 0.8
              onVisibleChanged: handleConnectionStateChange()

              MZInterLabel {
                id: connectedStateDescription
                objectName: "secureAndPrivateSubtitle"

                color: MZTheme.colors.fontColorInverted
                lineHeight: MZTheme.theme.controllerInterLineHeight
                Accessible.ignored: ipInfoPanel.isOpen || !visible

                //% "Secure and private"
                //: This refers to the user’s internet connection.
                text: qsTrId("vpn.controller.active") + " • "
                onPaintedHeightChanged: if (visible) col.handleMultilineText()
                onVisibleChanged: if (visible) col.handleMultilineText()
              }

              ConnectionTimer {
                id: connectionTime
                objectName: "connectionTimer"
                ignoreForAccessibility: true
              }
            }

            ConnectionStability {
                id: connectionStability
                Accessible.ignored: !visible
                Layout.preferredWidth: col.width
                implicitHeight: childrenRect.height
            }
        }

        MZInterLabel {
            id: obfuscationEnabled
            anchors.horizontalCenter: parent.horizontalCenter
            opacity: MZSettings.obfuscationPolicy !== MZSettings.NoObfuscation &&
                     MZSettings.obfuscationPolicy !== MZSettings.Port53 ? 0.8 : 0
            color: MZTheme.colors.fontColorInverted
            lineHeight: MZTheme.theme.controllerInterLineHeight
            visible: false

            Accessible.ignored: ipInfoPanel.isOpen || !visible

            text: MZI18n.ControllerObfuscationOn
        }

    }

    VPNToggle {
        id: toggle
        objectName: "controllerToggle"

        anchors {
            bottom: parent.bottom
            bottomMargin: 48
            horizontalCenterOffset: 0
            horizontalCenter: parent.horizontalCenter
        }
        enabled: !ipInfoPanel.visible

        Accessible.ignored: ipInfoPanel.isOpen || !visible
    }

    IPInfoPanel {
        id: ipInfoPanel
        objectName: "ipInfoPanel"

        opacity: ipInfoPanel.isOpen ? 1 : 0
        property int previousOpacity: opacity
        visible: opacity > 0

        onOpacityChanged: {
            previousOpacity = opacity
        }

        Connections {
            target: VPNConnectionHealth
            function onStabilityChanged() {
                if (ipInfoPanel.isOpen &&
                    VPNConnectionHealth.stability === VPNConnectionHealth.NoSignal) {
                     ipInfoPanel.isOpen = false;
                 }
            }
        }

        Connections {
            target: VPNController
            function onStateChanged() {
                if (VPNController.state === VPNController.StateDisconnecting || VPNController.state === VPNController.StateOff
                    || VPNController.state === VPNController.StateConnectionError || VPNController.state === VPNController.StateSwitching) {
                        ipInfoPanel.isOpen = false
                }
            }
        }
    }
}
