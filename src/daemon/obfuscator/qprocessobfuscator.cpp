/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "qprocessobfuscator.h"

#include <QByteArray>
#include <QCoreApplication>
#include <QDeadlineTimer>
#include <QDir>
#include <QFileInfo>
#include <QScopeGuard>
#include <QStringList>

#include "leakdetector.h"
#include "logger.h"

constexpr int OBFUSCATOR_PROC_TIMEOUT_MS = 5000;

namespace {
Logger logger("QProcessObfuscator");
}

QProcessObfuscator::QProcessObfuscator(const QString& path,
                                       const InterfaceConfig& config,
                                       QObject* parent)
    : Obfuscator(parent) {
  MZ_COUNT_CTOR(QProcessObfuscator);

  m_arguments = buildArgs(config);

  m_process.setProgram(path);
  m_process.setProcessChannelMode(QProcess::SeparateChannels);

  // Ensure the log connections are terminated on shutdown.
  connect(&m_process, &QProcess::finished, this, [this]() {
    disconnect(&m_process, &QProcess::readyReadStandardError, this, nullptr);
    disconnect(&m_process, &QProcess::readyReadStandardOutput, this, nullptr);
  });
}

bool QProcessObfuscator::start() { return launch(0); }

bool QProcessObfuscator::restart() {
  stop();
  // Reuse the port assigned by the previous launch so the WireGuard peer config
  // that still points at 127.0.0.1:<port> keeps working.
  return launch(m_localPort);
}

bool QProcessObfuscator::isRunning() const {
  return m_process.state() == QProcess::Running;
}

bool QProcessObfuscator::launch(quint16 listenPort) {
  if (m_arguments.isEmpty()) {
    logger.error() << "Unsupported obfuscation method";
    return false;
  }

  // Add extra arguments.
  QStringList args = m_arguments;
  if (listenPort != 0) {
    args << QStringLiteral("--listen-port") << QString::number(listenPort);
  }

  QDeadlineTimer deadline(OBFUSCATOR_PROC_TIMEOUT_MS);

  logger.debug() << "Starting obfuscator";
  m_process.setArguments(args);
  m_process.start();
  if (!m_process.waitForStarted(OBFUSCATOR_PROC_TIMEOUT_MS)) {
    logger.error() << "Failed to start obfuscator process"
                   << m_process.errorString();
    return false;
  }

  // Hook on the started() signal to detect when the port has been
  // announced and this method can return.
  bool done = false;
  auto conn = connect(this, &QProcessObfuscator::started, this,
                      [&done](quint16 p) { done = true; },
                      Qt::SingleShotConnection);
  auto guard = qScopeGuard([this, conn]() { disconnect(conn); });

  // Manually process the output streams from the process until a
  // port announcement is made.
  while (!deadline.hasExpired()) {
    if (!m_process.waitForReadyRead(deadline.remainingTime())) {
      break;
    }

    // Process the stderr and stdout streams.
    stderrReady();
    stdoutReady();
    if (!done) {
      continue;
    }

    // The obfuscator has started successfully.
    connect(&m_process, &QProcess::readyReadStandardError, this,
            &QProcessObfuscator::stderrReady);
    connect(&m_process, &QProcess::readyReadStandardOutput, this,
            &QProcessObfuscator::stdoutReady);
    connect(&m_process, &QProcess::finished, this,
            &QProcessObfuscator::processFinished,
            Qt::SingleShotConnection);
    return true;
  }

  // The obfuscator either failed to start, or never reported a listening port.
  logger.error() << "Obfuscator exited before announcing a port";
  m_process.kill();
  return false;
}

void QProcessObfuscator::stderrReady() {
  m_process.setReadChannel(QProcess::StandardError);
  while (m_process.canReadLine()) {
    QString line = QString::fromUtf8(m_process.readLine());
    if (line.isEmpty()) {
      break;
    }
    logger.warning() << line;
  }
}

void QProcessObfuscator::stdoutReady() {
  static const QString prefix("listening on 127.0.0.1:");

  m_process.setReadChannel(QProcess::StandardOutput);
  while (m_process.canReadLine()) {
    QString line = QString::fromUtf8(m_process.readLine());
    if (line.isEmpty()) {
      break;
    }
    if (line.startsWith(prefix)) {
      m_localPort = line.sliced(prefix.length()).toUShort();
      emit started(m_localPort);
    }
    logger.info() << line;
  }
}

void QProcessObfuscator::processFinished(int code, QProcess::ExitStatus st) {
  if (st == QProcess::CrashExit) {
    logger.error() << "Obfuscator crashed with signal" << code;
  } else {
    logger.error() << "Obfuscator terminated with code" << code;
  }
  emit backendFailure(DaemonError::ERROR_OBFUSCATOR_CRASHED);
}

QStringList QProcessObfuscator::buildArgs(const InterfaceConfig& config) {
  QStringList args;

  const QString server = !config.m_serverIpv4AddrIn.isEmpty()
                             ? config.m_serverIpv4AddrIn
                             : config.m_serverIpv6AddrIn;
  args << QStringLiteral("--server") << server;
  args << QStringLiteral("--port") << QString::number(config.m_serverPort);

  switch (config.m_obfuscationMethod) {
    case Server::ObfuscationMethod::UdpOverTcp:
      args << QStringLiteral("udp-over-tcp");
      break;
    case Server::ObfuscationMethod::LWO:
      args << QStringLiteral("lwo");
      args << QStringLiteral("--lwo-version")
           << QStringLiteral("v%1").arg(config.m_lwoVersion);
      args << QStringLiteral("--public-key") << config.m_publicKey;
      args << QStringLiteral("--server-public-key") << config.m_serverPublicKey;
      break;
    default:
      return {};
  }

  return args;
}

void QProcessObfuscator::stop() {
  disconnect(&m_process, &QProcess::finished, this,
             &QProcessObfuscator::processFinished);

  if (m_process.state() == QProcess::NotRunning) {
    return;
  }
  logger.debug() << "Stopping obfuscator";

  // On Windows terminate() posts WM_CLOSE, which a console app without a
  // message loop never receives so we just kill it.
#if !defined(Q_OS_WIN)
  m_process.terminate();
  if (m_process.waitForFinished(OBFUSCATOR_PROC_TIMEOUT_MS)) {
    return;
  }
#endif

  m_process.kill();
  m_process.waitForFinished(OBFUSCATOR_PROC_TIMEOUT_MS);
}

QProcessObfuscator::~QProcessObfuscator() {
  MZ_COUNT_DTOR(QProcessObfuscator);
  stop();
}
