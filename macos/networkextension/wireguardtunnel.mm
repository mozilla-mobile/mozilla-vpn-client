/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#import "wireguardtunnel.h"

#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <NetworkExtension/NetworkExtension.h>

#include <errno.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <net/if_utun.h>
#include <net/route.h>
#include <netinet/in.h>
#include <netinet/ip_var.h>
#include <netinet/ip6.h>
#include <netinet/in_var.h>
#include <netinet/udp.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/sys_domain.h>
#include <sys/sysctl.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#import "utils.h"

extern "C" {
#include "wireguard_ffi.h"
};

// Private method in the network framework
extern "C" nw_interface_t nw_interface_create_with_index_and_name(int ifindex, const char *ifname);

@implementation WireguardTunnel {
  int                  m_tunfd;
  dispatch_semaphore_t m_semaphore; 
  NSThread *           m_worker;
  os_log_t             m_logger;

  // Routes managed by this tunnel.
  NSMutableSet<RoutePrefix*>* m_routes;
  int                         m_rtseq;
  int                         m_rtsock;

  // Not used for anything, we just hold them for status generation.
  nw_endpoint_t        m_ipv4gateway;
  nw_endpoint_t        m_ipv6gateway;
}

constexpr const int64_t WG_WORKQUEUE_TIMEOUT = 5LL * 1000000000LL;

static void wgLog(const char* msg) {
  static os_log_t logger = vpn_log_create(@"wireguard");
  static auto pattern = @"\\A\\d{4}-\\d{2}-\\d{2}\\S*\\s";
  static auto regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                options:0
                                                                  error:nil];

  // Omit the timestamp, if present.
  size_t length = strlen(msg);
  auto text = [[NSMutableString alloc] initWithBytes:msg
                                             length:length
                                           encoding:NSUTF8StringEncoding];
  auto match = [regex firstMatchInString:text
                                 options:NSMatchingAnchored
                                   range:NSMakeRange(0, text.length)];
  if (match.range.location != NSNotFound) {
    [text deleteCharactersInRange:match.range];
  }
  
  os_log_debug(logger, "%{public}@", text);
}

- (id)init {
  self = [super init];
  set_logging_function(wgLog);

  m_logger = vpn_log_create(self);
  m_tunfd = -1;
  m_rtseq = 0;
  m_rtsock = socket(PF_ROUTE, SOCK_RAW, 0);
  if (m_rtsock < 0) {
    return nil;
  }
  m_tunfd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
  if (m_tunfd < 0) {
    close(m_rtsock);
    return nil;
  }
  m_routes = [NSMutableSet new];

  // Connect to the utun control kernel service.
  struct ctl_info info = {.ctl_name = UTUN_CONTROL_NAME};
  int err = ioctl(m_tunfd, CTLIOCGINFO, &info);
  if (err < 0) {
    close(m_tunfd);
    close(m_rtsock);
    return nil;
  }
  struct sockaddr_ctl addr = {};
  addr.sc_len = sizeof(addr);
  addr.sc_family = AF_SYSTEM;
  addr.ss_sysaddr = AF_SYS_CONTROL;
  addr.sc_id = info.ctl_id;
  addr.sc_unit = 0;
  err = connect(m_tunfd, (struct sockaddr*)&addr, sizeof(addr));
  if (err < 0) {
    close(m_tunfd);
    close(m_rtsock);
    return nil;
  }

  // Allow packets to queue up in the kernel when under load.
  uint32_t utun_max_backlog = 64;
  setsockopt(m_tunfd, SYSPROTO_CONTROL, UTUN_OPT_MAX_PENDING_PACKETS,
             &utun_max_backlog, sizeof(utun_max_backlog));

  // Get the tunnel device's name.
  struct ifreq ifr;
  socklen_t ifnamesize = sizeof(ifr.ifr_name);
  err = getsockopt(m_tunfd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, ifr.ifr_name,
                   &ifnamesize);
  if (err < 0) {
    close(m_tunfd);
    close(m_rtsock);
    return nil;
  }
  int ifindex = if_nametoindex(ifr.ifr_name);
  self.virtualInterface = nw_interface_create_with_index_and_name(ifindex, ifr.ifr_name);

  // Set a base MTU, it will get updated later.
  ifr.ifr_mtu = IPV6_MMTU;
  if (ioctl(m_tunfd, SIOCSIFMTU, &ifr) == 0) {
    _mtu = IPV6_MMTU;
  } else if (ioctl(m_tunfd, SIOCGIFMTU, &ifr) == 0) {
    _mtu = ifr.ifr_mtu;
  } else {
    _mtu = IPV6_MMTU;
  }

  // Start outbound encryption workers.
  m_semaphore = dispatch_semaphore_create(0);
  m_worker = [[NSThread alloc] initWithTarget:self
                                     selector:@selector(tunnelWorker:)
                                       object:nil];
  [m_worker start];

  return self;
}

