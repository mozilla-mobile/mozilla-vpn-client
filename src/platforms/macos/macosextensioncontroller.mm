/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "macosextensioncontroller.h"

#import <Foundation/Foundation.h>
#import <NetworkExtension/NetworkExtension.h>
#import <ServiceManagement/ServiceManagement.h>
#import <SystemExtensions/SystemExtensions.h>

#include <QMetaMethod>
#include <QPointer>
#include <QtEndian>

#include "logger.h"
#include "macoscontroller.h"
#include "macosutils.h"
#include "wgconfig.h"
#include "wgstatus.h"

#if __has_feature(objc_arc)
#error "This file requires compilation under manual reference counting."
#endif

// An extension loader - used to forward Obj-C messages back to Qt.
@interface MacOSExtensionDelegate : NSObject <OSSystemExtensionRequestDelegate, OSSystemExtensionsWorkspaceObserver>
@property (readonly, getter=getBundleVersion) NSString* bundleVersion;
@property (readonly, getter=getQueue) dispatch_queue_t queue;

- (id)initWithObject:(MacOSExtensionController*)controller;
- (void)notifyEnabledChanged:(NSNotification*)notify;
- (void)notifyStatusChanged:(NSNotification*)notify;

- (BOOL)checkStatus:(NETunnelProviderSession*)session
        returnError:(NSError**)err;
@end

namespace {
Logger logger("MacOSExtensionController");
}  // namespace

MacOSExtensionController::MacOSExtensionController() : ControllerImpl()  {
  // Create the system extension loader delegate.
  m_delegate = [[MacOSExtensionDelegate alloc] initWithObject:this];

  // For macOS 15.1 and beyond - observe system extension status changes.
  if (@available(macOS 15.1, *)) {
    NSError* err = nil;
    OSSystemExtensionsWorkspace* workspace = [OSSystemExtensionsWorkspace sharedWorkspace];
    if (![workspace addObserver:m_delegate error:&err]) {
      logger.warning() << "sysex observer error:" << err;
    }
  }
}

MacOSExtensionController::~MacOSExtensionController() {
  // Release the manager and sessions
  if (m_session) {
    [m_session release];
    m_session = nil;
  }
  if (m_manager) {
    [m_manager release];
    m_manager = nil;
  }

  // Remove the delegate observers.
  if (@available(macOS 15.1, *)) {
    OSSystemExtensionsWorkspace* workspace = [OSSystemExtensionsWorkspace sharedWorkspace];
    [workspace removeObserver:m_delegate];
  }
  NSNotificationCenter* notify = [NSNotificationCenter defaultCenter];
  [notify removeObserver:m_delegate];

  // Garbage collect the delegate.
  [m_delegate release];
}

void MacOSExtensionController::initialize(const Device* device, const Keys* keys) {
  // Fetch the currently installed system extensions.
  OSSystemExtensionRequest* req =
      [OSSystemExtensionRequest propertiesRequestForExtension: extIdentifier()
                                                        queue: m_delegate.queue];

  // Start the request
  logger.debug() << "property request started:" << req.identifier;
  req.delegate = m_delegate;
  [[OSSystemExtensionManager sharedManager] submitRequest: req];

  // Attempt to register the socks proxy tool.
  NSError* err = nil;
  NSString* proxyPlistName = MacOSUtils::appId(".socksproxy.plist").toNSString();
  SMAppService* proxy = [SMAppService agentServiceWithPlistName:proxyPlistName];
  if (![proxy registerAndReturnError:&err]) {
    logger.debug() << "socks proxy agent registration failed:" << err;
  } else {
    logger.debug() << "socks proxy agent registration successful";
  }

  // Remove the old XPC daemon upon upgrade to network extension.
  MacOSController::removeService();
}

NSString* MacOSExtensionController::extIdentifier() {
  return MacOSUtils::appId(".network-extension").toNSString();
}

