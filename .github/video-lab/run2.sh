#!/bin/bash
# the released encoder, the next build's and the proposed one, on made-up and public clips
cd "$(dirname "$0")"; B=$PWD; T=/tmp/vq; mkdir -p $T/pics $T/old $T/next $T/n60; PY=$T/venv/bin/python; APP=../../apple/HavenApp
python3 -m venv $T/venv && $T/venv/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | tail -1
F=$($PY -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())")
git fetch -q --depth 1 origin main:refs/remotes/origin/main video-post-upload:refs/remotes/origin/vpu
for f in VideoEncoder VideoEncoderTargets; do git show origin/main:apple/HavenApp/$f.swift > $T/old/$f.swift; git show origin/vpu:apple/HavenApp/$f.swift > $T/next/$f.swift; cp $APP/$f.swift $T/; cp $APP/$f.swift $T/n60/; done
sed -i '' 's/static let maxFrameRate = 30/static let maxFrameRate = 60/' $T/n60/VideoEncoderTargets.swift
sed 's/@MainActor final class MediaProcessing.*//;s/let ok = /let ok: Any? = /' old.swift | grep -v "^typealias\|^extension\|^import AppKit" > $T/next/main.swift; cp $T/next/main.swift $T/n60/; cp old.swift $T/old/main.swift
cp main.swift lab.swift measure.swift $T/
(cd $T && swiftc -swift-version 5 -O main.swift lab.swift measure.swift VideoEncoder.swift VideoEncoderTargets.swift -o lab 2>&1 | grep -E "error" -A3)
for d in old next n60; do (cd $T/$d && swiftc -swift-version 5 -O *.swift -o ../lab_$d 2>&1 | grep -E "error" -A3); done; ls $T/lab $T/lab_* || exit 1
(cd $T; bash $B/mk.sh $F $PY lights.mov 6 1; bash $B/mk.sh $F $PY fast.mov 2.5 1 120) &
get() { curl -sS --retry 2 -r 0-$(($2 * 3110406 + 200)) https://media.xiph.org/video/derf/y4m/$1.y4m | $F -hide_banner -loglevel error -y -f yuv4mpegpipe -i - -frames:v $2 -c:v libx265 -preset ultrafast -crf 10 -x265-params log-level=error -tag:v hvc1 $T/$3.mov; }
get crowd_run_1080p50 200 crowd & get pedestrian_area_1080p25 150 street & wait; cd $T
$F -hide_banner -loglevel error -y -stream_loop 3 -i lights.mov -c copy long.mov; $F -hide_banner -loglevel error -y -stream_loop 9 -i street.mov -c copy calm60.mov
$F -hide_banner -loglevel error -y -ss 0 -t 4 -i street.mov -vf scale=1280:-2 -c:v libx264 -b:v 1000k lean.mp4
for s in lights crowd street fast long calm60 lean; do [ $s = lean ] && x=mp4 || x=mov; echo "== $s"; ./lab about $s.$x; ./lab ref $s.$x ref_$s.mov | grep FAILED
  for v in old next n60; do echo "$v"; ./lab_$v $s.$x ${s}_$v.mp4 2>&1 | grep -v IOService; done; echo new; ./lab app $s.$x ${s}_new.mp4 | grep -v IOService; done
for q in 0.45 0.50 0.55 0.60; do for s in lights crowd street; do ./lab w $s.mov ${s}_q$q.mp4 q=$q > /dev/null; ./lab w $s.mov ${s}_q${q}m.mp4 q=$q dim=1600 > /dev/null; done; done
for s in lights crowd street; do ./lab w $s.mov ${s}_m8000.mp4 br=8000 lim=1.5 win=1 dim=1600 > /dev/null;  ./lab w $s.mov ${s}_b8000.mp4 br=8000 lim=1.5 win=1 > /dev/null; done
for s in lights crowd street; do echo "=== $s"; $PY $B/measure.py $F ref_$s.mov $(ls ${s}_*.mp4) 2>&1 | grep "^M\|Error"; done
for s in fast; do ./lab score ref_$s.mov $(ls ${s}_*.mp4); done
for f in long_*.mp4 calm60_*.mp4 lean_*.mp4 lean.mp4; do $F -hide_banner -i $f 2>&1 | grep -E "Duration|Video:" | cut -c1-160 | tr '\n' ' '; echo $f; done
./lab sheet pics/a.jpg ref_fast.mov 1.6 400 "Haven now" fast_old.mp4 "next build" fast_next.mp4 "new" fast_new.mp4 "new, 60 frames" fast_n60.mp4
./lab sheet pics/b.jpg ref_street.mov 3 400 "Haven now" street_old.mp4 "next build" street_next.mp4 "new" street_new.mp4
./lab sheet pics/c.jpg ref_crowd.mov 2 400 "Haven now" crowd_old.mp4 "next build" crowd_next.mp4 "new" crowd_new.mp4 "8 Mbps, full size" crowd_b8000.mp4
./lab sheet pics/d.jpg ref_fast.mov 1.6 0 "Haven now" fast_old.mp4 "next build" fast_next.mp4 "new" fast_new.mp4
for n in a b c d; do base64 -i pics/$n.jpg | fold -w 50000 | sed "s/^/PIC $n /"; done
