/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#import "wireguardpeer.h"

#include <sys/random.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#include "transport/lwo.h"
#include "transport/tcp.h"
#include "transport/udp.h"
#include "transport/wgtransport.h"
#include "utils.h"
#include "wireguardtunnel.h"

extern "C" {
#include "wireguard_ffi.h"
};

@implementation WireguardPeer {
  // The wireguard tunnel provided by boringtun.
  struct wireguard_tunnel*  m_wireguard;

  NSTimer*                  m_timer;
  NSThread*                 m_worker;
  os_log_t                  m_logger;
}

- (id) initWithOptions:(WgConfig*) options {
  self = [super init];
  self->_tunfd = -1;
  self->_publicKey = options.serverPublicKey;
  self->m_logger = vpn_log_create(self);

  // Prepare the wireguard transport
  switch (options.obfuscation) {
    case kObfuscationNone:
      self->_transport = [[UdpTransport alloc] initWithEndpoint:options.serverIpv4Addr];
      break;

    case kObfuscationLWO:
    case kObfuscationLWOv2:
      self->_transport = [[LwoTransport alloc] initWithOptions:options];
      break;

    case kObfuscationTCP:
      self->_transport = [[TcpTransport alloc] initWithEndpoint:options.serverIpv4Addr];
      break;

    default:
      // Unsupported transport.
      return nil;
  }

  // Create the wireguard tunnel.
  uint32_t index;
  getentropy(&index, sizeof(index));
  m_wireguard = new_tunnel(options.privateKey.UTF8String,
                           options.serverPublicKey.UTF8String,
                           nil, // Preshared key
                           300, // Keepalive period
                           index % (1U << 24));
  if (!m_wireguard) {
    return nil;
  }

  // Give the socket its own worker.
  m_worker = [[NSThread alloc] initWithTarget:self
                                     selector:@selector(socketWorker:)
                                       object:nil];
  return self;
}

- (void) dealloc {
  os_log_debug(m_logger, "wireguard peer dealloc");
  if (m_wireguard) {
    tunnel_free(m_wireguard);
  }

#if !__has_feature(objc_arc)
  [super dealloc];
#endif
}

- (void) startWithOptions:(WgConfig*) options
        completionHandler:(void (^)(NSError *error)) completionHandler {
#ifdef MZ_DEBUG
  char *addrstr = nw_endpoint_copy_address_string(options.serverIpv4Addr);
  os_log_debug(m_logger, "wireguard peer: %{public}s port=%d", addrstr,
               nw_endpoint_get_port(options.serverIpv4Addr));
  free(addrstr);
#endif

  WgHandshakeOperation* op =
      [WgHandshakeOperation handshakeWithPeer:self completionHandler:completionHandler];
  [[NSOperationQueue mainQueue] addOperation:op];

  // Start the timer.
  m_timer = [NSTimer timerWithTimeInterval:0.1
                                    target:self
                                  selector:@selector(handleTimer:)
                                  userInfo:nil
                                   repeats:YES];
  [[NSRunLoop mainRunLoop] addTimer:m_timer forMode:NSDefaultRunLoopMode];

  // Start the socket worker
  [m_worker start];
}