- (void) startTunnelWithOptions:(WgConfig *)options 
              completionHandler:(void (^)(NSError *error)) completionHandler {
  m_ipv4gateway = options.serverIpv4Gateway;
  m_ipv6gateway = options.serverIpv6Gateway;

  // Assign addresses
  if (NSError *err = [self setTunnelAddress:options.deviceIpv4Addr]) {
    completionHandler(err);
    return;
  }
  if (NSError *err = [self setTunnelAddress:options.deviceIpv6Addr]) {
    completionHandler(err);
    return;
  }

  // Configure the peer
  self.peer = [[WireguardPeer alloc] initWithOptions:options];
  self.peer.tunfd = m_tunfd;
  [self.peer startWithOptions:options completionHandler:^(NSError* error){
    os_log_info(m_logger, "handshake completed");
    if (error) {
      completionHandler(error);
      return;
    }

    // Set the MTU according to the Wireguard peer.
    [self syncMtu:options.serverIpv4Addr];

    // Bring the device up, if not already done.
    struct ifreq ifr;
    socklen_t ifnamesize = sizeof(ifr.ifr_name);
    int result = getsockopt(m_tunfd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME,
                            ifr.ifr_name, &ifnamesize);
    if (result < 0) {
      completionHandler(vpnPosixError(errno, @"failed to get interface name"));
      return;
    }
    result = ioctl(m_tunfd, SIOCGIFFLAGS, &ifr);
    if (result) {
      completionHandler(vpnPosixError(errno, @"failed to get interface flags"));
      return;
    }
    ifr.ifr_flags |= (IFF_UP | IFF_RUNNING);
    result = ioctl(m_tunfd, SIOCSIFFLAGS, &ifr);
    if (result != 0) {
      completionHandler(vpnPosixError(errno, @"failed to set device up"));
      return;
    }

    completionHandler(nil);
  }];
}

- (void) stopTunnelWithReason:(NEProviderStopReason)reason 
            completionHandler:(void (^)()) completionHandler {
  if (!self.peer) {
    [self shutdownTunnel];
    completionHandler();
  }

  [self.peer stopWithReason:reason];
  [self shutdownTunnel];
  completionHandler();
}

