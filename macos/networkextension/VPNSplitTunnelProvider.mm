/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#import <NetworkExtension/NetworkExtension.h>

#import "utils.h"
#import "wgconfig.h"
#import "wireguardtunnel.h"

#include <atomic>
#include <arpa/inet.h>
#include <libkern/OSAtomic.h>

#include <net/if.h>
#include <net/route.h>
#include <sys/ioctl.h>
#include <sys/socket.h>

@interface VPNSplitTunnelProvider : NETransparentProxyProvider

- (void)startProxyWithOptions:(NSDictionary<NSString *,id> *)options
            completionHandler:(void (^)(NSError *))completionHandler;

- (void)stopProxyWithReason:(NEProviderStopReason)reason
          completionHandler:(void (^)(void))completionHandler;

- (void)connectProxyWithCompletionHandler:(void (^)(NSError *))completionHandler;

- (void)updateProxyConfiguration;

- (BOOL)handleNewFlow:(NEAppProxyFlow *)flow;

- (BOOL)matchExcludedFlow:(NEAppProxyFlow *)flow;

@property (strong) NETransparentProxyNetworkSettings* settings;
@property (strong) WireguardTunnel* wireguard;
@property (strong) WgConfig* config;

@property (strong) NSSet* vpnHardcodeApps;

@property (strong) NSTask* dnsManager;

@end

@implementation VPNSplitTunnelProvider {
  std::atomic_uint64_t m_handledTcpFlows;
  std::atomic_uint64_t m_handledUdpFlows;
  std::atomic_uint64_t m_handledUnknown;

  bool m_kvoSetup;

  os_log_t m_logger;
}

- (id)init{
  self = [super init];
  m_logger = vpn_log_create(self);
  os_log_debug(m_logger, "init proxy class");

  NSString* extensionId = [[NSBundle mainBundle] bundleIdentifier];
  NSMutableArray* parts = [NSMutableArray new];
  [parts setArray:[extensionId componentsSeparatedByString:@"."]];
  [parts replaceObjectAtIndex:parts.count-1
                   withObject:@"socksproxy"];

  self.vpnHardcodeApps = [NSSet setWithObject:[parts componentsJoinedByString:@"."]];

  m_handledTcpFlows = 0;
  m_handledUdpFlows = 0;
  m_handledUnknown = 0;

  return self;
}

+ (nw_endpoint_t)convertEndpoint:(NWEndpoint*)old {
  if (old == nil) {
    return nil;
  } else if ([old isKindOfClass:[NWBonjourServiceEndpoint class]]) {
    NWBonjourServiceEndpoint* service = (NWBonjourServiceEndpoint*)old;
    return nw_endpoint_create_bonjour_service([service.name UTF8String],
                                              [service.type UTF8String],
                                              [service.domain UTF8String]);
  } else if (![old isKindOfClass:[NWHostEndpoint class]]) {
    // Some endpoint type we don't support.
    return nil;
  }
  NWHostEndpoint* host = (NWHostEndpoint*)old;
  
  // If possible, try to convert it into an address endpoint.
  int port = host.port.intValue;
  if ([host.hostname containsString:@":"]) {
    struct sockaddr_in6 sin6;
    memset(&sin6, 0, sizeof(sin6));
    sin6.sin6_family = AF_INET6;
    sin6.sin6_len = sizeof(sin6);
    sin6.sin6_port = htons(port);
    if (inet_pton(AF_INET6, host.hostname.UTF8String, &sin6.sin6_addr.s6_addr)) {
      return nw_endpoint_create_address((struct sockaddr*)&sin6);
    }
  } else {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_len = sizeof(sin);
    sin.sin_port = htons(port);
    sin.sin_addr.s_addr = inet_addr(host.hostname.UTF8String);
    if (sin.sin_addr.s_addr != INADDR_NONE) {
      return nw_endpoint_create_address((struct sockaddr*)&sin);
    }
  }

  return nw_endpoint_create_host(host.hostname.UTF8String, host.port.UTF8String);
}

