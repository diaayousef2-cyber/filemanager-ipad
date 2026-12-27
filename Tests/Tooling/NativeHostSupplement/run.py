#!/usr/bin/env python3
"""GitHub Linux only. Opt-in, publisher-curated tests through the shipping Swift download engine."""
import argparse, concurrent.futures, datetime as dt, hashlib, importlib.util, json, math, os, pathlib, re
import shutil, subprocess, sys, tempfile, threading, time
from fractions import Fraction

HERE = pathlib.Path(__file__).resolve().parent
ADAPTER_FILES = ("NativeSiteHost.swift", "fixtures.json", "run.py")
CANDIDATE = {
    "App/Downloads/Engine/StreamBodyWindow.swift":"6b9cadee6747a6fc581563e36d1625bcb805b707ebf2c365739a37cb782710f1",
    "App/Downloads/Engine/StreamInspector.swift":"750ec9bc3f60c8d32849e80810cfe820ba83b50efec987d081cc40172fc14ea6",
    "App/Downloads/Engine/StreamTransfer+Pieces.swift":"b294010ca87c71e61830aa6b45a3cae9107c0e53df388a94c92fc9dd5d87b6f8",
    "Packages/FileManagerCore/Sources/FileManagerCore/DownloadPolicy.swift":"e968332d67ccacaa5ba2e008bec33e2256e1529e7aea7acb19d9417318058dac",
}
def write(path,obj):
    temp=path.with_name(path.name+".tmp")
    temp.write_text(json.dumps(obj,indent=2,ensure_ascii=True,allow_nan=False)+"\n",encoding="utf8")
    temp.replace(path)
def now():
    return dt.datetime.now(dt.timezone.utc).isoformat()
def sha(path):
    with open(path,"rb") as fd:
        h=hashlib.sha256()
        for chunk in iter(lambda: fd.read(1<<20),b""): h.update(chunk)
    return h.hexdigest()
def git(root,*args):
    return subprocess.check_output(["git","-C",str(root),*args],text=True,stderr=subprocess.STDOUT).strip()
def build(root,ev,jobs):
    # Stage like the commit's own harness; edit ONLY its generated, dedicated build output.
    out=root/"build"/"native-site-transport-host-supplement"
    os.environ["FM_HOST_OUT"]=str(out)
    spec=importlib.util.spec_from_file_location("native_audit_baseline_host",root/"scripts"/"host-swift-check.py")
    h=importlib.util.module_from_spec(spec);spec.loader.exec_module(h)
    if h.ROOT!=root or h.OUT!=out: raise RuntimeError("different host checkout/build folder")
    h.validate_output(out); (out/"Sources").mkdir(parents=True,exist_ok=True);h.prepare(["downloads"])
    folder=out/"Sources"/"DownloadChecks"
    entry=folder/"DownloadChecks.swift"
    src=entry.read_text(encoding="utf8")
    gate='        if wanted == "parts"'
    if src.count(gate)!=1: raise RuntimeError("unknown host main; not running sites")
    src=src.replace(gate,'        if wanted == "public-site-audit" { let code = await runNativeHostSiteAudit(); exit(code) }\n'+gate,1)
    entry.write_text(src,encoding="utf8")
    swift_file=HERE/"NativeSiteHost.swift"
    (folder/"DownloadNativePublicSiteAudit.swift").write_text(h.located(swift_file,swift_file.read_text(encoding="utf8"),"@testable import FileManagerCore\n"),encoding="utf8")
    generated=sorted(p for p in (out/"Sources").rglob("*") if p.is_file())
    write(ev/"compiled-inputs.json",{p.relative_to(out).as_posix():sha(p) for p in generated})
    cmd=[h.find_swift(),"build","-c","release","--package-path",str(out),"--jobs",str(jobs)]
    print("Building exact Downloads host target; no media or site check before successful build.",flush=True)
    result=subprocess.run(cmd+["--product","DownloadChecks"],cwd=out)
    if result.returncode: raise RuntimeError("Swift build failed (%d); ALL unstarted sites NOT RUN"%result.returncode)
    path=pathlib.Path(subprocess.check_output(cmd+["--show-bin-path"],cwd=out,text=True).strip().splitlines()[-1])/"DownloadChecks"
    if not path.is_file(): raise RuntimeError("missing verified host executable")
    return path
