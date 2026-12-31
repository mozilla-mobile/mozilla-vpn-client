/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "xpcdaemonserver.h"

#include <QCoreApplication>
#include <QJsonDocument>
#include <QJsonObject>

#include "leakdetector.h"
#include "logger.h"
#include "platforms/macos/xpcdaemonprotocol.h"

constexpr const int XPC_SESSION_MAX_BACKLOG = 32;

namespace {
Logger logger("XpcDaemonServer");
}  // namespace

@interface XpcDaemonDelegate : NSObject<NSXPCListenerDelegate, XpcDaemonProtocol>
@property Daemon* daemon;
@property (copy) NSString* teamIdentifier;
@property (readonly) NSXPCInterface* clientInterface;
@property (readonly) NSXPCInterface* daemonInterface;

- (id)initWithObject:(Daemon*)daemon;
+ (NSString*)getTeamIdentifier:(SecTaskRef)task;
@end

XpcDaemonServer::XpcDaemonServer(Daemon* daemon) : QObject(daemon) {
  MZ_COUNT_CTOR(XpcDaemonServer);

  // To get the mach service name, take the bundle identifier and replace
  // the last segment with 'xpc-daemon'
  NSString* bundleIdentifer = [[NSBundle mainBundle] bundleIdentifier];
  QStringList bundleSplit = QString::fromNSString(bundleIdentifer).split('.');
  bundleSplit.last() = "xpc-daemon";

  NSString* machServiceName = bundleSplit.join('.').toNSString();
  logger.debug() << "XpcDaemonServer created:" << machServiceName;
  XpcDaemonDelegate* delegate = [[XpcDaemonDelegate alloc] initWithObject:daemon];

  m_listener = [[NSXPCListener alloc] initWithMachServiceName:machServiceName];
  m_listener.delegate = delegate;

  // Connections to the daemon require codesigning
  // TODO: It would be nice if we could turn this off for developers somehow.

  // These certificate extension OIDs are described in Apple's technical note
  // TN3127: Inside Code Signing Requirements, and are used to identify
  // certificates and authorities used by Apple for codesigning.
  //
  // The extension identifiers ending in 6.1.13 and 6.2.6 denote a Developer
  // ID certificate granted by the apple Developer ID CA. This permits release
  // software signed by our development team to access this service.
  //
  // The extension identifiers ending in 6.1.12 and 6.2.1 denote a macOS
  // developer certificate granted by the Apple WWDR intermediate CA. This
  // permits development builds signed by our development team to access this
  // service.
  //
  constexpr const char* oidExtAppleCodesign =
      "(certificate leaf[field.1.2.840.113635.100.6.1.13] or" \
      " certificate leaf[field.1.2.840.113635.100.6.1.12])";
  constexpr const char* oidExtAppleCaIntermediate =
      "(certificate 1[field.1.2.840.113635.100.6.2.6] or" \
      " certificate 1[field.1.2.840.113635.100.6.2.1])";
  QString devTeamIdentifier =
      QString::fromNSString(delegate.teamIdentifier);
  QString devTeamSubject =
      QString("certificate leaf[subject.OU] = \"%1\"").arg(devTeamIdentifier);

  QStringList xpcCodesignList;
  xpcCodesignList.append("anchor apple generic");
  xpcCodesignList.append(devTeamSubject);
  xpcCodesignList.append(oidExtAppleCodesign);
  xpcCodesignList.append(oidExtAppleCaIntermediate);
  QString xpcCodesignReq = xpcCodesignList.join(" and ");
  [m_listener setConnectionCodeSigningRequirement:xpcCodesignReq.toNSString()];
  [m_listener retain];
  [m_listener resume];
}

XpcDaemonServer::~XpcDaemonServer() {
  MZ_COUNT_DTOR(XpcDaemonServer);
  logger.debug() << "XpcDaemonServer destroyed.";
  [m_listener release];
}

@implementation XpcDaemonDelegate
- (id)initWithObject:(Daemon*)daemon {
  self = [super init];
  self.daemon = daemon;
  _clientInterface = [NSXPCInterface interfaceWithProtocol:@protocol(XpcClientProtocol)];
  _daemonInterface = [NSXPCInterface interfaceWithProtocol:@protocol(XpcDaemonProtocol)];

  SecCodeRef code;
  OSStatus status = SecCodeCopySelf(kSecCSDefaultFlags, &code);
  if (status != errSecSuccess) {
    logger.warning() << "Failed to retrieve code signature";
    return self;
  }

  // Get the team identifier used to sign this binary.
  CFDictionaryRef dict;
  status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &dict);
  if (status != errSecSuccess) {
    logger.warning() << "Failed to retrieve signing information";
  } else {
    const void* team = CFDictionaryGetValue(dict, kSecCodeInfoTeamIdentifier);
    if (team) {
      self.teamIdentifier = [NSString stringWithString:(NSString*)team];
      logger.debug() << "Signing team identifier:" << self.teamIdentifier;
    }
    CFRelease(dict);
  }

  CFRelease(code);
  return self;
}

+ (NSString*) getTeamIdentifier:(SecTaskRef)task {
  CFErrorRef error = nullptr;
  CFStringRef cfTeamId = CFSTR("com.apple.developer.team-identifier");
  CFTypeRef result = SecTaskCopyValueForEntitlement(task, cfTeamId, &error);
  if (error != nullptr) {
    logger.warning() << "Failed to determine team identifier";
    CFRelease(error);
    return nil;
  }

  if (CFGetTypeID(result) == CFStringGetTypeID()) {
    NSString* teamIdentifier = static_cast<NSString*>(result);
    [teamIdentifier autorelease];
    return teamIdentifier;
  }
  CFRelease(result);
  return nil;
}

