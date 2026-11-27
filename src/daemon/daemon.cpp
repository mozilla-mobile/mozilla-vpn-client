/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "daemon.h"

#include <QCoreApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QMetaEnum>
#include <QTimer>

#include "dnsutils.h"
#include "iputils.h"
#include "leakdetector.h"
#include "logger.h"
#include "loghandler.h"
#include "obfuscator/obfuscator.h"
#include "wireguardutils.h"

#if defined(MZ_WASM) || defined(MZ_IOS)
#  include "obfuscator/dummyobfuscator.h"
#else
#  include "obfuscator/qprocessobfuscator.h"
#endif

constexpr int HANDSHAKE_POLL_MSEC = 250;

namespace {
Logger logger("Daemon");
}  // namespace

Daemon::Daemon(QObject* parent) : QObject(parent) {
  MZ_COUNT_CTOR(Daemon);

  logger.debug() << "Daemon created";

  m_handshakeTimer.setSingleShot(true);
  connect(&m_handshakeTimer, &QTimer::timeout, this, &Daemon::checkHandshake);
}

Daemon::~Daemon() {
  MZ_COUNT_DTOR(Daemon);
  logger.debug() << "Daemon released";
}

QString Daemon::interfaceName() const { return wgutils()->interfaceName(); }

bool Daemon::activate(const QString& json) {
  QJsonDocument jsDocument = QJsonDocument::fromJson(json.toUtf8());
  InterfaceConfig ifConfig(jsDocument.object());

  if (!ifConfig.isValid()) {
    return false;
  }

  return activate(ifConfig);
}

bool Daemon::activate(const InterfaceConfig& config) {
  Q_ASSERT(wgutils() != nullptr);

  // There are 3 possible scenarios in which this method is called:
  //
  // 1. the VPN is off: the method tries to enable the VPN.
  // 2. the VPN is on and the platform doesn't support the server-switching:
  //    this method calls deactivate() and then it continues as 1.
  // 3. the VPN is on and the platform supports the server-switching: this
  //    method calls switchServer().
  //
  // At the end, if the activation succeds, the `connected` signal is emitted.
  // If the activation abort's for any reason `the `activationFailure` signal is
  // emitted.
  // Only supporting single-hop for now - will fix in a followup commit.
  WireguardUtils::PeerConfig peer(config.m_serverPublicKey);
  peer.m_port = config.m_serverPort;
  for (const IPAddress& ip : config.m_allowedIPAddressRanges) {
    peer.m_allowedips.insert(ip);  
  }
  peer.m_multihop = !config.m_multihopPublicKey.isEmpty();
  peer.m_address = chooseAddress({config.m_serverIpv4AddrIn, config.m_serverIpv6AddrIn});
  if (peer.m_address.isNull()) {
    logger.debug() << "Server is unreachable via any route";
    return false;
  }

  if (wgutils()->interfaceExists()) {
    if (supportServerSwitching(config)) {
      logger.debug() << "Already connected. Server switching supported.";
      return switchServer(config);
    }

    // Otherwise, if server switching is not supported, perform a full interface
    // teardown and proceed as if it were a normal connection activation.
    logger.warning() << "Already connected. Server switching not supported.";
    if (!deactivate(false)) {
      return false;
    }
  }

  // At the end, if the activation succeds, the `connected` signal is emitted.
  // If the activation abort's for any reason `the `activationFailure` signal is
  // emitted.
  logger.debug() << "Activating interface.";
  auto emit_failure_guard = qScopeGuard([this] {
    deactivate(false);
    emit activationFailure();
  });

  // Bring up the wireguard interface if not already done.
  if (!wgutils()->interfaceExists()) {
    // Create the interface.
    if (!wgutils()->addInterface(config)) {
      logger.error() << "Interface creation failed.";
      return false;
    }

    // Bring the interface up.
    IPUtils* ipu = iputils();
    if (ipu) {
      if (!ipu->addInterfaceIPs(config)) {
        return false;
      }
      if (!ipu->setMTUAndUp(config)) {
        return false;
      }
    }

    // Configure LAN exclusion policies
    auto lanAddressRanges = IPAddress::lanAddressRanges();
    if (!wgutils()->excludeLocalNetworks(lanAddressRanges)) {
      logger.error() << "LAN exclusion failed.";
      return false;
    }
  }

  // set routing
  for (const IPAddress& ip : peer.m_allowedips) {
    if (!wgutils()->updateRoutePrefix(ip)) {
      logger.debug() << "Routing configuration failed for"
                     << logger.sensitive(ip.toString());
      return false;
    }
    m_routes.insert(ip, peer.m_pubkey);
  }

  // Run the daemon event hook.
  bool status = run(Up, config);
  if (!status) {
    return false;
  }

  // Setup DNS
  if (!maybeUpdateResolvers(config)) {
    return false;
  }

  // Start multihop peers first.
  if (peer.m_multihop) {
    if (!activateMultihop(config)) {
      logger.error() << "Multihop peer creation failed";
      return false;
    }

    // The rest of the connection activation will take place after we get a
    // connected signal from the multihop entry peer.
    m_multihop = config.m_multihopPublicKey;
    connect(this, &Daemon::multihopConnected, this,
            [this, peer]() { wgutils()->updatePeer(peer); },
            Qt::SingleShotConnection);
  }
  // Apply obfuscation to the peer.
  else if (!activateObfuscator(config, peer)) {
    logger.error() << "Failed to start obfuscator"
                   << config.m_obfuscationMethod;
    return false;
  }
  // Add the peer to this interface.
  else if (!wgutils()->updatePeer(peer)) {
    logger.error() << "Peer creation failed.";
    return false;
  }

  // Store the connection details and return success.
  m_connections[peer.m_pubkey] = peer;
  m_awaiting.append(peer.m_pubkey);
  m_handshakeTimer.start(HANDSHAKE_POLL_MSEC);
  m_config = config;
  emit_failure_guard.dismiss();
  return true;
}

