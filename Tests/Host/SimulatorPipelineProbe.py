if not __debug__:
    raise SystemExit("This test requires Python assertions. Disable -O/PYTHONOPTIMIZE.")
import json,os,pathlib,platform,shutil,subprocess,tempfile
root=pathlib.Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix='fm-pipeline-probe-') as tmp:
    w=pathlib.Path(tmp); (w/'scripts').mkdir(); (w/'bin').mkdir(); (w/'Tests/Fixtures').mkdir(parents=True)
    for n in ['test-apple.sh','build-simulator-tests.sh','simulator-device.sh']:
        shutil.copy(root/'scripts'/n,w/'scripts'/n)
    (w/'Tests/Fixtures/server.py').write_text('import time;time.sleep(10)')
    capture=w/'args.json'
    def mock(name,body):
        p=w/'bin'/name;p.write_text('#!/usr/bin/env python3\n'+body);p.chmod(0o755)
    mock('git','print("exact-head")\n')
    mock('xcrun','import sys,json\nif sys.argv[1:3]==["simctl","list"]: print(json.dumps({"devices":{"runtime-iOS-27-3":[{"isAvailable":True,"name":"iPad Pro M4 13-inch","udid":"mock-udid"}]}}))\nelse: print("27.3")\n')
    mock('xcodebuild', '''import sys,pathlib,json,os
a=sys.argv[1:]
if a==["-version"]: print("Xcode 27.3\\nBuild version mock")
elif "build-for-testing" in a:
 p=pathlib.Path("build/TestDerivedData/Build/Products");p.mkdir(parents=True,exist_ok=True)
 (p/"FileManager.xctestrun").write_text("fixture")
 f=p/"binary";f.write_text("run");f.chmod(0o755);(p/"link").symlink_to("binary")
 print("** TEST BUILD SUCCEEDED **")
else:
 pathlib.Path(os.environ["CAPTURE"]).write_text(json.dumps(a));print("Test Case mocked passed")
 print("** TEST SUCCEEDED **")
''')
    env=dict(os.environ,PATH=str(w/'bin')+':'+os.environ['PATH'],CAPTURE=str(capture))
    def run(script,args=(),**extra):
        return subprocess.run(['bash','scripts/'+script,*args],cwd=w,env=dict(env,**extra),stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    build=run('build-simulator-tests.sh');assert build.returncode==0,(build.stdout,build.stderr)
    archive=w/'build/SimulatorProducts.tar.gz';assert archive.is_file()
    shutil.rmtree(w/'build/TestDerivedData/Build/Products')
    subprocess.run(['tar','-xzf',str(archive),'-C',str(w/'build/TestDerivedData/Build')],check=True)
    p=w/'build/TestDerivedData/Build/Products';assert (p/'binary').stat().st_mode&0o111 and (p/'link').is_symlink()
    cases=['FileManagerTests/Alpha/testOne','FileManagerUITests/Other/testTwo']
    args=('FileManagerTests',','.join(cases))
    r=run('test-apple.sh',args,FM_PREBUILT_TESTS='1');assert r.returncode==0,(r.stdout,r.stderr)
    a=json.loads(capture.read_text());assert 'test-without-building' in a and '-xctestrun' in a and '-project' not in a and cases[0] in a and cases[1] not in a
    r=run('test-apple.sh',args);assert r.returncode==0,(r.stdout,r.stderr)
    a=json.loads(capture.read_text())
    # The build action is followed by the diagnostic options; don't require it to be the final argument.
    assert '-project' in a and a.count('test') == 1 and 'test-without-building' not in a
    assert a[-3:]==['test','-collect-test-diagnostics','never'] and cases[0] in a and cases[1] not in a
    meta=p/'filemanager-test-build.json';m=json.loads(meta.read_text());m['commit']='wrong-head';meta.write_text(json.dumps(m));capture.unlink()
    r=run('test-apple.sh',args,FM_PREBUILT_TESTS='1');assert r.returncode!=0 and 'different commit' in r.stderr and not capture.exists()
    print('Pipeline fixture: exact commit binding, one archive + preserved executables/symlink, prebuilt test filtering, default build filtering, stale artifact refusal PASS')
