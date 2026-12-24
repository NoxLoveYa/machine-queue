# GPU load of a Mac for `mq job -Status`: `gpu=<busy %>` from the accelerator statistics (no root), nothing when they cannot be read.
v=$(ioreg -r -d 1 -w 0 -c IOAccelerator 2>/dev/null | grep -o '"Device Utilization %"=[0-9]*' | sed 's/.*=//' | sort -n | tail -n 1)
if [ -n "$v" ]; then echo "gpu=$v"; fi
