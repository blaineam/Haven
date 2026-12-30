#!/bin/bash
# encode.sh folder-of-originals out : each original through Haven's own encoder, old and new, on Apple's hardware
set -u; B="$(cd "$(dirname "$0")" && pwd)"; I="$1"; O="$2"; T=/tmp/vq; mkdir -p $T "$O"
swiftc -swift-version 5 -O "$B"/encoder/*.swift -o $T/new 2>&1 | grep -A3 error: & swiftc -swift-version 5 -O "$B"/released/*.swift -o $T/old 2>&1 | grep -A3 error: & swiftc -swift-version 5 -O "$B"/lab/*.swift -o $T/lab 2>&1 | grep -A3 error: &
(python3 -m venv $T/v && $T/v/bin/pip -q install numpy opencv-python-headless imageio-ffmpeg 2>&1 | grep -v notice) & wait; ls $T/new $T/old $T/lab || exit 1
F=$($T/v/bin/python -c "import imageio_ffmpeg as i;print(i.get_ffmpeg_exe())")
for f in "$I"/*.mov; do n=$(basename "$f" .mov); echo "== $n"; $T/lab about "$f"
  $T/old "$f" "$O/$n-old.mp4" 2>&1 | grep -v IOService; $T/new "$f" "$O/$n-free.mp4" 2>&1 | grep -v IOService; $T/new "$f" "$O/$n-high.mp4" high 2>&1 | grep -v IOService
  $T/lab ref "$f" $T/r30.mov > /dev/null 2>&1; $T/lab ref "$f" $T/r60.mov fps=60 > /dev/null 2>&1
  $T/v/bin/python "$B/measure.py" "$F" $T/r30.mov "$O/$n-old.mp4" "$O/$n-free.mp4" 2>&1 | grep "^M\|Error"; $T/v/bin/python "$B/measure.py" "$F" $T/r60.mov "$O/$n-high.mp4" "$O/$n-free.mp4" 2>&1 | grep "^M\|Error" | sed 's/^/60 /'
  $T/lab sheet "$O/$n-sheet.jpg" $T/r30.mov 1.5 420 old "$O/$n-old.mp4" free "$O/$n-free.mp4" high "$O/$n-high.mp4"
  "$F" -hide_banner -loglevel error -y -i $T/r60.mov -c:v libx264 -preset slow -crf 17 -pix_fmt yuv420p -movflags +faststart -an "$O/$n-original.mp4"
  $T/lab ref "$O/$n-high.mp4" $T/h30.mov > /dev/null 2>&1; $T/v/bin/python "$B/measure.py" "$F" $T/r30.mov $T/h30.mov 2>&1 | grep "^M" | sed "s/^/high at 30 /"
  for v in old free high; do "$F" -hide_banner -i "$O/$n-$v.mp4" 2>&1 | grep Video: | cut -c1-200; done; done 2>&1 | tee "$O/numbers.txt"; rm -f "$O"/*.sb-*; ls -la "$O"
