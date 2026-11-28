/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "leakdetector.h"

#include <QGlobalStatic>
#include <QHash>
#include <QMutex>
#include <QObject>
#include <QTextStream>

#ifdef MZ_DEBUG
Q_GLOBAL_STATIC(LeakDetector, detector);
#endif

LeakDetector::LeakDetector() {
#ifndef MZ_DEBUG
  qFatal("LeakDetector _must_ be created in debug builds only!");
#endif
}

LeakDetector::~LeakDetector() { check(); }

bool LeakDetector::check() {
  bool okay = true;

#ifdef MZ_DEBUG
  QTextStream out(stderr);
  QMutexLocker lock(&detector->m_mutex);

  out << "== MZ  - Leak report ===================" << Qt::endl;

  for (auto i = detector->m_leaks.begin(); i != detector->m_leaks.end(); ++i) {
    QString className = i.key();
    if (i->isEmpty()) {
      continue;
    }

    okay = false;
    out << className << Qt::endl;

    for (auto l = i->begin(); l != i->end(); ++l) {
      out << "  - ptr: " << l.key() << " size:" << l.value() << Qt::endl;
    }
  }

  if (okay) {
    out << "No leaks detected." << Qt::endl;
  }
#endif
  return okay;
}

void LeakDetector::logCtor(void* ptr, const char* typeName, uint32_t size) {
#ifdef MZ_DEBUG
  QMutexLocker lock(&detector->m_mutex);
  Q_ASSERT(size > 0);
  detector->m_leaks[QString(typeName)].insert(ptr, size);
#else
  Q_UNUSED(ptr);
  Q_UNUSED(typeName);
  Q_UNUSED(size);
#endif
}

void LeakDetector::logDtor(void* ptr, const char* typeName, uint32_t size) {
#ifdef MZ_DEBUG
  QMutexLocker lock(&detector->m_mutex);
  Q_ASSERT(size > 0);

  QString type(typeName);
  Q_ASSERT(detector->m_leaks.contains(type));

  QHash<void*, uint32_t>& leak = detector->m_leaks[type];
  uint32_t value = leak.take(ptr);
  Q_ASSERT(value == size);
#else
  Q_UNUSED(ptr);
  Q_UNUSED(typeName);
  Q_UNUSED(size);
#endif
}