// Select an address to reach the wireguard server from a list of candidates.
QHostAddress Daemon::chooseAddress(const QStringList& candidates) {
  for (const QString& i : candidates) {
    if (i.isEmpty()) {
      continue;
    }

    QHostAddress addr(i);
    if (addr.isNull() || !wgutils()->isRouteReachable(addr)) {
      continue;
    }
    return addr;
  }

  return QHostAddress();
}

// Activate the obfuscator for a given peer.
bool Daemon::activateObfuscator(const InterfaceConfig& config,
                                WireguardUtils::PeerConfig &peer) {
  if (config.m_obfuscationMethod == Server::ObfuscationMethod::NoObfuscation) {
    return true;
  }                               

  // If an obfuscator is configured, start the relay and rewrite the peer
  // endpoint so WireGuard talks to it instead of the real server.
  // For multi-hop configure obfuscator only on the entry node.
  std::unique_ptr<Obfuscator> obfuscator = createObfuscator(config);

#if defined(MZ_WINDOWS)
  // Add exclusion route for exit server to prevent loopbacks
  QList<IPAddress> obfuscatorServer(IPAddress(peer.m_address));
  wgutils()->excludeLocalNetworks(obfuscatorServer);
#endif

  if (!obfuscator->start()) {
    logger.error() << "Failed to start obfuscator"
                   << config.m_obfuscationMethod;
    return false;
  }

  // Take ownership of the new obfuscator.
  m_obfuscator = std::move(obfuscator);

  peer.m_address = QHostAddress(QHostAddress::LocalHost);
  peer.m_port = obfuscator->localPort();
  return true;
}

bool Daemon::activateMultihop(const InterfaceConfig& config) {
  WireguardUtils::PeerConfig peer(config.m_multihopPublicKey);
  peer.m_port = config.m_multihopPort;
  peer.m_allowedips.insert(IPAddress(config.m_serverIpv4AddrIn));
  peer.m_allowedips.insert(IPAddress(config.m_serverIpv6AddrIn));
  peer.m_address = chooseAddress({config.m_multihopIpv4AddrIn, config.m_multihopIpv6AddrIn});
  if (peer.m_address.isNull()) {
    logger.debug() << "Multihop server is unreachable via any route";
    return false;
  }

  // Apply obfuscation to the peer.
  if (!activateObfuscator(config, peer)) {
    logger.error() << "Failed to start obfuscator"
                   << config.m_obfuscationMethod;
    return false;
  }

  // Add the peer to this interface.
  if (!wgutils()->updatePeer(peer)) {
    logger.error() << "Peer creation failed.";
    return false;
  }

  // update routes and give ownership of the routes to the exit server.
  for (const IPAddress& ip : peer.m_allowedips) {
    if (!wgutils()->updateRoutePrefix(ip)) {
      logger.debug() << "Multihop routing failed for"
                     << logger.sensitive(ip.toString());
      return false;
    }
    m_routes.insert(ip, config.m_serverPublicKey);
  }

  m_connections[peer.m_pubkey] = peer;
  m_awaiting.append(peer.m_pubkey);
  m_handshakeTimer.start(HANDSHAKE_POLL_MSEC);
  return true;
}

