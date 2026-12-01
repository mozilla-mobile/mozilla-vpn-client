/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "windowsdaemon.h"

#include <Windows.h>
#include <qassert.h>

#include <QCoreApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QLocalSocket>
#include <QNetworkInterface>
#include <QTextStream>
#include <QtGlobal>

#include "daemon/daemonerrors.h"
#include "dnsutilswindows.h"
#include "leakdetector.h"
#include "logger.h"
#include "obfuscator/qprocessobfuscator.h"
#include "platforms/windows/daemon/windowsfirewall.h"
#include "platforms/windows/daemon/windowssplittunnel.h"
#include "platforms/windows/windowscommons.h"
#include "windowsfirewall.h"

namespace {
Logger logger("WindowsDaemon");
}

WindowsDaemon::WindowsDaemon() : Daemon(nullptr) {
  MZ_COUNT_CTOR(WindowsDaemon);
  m_firewallManager = WindowsFirewall::create(this);
  Q_ASSERT(m_firewallManager != nullptr);

  m_wgutils = WireguardUtilsWindows::create(m_firewallManager, this);
  m_dnsutils = new DnsUtilsWindows(this);
  m_splitTunnelManager = WindowsSplitTunnel::create(m_firewallManager);
  if (!m_splitTunnelManager) {
    m_splitTunnelConflict = WindowsSplitTunnel::detectConflict();
  }

  connect(m_wgutils.get(), &WireguardUtils::backendFailure, this,
          &WindowsDaemon::abortBackendFailure);
  connect(this, &WindowsDaemon::activationFailure,
          [this]() { m_firewallManager->disableKillSwitch(); });
}

WindowsDaemon::~WindowsDaemon() {
  MZ_COUNT_DTOR(WindowsDaemon);
  logger.debug() << "Daemon released";
}

Obfuscator* WindowsDaemon::createObfuscator(const InterfaceConfig& config,
                                          QObject* parent) {
  QProcessObfuscator* obfuscator = new QProcessObfuscator(config, parent);
  obfuscator->arguments() << QStringLiteral("--interface")
                          << m_wgutils->interfaceName();
  return obfuscator;
}

bool WindowsDaemon::run(Op op, const InterfaceConfig& config) {
  if (!m_splitTunnelManager) {
    if (config.m_vpnDisabledApps.length() > 0) {
      // The Client has sent us a list of disabled apps, but we failed
      // to init the the split tunnel driver.
      // So let the client know this was not possible
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_INIT_FAILURE);
    }
    return true;
  }

  if (op == Down) {
    m_splitTunnelManager->stop();
    return true;
  }

  // Configure a firewall rule for the DNS servers, if any.
  if (!config.m_dnsServer.isEmpty()) {
    QStringList servers(config.m_dnsServer);
    // In some cases, we might configure a 2nd DNS server for IPv6, however
    // this should probably be cleaned up by converting m_dnsServer into
    // a QStringList instead.
    if (config.m_dnsServer == config.m_serverIpv4Gateway) {
      servers << config.m_serverIpv6Gateway;
    }
    if (!m_firewallManager->enablePeerDns(servers, config.m_serverPublicKey)) {
      return false;
    }
  }

  if (config.m_vpnDisabledApps.length() > 0) {
    // Before creating the interface we need to check which adapter routes to
    // the entry server endpoint. This will be selected as the outgoing
    // interface for split-tunnelled traffic.
    int inetAdapterIndex = -1;
    QStringList candidates;
    if (config.m_multihopPublicKey.isEmpty()) {
      candidates << config.m_serverIpv4AddrIn;
      candidates << config.m_serverIpv6AddrIn;
    } else {
      candidates << config.m_multihopIpv4AddrIn;
      candidates << config.m_multihopIpv6AddrIn;
    }
    for (const QString& a : candidates) {
      if (a.isEmpty()) continue;
      inetAdapterIndex = WindowsCommons::AdapterIndexTo(QHostAddress(a));
      if (inetAdapterIndex >= 0) break;
    }

    if (inetAdapterIndex < 0) {
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
      return true;
    }

    if (!m_splitTunnelManager->start(inetAdapterIndex)) {
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
    };
    if (!m_splitTunnelManager->excludeApps(config.m_vpnDisabledApps)) {
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_EXCLUDE_FAILURE);
    };
    // Now the driver should be running (State == 4)
    if (!m_splitTunnelManager->isRunning()) {
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
    }
    return true;
  }
  m_splitTunnelManager->stop();
  return true;
}

QStringList WindowsDaemon::getFeatures() const {
  QStringList list;
  if (m_splitTunnelManager) {
    list.append("splitTunnel");
  } else if (m_splitTunnelConflict) {
    list.append("splitTunnelDisabled:conflict");
  } else {
    list.append("splitTunnelDisabled:error");
  }
  return list;
}
