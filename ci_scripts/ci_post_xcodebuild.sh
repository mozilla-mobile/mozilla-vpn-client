#!/bin/sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.

echo "Setting up Sentry..."
if [[ $(command -v sentry) == "" ]]; then
    curl https://cli.sentry.dev/install -fsS | SENTRY_INSTALL_DIR=$PWD bash
fi
export SENTRY_AUTH_TOKEN=$SENTRY_UPLOAD_KEY
export SENTRY_FORCE_ENV_TOKEN=1

# No need to call `sentry auth`, as the environment variable is set.

# echo "Extracting the Symbols..."
# dsymutil ${CI_ARCHIVE_PATH}/Products/Applications/Mozilla\ VPN.app/Contents/MacOS/Mozilla\ VPN  -o MozillaVPN.dSYMs

echo "Checking & genrating a symbols bundle"
# ls MozillaVPN.dSYMs/Contents/Resources/DWARF/
# sentry debug-files check MozillaVPN.dSYMs/Contents/Resources/DWARF/*
# sentry debug-files bundle-sources MozillaVPN.dSYMs/Contents/Resources/DWARF/*

sentry debug-files upload --org mozilla \
    --include-sources . \
    --project vpn-client \
    $CI_ARCHIVE_PATH

# sentry debug-files upload \
#   --include-sources \
#   --org mozilla \
#   --project vpn-client \
#   MozillaVPN.dSYMs
