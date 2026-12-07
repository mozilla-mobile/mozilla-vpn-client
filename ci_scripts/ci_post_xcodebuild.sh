#!/bin/sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.


# This is necessary in order to have sentry-cli
# install locally into the current directory
# export INSTALL_DIR=$PWD

if [[ $(command -v sentry) == "" ]]; then
    curl https://cli.sentry.dev/install -fsS | bash
fi

SENTRY_AUTH_TOKEN=$SENTRY_UPLOAD_KEY
SENTRY_FORCE_ENV_TOKEN=1

sentry auth login

echo "Extracting the Symbols..."
dsymutil ${$CI_ARCHIVE_PATH}/Products/Applications/Mozilla\ VPN.app/Contents/MacOS/Mozilla\ VPN  -o MozillaVPN.dSYMs

echo "Checking & genrating a symbols bundle"
ls MozillaVPN.dSYMs/Contents/Resources/DWARF/
sentry debug-files check MozillaVPN.dSYMs/Contents/Resources/DWARF/*
sentry debug-files bundle-sources MozillaVPN.dSYMs/Contents/Resources/DWARF/*

sentry debug-files upload --org mozilla \
    --include-sources . \
    --project vpn-client \
    $CI_ARCHIVE_PATH

sentry debug-files upload \
  --include-sources \
  --org mozilla \
  --project vpn-client \
  MozillaVPN.dSYMs
