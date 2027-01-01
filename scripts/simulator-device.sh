#!/bin/bash
set -euo pipefail
xcrun simctl list devices available -j | python3 -c 'import json,os,sys; devices=[x for runtime,group in json.load(sys.stdin)["devices"].items() if "iOS-27" in runtime for x in group if x.get("isAvailable") and "iPad Pro" in x["name"]]; devices.sort(key=lambda x:("M4" in x["name"] or "M5" in x["name"],os.environ.get("FM_SIM_SIZE","13-inch") in x["name"]),reverse=True); assert devices,"No available iPadOS 27 iPad Pro simulator"; print(devices[0]["udid"])'
