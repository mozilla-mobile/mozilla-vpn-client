/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef UTEST_FEATURES_H
#define UTEST_FEATURES_H

#include <QObject>

#include "testdaemon.h"

class TestFeatures : public TestDaemon {
  Q_OBJECT

 private slots:
  void features();
};

#endif  // UTEST_FEATURES_H
