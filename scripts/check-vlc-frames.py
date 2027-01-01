"""Capture actual Windows libVLC vout callbacks from a generated repeat input. Not an iPad hardware claim."""
if not __debug__:
    raise SystemExit("This test requires Python assertions. Disable -O/PYTHONOPTIMIZE.")
import ctypes as C, time, sys, os
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Tests/Host"))
from vlc_frame_evidence import RV32Frames, rgb_peak

D=Path(os.environ["ProgramFiles"])/"VideoLAN/VLC"
dll_dir=os.add_dll_directory(str(D)); os.environ["VLC_PLUGIN_PATH"]=str(D/"plugins")
lib=C.CDLL(str(D/"libvlc.dll"))
lib.libvlc_get_version.restype=C.c_char_p
print("libVLC",lib.libvlc_get_version().decode(),Path(sys.argv[1]).name)
def api(name,out,*args):
 f=getattr(lib,name); f.restype=out; f.argtypes=list(args); return f
P=C.c_void_p; I=C.c_int; S=C.c_char_p; U=C.c_uint
N=api("libvlc_new",P,I,C.POINTER(S)); newmedia=api("libvlc_media_new_path",P,P,S)
newmp=api("libvlc_media_player_new_from_media",P,P); play=api("libvlc_media_player_play",I,P)
stop=api("libvlc_media_player_stop",None,P); freep=api("libvlc_media_player_release",None,P); freem=api("libvlc_media_release",None,P); free=api("libvlc_release",None,P)
setfmt=api("libvlc_video_set_format",None,P,S,U,U,U)
LOCK=C.CFUNCTYPE(P,P,C.POINTER(P)); UNLOCK=C.CFUNCTYPE(None,P,P,C.POINTER(P)); DISPLAY=C.CFUNCTYPE(None,P,P)
callbacks=api("libvlc_video_set_callbacks",None,P,LOCK,UNLOCK,DISPLAY,P)
options=[b"--intf=dummy",b"--no-video-title-show",b"--no-osd",b"--avcodec-hw=none",b"--aout=dummy",b"--quiet"]
instance=N(len(options),(S*len(options))(*options)); assert instance
media=newmedia(instance,str(Path(sys.argv[1]).resolve()).encode("utf-8")); assert media
mp=newmp(media); assert mp
# Match actual displayed picture tokens to immutable decode samples, not a rotating live buffer.
w,h=32,32; seen=[]
def sample(buf):
 pixels=memoryview(buf).cast("B"); off=(h//2*w+w//2)*4
 return (pixels[off+1],pixels[off],pixels[off+2],rgb_peak(buf))
sensor=RV32Frames(w*h,sample,lambda stamp,values:seen.append((stamp,*values)))
callbacks(mp,*sensor.bind(LOCK,UNLOCK,DISPLAY),None); setfmt(mp,b"RV32",w,h,w*4)
try:
 assert play(mp)==0
 deadline=time.monotonic()+12
 while time.monotonic()<deadline and (not seen or seen[-1][0]-seen[0][0]<8.9):time.sleep(.02)
finally:
 stop(mp); freep(mp); freem(media); free(instance)
sensor.check()
assert len(seen)>120,len(seen)
# Original HEVC fixture ramps green. A new pass drops sharply in green, never to black.
cuts=[i for i in range(1,len(seen)) if seen[i-1][1]-seen[i][1]>50 and seen[i][1]>30]
black=[(i,row) for i,row in enumerate(seen) if row[4]<20]
intervals=[round((seen[i][0]-seen[i-1][0])*1000,1) for i in cuts]
cadence=[round(seen[b][0]-seen[a][0],3) for a,b in zip(cuts,cuts[1:])]
print("frames",len(seen),"cuts",len(cuts),"black",len(black),"cut_intervals_ms",intervals,"pass_seconds",cadence, "range",min(x[1] for x in seen),max(x[1] for x in seen))
assert len(cuts)>=4 and not black
assert all(abs(x-1.7)<.12 for x in cadence)
assert max(intervals)<110, intervals
