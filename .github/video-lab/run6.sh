#!/bin/bash
# Short, very busy clips: is high quality (60 frames) softer than free, and what is better at the same size? Made-up and public clips only.
cd "$(dirname "$0")"; B=$PWD; T=/tmp/vq; mkdir -p $T/pics; PY=$T/venv/bin/python; APP=../../apple/HavenApp
python3 -m venv $T/venv && $T/venv/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | tail -1; F=$($PY -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())")
cp main.swift lab.swift measure.swift $APP/VideoEncoder*.swift $APP/EncodeWatch.swift $T/; (echo "import Foundation"; sed -n '/^enum EncodingRoute/,/^}/p;/^struct VideoPieces/,/^}/p' $APP/PostingPlan.swift; echo 'enum HavenLog { static func sync(_ s: String) { print(s) } }') > $T/plan.swift
(cd $T && swiftc -swift-version 5 -O main.swift lab.swift measure.swift VideoEncoder*.swift EncodeWatch.swift plan.swift -o lab 2>&1 | grep error -A3); ls $T/lab || exit 1
X="-c:v libx265 -preset ultrafast -crf 10 -x265-params log-level=error -tag:v hvc1"
(cd $T; bash $B/mk.sh $F $PY lights.mov 4 1 60) &
($PY ground.py 3 60 shaky | $F -hide_banner -loglevel error -y -f rawvideo -pix_fmt rgb24 -s 1080x1920 -r 60 -i - -vf "scale=out_color_matrix=bt709:out_range=tv" -colorspace bt709 -color_primaries bt709 -color_trc bt709 $X -pix_fmt yuv420p10le $T/shaky.mov) &
get() { curl -sS --retry 2 -r 0-$(($2 * 3110406 + 200)) https://media.xiph.org/video/derf/y4m/$1.y4m | $F -hide_banner -loglevel error -y -f yuv4mpegpipe -i - -frames:v $2 $X $T/$3.mov || echo "no $1"; }
get in_to_tree_1080p50 200 tree & get crowd_run_1080p50 200 crowd & get park_joy_1080p50 200 park & wait; cd $T; ls -la *.mov
for s in lights shaky tree crowd park; do [ -f $s.mov ] || continue; echo "== $s"
  ./lab ref $s.mov ref_$s.mov | grep FAILED; ./lab ref $s.mov ref60_$s.mov fps=60 | grep FAILED
  ./lab app $s.mov ${s}_free.mp4 | grep -v IOS; ./lab app $s.mov ${s}_high.mp4 high | grep -v IOS; ./lab about ${s}_free.mp4; ./lab about ${s}_high.mp4
  for d in 1920 1600 1280; do ./lab w $s.mov ${s}_60b$d.mp4 br=6400 lim=1.5 win=1 dim=$d fps=60 > /dev/null; ./lab w $s.mov ${s}_30b$d.mp4 br=6400 lim=1.5 win=1 dim=$d > /dev/null; done; ./lab w $s.mov ${s}_60q.mp4 q=0.55 fps=60 > /dev/null; ./lab w $s.mov ${s}_30q.mp4 q=0.55 > /dev/null; ls -l ${s}_60q.mp4 ${s}_30q.mp4 | awk '{print $5,$9}'
  h=ref_; [ "$($F -hide_banner -i ${s}_high.mp4 2>&1 | grep -c -E ' (50|59.9[0-9]*|60) fps')" = 1 ] && h=ref60_
  echo "M30"; $PY $B/measure.py $F ref_$s.mov ${s}_free.mp4 ${s}_30b*.mp4 ${s}_30q.mp4 $([ $h = ref_ ] && echo ${s}_high.mp4) 2>&1 | grep "^M\|Error"; echo "M60"; $PY $B/measure.py $F ref60_$s.mov ${s}_60b*.mp4 ${s}_60q.mp4 $([ $h = ref60_ ] && echo ${s}_high.mp4) 2>&1 | grep "^M\|Error"
  ./lab sheet pics/$s.jpg ref_$s.mov 1.6 400 free ${s}_free.mp4 "high new" ${s}_high.mp4 "high before" ${s}_60b1600.mp4 "60, 1280" ${s}_60b1280.mp4
done
for s in lights crowd park shaky; do base64 -i pics/$s.jpg | fold -w 50000 | sed "s/^/PIC $s /"; done
