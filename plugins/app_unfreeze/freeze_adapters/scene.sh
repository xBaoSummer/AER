#!/system/bin/sh
adapter_probe_scene() { command -v pm >/dev/null 2>&1 && pm list packages 2>/dev/null | grep -qi scene; }
adapter_read_scene() { return 2; }
