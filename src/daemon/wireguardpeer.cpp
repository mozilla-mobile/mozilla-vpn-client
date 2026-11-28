/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "wireguardpeer.h"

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
