/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import QtQuick 2.15
import QtQuick.Layouts 1.15

import Mozilla.Shared 1.0
import Mozilla.VPN 1.0
import components 0.1
import components.forms 0.1

ColumnLayout {
    id: root

    property int dividerSpacing: MZTheme.theme.toggleRowDividerSpacing


    spacing: dividerSpacing

    // Whether the selected city (the entry city for multihop) has a server for
    // the method. Methods it doesn't support can't be picked.
    function cityOffersMethod(policy) {
        VPNCurrentServer.exitCityName;
        VPNCurrentServer.entryCityName;
        if (VPNCurrentServer.exitCityName === "") {
            return true;
        }
        return VPNCurrentServer.currentCityOffersObfuscationMethod(policy);
    }

    // Policy to restore when obfuscation is turned back on: the last one used
    // if the current city offers it, otherwise the first offered method.
    readonly property int policyToEnable: {
        if (MZSettings.lastObfuscationPolicy != MZSettings.NoObfuscation
            && cityOffersMethod(MZSettings.lastObfuscationPolicy)) {
            return MZSettings.lastObfuscationPolicy;
        }
        if (availableMethods.length > 0) {
            return availableMethods[0].settingValue;
        }
        return MZSettings.NoObfuscation;
    }

    readonly property var methods: [
        {
            objectName: "alwaysUsePort53",
            visible: true,
            settingValue: MZSettings.Port53,
            settingTitle: MZI18n.SettingsObfuscationPort53Title,
            settingDescription: MZI18n.SettingsObfuscationPort53Body,
        }, {
            objectName: "udpOverTcp",
            visible: MZFeatureList.get("obfuscationUdpOverTcp").isSupported,
            settingValue: MZSettings.UdpOverTcp,
            settingTitle: MZI18n.SettingsObfuscationUdpOverTcpTitle,
            settingDescription: MZI18n.SettingsObfuscationUdpOverTcpBody,
        }, {
            objectName: "lwo",
            visible: MZFeatureList.get("obfuscationLwo").isSupported,
            settingValue: MZSettings.LWO,
            settingTitle: MZI18n.SettingsObfuscationLwoTitle,
            settingDescription: MZI18n.SettingsObfuscationLwoBody,
        }, {
            objectName: "lwoOverPort53",
            visible: MZFeatureList.get("obfuscationLwo").isSupported,
            settingValue: MZSettings.LwoOverPort53,
            settingTitle: MZI18n.SettingsObfuscationLwoOverPort53Title,
            settingDescription: MZI18n.SettingsObfuscationLwoOverPort53Body,
        }, {
            objectName: "masque",
            visible: MZFeatureList.get("obfuscationMasque").isSupported,
            settingValue: MZSettings.Masque,
            settingTitle: MZI18n.SettingsObfuscationMasqueTitle,
            settingDescription: MZI18n.SettingsObfuscationMasqueBody,
        },{
            objectName: "shadowsocks",
            visible: MZFeatureList.get("obfuscationShadowsocks").isSupported,
            settingValue: MZSettings.Shadowsocks,
            settingTitle: MZI18n.SettingsObfuscationShadowsocksTitle,
            settingDescription: MZI18n.SettingsObfuscationShadowsocksBody,
        }
    ]

    readonly property var availableMethods: methods.filter(m => m.visible && cityOffersMethod(m.settingValue))
    readonly property var unsupportedMethods: methods.filter(m => m.visible && !cityOffersMethod(m.settingValue))

    MZToggleRow {
            objectName: "enableObfuscationFeatures"
            id: obfuscationFeaturesToggle

            labelText: MZI18n.SettingsObfuscationSettingsEnable
            checked: MZSettings.obfuscationPolicy != MZSettings.NoObfuscation
            toggleEnabled: checked || root.policyToEnable != MZSettings.NoObfuscation
            dividerTopMargin: dividerSpacing
            onClicked: {
                if (obfuscationFeaturesToggle.checked) {
                    MZSettings.obfuscationPolicy = MZSettings.NoObfuscation;
                    return;
                }
                MZSettings.lastObfuscationPolicy = root.policyToEnable;
                MZSettings.obfuscationPolicy = root.policyToEnable;
            }
    }

    Repeater {
        model: root.availableMethods
        delegate: methodDelegate
    }

    MZInterLabel {
        objectName: "obfuscationUnsupportedHeader"
        visible: root.unsupportedMethods.length > 0
        text: MZI18n.SettingsObfuscationNotSupportedBySelectedLocation
        color: MZTheme.colors.fontColorMuted
        horizontalAlignment: Text.AlignLeft
        wrapMode: Text.WordWrap
        Layout.fillWidth: true
        Layout.topMargin: MZTheme.theme.vSpacingSmall
        Accessible.role: Accessible.Heading
        Accessible.name: text
    }

    Rectangle {
        visible: root.unsupportedMethods.length > 0
        Layout.fillWidth: true
        Layout.preferredHeight: 1
        color: MZTheme.colors.divider
    }

    Repeater {
        model: root.unsupportedMethods
        delegate: methodDelegate
    }

    Component {
        id: methodDelegate

        Item {
            id: delegateRoot

            readonly property bool cityOffersMethod: root.cityOffersMethod(modelData.settingValue)

            visible: modelData.visible
            enabled: obfuscationFeaturesToggle.checked && cityOffersMethod && (VPNController.obfuscationSupported || modelData.settingValue === MZSettings.Port53)
            Layout.fillWidth: true
            Layout.rightMargin: MZTheme.theme.windowMargin / 2
            implicitHeight: featureRow.implicitHeight

            RowLayout {
                id: featureRow
                anchors.fill: parent
                spacing: MZTheme.theme.windowMargin

                MZRadioButton {
                    objectName: modelData.objectName

                    Layout.preferredWidth: MZTheme.theme.vSpacing
                    Layout.preferredHeight: MZTheme.theme.rowHeight
                    Layout.alignment: Qt.AlignTop
                    // While off, show the method that turning it on would select.
                    checked: obfuscationFeaturesToggle.checked
                        ? MZSettings.obfuscationPolicy == modelData.settingValue
                        : root.policyToEnable == modelData.settingValue
                    accessibleName: `${modelData.settingTitle}. ${modelData.settingDescription}`
                    onClicked: () => {
                        MZSettings.obfuscationPolicy = modelData.settingValue;
                        MZSettings.lastObfuscationPolicy = modelData.settingValue;
                    }
                }

                ColumnLayout {
                    spacing: 4

                    MZInterLabel {
                        Layout.fillWidth: true

                        color: enabled ? MZTheme.colors.fontColorDark : MZTheme.colors.fontColorDarkMuted
                        text: modelData.settingTitle
                        wrapMode: Text.WordWrap
                        horizontalAlignment: Text.AlignLeft
                    }

                    MZTextBlock {
                        text: modelData.settingDescription
                        Layout.fillWidth: true
                    }
                }
            }

            MZMouseArea {
                propagateClickToParent: false
                onClicked: () => {
                    MZSettings.obfuscationPolicy = modelData.settingValue;
                    MZSettings.lastObfuscationPolicy = modelData.settingValue;
                }
            }
        }
    }
}
