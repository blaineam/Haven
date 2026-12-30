#!/bin/bash
# everything, one after another; nothing here is anybody's own video
cd "$(dirname "$0")"; B=$PWD; T=/tmp/vq; mkdir -p $T/pics; PY=$T/venv/bin/python
python3 -m venv $T/venv && $T/venv/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | tail -1
F=$($PY -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())"); $F -hide_banner -filters 2>/dev/null | grep -c libvmaf
$F -hide_banner -encoders 2>/dev/null | grep -q libx265 || { brew install ffmpeg 2>&1 | tail -1; F=$(brew --prefix)/bin/ffmpeg; }
sw_vers | tr '\n' ' '; sysctl -n machdep.cpu.brand_string hw.ncpu | tr '\n' ' '; echo
APP=../../apple/HavenApp
perl -pe 's/^(\s*)(aim = aim\.lowered\(got: got\))/$1$2; print("  over: \\(got \/ 1000) kbps, now asks for \\(aim.bitrate \/ 1000) at \\(Int(aim.maxDimension))")/' $APP/VideoEncoder.swift > $T/VideoEncoder.swift
cp main.swift lab.swift measure.swift $APP/VideoEncoderTargets.swift $T/
(cd $T && swiftc -swift-version 5 -O main.swift lab.swift measure.swift VideoEncoder.swift VideoEncoderTargets.swift -o lab 2>&1 | grep -E "error" -A3); ls -la $T/lab || exit 1
# the encoder people have today (2.4.4), which kept every frame of a 120 fps clip
git show origin/main:apple/HavenApp/VideoEncoder.swift > /dev/null 2>&1 || git fetch -q --depth 1 origin main:refs/remotes/origin/main
mkdir -p $T/old; for f in VideoEncoder VideoEncoderTargets; do git show origin/main:apple/HavenApp/$f.swift > $T/old/$f.swift; done
perl -pi -e 's/^(\s*)(aim = max\(300_000.*)$/$1$2; print("  over: \\(got \/ 1000) kbps, now asks for \\(aim \/ 1000)")/' $T/old/VideoEncoder.swift; cp old.swift $T/old/main.swift
(cd $T/old && swiftc -swift-version 5 -O *.swift -o ../labold 2>&1 | grep -E "error" -A3); ls -la $T/labold
(cd $T; bash $B/mk.sh $F $PY lights.mov 6 1; bash $B/mk.sh $F $PY fast.mov 2.5 1 120) &
get() { curl -sS --retry 2 -r 0-$(($2 * 3110406 + 200)) https://media.xiph.org/video/derf/y4m/$1.y4m | $F -hide_banner -loglevel error -y -f yuv4mpegpipe -i - -frames:v $2 -c:v libx265 -preset ultrafast -crf 10 -x265-params log-level=error -tag:v hvc1 $T/$3.mov; }
get crowd_run_1080p50 200 crowd & get pedestrian_area_1080p25 150 street & wait
$F -hide_banner -loglevel error -y -stream_loop 3 -i $T/lights.mov -c copy $T/long.mov
ls -la $T/*.mov; cd $T
./lab caps; ./lab caps hevc
for s in lights crowd street; do ./lab ref $s.mov ref_$s.mov; done
echo "=== a 120 fps clip: the released encoder, then the new one"
./labold fast.mov fast_released.mp4; ./lab app fast.mov fast_new.mp4; for b in 3500 5000 8000; do ./lab w fast.mov fast_30_$b.mp4 br=$b lim=1.5 win=1; ./lab w fast.mov fast_60_$b.mp4 br=$b lim=1.5 win=1 fps=60; done; ./lab cut fast.mov cut.mov 1 && ./lab about cut.mov; ./lab ref fast.mov ref_fast.mov
$F -hide_banner -loglevel error -y -i fast_released.mp4 -vf "select=not(mod(n\,4)),setpts=N/30/TB" -r 30 -c:v libx264 -qp 0 -preset ultrafast fast_released_30.mkv
for f in fast_released.mp4 fast_new.mp4; do $F -hide_banner -i $f 2>&1 | grep -E "Video:|Duration"; done
./lab score ref_fast.mov fast_released.mp4 fast_new.mp4 fast_30_*.mp4 fast_60_*.mp4
$PY $B/measure.py $F ref_fast.mov fast_released_30.mkv fast_new.mp4 fast_30_*.mp4
echo "=== the app as it is"
for s in lights crowd street long; do echo "$s"; ./lab app $s.mov ${s}_app.mp4; done
echo "=== others"
while read -r name how opts; do for s in lights crowd street; do echo "$s $name $how $opts"; ./lab $how $s.mov ${s}_$name.mp4 $opts 2>&1 | cut -c1-300; done; done < $B/variants.txt
for s in lights crowd street; do echo "=== $s"; $PY $B/measure.py $F ref_$s.mov $(ls ${s}_*.mp4); done
echo "=== the same without ffmpeg (what the Mac script uses)"
for s in lights street; do ./lab score ref_$s.mov ${s}_app.mp4 ${s}_b2400.mp4 ${s}_b5000.mp4 ${s}_b10000.mp4 ${s}_s3500.mp4; done
./lab about fast.mov; ./lab middle fast.mov
./lab sheet pics/sheet1.jpg ref_lights.mov 2.5 400 today lights_app.mp4 "3.5 Mbps" lights_b3500.mp4 "7 Mbps" lights_b7000.mp4
./lab sheet pics/sheet0.jpg ref_lights.mov 2.5 0 today lights_app.mp4 "7 Mbps" lights_b7000.mp4
for n in sheet0 sheet1; do base64 -i pics/$n.jpg | fold -w 50000 | sed "s/^/PIC $n /"; done
echo "=== pictures"
pic() { $F -hide_banner -loglevel error -y -ss ${5:-2.5} -i $2 -vf "scale=$4:flags=bicubic,crop=$3" -frames:v 1 -c:v mjpeg -q:v 4 -pix_fmt yuvj420p pics/$1.jpg; base64 -i pics/$1.jpg | fold -w 50000 | sed "s/^/PIC $1 /"; }
for v in ref app b2400 b3500 b5000 b7000 s3500 q50 hevc3500; do for s in lights street; do f=${s}_$v.mp4; [ $v = ref ] && f=ref_$s.mov
  if [ $s = lights ]; then pic ${s}_$v $f 720:900:180:300 1080:1920; else pic ${s}_$v $f 900:720:500:200 1920:1080; fi; done; done
for v in ref new released_30; do f=fast_$v.mp4; [ $v = ref ] && f=ref_fast.mov; [ $v = released_30 ] && f=fast_$v.mkv; pic fast_$v $f 720:900:180:300 1080:1920 1.8; done