+ (NENetworkRule*) matchRoute:(NSString*)dest
                    andPrefix:(NSUInteger)prefix {
  NENetworkRule* rule = [NENetworkRule alloc];
  if (@available(macOS 15, *)) {
    // NENetworkRule has a different API starting with macOS 15.
    struct sockaddr_storage addr;
    memset(&addr, 0, sizeof(addr));

    if ([dest containsString:@":"]) {
      struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&addr;
      sin6->sin6_family = AF_INET6;
      sin6->sin6_len = sizeof(struct sockaddr_in6);
      sin6->sin6_port = 0;
      inet_pton(AF_INET6, dest.UTF8String, &sin6->sin6_addr.s6_addr);
    } else {
      struct sockaddr_in *sin = (struct sockaddr_in *)&addr;
      sin->sin_family = AF_INET;
      sin->sin_len = sizeof(struct sockaddr_in);
      sin->sin_port = 0;
      inet_pton(AF_INET, dest.UTF8String, &sin->sin_addr.s_addr);
    }

    nw_endpoint_t dest = nw_endpoint_create_address((struct sockaddr*)&addr);
    return [rule initWithDestinationNetworkEndpoint:dest
                                             prefix:prefix
                                           protocol:NENetworkRuleProtocolAny];
  } else {
    // Deprecated API for macOS < 15.0
    NWHostEndpoint* host = [NWHostEndpoint endpointWithHostname:dest port:@"0"];
    return [rule initWithDestinationNetwork:host
                                     prefix:prefix
                                   protocol:NENetworkRuleProtocolAny];
  }
}

+ (void)dnsManagerPipeHandler:(NSFileHandle*)handle {
  static os_log_t logger = vpn_log_create(@"dnsmanager");
  NSData* data = handle.availableData;

  // Check for EOF.
  if (data.length == 0) {
    handle.readabilityHandler = nil;
    return;
  }

  // Parse the buffer as a sequence of newline-terminated UTF-8 strings.
  NSString* buffer = [[NSString alloc] initWithData:data
                                           encoding:NSUTF8StringEncoding];

  NSCharacterSet* newlines = [NSCharacterSet newlineCharacterSet];
  NSCharacterSet* whitespaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  for (NSString* line in [buffer componentsSeparatedByCharactersInSet:newlines]) {
    NSString* trimmed = [line stringByTrimmingCharactersInSet:whitespaces];
    if (trimmed.length) {
      os_log_info(logger, "dnsmanager: %{public}@", trimmed);
    }
  }
}

- (void)startDnsManager:(NEDNSSettings*)settings {
  // Encode the settings as the arguments to the dnsmanager.
  NSMutableArray* args = [NSMutableArray arrayWithObject:@"dnsmanager"];
  [args addObjectsFromArray:settings.servers];
  if (settings.domainName) {
    [args addObjectsFromArray:@[@"--domain", settings.domainName]];
  }

  // If the DNS manager exists - send it an update message.
  if ((self.dnsManager != nil) && (self.dnsManager.running)) {
    [args replaceObjectAtIndex:0 withObject:@"update"];
    NSString* message = [args componentsJoinedByString:@" "];
    NSMutableData* payload = [NSMutableData data];
    [payload appendData: [message dataUsingEncoding:NSUTF8StringEncoding]];
    [payload appendBytes:"\n" length:1];

    if (![self.dnsManager.standardInput isKindOfClass:[NSPipe class]]) {
      os_log_error(m_logger, "dns manager stdin is not a pipe");
      return;
    }

    NSError* error = nil;
    NSPipe* pipe = (NSPipe*)self.dnsManager.standardInput;
    if (![pipe.fileHandleForWriting writeData:payload error:&error]) {
      os_log_error(m_logger, "dns manager failed to update: %{public}@", error);
    }
    return;
  }

  // Create pipes to handle the stdout and stderr streams.
  NSPipe* stdoutPipe = [NSPipe new];
  stdoutPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle* handle){
    [VPNSplitTunnelProvider dnsManagerPipeHandler:handle];
  };
  NSPipe* stderrPipe = [NSPipe new];
  stderrPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle* handle){
    [VPNSplitTunnelProvider dnsManagerPipeHandler:handle];
  };

  // Setup the new DNS manager task.
  NSTask* task = [NSTask new];
  task.standardInput = [NSPipe new];
  task.standardError = stderrPipe;
  task.standardOutput = stdoutPipe;
  task.executableURL = [[NSBundle mainBundle] executableURL];
  task.arguments = args;

  // Launch the DNS manager to reconfigure the system DNS.
  NSError* err;
  self.dnsManager = task;
  if (![task launchAndReturnError:&err]) {
    os_log_error(m_logger, "dns manager failed to launch: %{public}@", err);
  }
}

