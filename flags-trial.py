import ctypes, gzip, json, os, platform, re, shutil, subprocess as sp, sys, time
from pathlib import Path
win=sys.platform=='win32'
wrap='libNativeWrapper.'+('dll' if win else 'so')
art=Path("art").resolve()
modes=["default","size","speed"]
def output(*cmd):
    return sp.check_output(cmd,text=True,errors="ignore")
def exports(f):
    if win:
        return sorted(re.findall(r'^\s*\d+\s+\w+\s+\w+\s+(\S+)',output("dumpbin","/exports",f),re.M))
    lines=output("nm","-D","--defined-only",f)
    return sorted(l.split()[-1] for l in lines.splitlines() if ' T ' in l and not l.split()[-1].startswith('_Z'))
def prepare():
    for mode in modes:
        d=art/mode
        kit=Path(mode)
        shutil.copytree('kit',kit)
        results=json.loads((d/'elapsed.json').read_text())
        for f in d.glob("libNativeWrapper*"):
            data={'before':f.stat().st_size}
            if not win: sp.check_call(['strip','--strip-unneeded',f])
            syms=exports(f)
            assert len(syms)>100,len(syms)
            ref=exports(art/'default'/f.name)
            data.update(after=f.stat().st_size,gzip=len(gzip.compress(f.read_bytes(),6)),symbols=len(syms),
                        missing=sorted(set(ref)-set(syms)),extra=sorted(set(syms)-set(ref)))
            results[f.name]=data
            shutil.copyfile(f,kit/f.name)
        (d/'summary.json').write_text(json.dumps(results,indent=2))
        print(results,flush=True)
def micro():
    funcs={}
    handles=[]
    if not win:
        dl=ctypes.CDLL(None)
        dl.dlopen.argtypes=[ctypes.c_char_p, ctypes.c_int]
        dl.dlopen.restype=ctypes.c_void_p
        dl.dlerror.restype=ctypes.c_char_p
    for mode in modes:
        kit=Path(mode).resolve()
        if win:
            handles.append(os.add_dll_directory(str(kit)))
            lib=ctypes.CDLL(str(kit/wrap))
        else:
            handle=dl.dlopen(os.fsencode(kit/wrap),os.RTLD_LAZY|os.RTLD_LOCAL)
            assert handle,dl.dlerror()
            lib=ctypes.CDLL(None,handle=handle)
        handles.append(lib)
        fn=lib.setWebviewHTMLContent
        fn.argtypes=[ctypes.c_uint32,ctypes.c_char_p]
        fn.restype=None
        funcs[mode]=fn
    rows=[]
    for n,count in [(64,250000),(1048576,1500)]:
        doc=b'a'*n
        for repeat in range(8):
            for mode in modes[::1 if repeat%2==0 else -1]:
                fn=funcs[mode]
                for i in range(64): fn(79,doc)
                start=time.process_time_ns()
                for i in range(count): fn(79,doc)
                elapsed=time.process_time_ns()-start
                fn(79,None)
                rows.append([n,repeat,mode,elapsed/count])
    (art/'setter.json').write_text(json.dumps(rows))
def studio(edit=False):
    for mode in modes[1:]:
        with (art/(mode+('-editor' if edit else '')+'.json')).open('wb') as out:
            sp.check_call(["node","package/scripts/perf/run.mjs","--suite","app","--samples","8","--mode","both","--order","abba","--editor" if edit else "--input","--cpu","--runner",platform.system()+"-flags-"+mode,"--devkit",str(Path(mode).resolve()),"--baseline-devkit",str(Path("default").resolve())],stdout=out)
def editor(): studio(True)
def calibrate():
    for i,mode in enumerate(['default']*5+['size','speed','size']):
        with (art/(str(i)+'-'+mode+'.json')).open('wb') as out:
            sp.check_call(["node","package/scripts/perf/run.mjs","--suite","app","--samples","4","--mode","both","--order","abba","--editor","--cpu","--runner",platform.system()+"-flags-"+os.environ['GITHUB_RUN_ID'],"--devkit",str(Path(mode).resolve()),"--baseline-devkit",str(Path("default").resolve()),"--paired-history",str(art/'history.jsonl')],stdout=out)
        r=json.loads((art/(str(i)+'-'+mode+'.json')).read_text())
        print(i,mode,'matched',r['pairedComparison']['priorControls'],'alerts',r['pairedComparison']['alerts'],flush=True)
        for key,val in r['balancedDeltas'].items():
            if 'edit_ack_p50' in key: print(key,val,r['pairedComparison']['metrics'].get(key))
        assert r['pairedComparison']['priorControls']==min(i,5)
        assert r['pairing']['control']==(mode=='default')
globals()[sys.argv[1]]()
