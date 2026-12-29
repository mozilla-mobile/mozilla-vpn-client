/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "controllerimpl.h"

#include "daemon/daemonerrors.h"
#include "logger.h"

namespace {
Logger logger("ControllerImpl");
}  // namespace

void ControllerImpl::getBackendLogs(QIODevice* device) {
  QString name = metaObject()->className();
  QString reply = QString("Backend logs are not supported with %1").arg(name);
  device->write(reply.toUtf8());
  device->close();
}

Controller::ErrorCode ControllerImpl::mapDaemonError(unsigned int code) {
  switch (static_cast<DaemonError>(code)) {
    case DaemonError::ERROR_NONE:
      return Controller::ErrorNone;
    case DaemonError::ERROR_FATAL:
      return Controller::ErrorFatal;

    case DaemonError::ERROR_SPLIT_TUNNEL_INIT_FAILURE:
      return Controller::ErrorSplitTunnelInit;
    case DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE:
      return Controller::ErrorSplitTunnelStart;
    case DaemonError::ERROR_SPLIT_TUNNEL_EXCLUDE_FAILURE:
      return Controller::ErrorSplitTunnelExclude;

    case DaemonError::ERROR_OBFUSCATOR_CRASHED:
      return Controller::ErrorFatal;
    case DaemonError::ERROR_ACTIVATION_FAILURE:
      return Controller::ErrorFatal;
    default:
      return Controller::ErrorFatal;
  }
}
