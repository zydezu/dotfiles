#!/bin/bash
# VRAM usage meter for waybar (NVIDIA)

out=$(LC_ALL=C nvidia-smi --query-gpu=memory.total,memory.free,memory.used,memory.reserved --format=csv,noheader,nounits 2>/dev/null | head -n1)
if [ -z "$out" ]; then
    printf '{"text":"N/A","tooltip":"No GPU detected"}'
    exit 0
fi

# One awk pass: parse fields and compute display values (MiB).
read -r used total reserved used_g total_g pct < <(
    awk -F, '{
        for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
        total = $1 + 0; free = $2 + 0; reported = $3 + 0; reserved = $4 + 0
        used = total - free
        if (used < 0) used = reported + reserved
        if (total <= 0) { printf "0 0 0 0.0 0.0 0\n"; next }
        printf "%d %d %d %.1f %.1f %.0f\n", used, total, reserved, used/1024, total/1024, (used/total)*100
    }' <<<"$out"
)

if [ -z "$total" ] || [ "$total" = "0" ]; then
    printf '{"text":"N/A","tooltip":"GPU query failed"}'
    exit 0
fi

if [ -n "$reserved" ] && [ "$reserved" != "0" ]; then
    printf '{"text":"%sG","tooltip":"VRAM: %s / %s MiB (%s%%)\\nReserved: %s MiB (driver/kernel, included)"}' \
        "$used_g" "$used" "$total" "$pct" "$reserved"
else
    printf '{"text":"%sG","tooltip":"VRAM: %s / %s MiB (%s%%)"}' \
        "$used_g" "$used" "$total" "$pct"
fi