- (NSError*) socketRecvLoop {
  NSThread* thread = [NSThread currentThread];
  while (!thread.cancelled) {
    NSMutableData* dgram = [self.transport recv];
    if (!dgram) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) continue;
      if (errno != ESHUTDOWN) {
        os_log_error(m_logger, "socket error: %{darwin.errno}d", errno);
        return vpnPosixError(errno, @"socket receive failed");
      }

      os_log_debug(m_logger, "socket closed");
      if (thread.cancelled) {
        return nil;
      } else {
        return vpnPosixError(errno, @"unexpected socket closure");
      }
    }
    if (dgram.length < WG_MSG_LEN_MIN) {
      // Packet truncated.
      continue;
    }

    const uint8_t* ciphertext = (const uint8_t *)dgram.bytes;
    uint8_t plaintext[dgram.length];
    struct wireguard_result result =
        wireguard_read(m_wireguard, ciphertext, dgram.length, plaintext, dgram.length);
    [self handleWireguard:result withBuffer:plaintext];

    // After processing a handshake response, update the lastHandshake time
    // if it looks and smells like the handshake was successful.
    if (ciphertext[0] == WG_MSG_TYPE_HANDSHAKE_RESP) {
      struct stats wgStats = wireguard_stats(m_wireguard);
      if (wgStats.time_since_last_handshake < 0) {
        os_log_debug(m_logger, "handshake invalidated");
        self.lastHandshake = nil;
      } else if (wgStats.time_since_last_handshake < 5) {
        os_log_debug(m_logger, "handshake established");
        self.lastHandshake = [NSDate now];
      }
    }
  }

  return nil;
}

- (void) socketWorker:(id)unusued {
  os_log_debug(m_logger, "socket worker started");
  if ([self.transport connect] < 0) {
    self.socketError = vpnPosixError(errno, @"socket connect failed");
    return;
  }

  // Once the socket is connected, start an initial handshake.
  [self renegotiate:nil];

  // Run the socket receive loop to handle inbound packets.
  NSError* err = [self socketRecvLoop];
  if (err != nil) {
    self.socketError = err;
  }
}

- (void) stopWithReason:(NEProviderStopReason)reason {
  // Stop the timer - this should be done from the main thread to ensure
  // the run loop source is removed.
  if (m_timer) {       
    auto op = [[NSInvocationOperation alloc] initWithTarget:m_timer
                                                   selector:@selector(invalidate)
                                                     object:nil];
    [[NSOperationQueue mainQueue] addOperation:op];
    m_timer = nil;
  }

  // Terminate the worker thread
  [m_worker cancel];
  [self.transport shutdown];

  self.socketError = vpnProviderError(reason);
}

- (void) renegotiate:(void (^)(NSError *error)) completionHandler {
  os_log_info(m_logger, "wireguard renegotiate");
  uint8_t handshake[WG_MAX_HANDSHAKE_SIZE];

  if (completionHandler != nil) {
    WgHandshakeOperation* op =
        [WgHandshakeOperation handshakeWithPeer:self completionHandler:completionHandler];
    [[NSOperationQueue mainQueue] addOperation:op];
  }

  struct wireguard_result result;
  result = wireguard_force_handshake(m_wireguard, handshake, WG_MAX_HANDSHAKE_SIZE);
  [self handleWireguard:result withBuffer:handshake];
}

- (void) writePacket:(int)protocol
            withData:(NSData*)data {
  uint8_t ciphertext[data.length + WG_PACKET_OVERHEAD];
  const uint8_t* plaintext = (const uint8_t*)data.bytes;
  struct wireguard_result result;
  result = wireguard_write(m_wireguard, plaintext, data.length,
                           ciphertext, sizeof(ciphertext));
  [self handleWireguard:result withBuffer:ciphertext];
}

- (void) handleTimer:(NSTimer*)timer {
  uint8_t handshake[WG_MAX_HANDSHAKE_SIZE];
  struct wireguard_result result;
  result = wireguard_tick(m_wireguard, handshake, WG_MAX_HANDSHAKE_SIZE);
  [self handleWireguard:result withBuffer:handshake];
}

- (void) handleWireguard:(struct wireguard_result)result
              withBuffer:(const uint8_t*)data {
  uint32_t header = htonl(AF_INET);
  ssize_t err;
  switch (result.op) {
    case WIREGUARD_DONE:
      break;

    case WRITE_TO_NETWORK:
      [self.transport send:[NSData dataWithBytes:data length:result.size]];
      break;

    case WIREGUARD_ERROR:
      os_log_error(m_logger, "peer error: %zu", result.size);
      break;

    case WRITE_TO_TUNNEL_IPV6:
      header = htonl(AF_INET6);
      [[fallthrough]];
    case WRITE_TO_TUNNEL_IPV4:
      struct iovec iov[2] = {
        {.iov_base = &header, .iov_len = sizeof(header)},
        {.iov_base = (void *)data, .iov_len = result.size},
      };
      const struct msghdr msg = {
        .msg_iov = iov,
        .msg_iovlen = 2,
      };
      ssize_t err = sendmsg(self->_tunfd, &msg, MSG_DONTWAIT);
      break;
  }
}

