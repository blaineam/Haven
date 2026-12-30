#!/bin/bash
# two looks: which steady quality gives ordinary footage 1.8 Mbps, how it looks, and what 60 frames cost. Public and made-up clips only.
cd "$(dirname "$0")"; B=$PWD; T=/tmp/vq; mkdir -p $T/pics $T/next; PY=$T/venv/bin/python; APP=../../apple/HavenApp
python3 -m venv $T/venv && $T/venv/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | tail -1
F=$($PY -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())")
git fetch -q --depth 1 origin video-post-upload:refs/remotes/origin/vpu
for f in VideoEncoder VideoEncoderTargets; do git show origin/vpu:apple/HavenApp/$f.swift > $T/next/$f.swift; cp $APP/$f.swift $T/; done
sed 's/@MainActor final class MediaProcessing.*//;s/let ok = /let ok: Any? = /' old.swift | grep -v "^typealias\|^extension\|^import AppKit" > $T/next/main.swift
cp main.swift lab.swift measure.swift $T/
(cd $T && swiftc -swift-version 5 -O main.swift lab.swift measure.swift VideoEncoder.swift VideoEncoderTargets.swift -o lab 2>&1 | grep -E "error" -A3)
(cd $T/next && swiftc -swift-version 5 -O *.swift -o ../lab_next 2>&1 | grep -E "error" -A3); ls $T/lab $T/lab_next || exit 1
(cd $T; bash $B/mk.sh $F $PY lights.mov 4 1 60) &
get() { curl -sS --retry 2 -r 0-$(($2 * 3110406 + 200)) https://media.xiph.org/video/derf/y4m/$1.y4m | $F -hide_banner -loglevel error -y -f yuv4mpegpipe -i - -frames:v $2 -c:v libx265 -preset ultrafast -crf 10 -x265-params log-level=error -tag:v hvc1 $T/$3.mov || echo "no $1"; }
get pedestrian_area_1080p25 125 street & get rush_hour_1080p25 125 rush & wait
get sunflower_1080p25 125 flower & get tractor_1080p25 125 tractor & get station2_1080p25 125 station & wait
get in_to_tree_1080p50 200 tree & get old_town_cross_1080p50 200 town & wait; get crowd_run_1080p50 200 crowd; cd $T; ls -la *.mov
ALL="street rush flower tractor station tree town crowd lights"; FAST="tree town crowd lights"
for s in $ALL; do ./lab ref $s.mov ref_$s.mov | grep FAILED; ./lab_next $s.mov ${s}_next.mp4 > /dev/null 2>&1; ./lab app $s.mov ${s}_new.mp4 | grep -v IOService
  for q in 0.40 0.43 0.46 0.49 0.52; do ./lab w $s.mov ${s}_q$q.mp4 q=$q > /dev/null; ./lab w $s.mov ${s}_q${q}m.mp4 q=$q dim=1600 > /dev/null; done
  for q in 0.43 0.49; do ./lab w $s.mov ${s}_hevc$q.mp4 q=$q hevc > /dev/null; done; done
for s in $FAST; do ./lab ref $s.mov ref60_$s.mov fps=60 | grep FAILED; ./lab app $s.mov ${s}_60high.mp4 high | grep -v IOService
  for q in 0.46 0.52 0.58; do ./lab w $s.mov ${s}_60q$q.mp4 q=$q fps=60 > /dev/null; done; done
for s in street rush flower tractor station; do ./lab app $s.mov ${s}_high.mp4 high | grep -v IOService; done
for s in $ALL; do echo "=== $s"; $PY $B/measure.py $F ref_$s.mov $(ls ${s}_*.mp4 | grep -v _60) 2>&1 | grep "^M\|Error"; [ -f ref60_$s.mov ] && $PY $B/measure.py $F ref60_$s.mov $(ls ${s}_60*.mp4) 2>&1 | grep "^M\|Error"; $PY $B/qp.py $F ${s}_new.mp4 ${s}_q0.46.mp4 ${s}_q0.52.mp4; done
sh() { ./lab sheet pics/$1.jpg ref_$2.mov $3 400 "next build" $2_next.mp4 "0.43" $2_q0.43.mp4 "0.49" $2_q0.49.mp4 "0.49, 1600" $2_q0.49m.mp4 "high" $4; }
sh a street 2 street_high.mp4; sh b tractor 2 tractor_high.mp4; sh c crowd 2 crowd_60high.mp4; sh d lights 2 lights_60high.mp4; sh e tree 2 tree_60high.mp4
for n in a b c d e; do base64 -i pics/$n.jpg | fold -w 50000 | sed "s/^/PIC $n /"; done
