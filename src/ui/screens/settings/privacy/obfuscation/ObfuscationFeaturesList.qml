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

    MZToggleRow {
            objectName: "enableObfuscationFeatures"
            id: obfuscationFeaturesToggle

            labelText: MZI18n.SettingsObfuscationSettingsEnable
            checked: MZSettings.obfuscationPolicy != MZSettings.NoObfuscation
            dividerTopMargin: dividerSpacing
            onClicked: {
                MZSettings.obfuscationPolicy = obfuscationFeaturesToggle.checked ? MZSettings.NoObfuscation : MZSettings.lastObfuscationPolicy;
            }
    }


    Repeater {
        id: repeater

        model: [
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
        ];

        delegate: Item {
            id: delegateRoot

            // While connected switching the obfuscation policy triggers a switch
            // that can only pick another server in the current city.
            // Disable methods the current city has no server for, so we don't confuse users.
            // Keep it enabled only when off otherwise it's impossible to switch obfuscation method.
            readonly property bool cityOffersMethod: {

                VPNCurrentServer.exitCityName;
                VPNCurrentServer.entryCityName;
                return VPNController.state === VPNController.StateOff
                    || VPNCurrentServer.currentCityOffersObfuscationMethod(modelData.settingValue);
            }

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
                    checked: MZSettings.obfuscationPolicy == modelData.settingValue || MZSettings.lastObfuscationPolicy == modelData.settingValue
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
