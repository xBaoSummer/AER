#!/system/bin/sh
adapter_probe_icebox() { command -v pm >/dev/null 2>&1 && pm list packages 2>/dev/null | grep -qi icebox; }
adapter_read_icebox() { return 2; }