- (NSError*)setTunnelAddress:(nw_endpoint_t)endpoint {
  if (nw_endpoint_get_type(endpoint) != nw_endpoint_type_address) {
    return vpnPosixError(EINVAL, @"failed to set tunnel address");
  }
  const struct sockaddr *sa = nw_endpoint_get_address(endpoint);

  NSError *err = nil;
  int sock = socket(sa->sa_family, SOCK_DGRAM, IPPROTO_IP);
  if (sock < 0) {
    return vpnPosixError(errno, @"failed to set tunnel address");
  }

  if (sa->sa_family == AF_INET) {
    struct ifaliasreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifra_name, nw_interface_get_name(self.virtualInterface), IFNAMSIZ);
    memcpy(&ifr.ifra_addr, sa, sa->sa_len);
    
    // Set the netmask to 255.255.255.255
    struct sockaddr_in *mask = (struct sockaddr_in*)&ifr.ifra_mask;
    memset(mask, 0, sizeof(struct sockaddr_in));
    mask->sin_family = AF_INET;
    mask->sin_len = sizeof(struct sockaddr_in);
    mask->sin_addr.s_addr = 0xffffffff;

    // Do we really need to set a broadcast address?
    struct sockaddr_in *bcast = (struct sockaddr_in*)&ifr.ifra_broadaddr;
    memset(bcast, 0, sizeof(struct sockaddr_in));
    bcast->sin_family = AF_INET;
    bcast->sin_len = sizeof(struct sockaddr_in);
    bcast->sin_addr.s_addr = 0xffffffff;

    if (ioctl(sock, SIOCAIFADDR, &ifr) < 0) {
      err = vpnPosixError(errno, @"failed to set tunnel address");
    } else {
      self.ipv4address = endpoint;
    }
  } else if (sa->sa_family == AF_INET6) {
    struct in6_aliasreq ifr6;
    memset(&ifr6, 0, sizeof(ifr6));
    strncpy(ifr6.ifra_name, nw_interface_get_name(self.virtualInterface), IFNAMSIZ);
    memcpy(&ifr6.ifra_addr, sa, sa->sa_len);
    ifr6.ifra_lifetime.ia6t_vltime = 0xffffffff;
    ifr6.ifra_lifetime.ia6t_pltime = 0xffffffff;

    // Set the prefix length to 128
    struct sockaddr_in6 *mask = (struct sockaddr_in6*)&ifr6.ifra_prefixmask;
    mask->sin6_family = AF_INET6;
    mask->sin6_len = sizeof(struct sockaddr_in6);
    memset(&mask->sin6_addr, 0xff, sizeof(struct in6_addr));

    if (ioctl(sock, SIOCAIFADDR_IN6, &ifr6) < 0) {
      err = vpnPosixError(errno, @"failed to set tunnel address");
    } else {
      self.ipv6address = endpoint;
    }
  } else {
    // We don't recognize this address type.
    err = vpnPosixError(EAFNOSUPPORT, @"failed to set tunnel address");
  }
  close(sock);
  return err;
}

- (void) tunnelWorker:(id)arg {
  size_t mtu = self.mtu;
  uint8_t plaintext[mtu + WG_PACKET_ALIGN];
  uint32_t header;

  NSThread* thread = [NSThread currentThread];
  while (!thread.cancelled) {
    NSMutableData* buffer = [NSMutableData dataWithLength:mtu + WG_PACKET_ALIGN];

    struct iovec iov[2];
    iov[0].iov_base = &header;
    iov[0].iov_len = sizeof(header);
    iov[1].iov_base = buffer.mutableBytes;
    iov[1].iov_len = mtu;

    int rx = readv(m_tunfd, iov, 2);
    if (rx == 0) {
      // Socket has closed.
      os_log_info(m_logger, "utun closed");
      break;
    }
    if (rx < 0) {
      // Socket error occurred.
      if (errno == EINTR) continue;
      os_log_error(m_logger, "utun error: %{darwin.errno}d", errno);
      break;
    }
    if ((rx < sizeof(header)) || (rx > (mtu - sizeof(header)))) {
      continue;
    }
    buffer.length = rx - sizeof(header);

    // I think there is a small bug in boringtun to do with message padding.
    // The wireguard protocol states that the encapsulated packet must first
    // be padded out to a multiple of 16 bytes in length, but boringtun does
    // no such padding during encryption. So let's do it manually ourself.
    int tail = buffer.length % WG_PACKET_ALIGN;
    if (tail) {
      buffer.length += WG_PACKET_ALIGN - tail;
    }

    // If there is no peer to handle this packet, then drop it.
    if (!self.peer) {
      continue;
    }

    [self.peer writePacket:htonl(header)
                  withData:buffer];
  }

  dispatch_semaphore_signal(m_semaphore);
}

