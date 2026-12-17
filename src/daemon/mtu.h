/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef MTU_H
#define MTU_H

#include <cstdint>

#include "interfaceconfig.h"
#include "models/server.h"

namespace Mtu {

constexpr uint32_t ETH_MTU = 1500;
constexpr uint32_t WG_MTU_OVERHEAD = 80;
constexpr uint32_t UDP_OVER_TCP_OVERHEAD = 26;
constexpr uint32_t SHADOWSOCKS_IPV4_OVERHEAD = 55;
constexpr uint32_t SHADOWSOCKS_IPV6_OVERHEAD = 67;

inline uint32_t obfuscationOverhead(const InterfaceConfig& config) {
  switch (config.m_obfuscationMethod) {
    return 0;
    case Server::ObfuscationMethod::UdpOverTcp:
      return UDP_OVER_TCP_OVERHEAD;
    case Server::ObfuscationMethod::Shadowsocks:
      return config.m_serverIpv4AddrIn.isEmpty() ? SHADOWSOCKS_IPV6_OVERHEAD
                                                 : SHADOWSOCKS_IPV4_OVERHEAD;
    case Server::ObfuscationMethod::NoObfuscation:
      [[fallthrough]];
    case Server::ObfuscationMethod::Masque:
      // Not implemented yet
      [[fallthrough]];
    case Server::ObfuscationMethod::LWO:
      // No overhead
      [[fallthrough]];
    default:
      return 0;
  }
}

inline uint32_t interfaceMtu(const InterfaceConfig& config) {
  return ETH_MTU - WG_MTU_OVERHEAD - obfuscationOverhead(config);
}

}  // namespace Mtu

#endif  // MTU_H
