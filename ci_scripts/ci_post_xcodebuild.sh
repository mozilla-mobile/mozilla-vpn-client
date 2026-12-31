#!/bin/sh

# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.

echo "Setting up and running Sentry..."
if [[ $(command -v sentry) == "" ]]; then
    curl https://cli.sentry.dev/install -fsS | SENTRY_INSTALL_DIR=$PWD bash
fi
export SENTRY_AUTH_TOKEN=$SENTRY_UPLOAD_KEY
export SENTRY_FORCE_ENV_TOKEN=1
# No need to call `sentry auth`, as the environment variable is set.

sentry debug-files upload --org mozilla \
    --include-sources . \
    --project vpn-client \
    $CI_ARCHIVE_PATH
