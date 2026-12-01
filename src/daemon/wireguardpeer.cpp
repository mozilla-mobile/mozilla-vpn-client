/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "wireguardpeer.h"

#include <QtEndian>

#ifdef Q_OS_WIN
# include <ws2tcpip.h>
#else
# include <netinet/in.h>
# include <sys/socket.h>
#endif

#include "leakdetector.h"

WireguardPeer::WireguardPeer(const QString& pubkey) : m_pubkey(pubkey) {
  MZ_COUNT_CTOR(WireguardPeer);
}

WireguardPeer::~WireguardPeer() { MZ_COUNT_DTOR(WireguardPeer); }

void WireguardPeer::setHandshake(qint64 when) {
  bool wasConnected = isConnected();
  m_handshake = when;
  if (when && !wasConnected) {
    emit connected(m_pubkey);
  }
}

struct sockaddr* WireguardPeer::toSockAddr(void* buf, size_t len) const {
  if (m_address.protocol() == QAbstractSocket::IPv4Protocol) {
    Q_ASSERT(len >= sizeof(struct sockaddr_in));

    struct sockaddr_in* sin = (struct sockaddr_in*)buf;
    quint32 ipv4addr = m_address.toIPv4Address();

    memset(sin, 0, sizeof(struct sockaddr_in));
    sin->sin_family = AF_INET;
#ifdef Q_OS_APPLE
    sin->sin_len = sizeof(struct sockaddr_in);
#endif
    sin->sin_port = qToBigEndian<quint16>(m_port);
    sin->sin_addr.s_addr = qToBigEndian<quint32>(ipv4addr);
    return (struct sockaddr*)buf;
  } else if (m_address.protocol() == QAbstractSocket::IPv6Protocol) {
    Q_ASSERT(len >= sizeof(struct sockaddr_in6));

    struct sockaddr_in6* sin6 = (struct sockaddr_in6*)buf;
    Q_IPV6ADDR ipv6addr = m_address.toIPv6Address();

    memset(sin6, 0, sizeof(struct sockaddr_in6));
#ifdef Q_OS_APPLE
    sin6->sin6_len = sizeof(struct sockaddr_in6);
#endif
    sin6->sin6_family = AF_INET6;
    sin6->sin6_port = qToBigEndian<quint16>(m_port);
    memcpy(&sin6->sin6_addr, &ipv6addr, sizeof(ipv6addr));
  } else {
    return nullptr;
  }

  return (struct sockaddr*)buf;
}