bool Daemon::maybeUpdateResolvers(const InterfaceConfig& config) {
  QList<QHostAddress> resolvers;
  resolvers.append(QHostAddress(config.m_dnsServer));

  // If the DNS is not the Gateway, it's a user defined DNS
  // thus, not add any other :)
  if (config.m_dnsServer == config.m_serverIpv4Gateway) {
    resolvers.append(QHostAddress(config.m_serverIpv6Gateway));
  }

  if (!dnsutils()->updateResolvers(wgutils()->interfaceName(), resolvers)) {
    return false;
  }

  return true;
}

bool Daemon::deactivate(bool emitSignals) {
  Q_ASSERT(wgutils() != nullptr);
  logger.info() << "deactivate";

  // Disconnect everything from the multihopConnected signal in case some kind
  // of multihop connection is in progress.
  QObject::disconnect(this, &Daemon::multihopConnected, nullptr, nullptr);
  m_multihop = QString();

  // Deactivate the main interface.
  if (!m_connections.isEmpty()) {
    if (!run(Down, m_config)) {
      return false;
    }
  }

  // Emit signals upon return.
  auto guard = qScopeGuard([&]() {
    if (emitSignals) {
      emit disconnected();
    }
  });

  // Cleanup DNS
  if (!dnsutils()->restoreResolvers()) {
    logger.warning() << "Failed to restore DNS resolvers.";
  }

  // Cleanup peers and routing
  for (const WireguardUtils::PeerConfig& peer : m_connections) {
    wgutils()->deletePeer(peer);
  }
  for (auto i  = m_routes.begin(); i != m_routes.end(); i++) {
    wgutils()->deleteRoutePrefix(i.key());
  }

  m_routes.clear();
  m_awaiting.clear();
  m_connections.clear();

  // Delete the obfuscator
  m_obfuscator.reset();

  // Delete the interface
  return wgutils()->deleteInterface();
}

QString Daemon::logs() {
  QString output;

  {
    QTextStream out(&output);
    LogHandler::instance()->writeLogs(out);
  }

  return output;
}

void Daemon::cleanLogs() { LogHandler::instance()->cleanupLogs(); }

std::unique_ptr<Obfuscator> Daemon::createObfuscator(
    const InterfaceConfig& config) {
#if defined(MZ_WASM) || defined(MZ_IOS)
  return std::make_unique<DummyObfuscator>(config);
#else
  return std::make_unique<QProcessObfuscator>(config);
#endif
}

bool Daemon::supportServerSwitching(const InterfaceConfig& config) const {
  if (!m_config.isValid()) {
    return false;
  }

  // Gateways are intentionally not compared: a different-gateway switch is
  // still handled in-place by switchServer(), avoiding a teardown/leak gap.
  return m_config.m_privateKey == config.m_privateKey &&
         m_config.m_deviceIpv4Address == config.m_deviceIpv4Address &&
         m_config.m_deviceIpv6Address == config.m_deviceIpv6Address;
}

