/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "utest-multihop.h"

#include <QString>
#include <QtTest/QtTest>


InterfaceConfig TestMultihop::multihopConfig() {
  InterfaceConfig config = exampleConfig();

  // Add multihop configuration
  config.m_multihopPublicKey = exampleKey("MultihopEntryKey", 'A');
  config.m_multihopCityName = "Rivendell";
  config.m_multihopIpv4AddrIn = "10.123.88.99";
  config.m_multihopIpv6AddrIn = "fc02:abcd::dead:beef";
  config.m_multihopPort = 1234;

  return config;
}

void TestMultihop::activate() {
  InterfaceConfig config = multihopConfig();
  QSignalSpy spyConnected(m_daemon.get(), SIGNAL(connected(QString)));
  QSignalSpy spyDisconnected(m_daemon.get(), SIGNAL(disconnected()));
  QSignalSpy spyFailure(m_daemon.get(), SIGNAL(activationFailure()));

  // Activate it.
  QVERIFY(m_daemon->activate(config));

  // Check the connected signal.
  QTRY_VERIFY_WITH_TIMEOUT(spyConnected.length() == 2, 5000);
  QVERIFY(spyDisconnected.isEmpty());
  QString entryPubkey = spyConnected.takeFirst().at(0).toString();
  QString exitPubkey = spyConnected.takeFirst().at(0).toString();
  QCOMPARE(entryPubkey, config.m_multihopPublicKey);
  QCOMPARE(exitPubkey, config.m_serverPublicKey);

  // Check that we are connected.
  QJsonObject status = m_daemon->getStatus();
  QCOMPARE(status.value("connected"), QJsonValue(true));
  QVERIFY(status.contains("date"));

  // Verify the routing table.
  const QString msg("m_wgutils->routeTable().contains() failed for %1");
  for (const IPAddress& ip : config.m_allowedIPAddressRanges) {
    QVERIFY2(m_wgutils->routes().contains(ip),
             qPrintable(msg.arg(ip.toString())));
    QCOMPARE(m_wgutils->routes().value(ip), WireguardUtilsMock::RoutePeer);
  }
  QVERIFY2(m_wgutils->routes().contains(IPAddress(config.m_serverIpv4AddrIn)),
           qPrintable(config.m_serverIpv4AddrIn));
  QVERIFY2(m_wgutils->routes().contains(IPAddress(config.m_serverIpv6AddrIn)),
           qPrintable(config.m_serverIpv6AddrIn));
}

void TestMultihop::entryRouteFailure() {
  InterfaceConfig config = multihopConfig();
  QSignalSpy spyConnected(m_daemon.get(), SIGNAL(connected(QString)));
  QSignalSpy spyDisconnected(m_daemon.get(), SIGNAL(disconnected()));
  QSignalSpy spyFailure(m_daemon.get(), SIGNAL(activationFailure()));

  // Insert a conflicting route before activation.
  IPAddress conflict(config.m_serverIpv6AddrIn);
  m_wgutils->setRoutePrefix(conflict, WireguardUtilsMock::RouteFailure);

  // Activate it.
  QVERIFY(!m_daemon->activate(config));

  // Check the activationFailure signal.
  QTRY_VERIFY_WITH_TIMEOUT(!spyFailure.isEmpty(), 5000);
  QVERIFY(spyConnected.isEmpty());
  QVERIFY(spyDisconnected.isEmpty());

  // Verify that we cleanup after failure.
  QVERIFY(!m_wgutils->interfaceExists());
  QCOMPARE(m_wgutils->routes().count(), 1);
  QCOMPARE(m_wgutils->routes().value(conflict), WireguardUtilsMock::RouteFailure);
}