- (void)shutdownTunnel {
  // Drop all routes into the tunnel
  [self flushRoutes];

  // Shutdown the tunnel worker.
  if (m_worker) {
    shutdown(m_tunfd, SHUT_RDWR);
    [m_worker cancel];
    m_worker = nil;

    dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, WG_WORKQUEUE_TIMEOUT);
    dispatch_semaphore_wait(m_semaphore, delay);
  }

  // Close the interface
  self.virtualInterface = nil;
  if (m_tunfd >= 0) {
    close(m_tunfd);
    m_tunfd = -1;
  }

  if (m_rtsock >= 0) {
    close(m_rtsock);
    m_rtsock = -1;
  }

}

- (void)cancelTunnelWithError:(NSError*)error {
  if (self.peer) {
    [self.peer cancelWithError:error];
    self.peer = nil;
  }

  [self shutdownTunnel];
}

- (int)getTunfd {
  return m_tunfd;
}

- (WgStatus*)getStatus {
  if (!self.peer) {
    return [WgStatus new];
  }
  WgStatus* result = self.peer.status;

  // Get the interface addresses.
  if (self.ipv4address) {
    char* addrstr = nw_endpoint_copy_address_string(self.ipv4address);
    result.ipv4address = [[NSString alloc] initWithBytesNoCopy:addrstr
                                                        length:strlen(addrstr)
                                                      encoding:NSASCIIStringEncoding
                                                  freeWhenDone:YES];
  }
  if (self.ipv6address) {
    char* addrstr = nw_endpoint_copy_address_string(self.ipv6address);
    result.ipv6address = [[NSString alloc] initWithBytesNoCopy:addrstr
                                                        length:strlen(addrstr)
                                                      encoding:NSASCIIStringEncoding
                                                  freeWhenDone:YES];
  }
  if (m_ipv4gateway) {
    char* addrstr = nw_endpoint_copy_address_string(m_ipv4gateway);
    result.ipv4gateway = [[NSString alloc] initWithBytesNoCopy:addrstr
                                                        length:strlen(addrstr)
                                                      encoding:NSASCIIStringEncoding
                                                  freeWhenDone:YES];
  }
  if (m_ipv6gateway) {
    char* addrstr = nw_endpoint_copy_address_string(m_ipv6gateway);
    result.ipv6gateway = [[NSString alloc] initWithBytesNoCopy:addrstr
                                                        length:strlen(addrstr)
                                                      encoding:NSASCIIStringEncoding
                                                  freeWhenDone:YES];
  }

  return result;
}

- (void)setMtu:(NSUInteger)mtu {
  _mtu = mtu;

  struct ifreq ifr;
  strncpy(ifr.ifr_name, nw_interface_get_name(self.virtualInterface), sizeof(ifr.ifr_name));
  ifr.ifr_mtu = _mtu;
  if (ioctl(m_tunfd, SIOCSIFMTU, &ifr) != 0) {
    os_log_error(m_logger, "mtu update failed: %{darwin.errno}d", errno);
  }
}

- (void)syncMtu:(nw_endpoint_t)dest {
  // Get the MTU and subtract the wireguard overhead.
  const struct sockaddr* sa = nw_endpoint_get_address(dest);
  NSUInteger wgMtu = [self rtmFetchMtu:sa] - WG_PACKET_OVERHEAD;
  wgMtu -= [self.peer.transport overhead];

  if (wgMtu >= IPV6_MMTU) {
    self.mtu = wgMtu;
  } else {
    self.mtu = IPV6_MMTU;
  }
}

static void rtmAppendAddr(struct rt_msghdr* rtm, size_t maxlen, int rtaddr, const void* sa) {
  size_t sa_len = ((const struct sockaddr*)sa)->sa_len;
  if ((rtm->rtm_addrs & rtaddr) != 0) {
    return;
  }
  if ((rtm->rtm_msglen + sa_len) > maxlen) {
    return;
  }

  memcpy((char*)rtm + rtm->rtm_msglen, sa, sa_len);
  rtm->rtm_addrs |= rtaddr;
  rtm->rtm_msglen += sa_len;
  if (rtm->rtm_msglen % sizeof(uint32_t)) {
    rtm->rtm_msglen += sizeof(uint32_t) - (rtm->rtm_msglen % sizeof(uint32_t));
  }
}