- (void)startProxyWithOptions:(NSDictionary<NSString *,id> *)options
            completionHandler:(void (^)(NSError *error))completionHandler {
  os_log_info(m_logger, "starting proxy");

  m_handledTcpFlows = 0;
  m_handledUdpFlows = 0;
  m_handledUnknown = 0;

  // Parse the configuration
  _config = [[WgConfig alloc] initFromDict:options];
  if (!self.config) {
    completionHandler(vpnProviderError(NEProviderStopReasonConfigurationFailed));
    return;
  }

  self.wireguard = [WireguardTunnel new];
  self.settings = [[NETransparentProxyNetworkSettings alloc] initWithTunnelRemoteAddress:self.protocolConfiguration.serverAddress];

  // Configure the proxy to capture all traffic
  NENetworkRule* includeAllRule = nil;
  if (@available(macOS 15, *)) {
    includeAllRule =
        [[NENetworkRule alloc] initWithRemoteNetworkEndpoint:nil
                                                remotePrefix:0
                                        localNetworkEndpoint:nil
                                                 localPrefix:0
                                                    protocol:NENetworkRuleProtocolAny
                                                   direction:NETrafficDirectionOutbound];
  } else {
    includeAllRule =
        [[NENetworkRule alloc] initWithRemoteNetwork:nil
                                        remotePrefix:0
                                        localNetwork:nil
                                         localPrefix:0
                                            protocol:NENetworkRuleProtocolAny
                                           direction:NETrafficDirectionOutbound];
  }
  self.settings.includedNetworkRules = @[includeAllRule];

  auto excludeRules = [[NSMutableArray<NENetworkRule*> new] init];

  // Exclude LAN traffic
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"10.0.0.0" andPrefix:8]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"172.16.0.0" andPrefix:12]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"192.168.0.0" andPrefix:16]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"fc00::" andPrefix:7]];

  // Exclude multicast traffic
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"224.0.0.0" andPrefix:4]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"ff00::" andPrefix:8]];

  // Exclude link-local traffic
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"169.254.0.0" andPrefix:16]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"fe80::" andPrefix:10]];

  // Exclude loopback traffic
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"127.0.0.0" andPrefix:8]];
  [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:@"::1" andPrefix:128]];

  // Exclude connections to the VPN server
  NSString* serverIpv4Addr = [options objectForKey:@"serverIpv4AddrIn"];
  if (serverIpv4Addr) {
    [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:serverIpv4Addr andPrefix:32]];
  }
  NSString* serverIpv6Addr = [options objectForKey:@"serverIpv6AddrIn"];
  if (serverIpv6Addr) {
    [excludeRules addObject:[VPNSplitTunnelProvider matchRoute:serverIpv6Addr andPrefix:128]];
  }

  self.settings.excludedNetworkRules = excludeRules;

  // Capture a weak reference to avoid a retain cycle during activation.
  __weak VPNSplitTunnelProvider* weakSelf = self;
  [self setTunnelNetworkSettings: self.settings
               completionHandler:^(NSError* error){
    if (error != nil) {
      completionHandler(error);
      return;
    }

    __strong VPNSplitTunnelProvider* strongSelf = weakSelf;
    if (!strongSelf) {
      // This is probably impossible, but be sure to invoke the completion handler anyways.
      completionHandler(vpnPosixError(ECANCELED, @"tunnel provider closed during activation"));
      return;
    }
    [strongSelf connectProxyWithCompletionHandler:completionHandler];
  }];
}

- (void)connectProxyWithCompletionHandler:(void (^)(NSError *error))completionHandler {
  os_log_info(m_logger, "connecting proxy");
  [self.wireguard startTunnelWithOptions:self.config
                       completionHandler:^(NSError* error){
    if (error != nil) {
      completionHandler(error);
      return;
    }

    // Configure the routes into the tunnel.
    [self.wireguard setRoutes:self.config.routes];

    // Start the DNS manager, if configured.
    if (self.config.dnsSettings) {
      [self startDnsManager:self.config.dnsSettings];
    }

    // Register a KVO observer to switch servers upon configuration change.
    [self addObserver:self
          forKeyPath:@"protocolConfiguration"
              options:0
              context:nil];

    // Monitor the peer for unrecoverable errors.
    [self.wireguard.peer addObserver:self
                          forKeyPath:@"socketError"
                            options:NSKeyValueObservingOptionNew
                            context:nil];

    // Success
    self->m_kvoSetup = true;
    os_log_info(m_logger, "proxy setup successful");
    completionHandler(nil);
  }];
}

