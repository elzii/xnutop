#!/usr/bin/env bash

system_profiler SPBluetoothDataType 2>/dev/null | head -n 80; 
echo "=== IOREG BT ==="; 
ioreg -rc AppleBluetoothHIDDriver -l 2>/dev/null | grep -iE "rssi|address|product|battery" | head -n 30