- (BOOL)         listener:(NSXPCListener *) listener
shouldAcceptNewConnection:(NSXPCConnection *) newConnection {
  logger.debug() << "new connection";

  newConnection.exportedObject = self;
  newConnection.exportedInterface = self.daemonInterface;
  newConnection.remoteObjectInterface = self.clientInterface;

  XpcDaemonSession* bridge = new XpcDaemonSession(self.daemon, newConnection);
  newConnection.invalidationHandler = ^{
    logger.debug() << "closed connection";
    QMetaObject::invokeMethod(bridge, "deleteLater");
  };

  [newConnection resume];
  return true;
}

- (void)activate:(NSString*) config {
  QMetaObject::invokeMethod(self.daemon, "activate", QString::fromNSString(config));
}

- (void)deactivate {
  QMetaObject::invokeMethod(self.daemon, "deactivate");
}

- (void)getVersion: (void (^)(NSString *))reply {
  reply(QCoreApplication::applicationVersion().toNSString());
}

- (void)getStatus: (void (^)(NSString *))reply {
  NSString* result = nil;
  bool okay = QMetaObject::invokeMethod(self.daemon, [&]{
    QJsonObject status = self.daemon->getStatus();
    QByteArray jsBlob = QJsonDocument(status).toJson();
    result = [QString::fromUtf8(jsBlob).toNSString() retain];
  }, Qt::BlockingQueuedConnection);
  if (!okay) {
    reply(@"failure");
    return;
  }
  reply(result);
  [result release];
}

- (void)getBackendLogs: (void (^)(NSString *))reply {
  NSString* result = nil;
  bool okay = QMetaObject::invokeMethod(self.daemon, [&]{
    result = [self.daemon->logs().toNSString() retain];
  }, Qt::BlockingQueuedConnection);
  if (!okay) {
    reply(@"failure");
    return;
  }
  reply(result);
  [result release];
}

- (void)cleanupBackendLogs {
  QMetaObject::invokeMethod(self.daemon, "cleanLogs");
}

@end

XpcDaemonSession::XpcDaemonSession(Daemon* daemon, NSXPCConnection* connection)
    : QObject(nullptr), m_backlog(new QAtomicInt(0)) {
  m_connection = [connection retain];

  // Move this object to the same thread as the daemon, and make it our parent.
  // The XPC connection runs in its own thread, so it lacks a Qt event loop to
  // process signals.
  moveToThread(daemon->thread());
  setParent(daemon);

  connect(daemon, &Daemon::connected, this, &XpcDaemonSession::connected);
  connect(daemon, &Daemon::disconnected, this, &XpcDaemonSession::disconnected);
  connect(daemon, &Daemon::backendFailure, this,
          &XpcDaemonSession::backendFailure);
}

XpcDaemonSession::~XpcDaemonSession() {
  [m_connection release];
}

// It's not entirely clear if the ObjC runtime will handle thread-safety when
// invoking methods on the remoteObjectProxy for us. So this wrapper will take
// a method to be invoked and schedule it for execution on the XPC thread.
//
// This also counts the number of method calls waiting on the connection to
// detect if the client has stopped processing messages, in which case we might
// need to abandon the connection in order to prevent memory leaks.
void XpcDaemonSession::invokeClient(SEL selector) {
  if (m_backlog->fetchAndAddOrdered(1) > XPC_SESSION_MAX_BACKLOG) {
    [m_connection invalidate];
    return;
  }

  QSharedPointer<QAtomicInt> backlog(m_backlog);
  NSObject* remote = m_connection.remoteObjectProxy;
  NSMethodSignature* sig = [[remote methodSignatureForSelector:selector] autorelease];
  NSInvocation* invocation = [[NSInvocation invocationWithMethodSignature:sig] autorelease];
  [invocation setSelector:selector];
  [invocation invokeWithTarget:remote];
  [m_connection scheduleSendBarrierBlock:^{ backlog->fetchAndSubOrdered(1); }];
}

// Same as above - but it can take an argument.
template <typename T>
void XpcDaemonSession::invokeClient(SEL selector, T arg) {
  if (m_backlog->fetchAndAddOrdered(1) > XPC_SESSION_MAX_BACKLOG) {
    [m_connection invalidate];
    return;
  }

  QSharedPointer<QAtomicInt> backlog(m_backlog);
  NSObject* remote = m_connection.remoteObjectProxy;
  NSMethodSignature* sig = [[remote methodSignatureForSelector:selector] autorelease];
  NSInvocation* invocation = [[NSInvocation invocationWithMethodSignature:sig] autorelease];
  [invocation setSelector:selector];
  [invocation setArgument:&arg atIndex:2];
  [invocation invokeWithTarget:remote];
  [m_connection scheduleSendBarrierBlock:^{ backlog->fetchAndSubOrdered(1); }];
}

void XpcDaemonSession::connected(const QString& pubkey) {
  invokeClient(@selector(connected:), pubkey.toNSString());
}

void XpcDaemonSession::disconnected() {
  invokeClient(@selector(disconnected));
}

void XpcDaemonSession::backendFailure(DaemonError reason) {
  invokeClient(@selector(backendFailure:), static_cast<NSUInteger>(reason));
}