def decode_receipt(file,f,meta):
    # All decoding is strictly local on the exact file published by the app's PublicStore.
    n=file.stat().st_size
    if n!=meta["bytes"] or not 0<n<=f["limit"]: raise ValueError("published byte count does not match observation")
    h=sha(file)
    facts={"bytes":n,"sha256":h}
    if "sha256" in f and h!=f["sha256"]: raise ValueError("independent publisher SHA-256 mismatch")
    if "priorOutputSHA256" in f:
        facts["matchesHistoricalSourceDigest"]=(h==f["priorOutputSHA256"])
        if not facts["matchesHistoricalSourceDigest"]: raise ValueError("original file differs from pinned no-music fixture")
    if "gitBlob" in f:
        blob=hashlib.sha1(("blob %d\0"%n).encode())
        with file.open("rb") as fd:
            for chunk in iter(lambda:fd.read(1<<18),b""):blob.update(chunk)
        facts["gitBlob"]=blob.hexdigest()
        if facts["gitBlob"]!=f["gitBlob"]: raise ValueError("independent publisher Git blob mismatch")
    inp=str(file)
    probe=subprocess.run(["ffprobe","-v","error","-protocol_whitelist","file,pipe","-show_entries",
        "format=duration:stream=index,codec_type,width,height,start_time,duration,avg_frame_rate","-of","json",inp],
        capture_output=True,text=True,timeout=30)
    if probe.returncode: raise ValueError("ffprobe could not read published output: "+probe.stderr[-350:])
    p=json.loads(probe.stdout);streams=p.get("streams",[]);v=[s for s in streams if s.get("codec_type")=="video"];a=[s for s in streams if s.get("codec_type")=="audio"]
    if len(v)!=1 or f.get("audio") is not None and len(a)!=f["audio"]: raise ValueError("wrong saved tracks: video=%s audio=%s"%(len(v),len(a)))
    video=v[0]
    dur=float(p.get("format",{}).get("duration",video.get("duration",0)))
    if not math.isfinite(dur) or dur<=0: raise ValueError("invalid or missing saved duration")
    src=f.get("expectedSeconds") or meta.get("expectedSeconds")
    if src is not None and abs(dur-src)>max(.75,min(3,.006*src)): raise ValueError("wrong saved duration: %s vs %s"%(dur,src))
    if f.get("height") and video.get("height")!=f["height"]:raise ValueError("wrong saved height")
    if f.get("width") and video.get("width")!=f["width"]:raise ValueError("wrong saved width")
    if min(int(video.get("width",0)),int(video.get("height",0)))<=0:raise ValueError("no picture dimensions")
    try: fps=float(Fraction(video.get("avg_frame_rate","0/1")))
    except (ValueError,ZeroDivisionError):fps=0
    try: start=float(video.get("start_time","0"))
    except ValueError: start=0
    target=max(0,min(dur,src or dur)-.5)
    tol=max(.35,min(1.3,1.10/fps if fps>0 else .55)); edge=max(0,target-tol)
    # Accurate input seek near EOF, keep presentation timestamps. select one actual
    # local decoded frame in the final window, not a packet/keyframe table or header.
    vf="select=gte(t\\,%.9f),scale=w=128:h=128:force_original_aspect_ratio=decrease,showinfo"%(start+edge)
    cmd=["ffmpeg","-hide_banner","-nostdin","-nostats","-loglevel","info","-protocol_whitelist","file,pipe",
         "-copyts","-ss","%.6f"%max(0,edge-1.25),"-threads","2","-i",inp,"-map","0:v:0","-an","-sn","-dn",
         "-vf",vf,"-frames:v","1","-c:v","rawvideo","-threads","1","-fps_mode","passthrough","-f","framehash","-hash","sha256","pipe:1"]
    dec=subprocess.run(cmd,capture_output=True,text=True,timeout=90)
    rows=[l for l in dec.stdout.splitlines() if l.strip() and not l.startswith("#")]
    times=re.findall(r'\bn:\s*\d+\s+pts:\s*-?\d+\s+pts_time:\s*([-+\d.eE]+)',dec.stderr)
    if dec.returncode or len(rows)!=1 or not times or not re.search(r'\b[0-9a-fA-F]{64}\s*$',rows[0]):
        raise ValueError("late frame not decoded (no pixel framehash/PTS); "+dec.stderr[-240:])
    pts=float(times[0])-start
    if not math.isfinite(pts) or pts<edge-.015 or pts>target+tol+.1: raise ValueError("decoded picture outside final window: %s vs %s"%(pts,target))
    facts.update(seconds=dur,referenceSeconds=src,videoTracks=len(v),audioTracks=len(a),width=video["width"],height=video["height"],
                 lateTargetSeconds=target,lateDecodedSeconds=pts,lateFrameSHA256=rows[0].split(",")[-1].strip().lower())
    return facts