void MacOSExtensionController::extLoaderSuccess(int result) {
  logger.info() << "activation request complete:" << result;

  // Start by loading all the proxy managers.
  [NETransparentProxyManager loadAllFromPreferencesWithCompletionHandler:^(NSArray<NETransparentProxyManager *>* managers, NSError* err){
    if (err != nil) {
      logger.debug() << "activation setup failed:" << err;
      emit initialized(false, false, QDateTime());
      return;
    }

    // Check if an existing manager can be used.
    NSString* extId = MacOSExtensionController::extIdentifier();
    for (NETransparentProxyManager* mgr in managers) {
      if (![mgr.protocolConfiguration isKindOfClass:[NETunnelProviderProtocol class]]) {
        continue;
      }
      NETunnelProviderProtocol* proto =
          static_cast<NETunnelProviderProtocol*>(mgr.protocolConfiguration);
      if ([proto.providerBundleIdentifier isEqualToString:extId]) {
        logger.info() << "proxy manager found for:" << proto.providerBundleIdentifier;
        m_manager = [mgr retain];
        break;
      }
    }

    // Otherwise - create a new manager.
    if (m_manager == nil) {
      m_manager = [NETransparentProxyManager new];
      m_manager.localizedDescription = @"Mozilla VPN Network Extension";
      logger.info() << "proxy manager created for:" << extId;
    }

    // Update the tunnel configuration.
    auto protocol = [NETunnelProviderProtocol new];
    [protocol autorelease];
    protocol.providerBundleIdentifier = extId;
    protocol.serverAddress = @"127.0.0.1";
    m_manager.protocolConfiguration = protocol;
    m_manager.enabled = true;

    // Register the delegate to receive updates when the extension state is changed.
    NSNotificationCenter* notify = [NSNotificationCenter defaultCenter];
    [notify addObserver:m_delegate
               selector:@selector(notifyEnabledChanged:)
                   name:NEVPNConfigurationChangeNotification
                 object:m_manager];

    [notify addObserver:m_delegate
               selector:@selector(notifyStatusChanged:)
                   name:NEVPNStatusDidChangeNotification
                 object:m_manager.connection];

    // Sync the manager to preferences
    [m_manager saveToPreferencesWithCompletionHandler:^(NSError* saveErr){
      if (saveErr != nil) {
        // We still consider the extension loaded - and thus the permission
        // request state can be passed. However, setup is not yet fully
        // complete and we will have to retry on the next activation.
        logger.debug() << "proxy prefs setup failed:"
                       << saveErr.localizedDescription;
        emit initialized(true, false, QDateTime());
        return;
      }

      // Re-load the connecion manager from prefernces to complete the sync.
      [m_manager loadFromPreferencesWithCompletionHandler:^(NSError* loadErr){
        if (loadErr != nil) {
          logger.debug() << "proxy prefs load failed:"
                         << loadErr.localizedDescription;
        }

        if (m_manager.connection.status == NEVPNStatusConnected) {
          emit initialized(true, true, QDateTime::fromNSDate(m_manager.connection.connectedDate));
        } else {
          emit initialized(true, false, QDateTime());
        }
      }];
    }];
  }];
}

void MacOSExtensionController::extLoaderFailure(const QString& reason) {
  logger.warning() << "activation request failed:" << reason;
}

void MacOSExtensionController::extNeedsApproval() {
  logger.warning() << "activation request needs user approval";
  emit permissionRequired();
}

void MacOSExtensionController::extEnabledChange(bool enabled) {
  logger.warning() << "activation enable changed:" << enabled;
}

void MacOSExtensionController::extStatusChange(int status) {
  logger.warning() << "connection status changed:" << status;
  if (status == NEVPNStatusConnected) {
    emit connected(m_serverPublicKey);
  }
  if (status == NEVPNStatusDisconnected) {
    // Log the disconnection error, if any.
    if (!m_session) {
      emit disconnected();
      return;
    }
    [m_session fetchLastDisconnectErrorWithCompletionHandler:^(NSError *err){
      auto guard = qScopeGuard([this](){ emit disconnected(); });
      if (!err) {
        return;
      }
      logger.warning() << "tunnel disconnected:" << err;

      // Special handling for errors originating in the network extension.
      if (![err.domain isEqualToString:extIdentifier()]) {
        return;
      }

      // Special case: If the tunnel closed due to a superseded configuration
      // change, then restart it with the updated configuration.
      if (err.code == NEProviderStopReasonSuperceded) {
        logger.info() << "connection restarting";
        NETunnelProviderProtocol* proto = 
            static_cast<NETunnelProviderProtocol*>(m_manager.protocolConfiguration);
        NSError* startError = nil;
        [m_session startTunnelWithOptions:proto.providerConfiguration
                           andReturnError:&startError];
        if (startError) {
          logger.info() << "connection restart failed:" << startError;
        } else {
          logger.info() << "connection restart succeeded";
          guard.dismiss();
        }
      }
    }];
  }
}

