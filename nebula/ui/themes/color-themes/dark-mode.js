/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

// This is to determine whether to show the dark mode version of images or not.
color.useDarkAssets = true;

/**
 * Part 2: Theme colors
 * Named colors in this section should only be set to colors in part 1 or 2.
 * This file should be duplicated for additional themes, and is the only file
 * that needs to be duplicated.
 *
 * The named colors in this section and section 4 SHOULD be used in code -
 * and should be the ONLY colors used in code. (One exception: color.transparent
 * can be used in code.)
 */

// Primary
color.primary = color.purple90;
color.primaryBrighter = color.blue20;
color.primaryHovered = color.washedPurple;
color.primaryPressed = color.dullPurple;

// Backgrounds
color.bgColor = color.grey45;
color.bgColorStronger = color.brightSlate;
color.overlay = addTransparency(color.black, 0.4);

// Fonts
color.fontColor = mixColors(color.grey3, color.bgColor, 0.2);
color.fontColorMuted = color.greyWithContrast;
color.fontColorDark = color.white;
color.fontColorDarkMuted = color.grey15;
color.fontColorWarningForConnectionBox = color.yellow50;
color.fontColorWarningForBackground = color.yellow50;
color.fontColorInverted = color.white;
color.fontColorInvertedMuted = color.greyWithContrast;
color.fontTitleColor = color.grey3;
color.normalButtonFont = color.grey55;
color.destructiveButtonFont = color.grey55;
color.macosPermissionTitleFont = color.grey15;

// Dividers and borders
color.cardBorder = color.transparent;
color.divider = color.middlingGrey;
color.dropShadow = color.grey60;
color.scrollBar = color.grey40;
color.focusBorder = color.grey40;  // used for keyboard navigation highlighting
                                   // for settings toggles and swipe actions
color.inputHighlight = color.brightSlate;

// Buttons are built off these base colors
color.normalButtonDefault = color.blue20;
color.destructiveButtonDefault = color.red40;

// Success/Failure/Warning/Normal levels
color.normalLevelAccent = color.blue50;
color.successAccent = color.green90;
color.errorAccent = color.red80;
color.errorAccentLight = color.red30;
color.warningAccent = color.yellow70;

// Badges
color.normalLevelText = color.blue40;
color.normalLevelBackground = color.blue90;
color.successText = color.green30;
color.successBackground = color.green90;
color.errorText = color.red30;
color.errorBackground = color.red80;
color.warningText = color.orange10;
color.warningBackground = color.orange80;

// Disabled button colors
color.disabledButtonColor = color.grey30;
color.disabledButtonHovered = mixColors(color.bgColor, color.white, 0.2);
color.disabledButtonPressed = color.grey30;

// Step progress bar
color.stepProgressBarHighlight = color.purple20;
color.stepProgressBarIncomplete = color.brightSlate;
color.stepProgressBarComplete = color.purple60;
color.stepProgressBarCompleteText = color.purple20;
color.stepProgressIconIncomplete = mixColors(color.bgColor, color.white, 0.8);
color.stepProgressIconComplete = mixColors(color.bgColor, color.white, 0.8);

// Toggle
color.vpnToggleConnected = {
  defaultColor: color.green70,
  buttonHovered: mixColors(color.green70, color.black, 0.2),
  buttonPressed: mixColors(color.green70, color.black, 0.3),
  focusOutline: addTransparency(color.bgColor, 0.4),
  focusBorder: color.focusBorder,
};

color.vpnToggleDisconnected = {
  defaultColor: color.grey30,
  buttonHovered: mixColors(color.grey30, color.black, 0.2),
  buttonPressed: mixColors(color.grey30, color.black, 0.3),
  buttonDisabled: mixColors(color.grey30, color.white, 0.3),
  focusOutline: mixColors(color.grey30, color.white, 0.3),
  focusBorder: color.focusBorder,
};

color.vpnToggleDisconnectedBorder = color.grey30;
color.vpnToggleConnectedBorder = color.transparent;

color.connectedToggle = color.grey50;
color.disconnectedToggle = color.grey30;
color.connectingToggle = color.dullPurple;
color.connectingToggleBackground =
    mixColors(color.vpnToggleConnected.defaultColor, color.primary, 0.4);

// Objects (these aren't colors, these are objects of colors)
color.destructiveButton = {
  defaultColor: color.destructiveButtonDefault,
  buttonHovered: mixColors(color.destructiveButtonDefault, color.white, 0.5),
  buttonPressed: mixColors(color.destructiveButtonDefault, color.white, 0.65),
  buttonDisabled: mixColors(color.destructiveButtonDefault, color.black, 0.3),
  focusOutline: addTransparency(color.normalButtonDefault, 0.4),
  focusBorder: color.normalButtonDefault,
  fontColor: color.destructiveButtonFont,
};

color.successAlert = {
  defaultColor: color.green80,
  buttonHovered: mixColors(color.green80, color.black, 0.3),
  buttonPressed: mixColors(color.green80, color.black, 0.5),
  focusOutline: addTransparency(color.green80, 0.4),
  focusBorder: color.green80,
};
color.warningAlert = {
  buttonHovered: mixColors(color.yellow70, color.black, 0.3),
  buttonPressed: mixColors(color.yellow70, color.black, 0.5),
  focusOutline: addTransparency(color.yellow70, 0.4),
  focusBorder: color.yellow70,
};

color.textLink = {
  defaultColor: color.normalButtonDefault,
  buttonHovered: mixColors(color.normalButtonDefault, color.bgColor, 0.5),
  buttonPressed: mixColors(color.normalButtonDefault, color.bgColor, 0.65),
  buttonDisabled: mixColors(color.normalButtonDefault, color.black, 0.3),
};

color.onBoardingGradient = {
  start: color.lighterOnboardingPurple,
  middle: color.mediumOnboardingPurple,
  end: color.darkerOnboardingPurple,
};

color.shieldConnectedBackground = color.green80;
