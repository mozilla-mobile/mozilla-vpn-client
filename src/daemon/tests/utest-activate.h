/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef UTEST_ACTIVATE_H
#define UTEST_ACTIVATE_H

#include <QObject>

#include "testdaemon.h"

class TestActivate : public TestDaemon {
  Q_OBJECT

 private slots:
  void activate();
  void exclusionFailure();
  void routeFailure();
  void dnsFailure();
};

#endif  // UTEST_ACTIVATE_H