nw_endpoint_t MacOSExtensionController::encodeAddress(const QString& addr) {
  QHostAddress hostaddr;
  if (addr.contains('/')) {
    hostaddr.setAddress(addr.section('/', 0, 0));
  } else {
    hostaddr.setAddress(addr);
  }

  if (hostaddr.protocol() == QAbstractSocket::IPv4Protocol) {
    struct sockaddr_in sin = {};
    quint32 ipv4addr = hostaddr.toIPv4Address();
    sin.sin_family = AF_INET;
    sin.sin_len = sizeof(struct sockaddr_in);
    sin.sin_addr.s_addr = qToBigEndian<quint32>(ipv4addr);
    return nw_endpoint_create_address((const struct sockaddr*)&sin);
  }

  if (hostaddr.protocol() == QAbstractSocket::IPv6Protocol) {
    Q_IPV6ADDR raw = hostaddr.toIPv6Address();
    struct sockaddr_in6 sin6 = {};
    sin6.sin6_family = AF_INET6;
    sin6.sin6_len = sizeof(struct sockaddr_in6);
    memcpy(sin6.sin6_addr.s6_addr, &raw, sizeof(Q_IPV6ADDR));
    return nw_endpoint_create_address((const struct sockaddr*)&sin6);
  }

  return nil;
}

void MacOSExtensionController::activate(const InterfaceConfig& config,
                                        Controller::Reason reason) {
  Q_UNUSED(reason);

  // Create a new tunnel provider session.
  if ((m_manager == nil) || !m_manager.enabled) {
    // Split tunnelling is not supported.
    return;
  }

  // Save the public key for signal emissions.
  m_serverPublicKey = config.m_serverPublicKey;
  
  @autoreleasepool {
    // Serialize the interface configuration.
    WgConfig* options = [WgConfig new];
    [options autorelease];
    options.privateKey = config.m_privateKey.toNSString();
    options.deviceIpv4Addr = encodeAddress(config.m_deviceIpv4Address);
    options.deviceIpv6Addr = encodeAddress(config.m_deviceIpv6Address);
    
    options.serverPublicKey = config.m_serverPublicKey.toNSString();
    options.serverIpv4Addr = encodeAddress(config.m_serverIpv4AddrIn);
    options.serverIpv6Addr = encodeAddress(config.m_serverIpv6AddrIn);
    options.serverIpv4Gateway = encodeAddress(config.m_serverIpv4Gateway);
    options.serverIpv6Gateway = encodeAddress(config.m_serverIpv6Gateway);
    options.serverPort = config.m_serverPort;

    if (!config.m_dnsServer.isEmpty()) {
      options.dnsSettings = [[NEDNSSettings alloc] initWithServers:@[config.m_dnsServer.toNSString()]];
    }

    NSMutableArray* ipAddressRanges =
        [NSMutableArray arrayWithCapacity:config.m_allowedIPAddressRanges.length()];
    for (const IPAddress& range : config.m_allowedIPAddressRanges) {
      RoutePrefix* entry = [RoutePrefix parseRoute:range.toString().toNSString()];
      [entry autorelease];
      if (entry == nil) {
        continue;
      }
      [ipAddressRanges addObject:entry];
    }
    options.routes = ipAddressRanges;

    // Serialize the excluded application list.
    NSMutableSet* apps = [NSMutableSet setWithCapacity:config.m_vpnDisabledApps.length()];
    for (const QString& appId : config.m_vpnDisabledApps) {
      [apps addObject:appId.toNSString()];
    }
    options.excludedApps = apps;

    // Setup the obfuscation algorithm, if any.
    switch (config.m_obfuscationMethod) {
      case Server::ObfuscationMethod::UdpOverTcp:
        options.obfuscation = kObfuscationTCP;
        break;
      case Server::ObfuscationMethod::LWO:
        if (config.m_lwoVersion >= 2) {
          options.obfuscation = kObfuscationLWOv2;
        } else {
          options.obfuscation = kObfuscationLWO;
        }
        break;
      default:
        options.obfuscation = kObfuscationNone;
        break;
    }

    // Update the tunnel configuration.
    NETunnelProviderProtocol* proto =
        static_cast<NETunnelProviderProtocol*>(m_manager.protocolConfiguration);
    proto.providerConfiguration = options.dict;
    [m_manager saveToPreferencesWithCompletionHandler:^(NSError* saveErr) {
      if (saveErr) {
        logger.warning() << "prefs update error:" << saveErr;
        return;
      }

      // Start the tunnel if the extension configuration exists.
      if (m_manager.connection.status != NEVPNStatusInvalid) {
        startTunnel();
        return;
      }

      // We must re-load from preferences first.
      logger.debug() << "extension sync required:" << m_manager.connection.status;
      [m_manager loadFromPreferencesWithCompletionHandler:^(NSError* loadErr) {
        if (loadErr) {
          logger.warning() << "prefs sync error:" << loadErr;
        } else {
          startTunnel();
        }
      }];
    }];
  }
}

