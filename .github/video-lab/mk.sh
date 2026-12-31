#!/bin/bash
# mk.sh ffmpeg python out seconds [start] [fps]
"$2" "$(dirname "$0")/scene.py" "$4" "${6:-30}" "${5:-0}" | "$1" -hide_banner -loglevel error -y -f rawvideo -pix_fmt rgb48le -s 1080x1920 -r "${6:-30}" -i - -f lavfi -t "$4" -i "sine=330" \
 -vf "scale=out_color_matrix=bt2020:out_range=tv,format=yuv420p10le" -c:v libx265 -preset veryfast -crf 12 -x265-params "colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:log-level=error" \
 -colorspace bt2020nc -color_primaries bt2020 -color_trc arib-std-b67 -tag:v hvc1 -c:a aac "$3"
