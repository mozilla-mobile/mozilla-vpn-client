/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "wireguardutilswindows.h"

#include <dbghelp.h>
#include <iphlpapi.h>
#include <windows.h>
#include <winsock2.h>
#include <ws2ipdef.h>
#include <ws2tcpip.h>

#include <QFileInfo>

#include "daemon/mtu.h"
#include "leakdetector.h"
#include "logger.h"
#include "platforms/windows/windowscommons.h"
#include "platforms/windows/windowsutils.h"
#include "windowsfirewall.h"
#include "windowsroutemonitor.h"
#include "wireguard.h"

#pragma comment(lib, "Dbghelp.lib")
#pragma comment(lib, "iphlpapi.lib")

namespace {
Logger logger("WireguardUtilsWindows");

GUID ADAPTER_GUID = {0xf64063ab,
                     0xbfee,
                     0x4881,
                     {0xbf, 0x79, 0x36, 0x6e, 0x4c, 0xc7, 0xba, 0x75}};

Logger nt_logger("WireGuardNT");

static void CALLBACK WireGuardLogger(_In_ WIREGUARD_LOGGER_LEVEL Level,
                                     _In_ DWORD64 Timestamp,
                                     _In_z_ const WCHAR* LogLine) {
  Q_UNUSED(Timestamp);
  auto msg = QString::fromWCharArray(LogLine);
  switch (Level) {
    case WIREGUARD_LOG_INFO:
      nt_logger.info() << msg;
      break;
    case WIREGUARD_LOG_WARN:
      nt_logger.warning() << msg;
      break;
    case WIREGUARD_LOG_ERR:
      nt_logger.error() << msg;
      break;
    default:
      return;
  }
}

/**
 * @brief Assigns an ipv4 address to a network device with a given LUID
 *
 * @param ifindex - Interface Index of the Adapter
 * @param addr - Address and NetMask of the Adapter
 * @return ulong - nteContext - Call DeleteIPAddress(nteContext) to remove the
 * assignment.
 */
ulong setIPv4AddressAndMask(NET_IFINDEX ifindex, const IPAddress& addr) {
  ULONG nteContext = 0;
  ULONG nteInstance = 0;
  IN_ADDR inAddr, inMask;
  if (InetPtonA(AF_INET, qPrintable(addr.toHostString()), &inAddr) != 1) {
    return 0;
  }
  if (InetPtonA(AF_INET, qPrintable(addr.netmask().toString()), &inMask) != 1) {
    return 0;
  }
  // Add IP address and subnet mask
  DWORD dwResult = AddIPAddress(inAddr.S_un.S_addr, inMask.S_un.S_addr, ifindex,
                                &nteContext, &nteInstance);
  if (dwResult != NO_ERROR) {
    WindowsUtils::windowsLog("WELP, failed to add ip address to adapter");
    return 0;
  }
  return nteContext;
}

/**
 * @brief
 *
 * @param luid - locally unique identifier of the Adapter
 * @param ipAddress - Address and NetMask of the Adapter
 * @return bool - If the assignment was successful
 */
bool setIPv6AddressAndMask(NET_LUID luid, const IPAddress& ipAddress) {
  MIB_UNICASTIPADDRESS_ROW row;
  SOCKADDR_IN6 sockaddr = {};
  sockaddr.sin6_family = AF_INET6;
  if (InetPtonA(AF_INET6, qPrintable(ipAddress.toHostString()),
                &sockaddr.sin6_addr) != 1) {
    logger.error() << "Failed to assign ivp6: Cannot Parse IPv6 Address "
                   << ipAddress.toHostString();
    return false;
  }

  InitializeUnicastIpAddressEntry(&row);
  row.Address.si_family = AF_INET6;
  row.Address.Ipv6 = sockaddr;
  row.InterfaceLuid = luid;

  // Calculate prefix length from subnet mask
  unsigned int prefixLength = ipAddress.prefixLength();
  row.OnLinkPrefixLength = prefixLength;

  DWORD dwResult = CreateUnicastIpAddressEntry(&row);
  if (dwResult == ERROR_NOT_FOUND) {
    // This can occur if the user has globally disabled IPv6 support.
    logger.warning() << "Failed to assign ivp6: interface not found";
    return true;
  }
  if (dwResult != NO_ERROR) {
    logger.error() << "Failed to assign ivp6: CreateUnicastIpAddressEntry "
                      "failed with error : "
                   << dwResult;
    return false;
  }

  return true;
}

};  // namespace

