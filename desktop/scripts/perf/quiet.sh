#!/bin/bash
# Waits until the machine is reasonably idle (CPU idle >= $1 %, default 55), up to $2 seconds (default 180).
want=${1:-55}; max=${2:-180}; waited=0
while :; do
  idle=$(top -l 2 -n 0 -s 2 | grep 'CPU usage' | tail -1 | sed -E 's/.* ([0-9.]+)% idle.*/\1/')
  if [ "$(echo "$idle >= $want" | bc)" = "1" ]; then echo "quiet: ${idle}% idle after ${waited}s"; exit 0; fi
  waited=$((waited+4)); if [ $waited -ge $max ]; then echo "NOT quiet: ${idle}% idle after ${waited}s"; exit 1; fi
  sleep 2
done