bool Daemon::switchServer(const InterfaceConfig& config) {
  Q_ASSERT(wgutils() != nullptr);

  WireguardUtils::PeerConfig peer(config.m_serverPublicKey);
  peer.m_port = config.m_serverPort;
  for (const IPAddress& ip : config.m_allowedIPAddressRanges) {
    peer.m_allowedips.insert(ip);
  }
  peer.m_multihop = !config.m_multihopPublicKey.isEmpty();

  // If the server switch requires a change of mutlihop entry server, then
  // create the new peer and defer the rest of the switch for later, once the
  // entry peer finishes connecting.
  if (peer.m_multihop && !m_connections.contains(config.m_multihopPublicKey)) {
    // Create a new entry peer.
    logger.debug() << "Switching multihop" << logger.keys(config.m_multihopPublicKey);
    WireguardUtils::PeerConfig entryPeer(config.m_multihopPublicKey);
    entryPeer.m_port = config.m_multihopPort;
    entryPeer.m_allowedips.insert(IPAddress(config.m_serverIpv4AddrIn));
    entryPeer.m_allowedips.insert(IPAddress(config.m_serverIpv6AddrIn));
    entryPeer.m_address = chooseAddress({config.m_multihopIpv4AddrIn, config.m_multihopIpv6AddrIn});
    if (!wgutils()->updatePeer(entryPeer)) {
      logger.error() << "Server switch failed to create multihop entry peer";
      return false;
    }

    // Resume the server switch after the entry server connects.
    m_multihop = entryPeer.m_pubkey;
    connect(this, &Daemon::multihopConnected, this,
            [this, config]() { switchServer(config); },
            Qt::SingleShotConnection);

    m_connections[entryPeer.m_pubkey] = entryPeer;
    m_awaiting.append(entryPeer.m_pubkey);
    m_handshakeTimer.start(HANDSHAKE_POLL_MSEC);
    return true;
  } else if (peer.m_multihop) {
    // Otherwise, the entry peer already exists, we just need to add/update
    // routes to the exit server and maybe update obfuscator settings.
    auto entryPeer = m_connections.value(config.m_multihopPublicKey);
    entryPeer.m_allowedips.insert(IPAddress(config.m_serverIpv4AddrIn));
    entryPeer.m_allowedips.insert(IPAddress(config.m_serverIpv6AddrIn));
    if (!wgutils()->updatePeer(entryPeer)) {
      logger.error() << "Server switch failed to update multihop entry peer";
      return false;
    }

    // TODO: Upon cleanup, we should revisit the m_allowedips list to remove
    // entries pointing to the old exit server.
    m_connections[entryPeer.m_pubkey] = entryPeer;
  }

  // TODO: In the case of a multihop connection, I am not sure that it is
  // possible to switch only the entry server, as we would need to renegotiate
  // the exit hop as well. In this case we probably need to drop the exit
  // server to force a renegotiation using the new routes.
  logger.debug() << "Switching server" << logger.keys(peer.m_pubkey);
  Q_ASSERT(!m_connections.contains(peer.m_pubkey));

  QStringList serverAddrs;
  serverAddrs.append(config.m_serverIpv4AddrIn);
  serverAddrs.append(config.m_serverIpv6AddrIn);
  peer.m_address = chooseAddress(serverAddrs);
  if (peer.m_address.isNull()) {
    logger.debug() << "Server is unreachable via any route";
    return false;
  }

  // Run the daemon event hook.
  bool status = run(Switch, config);
  if (!status) {
    return false;
  }

  if (!activateObfuscator(config, peer)) {
    logger.error() << "Failed to start obfuscator on switch"
                   << config.m_obfuscationMethod;
    return false;
  }

  // Update and take ownership of any routes to the entry server.
  if (peer.m_multihop) {
    IPAddress entryIpv4Addr(config.m_serverIpv4AddrIn);
    if (wgutils()->updateRoutePrefix(entryIpv4Addr)) {
      m_routes.insert(entryIpv4Addr, peer.m_pubkey);
    }

    IPAddress entryIpv6Addr(config.m_serverIpv6AddrIn);
    if (wgutils()->updateRoutePrefix(entryIpv6Addr)) {
      m_routes.insert(entryIpv6Addr, peer.m_pubkey);
    }

    // TODO: If updatePeer() fails, this could be a mess to unwind as we should
    // probably make an effort to return ownership of these routes back to
    // whatever they were before.
  }

  // Activate the new peer and its routes. After this, we have applied an
  // irreversible configuration change, so the only path from here is to
  // continue with the switch.
  if (!wgutils()->updatePeer(peer)) {
    logger.error() << "Server switch failed to update the wireguard peer";
    return false;
  }

  // Update the routing table and take ownership of any routes that changed.
  for (const IPAddress& ip : peer.m_allowedips) {
    if (wgutils()->updateRoutePrefix(ip)) {
      m_routes.insert(ip, peer.m_pubkey);
    } else {
      logger.error() << "Server switch failed to update multihop entry routes";
    }
  }

  // updateResolvers() replaces the configuration in place.
  // Reverting first would expose the physical link's DNS until it lands
  if (!maybeUpdateResolvers(config)) {
    logger.error() << "Server switch failed to update DNS resolvers";
  }

  // Cleanup the old peer(s) and save the updated config.
  garbageCollectPeer(m_config.m_serverPublicKey);
  if (!m_config.m_multihopPublicKey.isEmpty() &&
      (m_config.m_multihopPublicKey != config.m_multihopPublicKey)) {
    garbageCollectPeer(m_config.m_multihopPublicKey);
  }

  m_config = config;
  m_connections[peer.m_pubkey] = peer;
  m_awaiting.append(peer.m_pubkey);
  m_handshakeTimer.start(HANDSHAKE_POLL_MSEC);
  return true;
}