- (void)rtmSendRoute:(int)action
       toDestination:(const struct sockaddr*)dest
          withPrefix:(NSUInteger)plen
            andFlags:(int)flags {
  constexpr size_t rtm_max_size = sizeof(struct rt_msghdr) +
                                  sizeof(struct sockaddr_in6) * 2 +
                                  sizeof(struct sockaddr_dl);
  char buf[rtm_max_size] = {0};
  struct rt_msghdr* rtm = (struct rt_msghdr*)buf;

  rtm->rtm_msglen = sizeof(struct rt_msghdr);
  rtm->rtm_version = RTM_VERSION;
  rtm->rtm_type = action;
  rtm->rtm_index = nw_interface_get_index(self.virtualInterface);
  rtm->rtm_flags = flags | RTF_STATIC | RTF_UP;
  rtm->rtm_addrs = 0;
  rtm->rtm_pid = 0;
  rtm->rtm_seq = m_rtseq++;
  rtm->rtm_errno = 0;
  rtm->rtm_inits = 0;
  memset(&rtm->rtm_rmx, 0, sizeof(rtm->rtm_rmx));

  // Append RTA_DST
  rtmAppendAddr(rtm, rtm_max_size, RTA_DST, dest);

  // Append RTA_GATEWAY
  if ((action != RTM_DELETE) || (flags & RTF_IFSCOPE)) {
    const char* ifname = nw_interface_get_name(self.virtualInterface);
    struct sockaddr_dl datalink;
    memset(&datalink, 0, sizeof(datalink));
    datalink.sdl_family = AF_LINK;
    datalink.sdl_len = offsetof(struct sockaddr_dl, sdl_data) + strlen(ifname);
    datalink.sdl_index = nw_interface_get_index(self.virtualInterface);
    datalink.sdl_type = IFT_OTHER;
    datalink.sdl_nlen = strlen(ifname);
    datalink.sdl_alen = 0;
    datalink.sdl_slen = 0;
    memcpy(datalink.sdl_data, ifname, datalink.sdl_nlen);
    rtmAppendAddr(rtm, rtm_max_size, RTA_GATEWAY, (struct sockaddr*)&datalink);
  }

  // Append RTM_NETMASK
  if (dest->sa_family == AF_INET6) {
    struct sockaddr_in6 mask;
    memset(&mask, 0, sizeof(mask));
    mask.sin6_family = AF_INET6;
    mask.sin6_len = sizeof(mask);
    if (plen < 128) {
      memset(&mask.sin6_addr.s6_addr, 0xff, plen / 8);
      mask.sin6_addr.s6_addr[plen / 8] = ~(0xff >> (plen % 8));
      rtmAppendAddr(rtm, rtm_max_size, RTA_NETMASK, &mask);
    } else {
      rtm->rtm_flags |= RTF_HOST;
    }
  } else if (dest->sa_family == AF_INET) {
    struct sockaddr_in mask;
    memset(&mask, 0, sizeof(mask));
    mask.sin_family = AF_INET;
    mask.sin_len = sizeof(mask);
    mask.sin_addr.s_addr = 0xffffffff;
    if (plen < 32) {
      mask.sin_addr.s_addr = ~htonl(0xffffffff >> plen);
      rtmAppendAddr(rtm, rtm_max_size, RTA_NETMASK, &mask);
    } else {
      rtm->rtm_flags |= RTF_HOST;
    }
  }

  // Send the routing message into the kernel.
  int len = write(m_rtsock, rtm, rtm->rtm_msglen);
  if (len == rtm->rtm_msglen) {
    return;
  }
  if ((action == RTM_ADD) && (errno == EEXIST)) {
    return;
  }
  if ((action == RTM_DELETE) && (errno == ESRCH)) {
    return;
  }
  os_log_error(m_logger, "Failed to send route to kernel: %{darwin.errno}d", errno);
}