/**
 * Helper for the WireguardNT api, containing pointers
 * to all exposed functions by wireguard.dll
 *
 * Open the dll using ::create();
 * If the struct is destroyed, the dll is unloaded aswell.
 */
struct WireGuardAPI {
  WIREGUARD_CREATE_ADAPTER_FUNC* CreateAdapter;
  WIREGUARD_OPEN_ADAPTER_FUNC* OpenAdapter;
  WIREGUARD_CLOSE_ADAPTER_FUNC* CloseAdapter;
  WIREGUARD_GET_ADAPTER_LUID_FUNC* GetAdapterLUID;
  WIREGUARD_GET_RUNNING_DRIVER_VERSION_FUNC* GetRunningDriverVersion;
  WIREGUARD_DELETE_DRIVER_FUNC* DeleteDriver;
  WIREGUARD_SET_LOGGER_FUNC* SetLogger;
  WIREGUARD_SET_ADAPTER_LOGGING_FUNC* SetAdapterLogging;
  WIREGUARD_GET_ADAPTER_STATE_FUNC* GetAdapterState;
  WIREGUARD_SET_ADAPTER_STATE_FUNC* SetAdapterState;
  WIREGUARD_GET_CONFIGURATION_FUNC* GetConfiguration;
  WIREGUARD_SET_CONFIGURATION_FUNC* SetConfiguration;
  HMODULE dll;  // Handle to DLL
  /**
   * Opens Wireguard DLL, constructs a  WireGuardAPI object
   * and returns that.
   * Returns nullptr on failure.
   */
  static std::unique_ptr<WireGuardAPI> create() {
    auto out = std::make_unique<WireGuardAPI>();
    HMODULE WireGuardDll = LoadLibraryExW(
        L"wireguard.dll", NULL,
        LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (WireGuardDll == nullptr) {
      WindowsUtils::windowsLog("Failed to open wireguard.dll");
      return {};
    }

    WindowsUtils::windowsLog("Wireguard DLL FOUND!");

    auto const getFunc = [WireGuardDll](LPCSTR lpProcName, auto* ref) -> bool {
      auto func = GetProcAddress(WireGuardDll, lpProcName);
      if (func == NULL) {
        WindowsUtils::windowsLog("Failed to get ");
        WindowsUtils::windowsLog(QString::fromLocal8Bit(lpProcName));
        return false;
      }
      static_assert(sizeof(ref) == sizeof(FARPROC));
      std::memcpy(ref, &func, sizeof(FARPROC));
      return true;
    };
    std::array ok = {
        getFunc("WireGuardCreateAdapter", &out->CreateAdapter),
        getFunc("WireGuardOpenAdapter", &out->OpenAdapter),
        getFunc("WireGuardCloseAdapter", &out->CloseAdapter),
        getFunc("WireGuardGetAdapterLUID", &out->GetAdapterLUID),
        getFunc("WireGuardGetRunningDriverVersion",
                &out->GetRunningDriverVersion),
        getFunc("WireGuardDeleteDriver", &out->DeleteDriver),
        getFunc("WireGuardSetLogger", &out->SetLogger),
        getFunc("WireGuardSetAdapterLogging", &out->SetAdapterLogging),
        getFunc("WireGuardGetAdapterState", &out->GetAdapterState),
        getFunc("WireGuardSetAdapterState", &out->SetAdapterState),
        getFunc("WireGuardGetConfiguration", &out->GetConfiguration),
        getFunc("WireGuardSetConfiguration", &out->SetConfiguration)};
    if (!std::ranges::all_of(ok, [](bool v) { return v; })) {
      return {};
    };
    WindowsUtils::windowsLog("OPENED wireguard.dll");
    out->SetLogger(WireGuardLogger);
    out->dll = WireGuardDll;
    return out;
  }
  ~WireGuardAPI() {
    if (this->dll) {
      FreeLibrary(this->dll);
    }
  }
  WIREGUARD_ADAPTER_HANDLE OpenOrCreateAdapter(const QStringView& name) {
    auto wireguard_adapter = this->OpenAdapter((const wchar_t*)name.utf16());
    if (wireguard_adapter != nullptr) {
      return wireguard_adapter;
    }
    wireguard_adapter = this->CreateAdapter((const wchar_t*)name.utf16(),
                                            L"Mozilla", &ADAPTER_GUID);

    return wireguard_adapter;
  }
};

std::unique_ptr<WireguardUtilsWindows> WireguardUtilsWindows::create(
    WindowsFirewall* fw, QObject* parent) {
  if (!fw) {
    logger.error() << "WireguardUtilsWindows::create: no wfp handle";
    return {};
  }
  auto wg_nt = WireGuardAPI::create();
  if (!wg_nt) {
    WindowsUtils::windowsLog("Failed to get a wireguard.dll");
    return {};
  }
  // Can't use make_unique here as the Constructor is private :(
  auto utils = new WireguardUtilsWindows(parent, fw, std::move(wg_nt));
  return std::unique_ptr<WireguardUtilsWindows>(utils);
}

WireguardUtilsWindows::WireguardUtilsWindows(
    QObject* parent, WindowsFirewall* fw,
    std::unique_ptr<WireGuardAPI> wireguard)
    : WireguardUtils(parent),
      m_wireguard_api(std::move(wireguard)),
      m_firewall(fw) {
  MZ_COUNT_CTOR(WireguardUtilsWindows);
  logger.debug() << "WireguardUtilsWindows created.";
}

WireguardUtilsWindows::~WireguardUtilsWindows() {
  MZ_COUNT_DTOR(WireguardUtilsWindows);
  logger.debug() << "WireguardUtilsWindows destroyed.";
  DeleteIPAddress(m_deviceIpv4_Handle);
  if (m_adapter) {
    m_wireguard_api->SetAdapterState(m_adapter, WIREGUARD_ADAPTER_STATE_DOWN);
    m_wireguard_api->CloseAdapter(m_adapter);
  }
}

bool WireguardUtilsWindows::interfaceExists() { return m_adapter != NULL; }

/**
 * Creates a Wireguard Adapter with that Private Key
 * -> Enables the Initial Killswitch for that Adapter
 * -> Enables the Route Monitor for that Adapter
 * Returns true on success.
 */
bool WireguardUtilsWindows::addInterface(const InterfaceConfig& config) {
  // Create the Adapter and Cleanup fallbacks in case of failure.
  const auto wireguard_adapter =
      m_wireguard_api->OpenOrCreateAdapter(interfaceName());

  if (wireguard_adapter == NULL) {
    logger.error() << "Failed creating Wireguard Adapter";
    return false;
  }
  auto cleanupDeviceOnFailure = qScopeGuard([wireguard_adapter, this]() {
    logger.error() << "Failure during Adapter Creation, Closing Device";
    m_wireguard_api->CloseAdapter(wireguard_adapter);
  });

  // Set the Private Key of the Device.
  WIREGUARD_INTERFACE wgConf = {
      .Flags = WIREGUARD_INTERFACE_HAS_PRIVATE_KEY,
      .ListenPort = 0,  // Choose Randomly
      .PeersCount = 0,  // that will happen later with updatePeer()
  };
  const auto privateKey = QByteArray::fromBase64Encoding(
      config.m_privateKey.toUtf8(), QByteArray::Base64Encoding);
  if (!privateKey || (privateKey.decoded.length() != WIREGUARD_KEY_LENGTH)) {
    logger.error() << "Failed to parse wireguard private key";
    return false;
  }
  std::copy(std::begin(*privateKey), std::end(*privateKey),
            std::begin(wgConf.PrivateKey));

  if (!m_wireguard_api->SetConfiguration(wireguard_adapter, &wgConf,
                                         sizeof(wgConf))) {
    logger.error() << "Failed setting Wireguard Adapter Config";
    return false;
  }
  if (!m_wireguard_api->SetAdapterState(wireguard_adapter,
                                        WIREGUARD_ADAPTER_STATE_UP)) {
    return false;
  }
#ifdef MZ_DEBUG
  // Wireguard does print things like "Receiving handshake response from peer 2
  // (178.255.149.140:2730)" as we probably do not want to record which ip the
  // users connect to, let's make it debug only.
  m_wireguard_api->SetAdapterLogging(wireguard_adapter,
                                     WIREGUARD_ADAPTER_LOG_ON);
#endif

  // Determine the interface LUID
  NET_LUID luid;
  m_wireguard_api->GetAdapterLUID(wireguard_adapter, &luid);
  m_luid = luid.Value;

  const ULONG mtu = Mtu::interfaceMtu(config);
  logger.debug() << "Setting MTU to" << mtu;
  setInterfaceMtu(luid, AF_INET, mtu);
  setInterfaceMtu(luid, AF_INET6, mtu);
  m_routeMonitor = new WindowsRouteMonitor(luid.Value, this);
  auto destroyRouteMonitorOnFailure =
      qScopeGuard([this]() { m_routeMonitor->deleteLater(); });

  NET_IFINDEX ifindex;
  const auto res = ConvertInterfaceLuidToIndex(&luid, &ifindex);
  if (res != NO_ERROR) {
    logger.error() << "ConvertInterfaceLuidToIndex failed with error:" << res;
    return false;
  }
  // Set the Adapters Address:
  m_deviceIpv4_Handle =
      setIPv4AddressAndMask(ifindex, IPAddress(config.m_deviceIpv4Address));
  if (m_deviceIpv4_Handle == 0) {
    logger.error() << "Failed setIPv4AddressAndMask";
    return false;
  }
  if (!setIPv6AddressAndMask(luid, IPAddress(config.m_deviceIpv6Address))) {
    logger.error() << "Failed setIPv6AddressAndMask";
    return false;
  };

  // Enable the windows firewall
  if (!m_firewall->enableInterface(ifindex)) {
    logger.error() << "Failed enabling Killswitch";
    m_firewall->disableKillSwitch();
    return false;
  };
  cleanupDeviceOnFailure.dismiss();
  destroyRouteMonitorOnFailure.dismiss();
  m_adapter = wireguard_adapter;
  return true;
}

bool WireguardUtilsWindows::setInterfaceMtu(NET_LUID luid,
                                            ADDRESS_FAMILY family, ULONG mtu) {
  MIB_IPINTERFACE_ROW row;
  InitializeIpInterfaceEntry(&row);
  row.Family = family;
  row.InterfaceLuid = luid;

  DWORD result = GetIpInterfaceEntry(&row);
  if (result != NO_ERROR) {
    logger.error() << "GetIpInterfaceEntry failed:" << result;
    return false;
  }

  row.NlMtu = mtu;
  // Quirk: for IPv4, SitePrefixLength comes back invalid from Get and must be
  // reset before Set, otherwise SetIpInterfaceEntry fails.
  if (family == AF_INET) {
    row.SitePrefixLength = 0;
  }

  result = SetIpInterfaceEntry(&row);
  if (result != NO_ERROR) {
    logger.error() << "SetIpInterfaceEntry (MTU) failed:" << result;
    return false;
  }
  return true;
}
/**
 * Turns down the Adapter and Deletes the Interface
 */
bool WireguardUtilsWindows::deleteInterface() {
  if (!m_adapter) {
    return false;
  }
  if (m_routeMonitor) {
    m_routeMonitor->deleteLater();
  }
  if (m_deviceIpv4_Handle != 0) {
    DeleteIPAddress(m_deviceIpv4_Handle);
  }
  m_firewall->disableKillSwitch();
  m_wireguard_api->SetAdapterState(m_adapter, WIREGUARD_ADAPTER_STATE_DOWN);
  m_wireguard_api->CloseAdapter(m_adapter);
  m_adapter = NULL;
  return true;
}

bool WireguardUtilsWindows::updatePeer(const InterfaceConfig& config) {
  // Enable the windows firewall for this peer.
  if (!m_firewall->enablePeerTraffic(config)) {
    return false;
  };

#pragma pack(push, 1)
  struct WireGuardNTConfig {
    WIREGUARD_INTERFACE interface;
    WIREGUARD_PEER peer;
    std::array<WIREGUARD_ALLOWED_IP, 2> allowedIP;
  };
#pragma pack(pop)
  auto wgnt_conf = WireGuardNTConfig{.interface{.PeersCount = 1}};
  wgnt_conf.peer.PersistentKeepalive = WG_KEEPALIVE_PERIOD;

  bool hasIpv4 = true;

  // Exclude the server address, except for multihop exit servers.
  if (m_routeMonitor && (config.m_hopType != InterfaceConfig::MultiHopExit)) {
    if (!config.m_serverIpv4AddrIn.isEmpty()) {
      IPAddress serverIpv4(config.m_serverIpv4AddrIn);
      m_routeMonitor->addExclusionRoute(serverIpv4);
      hasIpv4 = m_routeMonitor->getExclusionRouteLuid(serverIpv4) != 0;
    }
    if (!config.m_serverIpv6AddrIn.isEmpty()) {
      m_routeMonitor->addExclusionRoute(IPAddress(config.m_serverIpv6AddrIn));
    }
  }

  // Prefer IPv4, but fall back to IPv6 on IPv6-only networks.
  const bool useIPv4 = !config.m_serverIpv4AddrIn.isEmpty() &&
                       (config.m_serverIpv6AddrIn.isEmpty() || hasIpv4);

  if (useIPv4) {
    wgnt_conf.peer.Endpoint.si_family = AF_INET;
    wgnt_conf.peer.Endpoint.Ipv4.sin_family = AF_INET;
    wgnt_conf.peer.Endpoint.Ipv4.sin_port = htons(config.m_serverPort);
    if (!InetPtonA(AF_INET, qPrintable(config.m_serverIpv4AddrIn),
                   &wgnt_conf.peer.Endpoint.Ipv4.sin_addr)) {
      logger.error() << "Failed to parse m_serverIpv4AddrIn";
      return false;
    }
  } else {
    wgnt_conf.peer.Endpoint.si_family = AF_INET6;
    wgnt_conf.peer.Endpoint.Ipv6.sin6_family = AF_INET6;
    wgnt_conf.peer.Endpoint.Ipv6.sin6_port = htons(config.m_serverPort);
    if (!InetPtonA(AF_INET6, qPrintable(config.m_serverIpv6AddrIn),
                   &wgnt_conf.peer.Endpoint.Ipv6.sin6_addr)) {
      logger.error() << "Failed to parse m_serverIpv6AddrIn";
      return false;
    }
  }

  const auto peerPubKey = QByteArray::fromBase64Encoding(
      config.m_serverPublicKey.toUtf8(), QByteArray::Base64Encoding);
  if (!peerPubKey || (peerPubKey.decoded.length() != WIREGUARD_KEY_LENGTH)) {
    logger.error() << "Failed to parse peer public key";
    return false;
  }
  std::copy(std::begin(*peerPubKey), std::end(*peerPubKey),
            std::begin(wgnt_conf.peer.PublicKey));

  wgnt_conf.peer.Flags =
      WIREGUARD_PEER_HAS_PUBLIC_KEY | WIREGUARD_PEER_HAS_PERSISTENT_KEEPALIVE |
      WIREGUARD_PEER_HAS_ENDPOINT | WIREGUARD_PEER_REPLACE_ALLOWED_IPS;

  logger.debug() << "Configuring peer" << logger.keys(config.m_serverPublicKey)
                 << "via"
                 << (useIPv4 ? config.m_serverIpv4AddrIn
                             : config.m_serverIpv6AddrIn);

  // Everything that has reached the wireguard adapter should be accepted
  wgnt_conf.peer.AllowedIPsCount = 2;
  wgnt_conf.allowedIP[0] = WIREGUARD_ALLOWED_IP{.AddressFamily = AF_INET};
  wgnt_conf.allowedIP[1] = WIREGUARD_ALLOWED_IP{.AddressFamily = AF_INET6};

  if (!m_wireguard_api->SetConfiguration(m_adapter, &wgnt_conf.interface,
                                         sizeof(wgnt_conf))) {
    logger.error() << "Failed setting Wireguard Adapter Config";
    return false;
  }
  return true;
}

QList<WireguardUtils::PeerStatus> WireguardUtilsWindows::getPeerStatus() {
  if (!m_adapter) {
    return {};
  }
  DWORD bufferSize = 2048;
  QByteArray buffer(bufferSize, Qt::Uninitialized);

  // The handshake time is reported with an epoch date of 1601-01-01. We will
  // need to convert that into a UNIX timestamp, which uses 1970-01-01.
  static DWORD64 epochdiff = 0;
  if (!epochdiff) {
    QDate wgEpoch(1601, 1, 1);
    QDate qtEpoch(1970, 1, 1);
    epochdiff = wgEpoch.daysTo(qtEpoch) * (24 * 60 * 60 * 1000);
  }

  bool ok = m_wireguard_api->GetConfiguration(
      m_adapter, (WIREGUARD_INTERFACE*)buffer.data(), &bufferSize);
  if (!ok || (bufferSize < sizeof(WIREGUARD_INTERFACE))) {
    return {};
  }
  buffer.truncate(bufferSize);

  /**
   * The data we get from GetConfiguration is as follows:
   * WIREGUARD_INTERFACE -> has N .peerCounts
   * WIREGUARD_PEER peer1 -> i.e has 1 allowed_IP
   * ALLOWED_IP peer1_allowedIp_1
   * WIREGUARD_PEER peer2
   * ALLOWED_IP peer2_allowedIp_1
   * ALLOWED_IP peer2_allowedIp_2
   * ....
   *
   */
  QList<PeerStatus> peerList;
  auto iFaceConfig = (const WIREGUARD_INTERFACE*)buffer.constData();
  qsizetype offset = sizeof(WIREGUARD_INTERFACE);
  for (DWORD i = 0; i < iFaceConfig->PeersCount; i++) {
    if (offset + sizeof(WIREGUARD_PEER) > buffer.length()) {
      break;
    }

    // Pray this is a peer.
    auto peer = (const WIREGUARD_PEER*)(buffer.constData() + offset);
    if (peer->PersistentKeepalive == WG_KEEPALIVE_PERIOD &&
        (peer->Flags & WIREGUARD_PEER_HAS_PUBLIC_KEY)) {
      // The peer seems to be okay so
      // Fill in Data
      QByteArray key((const char*)peer->PublicKey, 32);
      auto status = PeerStatus{QString(key.toBase64())};

      // The handshake timestamp uses a time interval of 100ns per tick.
      status.m_handshake = (peer->LastHandshake / 10000) - epochdiff;
      status.m_rxBytes = peer->RxBytes;
      status.m_txBytes = peer->TxBytes;
      peerList.append(status);
    }

    // Calculate the next index.
    offset += sizeof(WIREGUARD_PEER);
    offset += sizeof(WIREGUARD_ALLOWED_IP) * peer->AllowedIPsCount;
  }

  return peerList;
}

/**
 * Removes a Peer matching the InterfaceConfig's Public Key
 */
bool WireguardUtilsWindows::deletePeer(const InterfaceConfig& config) {
  const auto currentPeers = getPeerStatus().count();
#pragma pack(push, 1)
  struct WireGuardNTConfig {
    WIREGUARD_INTERFACE interface;
    WIREGUARD_PEER peer;
  };
#pragma pack(pop)

  auto wgnt_conf = WireGuardNTConfig{
      .interface{.PeersCount = 1},
      .peer{
          .Flags = WIREGUARD_PEER_HAS_PUBLIC_KEY | WIREGUARD_PEER_REMOVE,
          .AllowedIPsCount = 0,
      }};
  const auto peerPubKey = QByteArray::fromBase64Encoding(
      config.m_serverPublicKey.toUtf8(), QByteArray::Base64Encoding);
  if (!peerPubKey || (peerPubKey.decoded.length() != WIREGUARD_KEY_LENGTH)) {
    logger.error() << "Failed to parse peer public key";
    return false;
  }
  std::copy(std::begin(*peerPubKey), std::end(*peerPubKey),
            std::begin(wgnt_conf.peer.PublicKey));

  if (!m_wireguard_api->SetConfiguration(m_adapter, &wgnt_conf.interface,
                                         sizeof(wgnt_conf))) {
    logger.error() << "Failed deletePeer";
    return false;
  }
  Q_ASSERT(getPeerStatus().count() < currentPeers);
  // Clear exclustion routes for this peer.
  if (m_routeMonitor && (config.m_hopType != InterfaceConfig::MultiHopExit)) {
    m_routeMonitor->deleteExclusionRoute(IPAddress(config.m_serverIpv4AddrIn));
    m_routeMonitor->deleteExclusionRoute(IPAddress(config.m_serverIpv6AddrIn));
  }
  // Disable the windows firewall for this peer.
  m_firewall->disablePeerTraffic(config.m_serverPublicKey);
  return true;
}

void WireguardUtilsWindows::buildMibForwardRow(const IPAddress& prefix,
                                               void* row) {
  MIB_IPFORWARD_ROW2* entry = (MIB_IPFORWARD_ROW2*)row;
  InitializeIpForwardEntry(entry);

  // Populate the next hop
  if (prefix.protocol() == QAbstractSocket::IPv6Protocol) {
    InetPtonA(AF_INET6, qPrintable(prefix.toHostString()),
              &entry->DestinationPrefix.Prefix.Ipv6.sin6_addr);
    entry->DestinationPrefix.Prefix.Ipv6.sin6_family = AF_INET6;
    entry->DestinationPrefix.PrefixLength = prefix.prefixLength();
  } else {
    InetPtonA(AF_INET, qPrintable(prefix.toHostString()),
              &entry->DestinationPrefix.Prefix.Ipv4.sin_addr);
    entry->DestinationPrefix.Prefix.Ipv4.sin_family = AF_INET;
    entry->DestinationPrefix.PrefixLength = prefix.prefixLength();
  }
  entry->InterfaceLuid.Value = m_luid;
  entry->NextHop.si_family = entry->DestinationPrefix.Prefix.si_family;

  // Set the rest of the flags for a static route.
  entry->ValidLifetime = 0xffffffff;
  entry->PreferredLifetime = 0xffffffff;
  entry->Metric = 0;
  entry->Protocol = MIB_IPPROTO_NETMGMT;
  entry->Loopback = false;
  entry->AutoconfigureAddress = false;
  entry->Publish = false;
  entry->Immortal = false;
  entry->Age = 0;
}

bool WireguardUtilsWindows::updateRoutePrefix(const IPAddress& prefix) {
  if (m_routeMonitor && (prefix.prefixLength() == 0)) {
    // If we are setting up a default route, instruct the route monitor to
    // capture traffic to all non-excluded destinations
    m_routeMonitor->setDetaultRouteCapture(true);
  }

  // Build the route
  MIB_IPFORWARD_ROW2 entry;
  buildMibForwardRow(prefix, &entry);

  // Install the route
  DWORD result = CreateIpForwardEntry2(&entry);
  if ((result == ERROR_NOT_FOUND) &&
      (prefix.protocol() == QAbstractSocket::IPv6Protocol)) {
    return true;
  }
  if (result == ERROR_OBJECT_ALREADY_EXISTS) {
    return true;
  }
  if (result != NO_ERROR) {
    logger.error() << "Failed to create route to"
                   << logger.sensitive(prefix.toString())
                   << "result:" << result;
  }
  return result == NO_ERROR;
}

bool WireguardUtilsWindows::deleteRoutePrefix(const IPAddress& prefix) {
  if (m_routeMonitor && (prefix.prefixLength() == 0)) {
    // Deactivate the route capture feature.
    m_routeMonitor->setDetaultRouteCapture(false);
  }

  // Build the route
  MIB_IPFORWARD_ROW2 entry;
  buildMibForwardRow(prefix, &entry);

  // Install the route
  DWORD result = DeleteIpForwardEntry2(&entry);
  if (result == ERROR_NOT_FOUND) {
    return true;
  }
  if (result != NO_ERROR) {
    logger.error() << "Failed to delete route to"
                   << logger.sensitive(prefix.toString())
                   << "result:" << result;
  }
  return result == NO_ERROR;
}

bool WireguardUtilsWindows::excludeLocalNetworks(
    const QList<IPAddress>& addresses) {
  // If the interface isn't up then something went horribly wrong.
  Q_ASSERT(m_routeMonitor);

  // For each destination - attempt to exclude it from the VPN tunnel.
  bool result = true;
  for (const IPAddress& prefix : addresses) {
    if (!m_routeMonitor->addExclusionRoute(prefix)) {
      result = false;
    }
  }

  // Permit LAN traffic through the firewall.
  if (!m_firewall->enableLanBypass(addresses)) {
    result = false;
  }

  return result;
}
