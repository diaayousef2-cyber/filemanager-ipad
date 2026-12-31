#!/bin/sh
# WebM fixtures: test pictures and tones in the forms the web's players use (FFMPEG=path to override).
# Output: Tests/Fixtures/Streams/webm (about 300 KB). Committed, so tests never need ffmpeg.
set -e
FF=${FFMPEG:-ffmpeg}
case "$FF" in /*) ;; */*) FF="$PWD/$FF" ;; esac
cd "$(dirname "$0")/webm"
encode() { "$FF" -hide_banner -loglevel error -y "$@"; }
V="-f lavfi -i testsrc2=size=320x180:rate=30:duration=4"
S="-f lavfi -i sine=frequency=440:sample_rate=48000:duration=4"
VP9="-c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 120k -g 30 -pix_fmt yuv420p"
encode $V $VP9 -an video.webm
encode $S -c:a libopus -b:a 32k -ac 2 -vn sound.webm
encode -f lavfi -i testsrc2=size=160x90:rate=30:duration=4 $VP9 -an small.webm
encode $V $S $VP9 -c:a libopus -b:a 32k -live 1 -f webm live.webm
encode $V $S -c:v libsvtav1 -preset 12 -crf 50 -g 30 -c:a libopus -b:a 32k av1.webm
encode $V $S -c:v libvpx -deadline realtime -cpu-used 8 -b:v 120k -g 30 -c:a libvorbis vp8-vorbis.webm
encode $V $VP9 -an -movflags +frag_keyframe+empty_moov+default_base_moof -f mp4 vp9-fragments.mp4
encode $V $S -c:v libx264 -preset veryfast -b:v 120k -g 30 -pix_fmt yuv420p -c:a aac -b:a 48k -movflags +frag_keyframe+empty_moov+default_base_moof -f mp4 fragments.mp4
