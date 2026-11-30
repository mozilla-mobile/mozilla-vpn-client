/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import QtQuick 2.5
import QtQuick.Layouts 1.14

import Mozilla.Shared 1.0
import Mozilla.VPN 1.0
import components 0.1
import "qrc:/nebula/utils/MZAssetLookup.js" as MZAssetLookup

// Collapsible group of locations that do not support the selected obfuscation
// method. The body is always instantiated (only clipped while collapsed), so
// its content, e.g. a Repeater count, stays observable.
Column {
    id: section

    property string title
    property string description: ""
    property bool expanded: false
    property real headerHeight: MZTheme.theme.rowHeight
    property real headerSideMargin: MZTheme.theme.windowMargin / 2
    property real headerLeftPadding: MZTheme.theme.windowMargin / 2
    property real bodySpacing: 0
    property real bodyLeftPadding: MZTheme.theme.hSpacing
    readonly property real titleLeftPadding: headerRow.x + headerText.x + headerTitleRow.x + headerTitle.x
    property real animationDuration: 200
    // Disable when an ancestor already animates its height to follow ours,
    // otherwise the two animations chase each other.
    property bool animateHeight: true
    default property alias content: body.data

    signal headerUpPressed()
    signal headerDownPressed()

    function focusHeader() {
        headerRow.forceActiveFocus();
    }

    MZClickableRow {
        id: headerRow
        objectName: section.objectName + "-header"

        // Keep the title where it sits in the collapsed row; the description
        // grows the row downwards.
        readonly property real titleTopPadding: Math.max(0, (section.headerHeight - headerTitleRow.implicitHeight) / 2)

        height: headerDescription.visible
            ? titleTopPadding + headerText.implicitHeight
            : Math.max(section.headerHeight, headerText.implicitHeight + MZTheme.theme.vSpacingSmall)
        canGrowVertical: true
        anchors.leftMargin: section.headerSideMargin
        anchors.rightMargin: section.headerSideMargin
        accessibleName: (section.description !== "" && section.expanded) ? section.title + ". " + section.description : section.title
        Accessible.role: Accessible.Button
        activeFocusOnTab: section.visible

        handleMouseClick: () => { section.expanded = !section.expanded; }
        handleKeyClick: () => { section.expanded = !section.expanded; }
        Keys.onReleased: event => {
            if (event.key === Qt.Key_Space) {
                handleKeyClick();
            }
        }
        Keys.onUpPressed: section.headerUpPressed()
        Keys.onDownPressed: section.headerDownPressed()

        ColumnLayout {
            id: headerText

            spacing: 0
            anchors {
                left: parent.left
                right: parent.right
            }
            y: headerDescription.visible ? headerRow.titleTopPadding : (headerRow.height - implicitHeight) / 2

            RowLayout {
                id: headerTitleRow

                spacing: 0
                Layout.fillWidth: true

                MZIcon {
                    id: headerToggle

                    source: MZAssetLookup.getImageSource("ArrowToggle")
                    transformOrigin: Image.Center
                    smooth: true
                    rotation: -90
                    Layout.leftMargin: section.headerLeftPadding
                    Layout.alignment: Qt.AlignVCenter

                    transitions: [
                        Transition {
                            to: "rotated"

                            RotationAnimation {
                                properties: "rotation"
                                duration: section.animationDuration
                                direction: RotationAnimation.Clockwise
                                easing.type: Easing.InOutQuad
                            }
                        },
                        Transition {
                            to: ""

                            RotationAnimation {
                                properties: "rotation"
                                duration: section.animationDuration
                                direction: RotationAnimation.Counterclockwise
                                easing.type: Easing.InOutQuad
                            }
                        }
                    ]

                    states: State {
                        name: "rotated"
                        when: section.expanded

                        PropertyChanges {
                            target: headerToggle
                            rotation: 0
                        }
                    }
                }

                MZBoldLabel {
                    id: headerTitle

                    text: section.title
                    color: MZTheme.colors.fontColorMuted
                    elide: Text.ElideRight
                    Layout.leftMargin: MZTheme.theme.hSpacing
                    Layout.rightMargin: MZTheme.theme.hSpacing
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignVCenter
                    Accessible.ignored: true
                }
            }

            MZTextBlock {
                id: headerDescription

                text: section.description
                visible: text !== "" && section.expanded
                Layout.topMargin: MZTheme.theme.listSpacing / 2
                Layout.leftMargin: headerTitleRow.x + headerTitle.x
                Layout.rightMargin: MZTheme.theme.hSpacing
                Layout.fillWidth: true
                Accessible.ignored: true
            }
        }
    }

    Item {
        id: bodyClip

        width: section.width
        height: section.expanded ? body.implicitHeight + section.bodySpacing : 0
        clip: true
        visible: height > 0
        Accessible.ignored: !section.expanded

        Behavior on height {
            enabled: section.animateHeight

            NumberAnimation {
                duration: section.animationDuration
                easing.type: Easing.OutQuad
            }
        }

        Column {
            id: body

            x: section.bodyLeftPadding
            y: section.bodySpacing
            width: parent.width - section.bodyLeftPadding
            spacing: section.bodySpacing
            opacity: section.expanded ? 1 : 0

            Behavior on opacity {
                NumberAnimation {
                    duration: section.animationDuration
                }
            }
        }
    }
}