- (void)stopProxyWithReason:(NEProviderStopReason)reason 
          completionHandler:(void (^)(void))completionHandler {
  os_log_info(m_logger, "stopping proxy");

  os_log_debug(m_logger, "handled tcp flows: %lld", std::atomic_load(&m_handledTcpFlows));
  os_log_debug(m_logger, "handled udp flows: %lld", std::atomic_load(&m_handledUdpFlows));
  os_log_debug(m_logger, "handled unknown flows: %lld", std::atomic_load(&m_handledUnknown));

  // Cleanup KVO observers
  if (self->m_kvoSetup) {
    [self removeObserver:self forKeyPath:@"protocolConfiguration"];
    [self.wireguard.peer removeObserver:self forKeyPath:@"socketError"];
    self->m_kvoSetup = FALSE;
  }

  if (self.dnsManager) {
    [self.dnsManager terminate];
    self.dnsManager = nil;
  }

  [self.wireguard stopTunnelWithReason:reason
                     completionHandler:completionHandler];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
  if ([keyPath isEqual:@"protocolConfiguration"]) {
    [self updateProxyConfiguration];
  }
  if ([keyPath isEqual:@"socketError"]) {
    [self cancelProxyWithError:[change objectForKey:@"new"]];
  }
}

- (void)updateProxyConfiguration {
  os_log_info(m_logger, "configuration changed");

  NSSet* prevExcludedApps = [NSSet setWithSet:self.config.excludedApps];

  // Parse and update the configuration
  NETunnelProviderProtocol* proto = (NETunnelProviderProtocol*)self.protocolConfiguration;
  _config = [[WgConfig alloc] initFromDict:proto.providerConfiguration];
  if (!self.config) {
    // We can't make sense of this configuration.
    [self.wireguard stopTunnelWithReason:NEProviderStopReasonConfigurationFailed
                       completionHandler:^(){
      [self cancelProxyWithError:vpnProviderError(NEProviderStopReasonConfigurationFailed)];
    }];
    return;
  }

  // Special case: we cannot gracefully update configuration if the excluded
  // applications change. So lets throw a special error here to let the client
  // know that an explicit restart is necessary.
  if (![self.config.excludedApps isEqualToSet:prevExcludedApps]) {
    [self stopProxyWithReason:NEProviderStopReasonSuperceded completionHandler:^(){
      [self cancelProxyWithError:vpnProviderError(NEProviderStopReasonSuperceded)];
    }];
    return;
  }

  // (Re)start the DNS manager, if configured.
  if (self.config.dnsSettings) {
    [self startDnsManager:self.config.dnsSettings];
  } else if (self.dnsManager) {
    // Otherwise, stop the DNS manager if it was running.
    [self.dnsManager terminate];
    self.dnsManager = nil;
  }

  // Check if the server identitiy changed. Do nothing if no changes.
  if ([self.wireguard.peer.publicKey isEqual:self.config.serverPublicKey]) {
    return;
  }

  // Shutdown the old wireguard peer and start a new one.
  self.reasserting = TRUE;

  // Start the new peer.
  WireguardPeer* wgPeer = [[WireguardPeer alloc] initWithOptions:self.config];
  wgPeer.tunfd = self.wireguard.tunfd;

  [wgPeer startWithOptions:self.config completionHandler:^(NSError*err){
    if (err) {
      [self cancelProxyWithError:err];
      return;
    }

    // Observe the peer for unrecoverable errors.
    [wgPeer addObserver:self
             forKeyPath:@"socketError"
                options:NSKeyValueObservingOptionNew
                context:nil];

    // Terminate the old peer and replace it with the new one.
    [self.wireguard.peer removeObserver:self forKeyPath:@"socketError"];
    [self.wireguard.peer stopWithReason:NEProviderStopReasonSuperceded];
    self.wireguard.peer = wgPeer;

    // Update the MTU and routes.
    [self.wireguard setRoutes:self.config.routes];
    [self.wireguard syncMtu:self.config.serverIpv4Addr];
    self.reasserting = FALSE;
  }];
}