- (NSUInteger)rtmFetchMtu:(const struct sockaddr*)dest {
  int rtsock = socket(PF_ROUTE, SOCK_RAW, 0);
  if (rtsock < 0) {
    return IPV6_MMTU;
  }
  
  constexpr size_t rtm_max_size = sizeof(struct rt_msghdr) +
                                  sizeof(struct sockaddr_in6);
  char buf[rtm_max_size] = {0};
  struct rt_msghdr* rtm = (struct rt_msghdr*)buf;

  rtm->rtm_msglen = sizeof(struct rt_msghdr);
  rtm->rtm_version = RTM_VERSION;
  rtm->rtm_type = RTM_GET;
  rtm->rtm_index = 0;
  rtm->rtm_flags = 0;
  rtm->rtm_addrs = 0;
  rtm->rtm_pid = 0;
  rtm->rtm_seq = m_rtseq++;
  rtm->rtm_errno = 0;
  rtm->rtm_inits = 0;
  memset(&rtm->rtm_rmx, 0, sizeof(rtm->rtm_rmx));
  rtmAppendAddr(rtm, rtm_max_size, RTA_DST, dest);

  // Send the routing message into the kernel.
  if (write(m_rtsock, rtm, rtm->rtm_msglen) != rtm->rtm_msglen) {
    os_log_error(m_logger, "Failed to send RTM_GET to kernel: %{darwin.errno}d", errno);
    close(rtsock);
    return IPV6_MMTU;
  }

  // Read the response from the kernel.
  ssize_t rxlen = recv(rtsock, buf, rtm_max_size, MSG_DONTWAIT);
  if (rxlen < 0) {
    os_log_error(m_logger, "Failed to read route from kernel: %{darwin.errno}d", errno);
    close(rtsock);
    return IPV6_MMTU;
  }
  close(rtsock);

  if ((rxlen < sizeof(struct rt_msghdr)) || (rtm->rtm_msglen < sizeof(struct rt_msghdr))) {
    return IPV6_MMTU;
  }
  if (rtm->rtm_rmx.rmx_mtu < IPV6_MMTU) {
    return IPV6_MMTU;
  }
  return rtm->rtm_rmx.rmx_mtu;
}

- (NSSet<RoutePrefix*>*) getRoutes {
  return [NSSet setWithSet:m_routes];
}

- (void) setRoutes:(id)routes {
  if (![routes conformsToProtocol:@protocol(NSFastEnumeration)]) {
    [self flushRoutes];
    return;
  }

  // Insert new routes into the kernel.
  NSMutableSet<RoutePrefix*>* old = [NSMutableSet setWithSet:m_routes];
  for (RoutePrefix* prefix in routes) {
    if ([old containsObject:prefix]) {
      [old removeObject:prefix];
    } else {
      [self insertRoute:prefix];
    }
  }

  // Remove unused routes from the kernel.
  for (RoutePrefix* prefix in old) {
    [self removeRoute:prefix];
  }
}

- (void) insertRoute:(RoutePrefix*)prefix {
  // Note that the default route should set RTF_IFSCOPE so that we
  // leave the real default route untouched.
  [self rtmSendRoute:RTM_ADD
       toDestination:prefix.destination
          withPrefix:prefix.prefixLength
            andFlags:(prefix.prefixLength == 0) ? RTF_IFSCOPE : 0];
  
  [m_routes addObject:[prefix copy]];
}

- (void) removeRoute:(RoutePrefix*)prefix {
  [self rtmSendRoute:RTM_DELETE
       toDestination:prefix.destination
          withPrefix:prefix.prefixLength
            andFlags:(prefix.prefixLength == 0) ? RTF_IFSCOPE : 0];

  [m_routes removeObject:prefix];
}

- (void) flushRoutes {
  for (RoutePrefix* prefix in m_routes) {
    [self rtmSendRoute:RTM_DELETE
        toDestination:prefix.destination
            withPrefix:prefix.prefixLength
              andFlags:(prefix.prefixLength == 0) ? RTF_IFSCOPE : 0];
  }
  [m_routes removeAllObjects];
}

@end
