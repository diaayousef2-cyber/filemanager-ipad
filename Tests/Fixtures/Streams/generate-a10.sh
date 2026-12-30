#!/bin/bash
# A10 stream fixtures: small real HLS/DASH streams made with ffmpeg (FFMPEG=path to override).
#   bash Tests/Fixtures/Streams/generate-a10.sh
# Output: Tests/Fixtures/Streams/a10 (about 1 MB). Committed, so tests never need ffmpeg.
set -euo pipefail
FF=${FFMPEG:-ffmpeg}
case "$FF" in /*) ;; */*) FF="$PWD/$FF" ;; esac
cd "$(dirname "$0")"
# Generate out of place: a missing encoder or interrupted conversion must not empty
# the checked-in fixture set. Keep the old tree if publication cannot complete.
target="$PWD/a10"
stage=$(mktemp -d "$PWD/.a10-stage.XXXXXX")
cleanup() {
  if [[ -e "$stage/previous" && ! -e "$target" ]]; then
    mv -- "$stage/previous" "$target" || return
  fi
  if [[ ! -e "$stage/previous" ]]; then rm -rf -- "$stage"; else printf 'Previous fixtures retained at %s\n' "$stage/previous" >&2; fi
}
trap cleanup EXIT
mkdir "$stage/new"
cd "$stage/new"
V=(-f lavfi -i testsrc2=size=160x90:rate=30)
A=(-f lavfi -i sine=frequency=440:sample_rate=48000)
ENC=(-c:v libx264 -pix_fmt yuv420p -profile:v high -preset veryfast -b:v 150k -g 60 -bf 2)
mkdir -p h264ts hevcts fmp4 fmp4clock dash ac3ts mp2ts aes a b master/v1 master/v2 master/audio master/subs
"$FF" -v error "${V[@]}" "${A[@]}" -t 6 "${ENC[@]}" -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'h264ts/s%03d.ts' h264ts/index.m3u8
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -x265-params log-level=error:keyint=60:bframes=3 -b:v 100k -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'hevcts/s%03d.ts' hevcts/index.m3u8
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 "${ENC[@]}" -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_type fmp4 -hls_fmp4_init_filename init.mp4 -hls_segment_filename 'fmp4/s%03d.m4s' fmp4/index.m3u8
# Wall-clock fragment times as live packagers write them: 1.7e9 s at a 10 MHz video timescale.
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 "${ENC[@]}" -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_type fmp4 -hls_segment_options "video_track_timescale=10000000" -hls_fmp4_init_filename init.mp4 -hls_segment_filename 'fmp4clock/s%03d.m4s' fmp4clock/index.m3u8
python3 - <<'PATCH'
import glob, struct
scales, epoch = {1: 10_000_000, 2: 48_000}, 1_700_000_000
for name in sorted(glob.glob('fmp4clock/s*.m4s')):
    data = bytearray(open(name, 'rb').read())
    at = data.find(b'tfhd')
    while at != -1:
        track = struct.unpack('>I', data[at + 8:at + 12])[0]
        tfdt = data.find(b'tfdt', at)
        assert data[tfdt + 4] == 1, 'tfdt must be 64-bit'
        value = struct.unpack('>Q', data[tfdt + 8:tfdt + 16])[0] + epoch * scales[track]
        data[tfdt + 8:tfdt + 16] = struct.pack('>Q', value)
        at = data.find(b'tfhd', tfdt)
    open(name, 'wb').write(data)
PATCH
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 -map 0:v -map 1:a "${ENC[@]}" -c:a aac -b:a 48k -f dash -seg_duration 2 -use_template 1 -use_timeline 1 -init_seg_name 'init-$RepresentationID$.m4s' -media_seg_name 'seg-$RepresentationID$-$Number%03d$.m4s' dash/manifest.mpd
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 "${ENC[@]}" -c:a ac3 -b:a 96k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'ac3ts/s%03d.ts' ac3ts/index.m3u8
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 "${ENC[@]}" -c:a mp2 -b:a 64k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'mp2ts/s%03d.ts' mp2ts/index.m3u8
printf '0123456789abcdef' > aes/key.bin
printf 'key.bin\naes/key.bin\n000102030405060708090a0b0c0d0e0f\n' > aes/keyinfo
"$FF" -v error "${V[@]}" "${A[@]}" -t 4 "${ENC[@]}" -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_key_info_file aes/keyinfo -hls_segment_filename 'aes/s%03d.ts' aes/index.m3u8
rm aes/keyinfo
"$FF" -v error "${V[@]}" "${A[@]}" -t 2 "${ENC[@]}" -c:a aac -b:a 48k -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'a/s%03d.ts' a/index.m3u8
"$FF" -v error -f lavfi -i testsrc=size=160x90:rate=25 -f lavfi -i sine=frequency=880:sample_rate=48000 -t 2 -c:v libx264 -pix_fmt yuv420p -b:v 120k -g 25 -c:a aac -b:a 48k -output_ts_offset 50 -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'b/s%03d.ts' b/index.m3u8
# A master playlist: two video qualities without sound, one audio rendition, WebVTT subtitles.
"$FF" -v error "${V[@]}" -t 4 -c:v libx264 -pix_fmt yuv420p -b:v 150k -g 60 -an -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'master/v1/s%03d.ts' master/v1/index.m3u8
"$FF" -v error -f lavfi -i testsrc2=size=96x54:rate=30 -t 4 -c:v libx264 -pix_fmt yuv420p -b:v 60k -g 60 -an -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'master/v2/s%03d.ts' master/v2/index.m3u8
"$FF" -v error "${A[@]}" -t 4 -c:a aac -b:a 48k -vn -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'master/audio/s%03d.ts' master/audio/index.m3u8
for i in 0 1; do
  printf 'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n\n00:00:0%d.200 --> 00:00:0%d.800\nLine %d\n' $((i*2)) $((i*2+1)) $i > master/subs/s00$i.vtt
done
printf '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:2,\ns000.vtt\n#EXTINF:2,\ns001.vtt\n#EXT-X-ENDLIST\n' > master/subs/index.m3u8
cat > master/master.m3u8 <<'M3U'
#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,CHANNELS="1",URI="audio/index.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,URI="subs/index.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=220000,AVERAGE-BANDWIDTH=200000,RESOLUTION=160x90,FRAME-RATE=30,CODECS="avc1.64000b,mp4a.40.2",AUDIO="aac",SUBTITLES="subs"
v1/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=110000,RESOLUTION=96x54,CODECS="avc1.64000a,mp4a.40.2",AUDIO="aac",SUBTITLES="subs"
v2/index.m3u8
M3U
"$FF" -v error "${A[@]}" -t 4 -c:a aac -b:a 48k -f adts packed.adts
du -sh .
cd "$stage"
if [[ -e "$target" ]]; then mv -- "$target" "$stage/previous"; fi
mv -- "$stage/new" "$target"
rm -rf -- "$stage/previous"
