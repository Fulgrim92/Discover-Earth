#!/bin/sh
# Renders every comparison shot at 1920x1080 for both renderers. Needs xvfb-run and Godot 4.8 at /tmp/godot/godot.
cd "$(dirname "$0")"
R=${RES:-1920x1080}
for d in vulkan:forwardplus:4 opengl3:compat:2; do
  drv=${d%%:*}; rest=${d#*:}; tag=${rest%%:*}; n=${rest#*:}
  for s in "saksun valley gold" "saksun valley noon" "cove cove gold" "cove clifftop gold" "cove coast gold"; do
    set -- $s
    t0=$(date +%s)
    ./run.sh $drv $R $1 $2 $3 out/$tag/$2-$3.png $n | grep -E "TRIAL|ERROR"
    echo "  wall $(( $(date +%s) - t0 )) s"
  done
done