void MacOSExtensionController::startTunnel() {
  if (m_session != nil) {
    // Tunnel already started
    return;
  }

  NETunnelProviderProtocol* proto =
      static_cast<NETunnelProviderProtocol*>(m_manager.protocolConfiguration);
  NETunnelProviderSession* session =
      static_cast<NETunnelProviderSession*>(m_manager.connection);

  NSError* error = nil;
  BOOL okay = [session startTunnelWithOptions:proto.providerConfiguration
                               andReturnError:&error];
  if (error) {
    logger.warning() << "proxy start error:" << error.localizedDescription;
  } else if (!okay) {
    logger.warning() << "proxy start failed";
  } else {
    // Save the session and retain it.
    m_session = [session retain];
  }
}

void MacOSExtensionController::deactivate() {
  if (m_session) {
    // Stop the split tunnel proxy.
    [m_session stopTunnel];
    [m_session release];
    m_session = nullptr;
  }
}

void MacOSExtensionController::checkStatus() {
  if (!m_session) {
    // Extension is not running.
    return;
  }

  @autoreleasepool {
    NSError* err = nil;
    if (![m_delegate checkStatus:m_session returnError:&err]) {
      logger.debug() << "status request failed:" << err;
      ControllerStatus st;
      emit statusUpdated(st);
    }
  }
}

@implementation MacOSExtensionDelegate {
  QPointer<MacOSExtensionController> m_parent;
}

- (id)initWithObject:(MacOSExtensionController*)controller {
  self = [super init];
  m_parent = controller;
  return self;
}

