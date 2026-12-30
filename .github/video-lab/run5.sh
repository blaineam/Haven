#!/bin/bash
# How few bits does shaky footage of grass and gravel need? And what did the build before do to it? Made-up and public clips only.
cd "$(dirname "$0")"; B=$PWD; T=/tmp/vq; mkdir -p $T/pics $T/next; PY=$T/venv/bin/python; APP=../../apple/HavenApp
python3 -m venv $T/venv && $T/venv/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | tail -1
F=$($PY -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())")
O=$(cat old-commit); git fetch -q --depth 1 origin $O
for f in VideoEncoder VideoEncoderTargets; do git show $O:apple/HavenApp/$f.swift > $T/next/$f.swift; done
sed 's/@MainActor final class MediaProcessing.*//;s/let ok = /let ok: Any? = /' old.swift | grep -v "^typealias\|^extension\|^import AppKit" > $T/next/main.swift
cp main.swift lab.swift measure.swift $APP/VideoEncoder.swift $APP/VideoEncoderPieces.swift $APP/VideoEncoderTargets.swift $T/; sed -n '/^enum EncodingRoute/,/^}/p;/^struct VideoPieces/,/^}/p' $APP/PostingPlan.swift > $T/plan.swift; sed -i '' '1i\
import Foundation
' $T/plan.swift
(cd $T && swiftc -swift-version 5 -O *.swift -o lab 2>&1 | grep -E "error" -A3)
(cd $T/next && swiftc -swift-version 5 -O *.swift -o ../lab_next 2>&1 | grep -E "error" -A3); ls $T/lab $T/lab_next || exit 1
X="-c:v libx265 -preset superfast -crf 12 -x265-params log-level=error -tag:v hvc1 -pix_fmt yuv420p10le"
for k in shaky calm; do $PY ground.py 6 30 $k | $F -hide_banner -loglevel error -y -f rawvideo -pix_fmt rgb24 -s 1080x1920 -r 30 -i - -vf "scale=out_color_matrix=bt709:out_range=tv" -colorspace bt709 -color_primaries bt709 -color_trc bt709 $X $T/$k.mov; done
get() { curl -sS --retry 2 -r 0-$(($2 * 3110406 + 200)) https://media.xiph.org/video/derf/y4m/$1.y4m | $F -hide_banner -loglevel error -y -f yuv4mpegpipe -i - -frames:v $2 $X $T/$3.mov || echo "no $1"; }
get tractor_1080p25 125 tractor & get crowd_run_1080p50 200 crowd & wait; cd $T; ls -la *.mov
for s in shaky calm; do $F -hide_banner -loglevel error -y -stream_loop 4 -i $s.mov -f lavfi -t 30 -i "anoisesrc=a=.05" -map 0:v -map 1:a -c:v copy -tag:v hvc1 -c:a aac -b:a 192k -shortest ${s}_long.mov; ./lab about ${s}_long.mov
  echo "OLD $s"; ./lab_next ${s}_long.mov ${s}_long_next.mp4 2>&1 | grep -v IOS; ls -l ${s}_long_next.mp4; ./lab about ${s}_long_next.mp4; ./lab app ${s}_long.mov ${s}_long_new.mp4 | grep -v IOS; ./lab about ${s}_long_new.mp4; done
for s in shaky calm tractor crowd; do ./lab ref $s.mov ref_$s.mov | grep FAILED; ./lab app $s.mov ${s}_new.mp4 | grep -v IOS
  for b in 1600 2000 2600 3200 4000 5000 8000; do for d in 1920 1600 1280; do ./lab w $s.mov ${s}_b${b}_$d.mp4 br=$b lim=1.5 win=1 dim=$d > /dev/null; done; done; ./lab w $s.mov ${s}_q47.mp4 q=0.47 > /dev/null; ./lab w $s.mov ${s}_q40.mp4 q=0.40 > /dev/null
  ./lab w $s.mov ${s}_crushed.mp4 br=300 lim=1.1 win=3 dim=1280 > /dev/null
  echo "=== $s"; $PY $B/measure.py $F ref_$s.mov ${s}_*0.mp4 ${s}_q*.mp4 ${s}_new.mp4 ${s}_crushed.mp4 2>&1 | grep "^M\|Error"; $PY $B/kept.py $F ref_$s.mov ${s}_*0.mp4 ${s}_q*.mp4 ${s}_new.mp4 ${s}_crushed.mp4; done
for s in shaky calm crowd; do ./lab sheet pics/$s.jpg ref_$s.mov 3 400 "0.3" ${s}_crushed.mp4 "2.6 1600" ${s}_b2600_1600.mp4 "3.2 1600" ${s}_b3200_1600.mp4 "4.0 full" ${s}_b4000_1920.mp4 "5.2 now" ${s}_new.mp4; base64 -i pics/$s.jpg | fold -w 50000 | sed "s/^/PIC $s /"; done
