#!/usr/bin/env python3

import objc
from Foundation import NSBundle, NSDate, NSPredicate
NSBundle.bundleWithPath_("/System/Library/Frameworks/OSLog.framework").load()
OSLogStore = objc.lookUpClass("OSLogStore")
store = OSLogStore.localStoreAndReturnError_(None)
pos = store.positionWithTimeIntervalSinceEnd_(-3600.0)
pred = NSPredicate.predicateWithFormat_("process == %@ AND composedMessage CONTAINS[c] %@", "bluetoothd", "0xc")
enum = store.entriesEnumeratorWithOptions_position_predicate_error_(0, pos, pred, None)
hits = []
for e in enum:
    msg = str(e.composedMessage())
    if "Classic [" not in msg:
        hits.append((str(e.date()), msg))
        if len(hits) >= 20: break
print("Non-periodic bluetoothd 0xc entries:", len(hits))
for d, m in hits:
    print(" ", d, m[:160])
