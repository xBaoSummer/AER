#!/system/bin/sh
adapter_probe_thanox() { command -v pm >/dev/null 2>&1 && pm list packages 2>/dev/null | grep -qi thanox; }
adapter_read_thanox() { return 2; }