- (WgStatus*)getStatus {
  WgStatus* result = [WgStatus new];

  // Fetch the rest of the stats directly from boringtun.
  struct stats wgStats = wireguard_stats(m_wireguard);
  if (wgStats.time_since_last_handshake >= 0) {
    result.lastHandshake = self.lastHandshake;
  }
  result.txBytes = wgStats.tx_bytes;
  result.rxBytes = wgStats.rx_bytes;
  result.estimatedLoss = wgStats.estimated_loss;
  result.estimatedRtt = wgStats.estimated_rtt;
  return result;
}

@end

@implementation WgHandshakeOperation {
  WireguardPeer*  peer;
  NSDate*         handshake;
  NSError*        error;
  NSTimer*        timeout;
  void            (^m_handler)(NSError *error);
}

- (id)initWithPeer:(WireguardPeer*)wgPeer
 completionHandler:(void (^)(NSError* error))completionHandler {
  self = [super init];
  self->m_handler = completionHandler;
  self->peer = wgPeer;
  self->timeout = [NSTimer timerWithTimeInterval:WG_MAX_HANDSHAKE_TIMEOUT
                                          target:self
                                        selector:@selector(handshakeTimeout:)
                                        userInfo:nil
                                         repeats:NO];
  [[NSRunLoop mainRunLoop] addTimer:self->timeout forMode:NSDefaultRunLoopMode];

  [self->peer addObserver:self
               forKeyPath:@"lastHandshake"
                  options:NSKeyValueObservingOptionNew
                  context:nil];

  [self->peer addObserver:self
               forKeyPath:@"socketError"
                  options:NSKeyValueObservingOptionNew
                  context:nil];

  return self;
}

- (void) dealloc {
  [self->peer removeObserver:self forKeyPath:@"lastHandshake"];
  [self->peer removeObserver:self forKeyPath:@"socketError"];
#if !__has_feature(objc_arc)
  [super dealloc];
#endif
}

+ (id)handshakeWithPeer:(WireguardPeer*)peer
      completionHandler:(void (^)(NSError* error))completionHandler {
  WgHandshakeOperation* op = [WgHandshakeOperation alloc];
  return [op initWithPeer:peer completionHandler:completionHandler];
}

- (void)observeValueForKeyPath:(NSString*) keyPath
                      ofObject:(id) object
                        change:(NSDictionary<NSString*,id>*) change
                       context:(void*) context {
  if ([keyPath compare:@"lastHandshake"] == NSOrderedSame) {
    [self willChangeValueForKey:@"isReady"];
    self->handshake = [change valueForKey:@"new"];
    [self didChangeValueForKey:@"isReady"];
  } else if ([keyPath compare:@"socketError"] == NSOrderedSame) {
    [self handshakeError:[change valueForKey:@"new"]];
  }
}

- (void) handshakeError:(NSError*)err {
  [self willChangeValueForKey:@"isReady"];
  self->error = err;
  [self didChangeValueForKey:@"isReady"];
}

- (void)handshakeTimeout:(NSTimer *)timer {
  [self handshakeError:vpnPosixError(ETIMEDOUT, @"handshake timeout")];
}

- (BOOL) isReady {
  return [super isReady] && ((self->handshake != nil) || (self->error != nil));
}

- (void) main {
  if (self->handshake) {
    self->m_handler(nil);
  } else {
    self->m_handler(self->error);
  }
  [self->timeout invalidate];
}

@end