void TestMultihop::exitRouteFailure() {
  InterfaceConfig config = multihopConfig();
  QSignalSpy spyConnected(m_daemon.get(), SIGNAL(connected(QString)));
  QSignalSpy spyDisconnected(m_daemon.get(), SIGNAL(disconnected()));
  QSignalSpy spyFailure(m_daemon.get(), SIGNAL(activationFailure()));

  // Insert a conflicting route before activation.
  IPAddress conflict = config.m_allowedIPAddressRanges.last();
  m_wgutils->setRoutePrefix(conflict, WireguardUtilsMock::RouteFailure);

  // Activate it.
  QVERIFY(!m_daemon->activate(config));

  // Check the activationFailure signal.
  QTRY_VERIFY_WITH_TIMEOUT(!spyFailure.isEmpty(), 5000);
  QVERIFY(spyConnected.isEmpty());
  QVERIFY(spyDisconnected.isEmpty());

  // Verify that we cleanup after failure.
  QVERIFY(!m_wgutils->interfaceExists());
  QCOMPARE(m_wgutils->routes().count(), 1);
  QCOMPARE(m_wgutils->routes().value(conflict), WireguardUtilsMock::RouteFailure);
}

void TestMultihop::switchExitServer() {
  // Start with the activate() test.
  activate();

  QSignalSpy spyConnected(m_daemon.get(), SIGNAL(connected(QString)));
  QSignalSpy spyDisconnected(m_daemon.get(), SIGNAL(disconnected()));
  QSignalSpy spyFailure(m_daemon.get(), SIGNAL(activationFailure()));

  // Change the exit server only.
  InterfaceConfig next = multihopConfig();
  next.m_serverPublicKey = exampleKey("ServerPublicKey", 'B');
  next.m_serverIpv4AddrIn = "10.123.67.69";
  next.m_serverIpv6AddrIn = "fc02:abcd::dead:aaaa";
  next.m_serverPort = 7777;

  // Activate it.
  QVERIFY(m_daemon->supportServerSwitching(next));
  QVERIFY(m_daemon->activate(next));

  // We should get only one connected signal for the new exit peer.
  QTRY_VERIFY_WITH_TIMEOUT(!spyConnected.isEmpty(), 5000);
  QVERIFY(spyDisconnected.isEmpty());
  QString connected = spyConnected.takeFirst().at(0).toString();
  QCOMPARE(connected, next.m_serverPublicKey);
}

void TestMultihop::switchBothServers() {
  // Start with the activate() test.
  activate();

  QSignalSpy spyConnected(m_daemon.get(), SIGNAL(connected(QString)));
  QSignalSpy spyDisconnected(m_daemon.get(), SIGNAL(disconnected()));
  QSignalSpy spyFailure(m_daemon.get(), SIGNAL(activationFailure()));

  // Change the both entry and exit servers.
  InterfaceConfig next = exampleConfig();
  next.m_serverPublicKey = exampleKey("ServerPublicKey", 'B');
  next.m_serverIpv4AddrIn = "10.123.67.69";
  next.m_serverIpv6AddrIn = "fc02:abcd::dead:aaaa";
  next.m_serverPort = 7777;

  next.m_multihopPublicKey = exampleKey("MultihopPublicKey", 'B');
  next.m_serverIpv4AddrIn = "10.123.4.5";
  next.m_serverIpv6AddrIn = "fc02:abcd::dead:bbbb";
  next.m_serverPort = 8888;

  // Activate it.
  QVERIFY(m_daemon->supportServerSwitching(next));
  QVERIFY(m_daemon->activate(next));

  // We should get two connected signals. The entry server followed by the exit.
  QTRY_VERIFY_WITH_TIMEOUT(spyConnected.count() == 2, 5000);
  QVERIFY(spyDisconnected.isEmpty());
  QString entryPubkey = spyConnected.takeFirst().at(0).toString();
  QCOMPARE(entryPubkey, next.m_multihopPublicKey);
  QString exitPubkey = spyConnected.takeFirst().at(0).toString();
  QCOMPARE(exitPubkey, next.m_serverPublicKey);
}
