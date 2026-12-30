#!/bin/bash
# pack.sh ffmpeg frames out.mov : the scene as a phone would hand it over, with a camera's grain, before any of Haven's compression
"$1" -hide_banner -loglevel error -y -framerate 60 -i "$2/%04d.png" -vf "noise=c0s=3:c0f=t+u:c1s=2:c1f=t+u:c2s=2:c2f=t+u:all_seed=11,scale=out_color_matrix=bt709:out_range=tv,format=yuv422p10le" \
 -c:v prores_ks -profile:v 3 -vendor apl0 -color_primaries bt709 -color_trc bt709 -colorspace bt709 "$3"
