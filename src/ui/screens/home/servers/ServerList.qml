/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import QtQuick 2.15
import QtQuick.Controls 2.14
import QtQuick.Layouts 1.14

import Mozilla.Shared 1.0
import Mozilla.VPN 1.0
import components 0.1
import components.forms 0.1
import QtQuick.Effects
import "qrc:/nebula/utils/MZAssetLookup.js" as MZAssetLookup

FocusScope {
    id: focusScope

    property real listOffset: (MZTheme.theme.menuHeight * 2)
    property bool showRecentConnections: false
    property bool showRecommendedConnections: showRecentConnections
    property var currentServer

    function setSelectedServer(countryCode, cityName, localizedCityName) {
        if (currentServer.whichHop === "singleHopServer") {
            VPNCurrentServer.changeServer(countryCode, cityName);
            stackview.pop();
            return;
        }

        segmentedNav[currentServer.whichHop] = [countryCode, cityName, localizedCityName];
        menu.title = qsTrId("vpn.servers.selectLocation");
        multiHopStackView.pop();
    }

    // A country is usable if at least one of its cities can serve the selected
    // obfuscation method. Only the obfuscated hop is filtered: the exit for
    // single hop and emulated multihop, the entry for native multihop.
    function countryOffersSelectedObfuscationMethod(country) {
        const whichHop = currentServer.whichHop;
        if (whichHop !== "singleHopServer"
            && (whichHop === "multiHopEntryServer") !== VPNController.multihopSupported()) {
            return true;
        }
        return country.cities.some(city => VPNCurrentServer.cityOffersSelectedObfuscationMethod(country.code, city.name));
    }

    function countryMatchesSearch(country, searchString) {
        const includesSearchString = nameString => (
            nameString.toLowerCase().includes(searchString)
            );
        const includesName = includesSearchString(country.name);
        const includesLocalizedName = includesSearchString(country.localizedName);
        const matchesCountryCode = country.code.toLowerCase() === searchString;

        return includesName || includesLocalizedName || matchesCountryCode;
    }

    function scrollToActiveServer(serverListFlickable) {
        if (!(serverListFlickable && serverListFlickable.countries)) {
            return;
        }
        // Scroll vpnFlickable so that the current server city is
        // vertically centered in the view
        const serverListYCenter = serverListFlickable.height * 0.5 - listOffset

        for (let idx = 0; idx < serverListFlickable.countries.count; idx++) {
            const countryItem = serverListFlickable.countries.itemAt(idx);

            if (
                    // Country does not host current active server
                    countryItem._countryCode !== currentServer.countryCode ||
                    // Country is already above the vertical center
                    countryItem.y < serverListYCenter
                    ) {
                continue;
            }

            if (!countryItem.cityListVisible) {
                countryItem.openCityList();
            }

            // Get distance to the current server city and scroll
            const currentCityYPosition = (countryItem.y
                                          + MZTheme.theme.cityListTopMargin * 3 * countryItem.currentCityIndex
                                          - serverListYCenter);
            const destinationY = (currentCityYPosition + serverListFlickable.height > serverListFlickable.contentHeight)
                                ? serverListFlickable.contentHeight - serverListFlickable.height
                                : currentCityYPosition;
            serverListFlickable.contentY = destinationY;

            // Call it again if we're not ready yet. However, we want to set the contentY
            // on each pass, as it gets close to the accurate contentY and thus prevents
            // one final large visual jump for the user.
            if (!countryItem.ready) {
              scrollTimer.serverList = serverListFlickable
              scrollTimer.restart();
            }
        }
    }

    Timer {
      id: scrollTimer
      interval: 50
      onTriggered: scrollToActiveServer(serverList)
      property var serverList: null
    }

    function centerActiveServer() {
        scrollToActiveServer(serverListLoader.item);
    }

    Layout.fillWidth: true
    Layout.fillHeight: true

    ButtonGroup {
        id: radioButtonGroup
    }

    // Recommended servers list
    Component {
        id: listServersRecommended

        MZFlickable {
            objectName: "serverCountryViewRecommend"
            id: vpnFlickable

            anchors.fill: parent
            flickContentHeight: {
                if(serverListRecommendedEmptyLoader.active) return serverListRecommendedEmptyLoader.item.implicitHeight + serverListRecommendedEmptyLoader.item.anchors.topMargin
                else if (serverListRecommendedLoader.active) return serverListRecommendedLoader.item.implicitHeight + serverListRecommendedLoader.item.anchors.topMargin
            }

            Loader {
                id: serverListRecommendedEmptyLoader

                active: VPNRecommendedLocationModel.rowCount() === 0 && VPNServerLatency.state !== VPNServerLatency.Loading
                anchors.fill: parent
                sourceComponent: ColumnLayout {

                    anchors {
                        top: parent.top
                        left: parent.left
                        right: parent.right
                        topMargin: 48
                        leftMargin: 32
                        rightMargin: 32
                    }

                    spacing: 0

                    Image {
                        Layout.alignment: Qt.AlignHCenter

                        Layout.preferredHeight: 184
                        Layout.preferredWidth: 184

                        fillMode: Image.PreserveAspectFit
                        source: MZAssetLookup.getImageSource("EmptyServerList")
                    }

                    MZTextBlock {
                        Layout.topMargin: 24
                        Layout.fillWidth: true

                        text: MZI18n.ServersViewRecommendedEmptyLabel
                        horizontalAlignment: Text.AlignHCenter
                        font.pixelSize: MZTheme.theme.fontSize
                    }

                    Item {
                        Layout.fillHeight: true
                    }
                }
            }

            Loader {
                id: serverListRecommendedLoader

                anchors.fill: parent

                active: VPNRecommendedLocationModel.rowCount() > 0 || VPNServerLatency.state === VPNServerLatency.Loading
                sourceComponent: Column {
                    objectName: "serverListRecommended"

                    spacing: MZTheme.theme.listSpacing * 1.5
                    width: parent.width

                    anchors {
                        top: parent.top
                        topMargin: MZTheme.theme.vSpacingSmall
                        left: parent.left
                        right: parent.right
                    }

                    // Status component
                    // TODO: Refresh server list and handle states
                    MZClickableRow {
                        id: statusComponent

                        anchors {
                            leftMargin: MZTheme.theme.windowMargin * 0.5
                            rightMargin: MZTheme.theme.windowMargin * 0.5
                        }
                        accessibleName: statusTitle.text + '. ' + MZI18n.ServersViewRecommendedRefreshLabel
                        canGrowVertical: true
                        height: statusTitle.implicitHeight + MZTheme.theme.vSpacingSmall
                        rowShouldBeDisabled: !(VPNController.state === VPNController.StateOff) || VPNServerLatency.state === VPNServerLatency.Loading
                        opacity: 1.0

                        onClicked: {
                            VPNServerLatency.refresh();
                        }

                        RowLayout {
                            anchors {
                                fill: parent
                                leftMargin: MZTheme.theme.listSpacing
                                rightMargin: MZTheme.theme.listSpacing
                            }
                            spacing: MZTheme.theme.listSpacing

                            MZIcon {
                                source: MZAssetLookup.getImageSource("IconReset")

                                Layout.alignment: Qt.AlignLeft | Qt.AlignTop
                                Layout.topMargin: MZTheme.theme.listSpacing
                            }

                            MZInterLabel {
                                id: statusTitle

                                Layout.alignment: Qt.AlignLeft | Qt.AlignVCenter
                                Layout.fillWidth: true
                                Layout.preferredWidth: parent.width
                                Layout.maximumWidth: parent.width

                                horizontalAlignment: Text.AlignLeft
                                text: {
                                    switch (VPNServerLatency.state) {
                                    case VPNServerLatency.Loading:
                                        return MZI18n.ServersViewRecommendedRefreshlLoadingLabel.arg(
                                            Math.round(VPNServerLatency.progress * 100));

                                    case VPNServerLatency.Initial:
                                        return (VPNController.state === VPNController.StateOff)
                                            ? MZI18n.ServersViewRecommendedRefreshNoUpdateLabel
                                            : MZI18n.ServersViewRecommendedRefreshNoUpdateDisabledLabel;

                                    case VPNServerLatency.Loaded:
                                    default:
                                        const formatted = MZLocalizer.formatDate(
                                            new Date(),
                                            VPNServerLatency.lastUpdateTime,
                                            MZI18n.ServersViewRecommendedRefreshLastUpdatedLabelYesterday);
                                        const template = (VPNController.state === VPNController.StateOff)
                                            ? MZI18n.ServersViewRecommendedRefreshLastUpdatedLabel
                                            : MZI18n.ServersViewRecommendedRefreshLastUpdatedDisabledLabel;
                                        return template.arg(formatted);
                                    }
                                }
                                wrapMode: Text.WordWrap
                            }

                            Item {
                                Layout.alignment: Qt.AlignRight | Qt.AlignVCenter

                                height: MZTheme.theme.iconSize * 1.5
                                visible: !statusComponent.rowShouldBeDisabled
                                width: MZTheme.theme.iconSize * 1.5

                                MZIcon {
                                    id: refreshIcon
                                    source: MZAssetLookup.getImageSource("RefreshArrowsTintable")
                                    sourceSize.height: parent.height
                                    sourceSize.width: parent.width
                                }

                                MultiEffect {
                                    anchors.fill: parent
                                    brightness: 1.0
                                    colorization: 1.0
                                    colorizationColor: MZTheme.colors.normalButton.defaultColor
                                    source: refreshIcon
                                }
                            }
                        }
                    }

                    Repeater {
                        id: recommendedRepeater
                        model: VPNRecommendedLocationModel

                        delegate: MZClickableRow {
                            property bool isAvailable: modelData.connectionScore >= 0
                            id: recommendedServer

                            accessibleName: latencyIndicator.accessibleName.arg(modelData.localizedName)

                            onClicked: {
                                if (!isAvailable) {
                                    return;
                                }
                                focusScope.setSelectedServer(city.country, city.name, city.localizedName);
                                MZSettings.recommendedServerSelected = true
                            }

                            RowLayout {
                                anchors.centerIn: parent;
                                height: parent.height
                                width: parent.width - MZTheme.theme.windowMargin

                                ServerLabel {
                                    id: recommendedServerLabel

                                    Layout.leftMargin: MZTheme.theme.listSpacing * 0.5
                                    fontColor: MZTheme.colors.fontColorDark
                                    narrowStyle: false
                                    serversList: [{
                                            countryCode: city.country,
                                            cityName: city.name,
                                            localizedCityName: city.localizedName
                                        }]
                                }

                                ServerLatencyIndicator {
                                    id: latencyIndicator
                                    Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
                                    score: city.connectionScore
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // All servers list
    Component {
        id: listServersAll

        MZFlickable {
            objectName: "serverCountryView"
            property alias countries: countriesRepeater
            property bool ready: !scrollAnimation.running
            id: vpnFlickable

            flickContentHeight: serverList.implicitHeight
            anchors.fill: parent

            onHeightChanged: {
                scrollToActiveServer(this)
            }

            NumberAnimation on contentY {
                id: scrollAnimation

                duration: 200
                easing.type: Easing.OutQuad
            }

            Column {
                id: serverList
                objectName: "serverCountryList"

                spacing: MZTheme.theme.listSpacing * 1.75
                width: parent.width
                anchors.top: parent.top

                Item {
                    height: MZTheme.theme.vSpacing - parent.spacing
                    width: parent.width
                }

                MZSearchBar {
                    id: searchBar
                    objectName: "countrySearchBar"

                    _filterProxySource: VPNServerCountryModel
                    _filterProxyCallback: country => countryMatchesSearch(country, getSearchBarText())
                                          && countryOffersSelectedObfuscationMethod(country)
                    _searchBarHasError: countriesRepeater.count === 0 && unavailableCountriesRepeater.count === 0
                    _searchBarPlaceholderText: MZI18n.ServersViewSearchPlaceholder
                    _editCallback: () => {
                        unavailableCountriesModel.invalidate();
                        unavailableCountriesSection.expanded = getSearchBarText().length > 0;
                    }

                    anchors {
                        left: parent.left
                        leftMargin: MZTheme.theme.vSpacing
                        right: parent.right
                        rightMargin: MZTheme.theme.vSpacing
                    }
                }


                RecentConnections {
                    id: recentConnections
                    anchors {
                        left: parent.left
                        leftMargin: anchors.rightMargin
                        right: parent.right
                        rightMargin: MZTheme.theme.windowMargin * 0.5
                    }
                    height: showRecentConnections ? implicitHeight : 0
                    showMultiHopRecentConnections: false
                    visible: showRecentConnections && searchBar.getSearchBarText().length === 0
                }

                Repeater {
                    id: countriesRepeater
                    model: searchBar.getProxyModel()
                    delegate: ServerCountry {}
                }

                UnavailableLocationsSection {
                    id: unavailableCountriesSection
                    objectName: "serverUnavailableCountriesSection"

                    width: parent.width
                    bodySpacing: serverList.spacing
                    visible: unavailableCountriesRepeater.count > 0
                    title: MZI18n.ServersViewUnavailableLocationsLabel
                    description: MZI18n.ServersViewUnavailableLocationsDescription

                    onHeaderUpPressed: {
                        if (countriesRepeater.count > 0) {
                            countriesRepeater.itemAt(countriesRepeater.count - 1).forceActiveFocus();
                        } else {
                            recentConnections.focusItemAt(recentConnections.numVisibleConnections - 1);
                        }
                    }
                    onHeaderDownPressed: {
                        if (expanded && unavailableCountriesRepeater.count > 0) {
                            unavailableCountriesRepeater.itemAt(0).forceActiveFocus();
                        } else if (countriesRepeater.count > 0) {
                            countriesRepeater.itemAt(0).forceActiveFocus();
                        }
                    }

                    Repeater {
                        id: unavailableCountriesRepeater
                        model: unavailableCountriesModel
                        delegate: ServerCountry {
                            countryRepeater: unavailableCountriesRepeater
                        }
                    }
                }

                // Countries with no city supporting the selected obfuscation
                // method, shown in the "Unavailable locations" section above.
                MZFilterProxyModel {
                    id: unavailableCountriesModel
                    source: VPNServerCountryModel
                    filterCallback: country => countryMatchesSearch(country, searchBar.getSearchBarText())
                                    && !countryOffersSelectedObfuscationMethod(country)
                }

                Connections {
                    target: MZSettings
                    function onObfuscationPolicyChanged() {
                        searchBar.getProxyModel().invalidate();
                        unavailableCountriesModel.invalidate();
                    }
                }
            }
        }
    }

    Component {
        id: serverTabsComponent

        MZTabNavigation {
            id: serverTabs

            height: parent.height - MZTheme.theme.menuHeight
            width: parent.width
            z: 1

            handleTabClick: (tabButton) => {
                                if (tabButton.objectName === "tabAllServers") {
                                    scrollToActiveServer(loaderServersAll.item);
                                }
                            }

            tabList: ListModel {
                id: tabButtonList

                ListElement {
                    tabLabelStringId: "ServersViewTabRecommendedLabel"
                    tabButtonId: "tabRecommendedServers"
                }

                ListElement {
                    tabLabelStringId: "ServersViewTabAllLabel"
                    tabButtonId: "tabAllServers"
                }
            }

            stackContent: [
                Loader {
                    id: loaderServersRecommended
                    sourceComponent: listServersRecommended
                    active: serverTabs.currentTab.objectName === "tabRecommendedServers"
                },
                Loader {
                    id: loaderServersAll
                    sourceComponent: listServersAll
                    active: serverTabs.currentTab.objectName === "tabAllServers"
                }
            ]

            Component.onCompleted: {
                serverTabs.setCurrentTabIndex(MZSettings.recommendedServerSelected ? 0 : 1)
            }
        }
    }

    Loader {
        id: serverListLoader

        anchors.fill: parent
        sourceComponent: showRecommendedConnections
                         ? serverTabsComponent
                         : listServersAll
    }
}
