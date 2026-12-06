#!/usr/bin/env python3

import objc
from Foundation import NSBundle, NSDate, NSPredicate
NSBundle.bundleWithPath_("/System/Library/Frameworks/OSLog.framework").load()
OSLogStore = objc.lookUpClass("OSLogStore")
store = OSLogStore.localStoreAndReturnError_(None)
pos = store.positionWithTimeIntervalSinceEnd_(-30.0)
pred = NSPredicate.predicateWithFormat_("subsystem == %@", "com.apple.bluetooth")
enum = store.entriesEnumeratorWithOptions_position_predicate_error_(0, pos, pred, None)
cnt = 0
rssi_lines = []
for e in enum:
    cnt += 1
    msg = str(e.composedMessage())
    if "rssi" in msg.lower():
        rssi_lines.append(msg)
print("Total bluetooth entries in last 30s via OSLogStore:", cnt)
for l in rssi_lines[:15]:
    print(" ", l)