- (dispatch_queue_t) getQueue {
  return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

- (NSString*) getBundleVersion {
  NSBundle* appBundle = [NSBundle mainBundle];
  return [appBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
}

- (void) request:(OSSystemExtensionRequest *) request
 foundProperties:(NSArray<OSSystemExtensionProperties *> *) properties {
#ifdef MZ_DEBUG
  // Log the discovered extensions for debugging purposes.
  logger.debug() << "sysex properties for:" << request.identifier;
  for (OSSystemExtensionProperties* ext in properties) {
    if ([ext.bundleIdentifier compare:request.identifier] != NSOrderedSame) {
      continue;
    }

    logger.debug() << "sysex:" << ext.URL.path;
    auto log = logger.debug();
    log << "version:" << ext.bundleVersion;
    if (ext.isUninstalling) {
      log << "uninstall";
    }
    if (ext.isAwaitingUserApproval) {
      log << "await";
    }
    if (ext.isEnabled) {
      log << "enabled";
    }
  }
#endif

  for (OSSystemExtensionProperties* ext in properties) {
    // Ignore extensions with a different identifier or version.
    if ([ext.bundleIdentifier compare:request.identifier] != NSOrderedSame) {
      continue;
    }
    if ([ext.bundleVersion compare:self.bundleVersion] != NSOrderedSame) {
      continue;
    }
    if (ext.isUninstalling) {
      continue;
    }

    if (m_parent.isNull()) {
      return;
    } else if (ext.isEnabled) {
      QMetaObject::invokeMethod(m_parent.get(), "extLoaderSuccess", Q_ARG(int, 0));
      return;
    } else if (@available(macOS 15.1, *)) {
      QMetaObject::invokeMethod(m_parent.get(), "extNeedsApproval");
      return;
    } else if (ext.isAwaitingUserApproval) {
      QMetaObject::invokeMethod(m_parent.get(), "extNeedsApproval");
      return;
    }
  }

  // Otherwise, we were unable to find a matching extension. Start a request
  // to install (or reinstall) the VPN network extension.
  OSSystemExtensionRequest* activationRequest =
      [OSSystemExtensionRequest activationRequestForExtension: request.identifier
                                                        queue: self.queue];

  logger.debug() << "activation request started:" << request.identifier;
  activationRequest.delegate = self;
  [[OSSystemExtensionManager sharedManager] submitRequest: activationRequest];
}

- (void) request:(OSSystemExtensionRequest *) request
didFailWithError:(NSError *) error {
  if (!m_parent.isNull()) {
    QString msg = QString::fromNSString(error.localizedDescription);
    QMetaObject::invokeMethod(m_parent.get(), "extLoaderFailure", Q_ARG(QString, msg));
  }
}

- (void) requestNeedsUserApproval:(OSSystemExtensionRequest *) request {
  if (!m_parent.isNull()) {
    QMetaObject::invokeMethod(m_parent.get(), "extNeedsApproval");
  }
}

- (OSSystemExtensionReplacementAction) request:(OSSystemExtensionRequest *) request
                   actionForReplacingExtension:(OSSystemExtensionProperties *) existing
                                 withExtension:(OSSystemExtensionProperties *) ext {
  logger.warning() << "extension replacement action:" << existing.bundleVersion
                   << "->" << ext.bundleVersion;
  return OSSystemExtensionReplacementActionReplace;
}

- (void)    request:(OSSystemExtensionRequest *) request
didFinishWithResult:(OSSystemExtensionRequestResult) result {
  if (!m_parent.isNull()) {
    QMetaObject::invokeMethod(m_parent.get(), "extLoaderSuccess", Q_ARG(int, result));
  }
}

- (void)notifyEnabledChanged:(NSNotification*)notify {
  bool enabled = static_cast<NETransparentProxyManager*>(notify.object).enabled;
  if (!m_parent.isNull()) {
    QMetaObject::invokeMethod(m_parent.get(), "extEnabledChange", Q_ARG(bool, enabled));
  }
}

- (void)notifyStatusChanged:(NSNotification*)notify {
  NEVPNConnection* conn = static_cast<NEVPNConnection*>(notify.object);
  if (!m_parent.isNull()) {
    QMetaObject::invokeMethod(m_parent.get(), "extStatusChange", Q_ARG(int, conn.status));
  }
}

// These observation methods are only supported for macOS 15.1 and beyond.
- (void)systemExtensionWillBecomeDisabled:(OSSystemExtensionInfo *)info API_AVAILABLE(macos(15.1)) {
  logger.debug() << "sysex disabled:" << info.bundleIdentifier << "version:" << info.bundleVersion;
}

- (void)systemExtensionWillBecomeEnabled:(OSSystemExtensionInfo *)info API_AVAILABLE(macos(15.1)) {
  logger.debug() << "sysex enabled:" << info.bundleIdentifier << "version:" << info.bundleVersion;
  if (!m_parent.isNull()) {
    QMetaObject::invokeMethod(m_parent.get(), "extLoaderSuccess", Q_ARG(int, 0));
  }
}

- (void)systemExtensionWillBecomeInactive:(OSSystemExtensionInfo *)info API_AVAILABLE(macos(15.1)) {
  logger.debug() << "sysex inactive:" << info.bundleIdentifier << "version:" << info.bundleVersion;
}

- (BOOL)checkStatus:(NETunnelProviderSession *)session
        returnError:(NSError**)returnError {
  NSKeyedArchiver* msg = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [msg autorelease];
  [msg encodeObject:@"status" forKey:@"action"];
  [msg finishEncoding];

  NSError* error = nil;
  [session sendProviderMessage:msg.encodedData
                   returnError:&error
               responseHandler:^(NSData* response){
    NSError* decodeError = nil;
    NSKeyedUnarchiver* archive = [NSKeyedUnarchiver alloc];
    if (![archive initForReadingFromData:response error:&decodeError]) {
      logger.debug() << "status decode failed:" << decodeError;
      return;
    }

    if (m_parent.isNull()) {
      return;
    }

    WgStatus* wgStats = [[WgStatus new] initWithCoder:archive];
    [wgStats autorelease];
    ControllerStatus st;
    if (!wgStats) {
      QMetaObject::invokeMethod(m_parent.get(), "statusUpdated",
                                Q_ARG(ControllerStatus, st));
      return;
    }

    if (wgStats.lastHandshake) {
      st.m_connected = true; 
      st.m_timestamp = QDateTime::fromCFDate((CFDateRef)wgStats.lastHandshake);
    }
    if (wgStats.ipv4gateway) {
      st.m_ipv4Gateway = QHostAddress(QString::fromNSString(wgStats.ipv4gateway));
    }
    if (wgStats.ipv6gateway) {
      st.m_ipv6Gateway = QHostAddress(QString::fromNSString(wgStats.ipv6gateway));
    }
    if (wgStats.ipv4address) {
      st.m_ipv4Address = QHostAddress(QString::fromNSString(wgStats.ipv4address));
    }
    if (wgStats.ipv6address) {
      st.m_ipv6Address = QHostAddress(QString::fromNSString(wgStats.ipv6address));
    }
    st.m_rxBytes = wgStats.rxBytes;
    st.m_txBytes = wgStats.txBytes;
    QMetaObject::invokeMethod(m_parent.get(), "statusUpdated",
                              Q_ARG(ControllerStatus, st));
  }];

  if (returnError != nil) {
    *returnError = error;
  }
  return (error != nil);
}

@end