void Daemon::garbageCollectPeer(const QString& pubkey) {
  // Drop the wireguard peer.
  WireguardUtils::PeerConfig peer = m_connections.take(pubkey);
  if (peer.isValid()) {
    wgutils()->deletePeer(peer);
  }

  // Drop any routes owned by the peer.
  QHash<IPAddress,QString> retain;
  for (auto i = m_routes.begin(); i != m_routes.end(); i++) {
    if (i.value() != pubkey) {
      retain.insert(i.key(), i.value());
    } else {
      wgutils()->deleteRoutePrefix(i.key());
    }
  }
  m_routes.swap(retain);

  // TODO: We should probably handle obfuscators independently per-peer, in
  // which case the cleanup should happen here.
}

QJsonObject Daemon::getStatus() {
  Q_ASSERT(wgutils() != nullptr);
  QJsonObject json;
  logger.debug() << "Status request";

  json.insert("version", QCoreApplication::applicationVersion());
  QJsonArray features;
  for (const QString& f : getFeatures()) {
    features.append(f);
  }
  json.insert("features", features);

  if (!wgutils()->interfaceExists() || m_connections.isEmpty()) {
    json.insert("connected", QJsonValue(false));
    return json;
  }

  QList<WireguardUtils::PeerStatus> peers = wgutils()->getPeerStatus();
  for (const WireguardUtils::PeerStatus& status : peers) {
    if (status.m_pubkey != m_config.m_serverPublicKey) {
      continue;
    }

    json.insert("connected", QJsonValue(true));
    json.insert("serverIpv4Gateway", QJsonValue(m_config.m_serverIpv4Gateway));
    json.insert("deviceIpv4Address", QJsonValue(m_config.m_deviceIpv4Address));
    if (status.m_handshake != 0) {
      QDateTime date = QDateTime::fromMSecsSinceEpoch(status.m_handshake);
      json.insert("date", date.toString());
    }
    json.insert("txBytes", QJsonValue(status.m_txBytes));
    json.insert("rxBytes", QJsonValue(status.m_rxBytes));
    return json;
  }

  json.insert("connected", QJsonValue(false));
  return json;
}

void Daemon::checkHandshake() {
  Q_ASSERT(wgutils() != nullptr);

  logger.debug() << "Checking for handshake...";
  for (const WireguardUtils::PeerStatus& peer : wgutils()->getPeerStatus()) {
    Q_ASSERT(m_connections.contains(peer.m_pubkey));
    if ((peer.m_handshake == 0) || !m_awaiting.contains(peer.m_pubkey)) {
      continue;
    }
    logger.info() << "peer" << logger.keys(peer.m_pubkey) << "connected";

    // Generate special signals for multihop connection bringup.
    if (peer.m_pubkey == m_multihop) {
      m_multihop = QString();
      emit multihopConnected();
    }

    m_awaiting.removeAll(peer.m_pubkey);
    emit connected(peer.m_pubkey);
  }

  // Check again if there were connections that haven't completed a handshake.
  if (!m_awaiting.isEmpty()) {
    m_handshakeTimer.start(HANDSHAKE_POLL_MSEC);
  }
}

void Daemon::abortBackendFailure() {
  logger.warning() << "Backend failure occured - disconnecting";
  emit backendFailure();
  deactivate();
}
