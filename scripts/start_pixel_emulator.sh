#!/usr/bin/env bash
# Launches the selected AVD (default Pixel_8_Pro_DEV; pass CodeTesting for the clean test AVD) with a phone-sized window on this HiDPI (KDE scale 2) desktop.
# The emulator resets window.scale to -1 in emulator-user.ini on exit, so re-apply it first.
set -euo pipefail

AVD="${1:-Pixel_8_Pro_DEV}"
INI="$HOME/.android/avd/$AVD.avd/emulator-user.ini"

if [ "$AVD" != "Max1" ] && [ -f "$INI" ]; then
  python3 - "$INI" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text()
s = re.sub(r'window\.x\s*=.*', 'window.x = 60', s)
s = re.sub(r'window\.y\s*=.*', 'window.y = 30', s)
s = re.sub(r'window\.scale\s*=.*', 'window.scale = 0.290000', s)
p.write_text(s)
PY
fi

exec android emulator start "$AVD"
