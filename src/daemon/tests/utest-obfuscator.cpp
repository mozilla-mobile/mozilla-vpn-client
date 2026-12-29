/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "utest-obfuscator.h"

#include <QString>
#include <QtTest/QtTest>

#ifdef Q_OS_WIN
# include <Windows.h>
# include <processthreadsapi.h>
#else
# include <signal.h>
# include <sys/types.h>
#endif

void TestObfuscator::activate() {
  InterfaceConfig config = exampleConfig();
  config.m_obfuscationMethod = Server::ObfuscationMethod::LWO;

  // Check that we are not connected.
  QJsonObject status = m_daemon->getStatus();
  QCOMPARE(status.value("connected"), QJsonValue(false));
  QVERIFY(!status.contains("date"));

  // Activate it.
  QVERIFY(m_daemon->activate(config));

  // Check the connected signal.
  QTRY_VERIFY_WITH_TIMEOUT(!m_connectedEvents.isEmpty(), 5000);
  QCOMPARE(m_connectedEvents.takeFirst(), config.m_serverPublicKey);
  QVERIFY(m_failureEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);

  // Check that an obfuscator is running.
  QVERIFY(obfuscator() != nullptr);
  QVERIFY(obfuscator()->isRunning());

  // Check that we are connected.
  status = m_daemon->getStatus();
  QCOMPARE(status.value("connected"), QJsonValue(true));
  QVERIFY(status.contains("date"));

  // Verify the routing table.
  for (const IPAddress& ip : config.m_allowedIPAddressRanges) {
    const QString msg("m_wgutils->routeTable().contains() failed for %1");
    QVERIFY2(m_wgutils->routes().contains(ip),
             qPrintable(msg.arg(ip.toString())));
    QCOMPARE(m_wgutils->routes().value(ip), WireguardUtilsMock::RoutePeer);
  }
}

void TestObfuscator::switchServerAndMethod() {
  // Start with the activation test
  activate();

  // Switch to a new server, with a different obfuscator method.
  InterfaceConfig next = exampleConfig('B');
  next.m_obfuscationMethod = Server::ObfuscationMethod::UdpOverTcp;
  QVERIFY(m_daemon->supportServerSwitching(next));
  QVERIFY(m_daemon->activate(next));

  QTRY_VERIFY_WITH_TIMEOUT(!m_connectedEvents.isEmpty(), 5000);
  QCOMPARE(m_connectedEvents.takeFirst(), next.m_serverPublicKey);
  QVERIFY(m_failureEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);

  // Check that an obfuscator is running.
  QVERIFY(obfuscator() != nullptr);
  QVERIFY(obfuscator()->isRunning());
}

void TestObfuscator::switchServerAddObfuscator() {
  InterfaceConfig config = exampleConfig();

  // Activate it.
  QVERIFY(m_daemon->activate(config));
  QTRY_VERIFY_WITH_TIMEOUT(!m_connectedEvents.isEmpty(), 5000);
  QCOMPARE(m_connectedEvents.takeFirst(), config.m_serverPublicKey);
  QVERIFY(m_failureEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);

  // Check that no obfuscator is running.
  QCOMPARE(obfuscator(), nullptr);

  // Switch to a new server, with an added obfuscator method.
  InterfaceConfig next = exampleConfig('B');
  next.m_obfuscationMethod = Server::ObfuscationMethod::LWO;
  QVERIFY(m_daemon->supportServerSwitching(next));
  QVERIFY(m_daemon->activate(next));

  QTRY_VERIFY_WITH_TIMEOUT(!m_connectedEvents.isEmpty(), 5000);
  QCOMPARE(m_connectedEvents.takeFirst(), next.m_serverPublicKey);
  QVERIFY(m_failureEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);

  // Check that an obfuscator is running.
  QVERIFY(obfuscator() != nullptr);
  QVERIFY(obfuscator()->isRunning());
}

void TestObfuscator::switchServerAndFailure() {
  // Start with the activation test
  activate();

  // Setup the mock obfuscator to fail.
  m_daemon->setObfuscatorFlags({"--exit", "1"});
  
  // Perform a server switch.
  InterfaceConfig next = exampleConfig('B');
  next.m_obfuscationMethod = Server::ObfuscationMethod::LWO;
  QVERIFY(m_daemon->supportServerSwitching(next));
  QVERIFY(!m_daemon->activate(next));
}

void TestObfuscator::startupFailure() {
  InterfaceConfig config = exampleConfig();
  config.m_obfuscationMethod = Server::ObfuscationMethod::LWO;

  // Pass the --nolisten flag to the mock obfuscator, which should cause
  // it to skip the port announcement line.
  m_daemon->setObfuscatorFlags({"--nolisten"});

  // Activate it.
  QVERIFY(!m_daemon->activate(config));
  QTRY_VERIFY_WITH_TIMEOUT(!m_failureEvents.isEmpty(), 5000);
  QCOMPARE(m_failureEvents.takeFirst(), DaemonError::ERROR_ACTIVATION_FAILURE);
  QVERIFY(m_connectedEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);

  // Try again with the obfuscator exiting immediately with an error code.
  m_daemon->setObfuscatorFlags({"--exit", "1"});
  QVERIFY(!m_daemon->activate(config));
  QTRY_VERIFY_WITH_TIMEOUT(!m_failureEvents.isEmpty(), 5000);
  QCOMPARE(m_failureEvents.takeFirst(), DaemonError::ERROR_ACTIVATION_FAILURE);
  QVERIFY(m_connectedEvents.isEmpty());
  QCOMPARE(m_disconnectedEventCount, 0);
}

void TestObfuscator::crash() {
  // Start with the activation test
  activate();
  QVERIFY(m_failureEvents.isEmpty());

  // Kill the obfuscator with a SIGSEGV
#ifdef Q_OS_WIN
  HANDLE h = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_TERMINATE, FALSE,
                         obfuscator()->processId());
  TerminateProcess(h, 123);
#else
  kill((pid_t)obfuscator()->processId(), SIGSEGV);
#endif

  QTRY_VERIFY_WITH_TIMEOUT(!m_failureEvents.isEmpty(), 5000);
  QCOMPARE(m_failureEvents.takeFirst(), DaemonError::ERROR_OBFUSCATOR_CRASHED);
}

void TestObfuscator::restart() {
  // Start with the activation test
  activate();
  QVERIFY(m_failureEvents.isEmpty());

  // Restart the obfuscator.
  qint64 beforePid = obfuscator()->processId();
  quint64 beforePort = obfuscator()->localPort();
  QVERIFY(obfuscator()->restart());

  // The process ID should have changed, but the port must remain the same.
  QCOMPARE_NE(obfuscator()->processId(), beforePid);
  QCOMPARE(obfuscator()->localPort(), beforePort);

  // Make sure there were no failure events reported during the restart.
  QVERIFY(m_failureEvents.isEmpty());
}
