#!/bin/sh
# usage: run.sh vulkan|opengl3 WxH scene view light out [frames] [extra args]
cd "$(dirname "$0")"
D=$1; RES=$2; shift 2
SCR=$(echo $RES | tr x ' ' | awk '{print $1"x"$2"x24"}')
exec xvfb-run -a -s "-screen 0 $SCR" timeout 1200 /tmp/godot/godot --path . --audio-driver Dummy --rendering-driver $D --resolution $RES --log-file /tmp/godot/last.log -- \
  scene=$1 view=$2 light=$3 out=$4 frames=${5:-24} $6 $7 $8 2>&1 | grep -v -E "^\s*$|ALSA"
