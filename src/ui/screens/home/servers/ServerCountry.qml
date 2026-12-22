/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import QtQuick 2.5
import QtQuick.Layouts 1.14

import Mozilla.Shared 1.0
import Mozilla.VPN 1.0
import components 0.1
import components.forms 0.1

MZClickableRow {
    id: serverCountry
    objectName: "serverCountry-" + code

    property bool cityListVisible: (code === focusScope.currentServer.countryCode)
    property real multiHopMenuHeight: MZFeatureList.get("multiHop").isSupported ? MZTheme.theme.menuHeight : 0
    property int cityCount: cities.length
    property real animationDuration: 200 + (cityCount * 25)
    property string _countryCode: code
    property var currentCityIndex
    property alias serverCountryName: countryName.text
    property var countryRepeater: countriesRepeater
    readonly property int cityRowHeight: 54
    readonly property int cityLabelLeftPadding: 38
    property var cityListExpandedHeight: cityRowHeight * (cities.length - unavailableCities.length)
        + (showUnavailableSection ? cityRowHeight * (unavailableSectionExpanded ? unavailableCities.length + 1 : 1)
                                  : cityRowHeight * unavailableCities.length)
    property bool ready: cityListVisible && !(scrollAnimation.running || heightAnim.running)

    // Skip the height animation for a country that starts expanded.
    property bool _initialized: false
    Component.onCompleted:{
       cityLoader.active = cityListVisible
       _initialized = true
    }

    // The city connection score can be used for every case except the multihop exit location,
    // where we need to use the scoring between the entry and exit locations instead.
    property bool useMultiHopScore: (focusScope.currentServer.whichHop === "multiHopExitServer")

    // Only the obfuscated hop filters cities: the exit for single hop and for
    // emulated multihop, the entry otherwise.
    property bool requiresObfuscation: focusScope.currentServer.whichHop === "singleHopServer"
        || (focusScope.currentServer.whichHop === "multiHopEntryServer") === VPNController.multihopSupported()

    property var unavailableCities: {
        MZSettings.obfuscationPolicy;
        if (!requiresObfuscation) {
            return [];
        }
        return cities.filter(city => !VPNCurrentServer.cityOffersSelectedObfuscationMethod(code, city.name));
    }
    property var availableCities: {
        MZSettings.obfuscationPolicy;
        if (!requiresObfuscation) {
            return cities;
        }
        return cities.filter(city => VPNCurrentServer.cityOffersSelectedObfuscationMethod(code, city.name));
    }
    // Nested section only for partially available countries; fully unavailable
    // ones already live in the list-level "Unavailable locations" section.
    property bool showUnavailableSection: unavailableCities.length > 0 && availableCities.length > 0
    property bool unavailableSectionExpanded: unavailableCities.some(city => code === focusScope.currentServer.countryCode
                                                                           && city.name === focusScope.currentServer.cityName)

    function openCityList() {
        if(!cityListVisible){
            // If we are currently collapsed, 
            // sync load the list, before we show it. 
            cityLoader.active = true
        }
        cityListVisible = !cityListVisible;
        const itemDistanceFromWindowTop = serverCountry.mapToItem(null, 0, 0).y - multiHopMenuHeight;
        const listScrollPosition = vpnFlickable.contentY

        if (itemDistanceFromWindowTop + cityListExpandedHeight < vpnFlickable.height || !cityListVisible) {
            return;
        }
        scrollAnimation.to = (cityListExpandedHeight > vpnFlickable.height) ? listScrollPosition + itemDistanceFromWindowTop - MZTheme.theme.rowHeight * 1.5 : listScrollPosition + cityListExpandedHeight + MZTheme.theme.rowHeight;
        scrollAnimation.duration = animationDuration
        scrollAnimation.start();
    }

    Keys.onReleased: event => {
        if (event.key === Qt.Key_Space) handleKeyClick()
    }

    handleMouseClick: openCityList
    handleKeyClick: openCityList
    clip: true

    activeFocusOnTab: true
    accessibleName: localizedName
    Keys.onDownPressed: {
        if (countryRepeater.itemAt(index + 1)) {
            countryRepeater.itemAt(index + 1).forceActiveFocus();
        } else if (countryRepeater === countriesRepeater && unavailableCountriesSection.visible) {
            unavailableCountriesSection.focusHeader();
        } else if (countriesRepeater.itemAt(0)) {
            countriesRepeater.itemAt(0).forceActiveFocus();
        } else {
            unavailableCountriesSection.focusHeader();
        }
    }
    Keys.onUpPressed: {
        if (countryRepeater.itemAt(index - 1)) {
            countryRepeater.itemAt(index - 1).forceActiveFocus();
        } else if (countryRepeater === countriesRepeater) {
            recentConnections.focusItemAt(recentConnections.numVisibleConnections - 1);
        } else {
            unavailableCountriesSection.focusHeader();
        }
    }
    Keys.onBacktabPressed: {
        serverSearchInput.forceActiveFocus();
    }

    height: serverCountryRow.height + ((cityListVisible && cityLoader.item) ? cityLoader.item.implicitHeight : 0)

    Behavior on height {
        enabled: serverCountry._initialized
        NumberAnimation {
            id: heightAnim
            duration: animationDuration
            easing.type: Easing.OutQuad
            onRunningChanged: {
                if (!running && !cityListVisible) {
                    cityLoader.active = false;
                }
            }
        }
    }

    // Closing without an animation: unload the list right away.
    onCityListVisibleChanged: {
        if (!cityListVisible && !heightAnim.running) {
            cityLoader.active = false;
        }
    }

    RowLayout {
        id: serverCountryRow

        spacing: 0
        height: MZTheme.theme.rowHeight
        anchors.left: parent.left


        ServerListToggle {
            id: serverListToggle

            Layout.leftMargin: MZTheme.theme.windowMargin / 2
        }

        Image {
            id: flag

            source: "qrc:/ui/resources/flags/" + code.toUpperCase() + ".png"
            fillMode: Image.PreserveAspectFit
            Layout.preferredWidth: MZTheme.theme.iconSize
            Layout.preferredHeight: MZTheme.theme.iconSize
            Layout.leftMargin: MZTheme.theme.hSpacing
        }

        MZBoldLabel {
            id: countryName

            text: localizedName
            Layout.leftMargin: MZTheme.theme.hSpacing
            Layout.fillWidth: true
        }

    }

    Loader {
        id: cityLoader
        active: false
        asynchronous: false // Load sync, once we need that

        anchors.top: serverCountryRow.bottom
        anchors.topMargin: 0
        anchors.left: parent.left
        anchors.leftMargin: MZTheme.theme.hSpacing + MZTheme.theme.vSpacing + 4
        width: serverCountry.width - anchors.leftMargin

  
        sourceComponent: Column {
            property alias count: citiesRepeater.count
            objectName: "serverCityList"

            Accessible.role: Accessible.List
            //% "Cities"
            //: The title for the list of cities.
            Accessible.name: qsTrId("cities")
            Accessible.ignored: !visible
            width: cityLoader.width
            opacity: cityListVisible ? 1 : 0

            Behavior on opacity {
                NumberAnimation {
                    duration: animationDuration
                }
            }

            Repeater {
                id: citiesRepeater
                model: showUnavailableSection ? availableCities : cities
                delegate: (availableCities.length === 0 && unavailableCities.length > 0) ? unavailableCityDelegate : cityDelegate
            }

            UnavailableLocationsSection {
                id: unavailableSection
                objectName: "serverCityUnavailableSection-" + code

                width: parent.width
                visible: showUnavailableSection
                title: MZI18n.ServersViewUnavailableCitiesLabel
                description: MZI18n.ServersViewUnavailableCitiesDescription
                headerHeight: cityRowHeight
                headerSideMargin: 0
                headerLeftPadding: 0
                bodyLeftPadding: titleLeftPadding
                expanded: unavailableSectionExpanded
                onExpandedChanged: unavailableSectionExpanded = expanded
                animateHeight: false
                onHeaderUpPressed: {
                    if (citiesRepeater.count > 0) {
                        citiesRepeater.itemAt(citiesRepeater.count - 1).forceActiveFocus();
                    }
                }
                animationDuration: serverCountry.animationDuration

                Repeater {
                    model: showUnavailableSection ? unavailableCities : []
                    delegate: unavailableCityDelegate
                }
            }

            Component {
                id: unavailableCityDelegate

                Item {
                    id: unavailableCity
                    property string _localizedCityName: modelData.localizedName

                    objectName: "serverCityUnavailable-" + modelData.name.replace(/ /g, '_')
                    width: parent.width
                    height: cityRowHeight

                    Accessible.role: Accessible.StaticText
                    Accessible.name: unavailableLatencyIndicator.accessibleName.arg(_localizedCityName)
                    Accessible.description: MZI18n.ServersViewUnavailableCityAccessibleDescription
                    Accessible.ignored: !cityListVisible

                    Component.onCompleted: {
                        if (code === focusScope.currentServer.countryCode && modelData.name === focusScope.currentServer.cityName) {
                            currentCityIndex = (showUnavailableSection ? availableCities.length + 1 : 0) + index;
                        }
                    }

                    MZRadioButtonLabel {
                        text: unavailableCity._localizedCityName
                        color: MZTheme.colors.fontColorMuted
                        elide: Text.ElideRight
                        anchors {
                            left: parent.left
                            leftMargin: showUnavailableSection ? 0 : cityLabelLeftPadding
                            right: unavailableLatencyIndicator.left
                            rightMargin: MZTheme.theme.hSpacing
                            verticalCenter: parent.verticalCenter
                        }
                        Accessible.ignored: true
                    }

                    ServerLatencyIndicator {
                        id: unavailableLatencyIndicator
                        anchors {
                            right: parent.right
                            rightMargin: MZTheme.theme.hSpacing
                            verticalCenter: parent.verticalCenter
                        }
                        score: modelData.connectionScore
                    }
                }
            }

            Component {
                id: cityDelegate

                MZRadioDelegate {
                    property string _cityName: modelData.name
                    property string _countryCode: code
                    property string _localizedCityName: modelData.localizedName
                    property bool isAvailable: (MZSettings.obfuscationPolicy, modelData.connectionScore >= 0)
                        && (!requiresObfuscation
                            || VPNCurrentServer.cityOffersSelectedObfuscationMethod(code, modelData.name))
                    property int itemHeight: 54

                    id: del
                    objectName: "serverCity-" + del._cityName.replace(/ /g, '_')
                    activeFocusOnTab: cityListVisible
                    Keys.onDownPressed: {
                        if (citiesRepeater.itemAt(index + 1)) {
                            citiesRepeater.itemAt(index + 1).forceActiveFocus();
                        } else if (showUnavailableSection) {
                            unavailableSection.focusHeader();
                        }
                    }
                    Keys.onUpPressed: if (citiesRepeater.itemAt(index - 1)) citiesRepeater.itemAt(index - 1).forceActiveFocus()
                    radioButtonLabelText: _localizedCityName
                    accessibleName: latencyIndicator.accessibleName.arg(_localizedCityName)
                    // Radio button label is ignored for Accesibility because accessibleName
                    // provides all the necessary information
                    isRadioButtonLabelAccessible: false
                    implicitWidth: parent.width
                    // Reserve space for the latency indicator
                    labelRightPadding: latencyIndicator.implicitWidth + MZTheme.theme.hSpacing

                    onClicked: {
                        if (!isAvailable) {
                            return;
                        }
                        focusScope.setSelectedServer(del._countryCode, del._cityName,del._localizedCityName);
                        MZSettings.recommendedServerSelected = false
                    }
                    height: itemHeight
                    checked: del._countryCode === focusScope.currentServer.countryCode && del._cityName === focusScope.currentServer.cityName
                    isHoverable: cityListVisible && del.isAvailable
                    enabled: cityListVisible && del.isAvailable

                    Component.onCompleted: {
                        if (checked) {
                            currentCityIndex = index;
                        }
                    }

                    ServerLatencyIndicator {
                        id: latencyIndicator
                        anchors {
                            right: parent.right
                            rightMargin: MZTheme.theme.hSpacing
                            verticalCenter: parent.verticalCenter
                        }
                        score: useMultiHopScore ? VPNServerLatency.multiHopScore(del._countryCode, del._cityName,
                                                                                 segmentedNav.multiHopEntryServer[0],
                                                                                 segmentedNav.multiHopEntryServer[1]) : modelData.connectionScore
                    }
                }
            }
        }
    }
}
