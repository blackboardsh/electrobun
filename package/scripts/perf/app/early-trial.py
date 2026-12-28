"""Ephemeral A/B for input sent as soon as the owned HWND and mount are visible.
Always preserve failed attempts. No sleep, hover, resend, or unobserved retry.
"""
from pathlib import Path
import json, os, shutil, subprocess, sys, tempfile, platform, time, re, statistics
import studio, windows
root = Path.cwd()
kit = root / "kit"
out = root / "results"
candidate = root / "candidate"
shutil.copytree(kit, candidate)
arch = platform.machine()
manifest = json.loads((kit / "native-devkit.json").read_text())
assert manifest["product"]["version"] == "2.0.9-beta.60"
shaders = kit / manifest["layout"]["sdks"]["zig"]["root"] / "spark-native/shaders"
assert shaders.is_dir(), shaders
native = root / "package/src/hop/native"
source = native / "build-target.py"
setup = source.read_text()
# Build only the two no-3D runners with unchanged compiler arguments and
# the verified platform shaders. Leave every other released file intact.
setup = setup[:setup.index('    run(ZIG, "build", *scene_flags, *sdk_flags, cwd=dest)')]
setup += """
    stage = args.stage_devkit.resolve()
    run(ZIG, "build", *flags, "-Dbundle-thunder=false", "-Dwith-worker=true", *sdk_flags, cwd=dest)
    run(ZIG, "build", "-Dtarget=" + zig_target, "-Doptimize=ReleaseFast", "-Daot=true", "-Dbundle-thunder=false", *sdk_flags, cwd=dest)
    for name in ["hop-ui.exe", "hop-ui-fast.exe"]:
        shutil.copy2(dest / "zig-out/bin" / name, stage / name)
main()
"""
sys.argv = [str(source), "--stage-devkit", str(candidate), "--ui-shaders", str(shaders), "--out", str(root / "build")]
exec(compile(setup,str(source),"exec"),{"__file__":str(source),"__name__":"first_frame"})
changed = [str(p.relative_to(kit)) for p in kit.rglob("*") if p.is_file() and studio.digest(p) != studio.digest(candidate / p.relative_to(kit))]
assert sorted(changed) == ['hop-ui-fast.exe', 'hop-ui.exe'], changed
rows = []
roles = {"baseline":kit,"candidate":candidate}
for label, fixture in [('input', studio.INPUT), ('editor',studio.EDITOR)]:
    with tempfile.TemporaryDirectory(prefix='first-ui-') as folder:
        work = Path(folder).resolve()
        env = os.environ.copy()
        resources = studio.compile_fixture(kit, work, fixture, env)
        workload = {name: studio.digest(resources / name) for name in ("main.wasm", "style.css", "view.html")}
        apps = {role:studio.build(path, work/role, studio.MODES, resources, workload, env, fixture, False, "win") for role,path in roles.items()}
        with windows.Runner(work, fixture) as runner:
            env["ELECTROBUN_SPARK_RENDERER_DIAGNOSTICS"]="1"
            for name in ("TEMP","TMP","APPDATA","LOCALAPPDATA","USERPROFILE"):
                sub=work/name
                sub.mkdir(exist_ok=True)
                env[name]=str(sub)
            for path in ("auto","cpu"):
                env["HOP_FORCE_CPU"]=str(int(path=="cpu"))
                for seq,(role,mode) in enumerate(studio.schedule(studio.MODES,roles,4,"abba",0)):
                    app=apps[role][mode]
                    # Auto probe is the same for both selectors. Do not wait for
                    # renderer diagnostics, even when exercising software.
                    run = subprocess.run([runner.probe,app/"bin",label,"0","0","auto"],cwd=work,env=env,capture_output=True,text=True,timeout=60)
                    ident=f"{label}-{path}-{seq}-{role}-{mode}"
                    (out/(ident+".txt")).write_text(run.stdout+"\n"+run.stderr,encoding="utf-8")
                    row=dict(arch=arch,fixture=label,renderer=path,mode=mode,role=role,attempt=seq,exit=run.returncode,workload=workload)
                    evidence={}
                    if not run.returncode:
                        row['values']=windows.parse(run.stdout,label,False,False,[],evidence)
                        assert len(evidence['ackSinceLaunchMs'])==21
                        row['evidence']=evidence
                        if path=="cpu": assert evidence['renderer']=="cpu"
                    else:
                        row['error']=run.stderr[-512:]
                        row['first_missing']=bool(re.search(r'Spark (button|editor) pid=\d+ sequence=1 ',run.stderr))
                    rows.append(row)
                    (out/"trials.json").write_text(json.dumps(rows,indent=2))
                    print(ident,run.returncode,evidence.get('renderer'),run.stderr[-260:])
for label in ("input","editor"):
    for mode in studio.MODES:
        for path in ("auto","cpu"):
            for role in roles:
                cases=[r for r in rows if (r["fixture"],r["mode"],r["renderer"],r["role"])==(label,mode,path,role)]
                print("FIRST",arch,label,mode,path,role,len(cases),sum(r['exit']!=0 for r in cases))
                assert len(cases)==4
assert len(rows)==64
assert all(not row["exit"] or (row["role"]=="baseline" and row.get("first_missing")) for row in rows)
