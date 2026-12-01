/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef WIREGUARDPEER_H
#define WIREGUARDPEER_H

#include <QHostAddress>
#include <QObject>
#include <QSet>
#include <QString>

#include "ipaddress.h"

struct sockaddr;

class WireguardPeer : public QObject {
  Q_OBJECT
  Q_DISABLE_COPY_MOVE(WireguardPeer)

 public:
  WireguardPeer(const QString& pubkey);
  ~WireguardPeer();

  QHostAddress m_address;
  QSet<IPAddress> m_allowedips;
  int m_port = 51820;
  bool m_multihop = false;

  const QString& pubkey() const { return m_pubkey; }
  bool isConnected() const { return m_handshake != 0; }
  qint64 handshake() const { return m_handshake; }

  struct sockaddr* toSockAddr(void* buf, size_t len) const;

  void setHandshake(qint64 when);

 signals:
  void connected(const QString& pubkey);

 protected:
  const QString m_pubkey;
  qint64 m_handshake = 0;
};

#endif  // WIREGUARDPEER_H