- (BOOL)matchExcludedFlow:(NEAppProxyFlow*)flow {
  // Without metadata - always direct the flow into the VPN.
  if (flow.metaData == nil) {
    return YES;
  }

  // If not signed - always direct the flow into the VPN.
  if (flow.metaData.sourceAppSigningIdentifier == nil) {
#ifdef MZ_DEBUG
    os_log_debug(m_logger, "new flow: unsigned -> %{public}@", flow.remoteHostname);
#endif
    return YES;
  }

  NSString* sourceId = flow.metaData.sourceAppSigningIdentifier;
#ifdef MZ_DEBUG
  os_log_debug(m_logger, "new flow: %{public}@ -> %{public}@", sourceId, flow.remoteHostname);
#endif

  // Check if the app has been hard-coded to bypass the VPN.
  if ([self.vpnHardcodeApps containsObject:sourceId]) {
    return NO;
  }

  for (NSString* appId in self.config.excludedApps) {
    if (sourceId.length < appId.length) {
      continue;
    }
    // The source application can also be a child of the application id.
    // for example: "com.example.foo.bar" would match "com.example.foo"
    if ((sourceId.length > appId.length) &&
        ([sourceId characterAtIndex:appId.length] != '.')) {
      continue;
    }

    NSRange range = NSMakeRange(0, sourceId.length);
    NSComparisonResult result = [sourceId compare:appId options:NSLiteralSearch range:range];
    if (result == NSOrderedSame) {
      return NO;
    }
  }

  // No application matches this signing identifier - direct the flow into the VPN.
  return YES;
}

- (BOOL)handleNewFlow:(NEAppProxyFlow*) flow {
  if (![self matchExcludedFlow:flow]) {
    return NO;
  }

  // Redirect these flows into the VPN.
  flow.networkInterface = self.wireguard.virtualInterface;
  if ([flow isKindOfClass:[NEAppProxyTCPFlow class]]) {
    std::atomic_fetch_add(&m_handledTcpFlows, 1);
  } else if ([flow isKindOfClass:[NEAppProxyUDPFlow class]]) {
    std::atomic_fetch_add(&m_handledUdpFlows, 1);
  } else {
    std::atomic_fetch_add(&m_handledUnknown, 1);
  }
  return NO;
}

- (void)handleAppMessage:(NSData *)messageData
       completionHandler:(void (^)(NSData*)) completionHandler {
  NSError* error;
  NSKeyedUnarchiver* msg =
    [[NSKeyedUnarchiver alloc] initForReadingFromData:messageData
                                                error:&error];
  if (error != nil) {
      os_log_error(m_logger, "app message error: %{public}@", error);
      [VPNSplitTunnelProvider sendAppResponse:error completionHandler:completionHandler];
      return;
  }
  NSString* action = [msg decodeObjectOfClass:NSString.class forKey:@"action"];
  if (!action) {
      os_log_error(m_logger, "app message invalid action");
      NSError* error = vpnProviderError(NEProviderStopReasonConfigurationFailed);
      [VPNSplitTunnelProvider sendAppResponse:error completionHandler:completionHandler];
      return;
  }
  [msg finishDecoding];

  // Wireguard Tunnel messages
  if ([action isEqualToString:@"status"]) {
    [VPNSplitTunnelProvider sendAppResponse:self.wireguard.status
                          completionHandler:completionHandler];
    return;
  }

  [VPNSplitTunnelProvider sendAppResponse:nil completionHandler:completionHandler];
}

+ (void)sendAppResponse:(id) obj
      completionHandler:(void (^)(NSData*)) completionHandler {
  if (!completionHandler) {
    return;
  }

  NSKeyedArchiver* encoder = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  if ([obj isKindOfClass:[NSError class]]) {
    [encoder encodeObject:obj forKey:@"error"];
  } else if ([obj respondsToSelector:@selector(encodeWithCoder:)]) {
    [obj encodeWithCoder: encoder];
  }
  [encoder finishEncoding];
  completionHandler(encoder.encodedData);
}

@end