def main():
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument("--root",type=pathlib.Path,default=pathlib.Path.cwd())
    ap.add_argument("--evidence",type=pathlib.Path,required=True,help="new, nonexisting result folder; no published media retained")
    ap.add_argument("--site",action="append",default=[],help="repeat to select explicit supplemental site IDs")
    ap.add_argument("--slice",help="1-based N/M round-robin slice (e.g. 1/3); never changes original 50-site denominator")
    ap.add_argument("--jobs",type=int,choices=(1,2,3),default=1);ap.add_argument("--build-jobs",type=int,default=3)
    args=ap.parse_args()
    if not sys.platform.startswith("linux") or os.environ.get("GITHUB_ACTIONS")!="true" or os.environ.get("FM_NATIVE_DOWNLOAD_LIVE")!="1":
        ap.error("per user scope: run only on GitHub Linux with explicit FM_NATIVE_DOWNLOAD_LIVE=1")
    for helper in ("swift","git","ffmpeg","ffprobe"):
        if not shutil.which(helper):ap.error("required runner tool unavailable: "+helper)
    root=args.root.resolve();ev=args.evidence.resolve()
    if ev.exists():ap.error("choose a NEW evidence folder; previous evidence will not be overwritten")
    data=json.loads((HERE/"fixtures.json").read_text(encoding="utf8"));sites=data["sites"];byid={x["id"]:x for x in sites}
    if len(sites)!=5 or len(byid)!=5 or len(sites)+len(data["excluded"])!=5:ap.error("unexpected supplemental matrix")
    if args.site:
        if set(args.site)-byid.keys() or len(set(args.site))!=len(args.site):ap.error("unknown/duplicate requested site")
        sites=[byid[s] for s in args.site]
    if args.slice:
        try:
            i,n=map(int,args.slice.split("/"))
            if not 1<=i<=n<=5:raise ValueError("slice")
        except (AssertionError,ValueError):ap.error("invalid slice")
        sites=sites[i-1::n]
    if not sites:ap.error("empty site selection; no vacuous success")
    ev.mkdir(parents=True);start=now()
    rows={f["id"]:dict(site=f["id"],state="NOT_RUN",ios="NOT_TESTED",domainScope="host published media transfer only",selector=f["originalSelector"]) for f in sites}
    lock=threading.Lock()
    def checkpoint():
        write(ev/"results.json",dict(start=start,updated=now(),publishedTargets=5,eligible=5,matrixScope="SUPPLEMENTAL_ONLY",originalPrimaryTargets=50,excluded=data["excluded"],rows=list(rows.values())))
    checkpoint()
    if not 1<=args.build_jobs<=16: ap.error("invalid compile parallelism")
    try:
        candidate={n:sha(root/n) for n in CANDIDATE}
        write(ev/"provenance.json",dict(commit=git(root,"rev-parse","HEAD"),candidateSHA256=candidate,expectedCandidateSHA256=CANDIDATE,
              adapterSHA256={n:sha(HERE/n) for n in ADAPTER_FILES},githubRun=os.environ.get("GITHUB_RUN_ID"),githubAttempt=os.environ.get("GITHUB_RUN_ATTEMPT"),
              branch=os.environ.get("GITHUB_REF"),swift=subprocess.check_output(["swift","--version"],text=True).strip(),
              ffmpeg=subprocess.check_output(["ffmpeg","-version"],text=True).splitlines()[0],ffprobe=subprocess.check_output(["ffprobe","-version"],text=True).splitlines()[0]))
        if candidate!=CANDIDATE: raise RuntimeError("checked-out production bytes differ from approved four-file candidate (verify byte provenance before retesting)")
        binary=build(root,ev,args.build_jobs)
        write(ev/"binary.json",{"binarySHA256":sha(binary),"path":binary.name})
    except Exception as e:
        write(ev/"infrastructure.json",{"stage":"preflight_or_compile","error":str(e)});print(e,flush=True);return 2
    def run(f):
        site=f["id"];timeline=[]; rec=rows[site].copy(); rec.update(state="RUNNING",started=now())
        with lock:rows[site]=rec.copy(); checkpoint();print("START "+site,flush=True)
        try:
            with tempfile.TemporaryDirectory(prefix="native-site-") as raw:
                own=pathlib.Path(raw);spec=own/"source.json";write(spec,f)
                env=dict(os.environ,HOME=raw,XDG_CONFIG_HOME=str(own/"config"),TMPDIR=raw,TEMP=raw,TMP=raw,
                         FM_NATIVE_HOST_ONE_SPEC=str(spec),FM_NATIVE_HOST_OUTPUT=raw)
                p=subprocess.run([str(binary),"1","1","public-site-audit"],env=env,capture_output=True,
                                 text=True,encoding="utf8",errors="replace",timeout=365)
                (ev/(site+".log")).write_text(p.stdout+"\n"+p.stderr,encoding="utf8")
                for line in p.stdout.splitlines():
                    if line.startswith("NATIVE_HOST_EVENT "): timeline.append(json.loads(line.partition(" ")[2]))
                rec["nativeExitCode"]=p.returncode
                if not timeline:raise RuntimeError("no native event was reported")
                rec["lastStage"]=timeline[-1]["stage"]
                if p.returncode:
                    rec["state"]={1:"NATIVE_FAILED_OR_OUTPUT_INVALID",2:"PREFLIGHT_OR_TRANSPORT_ERROR",3:"FIXTURE_CHANGED_OR_INELIGIBLE",4:"HTTP_ERROR"}.get(p.returncode,"HOST_PROCESS_FAILED")
                    rec["error"]=timeline[-1].get("error","see stage/log")
                else:
                    out=own/"published-video"; published=timeline[-1]
                    if published["stage"]!="published" or not out.is_file():raise RuntimeError("nominal completion without exact native publication")
                    rec.update(hostSave="PUBLISHED",nativeBytes=published["bytes"],nativeFileSHA256=sha(out),route=published["route"])
                    try:
                        facts=decode_receipt(out,f,published);rec.update(state="HOST_SAVE_AND_DECODE_PASS",**facts)
                    except (ValueError,RuntimeError,subprocess.SubprocessError,KeyError,OSError) as e:
                        rec.update(state="HOST_SAVED_VALIDATION_NOT_PASSED",error=str(e)[:1100])
        except subprocess.TimeoutExpired as e:
            rec.update(state="HOST_PROCESS_TIMEOUT",error="case hit 365s; not a pass")
            captured=e.stdout or b"";captured=captured.decode("utf8","replace") if isinstance(captured,bytes) else captured
            (ev/(site+".log")).write_text(captured,encoding="utf8")
        except Exception as e:rec.update(state="HOST_EXECUTION_ERROR",error=str(e)[:1100])
        rec["ended"]=now()
        with lock:rows[site]=rec;checkpoint();print("FINISH "+site+" "+rec["state"],flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool: list(pool.map(run,sites))
    passed=sum(r["state"]=="HOST_SAVE_AND_DECODE_PASS" for r in rows.values())
    print("%d/%d selected passed host native publication plus Linux late decode; NOT an iPad test."%(passed,len(rows)),flush=True)
    return 0 if passed==len(rows) else 1
if __name__=="__main__":sys.exit(main())

