import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn,spawnSync} from 'node:child_process';
import {symlinkSync,cpSync,readFileSync,writeFileSync,mkdtempSync,existsSync,readdirSync} from 'node:fs';
import {rm} from 'node:fs/promises';
import {join,dirname,resolve,relative,sep} from 'node:path';
import {fileURLToPath} from 'node:url';
import {selectHutchBinary} from './hutch-launcher.mjs';
import {tmpdir} from 'node:os';
import {randomUUID} from 'node:crypto';
import {setTimeout as sleep} from 'node:timers/promises';

// Build the shipped Bun/native template with local URL/identity configuration.
// Appended trusted-main instrumentation drives the real shell controls and tag;
// the remote document remains sandboxed and receives no RPC transport.
const windows=process.platform==='win32';
if (!windows && !['darwin', 'linux'].includes(process.platform)) {
 console.log('Remote template native acceptance requires a desktop OS.');
 process.exit(0);
}
if (process.platform === 'linux' && !process.env.DISPLAY) throw new Error('Remote template acceptance requires a Linux DISPLAY');
// Native exercises the template exactly as shipped; CEF exercises its documented
// renderer opt-in and the same controls/policy against bundled Chromium.
const renderer=process.env.ELECTROBUN_REMOTE_TEMPLATE_RENDERER;
if (!renderer) {
 for (const variant of ['native','cef']) {
  const status=await new Promise((resolve,reject)=>{
   const env={...process.env,ELECTROBUN_REMOTE_TEMPLATE_RENDERER:variant};
   const child=spawn(process.execPath,[fileURLToPath(import.meta.url)],{stdio:'inherit',env});
   child.once('error',reject);child.once('close',code=>resolve(code));
  });
  assert.equal(status,0,`Remote template ${variant} acceptance failed`);
 }
 process.exit(0);
}
assert.ok(['native','cef'].includes(renderer),'Invalid remote-template renderer');
const repo=resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const mainProcess=process.env.ELECTROBUN_REMOTE_TEMPLATE_MAIN || 'bun';
assert.ok(['bun','cottontail'].includes(mainProcess),'Invalid remote-template main process');
const source=process.env.TEMPLATE_SOURCE || join(repo,'templates/remote-web-app');
const devkit=resolve(process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || join(repo,'package/dist'));
const version=JSON.parse(readFileSync(join(devkit,'native-devkit.json'),'utf8')).product.version;
const root=mkdtempSync(join(tmpdir(),'electrobun-remote-template-runtime-'));
const id=randomUUID().replaceAll('-','');
const identifier=`dev.example.remote-template-${id}`;
const partition=`persist:remote-template-${id}`;
const token=`persist-${id}`;
const reports=[]; const requests=[]; const commands=[]; const failures=[];
let phase='seed'; let currentApp; let success=false; let observeNavigation=false;
const servers=[];
let home,additional,forbidden,cefDebugPort;
const reportEndpoint=()=>`${home}/report`;
const pageHTML=(origin,path)=>`<!doctype html><html><head><title>Hosted fixture ${path}</title></head><body>
<h1 id="page">Hosted fixture ${path}</h1>
<a id="allowed" href="${home}/next">Allowed same-origin</a>
<a id="additional" href="${additional}/second">Allowed additional-origin</a>
<a id="blocked" href="${forbidden}/blocked">Blocked origin</a>
<a id="redirect" href="${home}/redirect">Blocked redirect</a>
<a id="popup" href="${home}/popup" target="_blank">Popup</a>
<script>
const phase=${JSON.stringify(phase)},token=${JSON.stringify(token)};
if(phase==='seed' && location.pathname==='/home'){
 document.cookie='template_probe='+token+'; Max-Age=3600; Path=/; SameSite=Lax';
 localStorage.setItem('template_probe',token);
}
function reportPage(){fetch(${JSON.stringify(reportEndpoint())},{method:'POST',body:JSON.stringify({kind:'page',phase,path:location.pathname,origin:location.origin,cookie:document.cookie,storage:localStorage.getItem('template_probe'),socketToken:typeof window.__electrobunHostSocketToken,socketPort:typeof window.__electrobunHostSocketPort,receiveRPC:typeof window.__electrobun?.receiveMessageFromHost})});}
addEventListener('pageshow',reportPage);
</script></body></html>`;
async function startServer(label){
 const server=createServer(async(req,res)=>{
  const url=new URL(req.url,'http://localhost');
  res.setHeader('Access-Control-Allow-Origin','*');res.setHeader('Cache-Control','no-store');
  if(req.method==='OPTIONS'){res.setHeader('Access-Control-Allow-Methods','GET,POST,OPTIONS');res.end();return;}
  if(url.pathname==='/driver/next'){res.setHeader('Content-Type','application/json');res.end(JSON.stringify(commands.shift()||null));return;}
  if(url.pathname==='/report'){
   let body='';for await(const chunk of req)body+=chunk;
   try{const data=JSON.parse(body);if(data.kind==='event'&&typeof data.detail==='string'&&data.detail.startsWith('{'))data.detail=JSON.parse(data.detail);reports.push(data);console.log('REPORT',JSON.stringify(data));}catch(error){console.log('BAD_REPORT',body);}
   res.end('ok');return;
  }
  requests.push({label,path:url.pathname,phase});
  if(url.pathname==='/redirect'){res.writeHead(302,{Location:`${forbidden}/blocked-redirect`});res.end();return;}
  res.setHeader('Content-Type','text/html');res.end(pageHTML(label,url.pathname));
 });
 await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));servers.push(server);
 return `http://127.0.0.1:${server.address().port}`;
}
async function until(check,label,timeout=15000){const end=Date.now()+timeout;while(Date.now()<end){const value=check();if(value)return value;await sleep(25);}throw new Error(`Timeout: ${label}`);}
async function run(command,args,log,cwd=root){
 const child=spawn(command,args,{cwd,env:{...process.env,...(windows?{ELECTROBUN_TRACE_WINDOWS_RENDERERS:'1'}:{}),HUTCH_RUNTIME:'bun',HUTCH_NO_UPDATE_CHECK:'1',HUTCH_ELECTROBUN_DEVKIT_ROOT:devkit,TEMPLATE_PROBE_ENDPOINT:home,ELECTROBUN_CEF_REMOTE_DEBUGGING_PORT:renderer==='cef'?String(cefDebugPort):'0'},stdio:['ignore','pipe','pipe'],detached:!windows});
 let output='';let finished=false;for(const stream of [child.stdout,child.stderr])stream.on('data',chunk=>{output+=chunk;writeFileSync(log,output);});
 function terminate(signal){
  if(finished||!child.pid)return;
  if(windows){
   spawnSync('taskkill',['/PID',String(child.pid),'/T','/F'],{stdio:'ignore',timeout:10000});
  }else{
   try{process.kill(-child.pid,signal);}catch(error){if(error.code!=='ESRCH')throw error;}
  }
 }
 const timer=setTimeout(()=>terminate('SIGKILL'),180000);
 const exited=new Promise((resolve,reject)=>{child.once('error',error=>{clearTimeout(timer);reject(error);});child.once('close',(code,signal)=>{
  finished=true;
  clearTimeout(timer);
  // Keep runtime and class diagnostics after successful fixture cleanup too.
  if(windows)for(const line of output.split(/\r?\n/)){
   if(line.startsWith('[Windows renderer] '))console.log(line);
  }
  resolve({code,signal});
 });});
 return {child,exited,async stop(){if(finished)return;terminate('SIGTERM');await Promise.race([exited,sleep(5000)]);if(!finished){terminate('SIGKILL');await exited;}}};
}
function findLauncher(path){for(const e of readdirSync(path,{withFileTypes:true})){const p=join(path,e.name);if(e.isDirectory()){const found=findLauncher(p);if(found)return found;}else if(e.name===(windows?'launcher.exe':'launcher'))return p;}}
function send(target,js){commands.push({target,js});}
async function sampleShell(){
 const key=randomUUID();
 send('shell',`fetch(${JSON.stringify(reportEndpoint())},{method:'POST',body:JSON.stringify({kind:'shell',key:${JSON.stringify(key)},title:document.title,appTitle:document.getElementById('app-title').textContent,origin:document.getElementById('origin').textContent,status:document.getElementById('status').textContent,buttons:[...document.querySelectorAll('nav button')].map(x=>x.textContent),sandbox:document.querySelector('electrobun-webview').hasAttribute('sandbox'),partition:document.querySelector('electrobun-webview').getAttribute('partition'),webviewId:document.querySelector('electrobun-webview').webviewId,rect:document.querySelector('electrobun-webview').getBoundingClientRect().toJSON()})})`);
 return until(()=>reports.find(r=>r.key===key),'shell report');
}
async function cefCommand(method,params){
 const targets=await(await fetch(`http://127.0.0.1:${cefDebugPort}/json`)).json();
 const target=targets.find(t=>t.type==='page'&&(t.url.startsWith(home+'/')||t.url.startsWith(additional+'/')));
 assert.ok(target,'Expected the fixture CEF target');
 return new Promise((resolve,reject)=>{
  const socket=new WebSocket(target.webSocketDebuggerUrl);
  const timer=setTimeout(()=>{socket.close();reject(new Error(`CEF input command timed out: ${method}`));},5000);
  socket.addEventListener('open',()=>socket.send(JSON.stringify({id:1,method,params})));
  socket.addEventListener('message',event=>{const message=JSON.parse(event.data);if(message.id===1){clearTimeout(timer);socket.close();if(message.error)reject(new Error(JSON.stringify(message.error)));else resolve(message.result);}});
  socket.addEventListener('error',error=>{clearTimeout(timer);reject(error);});
 });
}
async function click(target,element){
 if(renderer!=='cef'||target!=='remote'){send(target,`document.getElementById(${JSON.stringify(element)}).click()`);return;}
 // CEF intentionally skips unactivated history entries. Real browser input
 // preserves user activation; executing element.click() does not. This local
 // fixture-only debugging port supplies Chromium input without requiring TCC.
 const key=randomUUID();
 const expression=`(()=>{const element=document.getElementById(${JSON.stringify(element)}),r=element.getBoundingClientRect();element.addEventListener('click',event=>fetch(${JSON.stringify(reportEndpoint())},{method:'POST',keepalive:true,body:JSON.stringify({kind:'trustedInput',key:${JSON.stringify(key)},trusted:event.isTrusted,activated:navigator.userActivation.hasBeenActive})}),{once:true});return {x:r.x+r.width/2,y:r.y+r.height/2};})()`;
 const result=await cefCommand('Runtime.evaluate',{expression,returnByValue:true});
 const point=result.result.value;
 await cefCommand('Input.dispatchMouseEvent',{type:'mousePressed',x:point.x,y:point.y,button:'left',clickCount:1});
 await cefCommand('Input.dispatchMouseEvent',{type:'mouseReleased',x:point.x,y:point.y,button:'left',clickCount:1});
 const input=await until(()=>reports.find(r=>r.kind==='trustedInput'&&r.key===key),'trusted CEF input');
 assert.ok(input.trusted&&input.activated,'CEF link input must carry user activation');
}

async function expectPage(path,after,waitForNative=observeNavigation){
 const page=await until(()=>reports.slice(after).find(r=>r.kind==='page'&&r.phase===phase&&r.path===path),`page ${path}`);
 if(waitForNative)await until(()=>reports.slice(after).some(r=>r.kind==='event'&&r.name==='did-navigate'&&r.detail===page.origin+path),`native load completion ${path}`);
 return page;
}
function check(condition,message){if(condition)console.log('PASS',message);else{failures.push(message);console.log('FAIL',message);}}
async function initialPolicyProbes(){
 for(const [name,rules] of [['initial-denied',JSON.stringify(['^*',home+'/*'])],['invalid-policy','{"invalid":true}']]){
  const key=randomUUID(),start=reports.length,url=forbidden+'/'+name;
  // This is a separate native tag, with policy installed before its first src.
  send('shell',`const probe=document.createElement('electrobun-webview');probe.dataset.templateProbe=${JSON.stringify(key)};probe.setAttribute('renderer',${JSON.stringify(renderer)});probe.style.cssText='position:fixed;left:10000px;top:10000px;width:20px;height:20px';probe.setAttribute('sandbox','');probe.setAttribute('navigation-rules',${JSON.stringify(rules)});probe.on('will-navigate',event=>fetch(${JSON.stringify(reportEndpoint())},{method:'POST',body:JSON.stringify({kind:'event',name:'will-navigate',probe:${JSON.stringify(key)},detail:event.detail})}));probe.setAttribute('src',${JSON.stringify(url)});document.body.appendChild(probe);`);
  await until(()=>reports.slice(start).some(r=>r.kind==='event'&&r.probe===key&&r.detail?.url===url&&r.detail?.allowed===false),name+' native denial');
  await sleep(200);
  check(!requests.some(r=>r.path==='/'+name),name+' cannot make an initial HTTP request');
  send('shell',`document.querySelector('[data-template-probe="${key}"]').remove()`);
 }
}
async function blockedBoundaryNavigation(name,url){
 const start=reports.length;
 if(name==='non-http')send('shell',`document.querySelector('electrobun-webview').loadURL(${JSON.stringify(url)})`);
 else send('remote',`location.href=${JSON.stringify(url)}`);
 // WK percent-encodes the data URL while CEF reports its original spelling.
 const normalized=decodeURI(new URL(url).href);
 await until(()=>reports.slice(start).some(r=>r.kind==='event'&&r.name==='will-navigate'&&r.detail?.allowed===false&&decodeURI(new URL(r.detail.url).href)===normalized),name+' native denial');
 send('remote','reportPage()');
 await expectPage('/second',start,false);
 check(!requests.some(r=>r.path==='/'+name),name+' is denied and current remote document survives');
}
async function quit(){commands.push({target:'quit'});const result=await currentApp.exited;assert.equal(result.code,0,`app exit: ${JSON.stringify(result)}`);currentApp=null;}
try{
 home=await startServer('home');additional=await startServer('additional');forbidden=await startServer('forbidden');
 if(renderer==='cef'){const listener=createServer();await new Promise(resolve=>listener.listen(0,'127.0.0.1',resolve));cefDebugPort=listener.address().port;await new Promise(resolve=>listener.close(resolve));}
 cpSync(source,root,{recursive:true,filter:path=>!['.hutch','node_modules','build','artifacts','dist'].includes(relative(source,path).split(sep)[0])});
 let config=readFileSync(join(root,'electrobun.config.ts'),'utf8').replace('name: "Hosted App"',`name: "RemoteTemplate-${id.slice(0,8)}"`).replace('identifier: "com.example.hosted-app"',`identifier: ${JSON.stringify(identifier)}`);
 if(mainProcess==='cottontail')config=config.replace('mainProcess: "bun"','mainProcess: "cottontail"').replace('bun: { entrypoint: "src/bun/index.ts" },','bun: { entrypoint: "src/bun/index.ts" },\n\t\tcottontail: { entrypoint: "src/bun/index.ts" },');
 if(renderer==='cef')config=config.replaceAll('bundleCEF: false', 'bundleCEF: true');
 writeFileSync(join(root,'electrobun.config.ts'),config);
 const hiddenStart = process.platform==='darwin' && renderer==='native';
 if(hiddenStart){
  const shellPath=join(root,'src/mainview/index.ts');
  const notify=`content.on("dom-ready", () => { void fetch(${JSON.stringify(reportEndpoint())}, {method:"POST",body:JSON.stringify({kind:"childReady"})}); });`;
  writeFileSync(shellPath,readFileSync(shellPath,'utf8').replace('document.getElementById("content")!',notify+'\ndocument.getElementById("content")!'));
 }
 if(renderer==='cef'){
  const shellPath=join(root,'src/mainview/index.ts');
  writeFileSync(shellPath,readFileSync(shellPath,'utf8').replace('content.setAttribute("sandbox", "");','content.setAttribute("renderer", "cef");\ncontent.setAttribute("sandbox", "");'));
 }
 let shared=readFileSync(join(root,'src/shared/hosted-app.ts'),'utf8').replace('title: "Hosted App"','title: "Hosted Runtime Fixture"').replace('url: "https://example.com/"',`url: ${JSON.stringify(home+'/home')}`).replace('partition: "persist:hosted-app"',`partition: ${JSON.stringify(partition)}`).replace('additionalOrigins: [] as string[]',`additionalOrigins: [${JSON.stringify(additional)}] as string[]`);
 writeFileSync(join(root,'src/shared/hosted-app.ts'),shared);
 const hutchPath=join(root,'hutch.config.ts');
 writeFileSync(hutchPath,readFileSync(join(repo,'package/hutch.config.ts'),'utf8').split('\n')[0]+'\n'+readFileSync(hutchPath,'utf8').replace('export default {',`export default { electrobun: {version: ${JSON.stringify(version)}},`));
 const mainPath=join(root,'src/bun/index.ts');
 const driverSource=readFileSync(mainPath,'utf8').replace('new BrowserWindow({',
  `const shellWindow = new BrowserWindow({ hidden: ${hiddenStart},`);
 writeFileSync(mainPath,driverSource+`
// Appended trusted test driver; production shell and sandboxed remote view are unchanged.
import { BrowserView, Utils } from 'electrobun/main';
const endpoint=process.env.TEMPLATE_PROBE_ENDPOINT!;
void(async()=>{while(true){try{
 const command=await(await fetch(endpoint+'/driver/next')).json() as any;
 if(command?.target==='quit'){Utils.quit();break;}
 if(command?.target==='show'){shellWindow.show();continue;}
 if(command?.target==='zoom'){
  const probe=new BrowserWindow({renderer:'cef',url:endpoint+'/zoom',sandbox:true});
  probe.setPageZoom(1.1);
  probe.setPageZoom(1.5);
  let loads=0;
  probe.webview.on('dom-ready',event=>{
   if((event as {data:{detail:string}}).data.detail!==endpoint+'/zoom')return;
   const factor=probe.getPageZoom();
   void fetch(endpoint+'/report',{method:'POST',body:JSON.stringify({kind:'zoom',loads:++loads,factor})});
   if(loads===1)probe.webview.reload();
   else probe.close();
  });
  continue;
 }
 if(command){const views=BrowserView.getAll();const view=views.find(v=>command.target==='shell'?!v.hostWebviewId:!!v.hostWebviewId);
  if(view)view.executeJavascript('(function(){'+command.js+'})();');else await fetch(endpoint+'/report',{method:'POST',body:JSON.stringify({kind:'driverError',message:'view not found',target:command.target,views:views.map(v=>({id:v.id,host:v.hostWebviewId}))})});}
 }catch(error){console.error('Template probe driver:',error);}await Bun.sleep(50);}})();
`);
 writeFileSync(join(root,'validation-config.json'),JSON.stringify({source,version,renderer,mainProcess,identifier,partition,home,additional,forbidden},null,2));
 console.log('FIXTURE',root,'RENDERER',renderer,'MAIN',mainProcess,'SDK',version,'SOURCE',source);
 const build=await run(selectHutchBinary(),['electrobun','build','--env=dev','--no-inspect'],join(root,'build.log'));
 assert.equal((await build.exited).code,0,`build failed: ${root}/build.log`);
 const launcher=findLauncher(join(root,'build'));assert.ok(launcher);
 console.log('BUILD_PASS',launcher);
 if(windows && renderer==='cef' && process.env.ELECTROBUN_TEST_MIXED_WEBVIEW2){
  // Keep stock WebView2 for native coverage. Only the mixed fixture uses
  // the pinned runtime, beside the executable in this disposable bundle.
  symlinkSync(process.env.ELECTROBUN_TEST_MIXED_WEBVIEW2,join(dirname(launcher),'WebView2Runtime'),'junction');
 }
 if(process.env.ELECTROBUN_REMOTE_TEMPLATE_WAIT_FOR_GUI==='1'){
  console.log('WAITING_FOR_GUI',join(root,'go'));
  writeFileSync('/tmp/electrobun-remote-template-current-root',root);
  await until(()=>existsSync(join(root,'go')),'GUI handoff',600000);
 }
 currentApp=await run(launcher,[],join(root,'seed.log'),dirname(launcher));
 if(hiddenStart){
  await until(()=>reports.some(r=>r.kind==='childReady'),'nested dom-ready before showing the window');
  commands.push({target:'show'});
 }
 const initial=await expectPage('/home',0);check(initial.storage===token&&initial.cookie.includes(token),'remote content initializes persistent storage');
 await sleep(500);
 const shell=await sampleShell();check(shell.title==='Hosted Runtime Fixture'&&shell.appTitle===shell.title&&JSON.stringify(shell.buttons)==='["Back","Reload","Home"]'&&shell.rect.width>500&&shell.rect.height>300,'actual local shell and embedded content geometry');
 check(shell.sandbox&&shell.partition===partition&&initial.socketToken==='undefined'&&initial.socketPort==='undefined'&&initial.receiveRPC==='undefined','remote child stays sandboxed without host RPC');
 check(shell.status==='','completed native navigation clears loading status');
 await initialPolicyProbes();
 send('shell',`const tag=document.querySelector('electrobun-webview');for(const kind of ['will-navigate','did-navigate','new-window-open'])tag.on(kind,event=>fetch(${JSON.stringify(reportEndpoint())},{method:'POST',body:JSON.stringify({kind:'event',name:kind,detail:event.detail})}));fetch(${JSON.stringify(reportEndpoint())},{method:'POST',body:JSON.stringify({kind:'eventsReady'})});`);
 await until(()=>reports.some(r=>r.kind==='eventsReady'),'native event observers ready');
 observeNavigation=true;
 let mark=reports.length;await click('remote','allowed');await expectPage('/next',mark);console.log('PASS allowed same-origin native navigation');
 // Test Back before the programmatic Home cycle: Chromium deliberately skips
 // history entries left without user activation. Synthetic DOM clicks are not
 // trusted user gestures.
 mark=reports.length;await click('shell','back');await expectPage('/home',mark);console.log('PASS Back control');
 mark=reports.length;await click('shell','reload');await expectPage('/home',mark);console.log('PASS Reload control');
 mark=reports.length;await click('remote','allowed');await expectPage('/next',mark);
 mark=reports.length;await click('shell','home');await expectPage('/home',mark);console.log('PASS Home control after child navigation');
 mark=reports.length;await click('remote','additional');await expectPage('/second',mark);console.log('PASS allowed additional-origin native navigation');
 await blockedBoundaryNavigation('hostname-prefix',home.replace('127.0.0.1','127.0.0.10')+'/hostname-prefix');
 await blockedBoundaryNavigation('credentials',home.replace('http://','http://fixture:secret@')+'/credentials');
 await blockedBoundaryNavigation('non-http','data:text/html,<h1>must-not-load</h1>');
 mark=reports.length;await click('remote','blocked');await sleep(750);
 check(reports.slice(mark).some(r=>r.kind==='event'&&r.name==='will-navigate'&&r.detail?.url===forbidden+'/blocked'&&r.detail?.allowed===false)&&!requests.some(r=>r.label==='forbidden'),'default-denied native navigation never reaches forbidden origin');
 mark=reports.length;await click('remote','redirect');await sleep(750);
 check(reports.slice(mark).some(r=>r.kind==='event'&&r.name==='will-navigate'&&r.detail?.url===forbidden+'/blocked-redirect'&&r.detail?.allowed===false)&&!requests.some(r=>r.label==='forbidden'),'allowed-origin redirect to forbidden origin is blocked');
 mark=reports.length;await click('remote','popup');
 await until(()=>reports.slice(mark).some(r=>r.kind==='event'&&r.name==='new-window-open'&&r.detail?.url===home+'/popup'),'reported popup URL');
 const popupShell=await sampleShell();
 check(popupShell.status.includes('not opened')&&!requests.some(r=>r.path==='/popup'),'new-window request is reported and not opened');
 if(windows&&renderer==='cef'){
  commands.push({target:'zoom'});
  for(const loads of [1,2]){
   const zoom=await until(()=>reports.find(r=>r.kind==='zoom'&&r.loads===loads),'Windows CEF startup zoom, load '+loads);
   check(Math.abs(zoom.factor-1.5)<0.001,'Windows CEF retains startup zoom, load '+loads);
  }
 }
 await quit();
 phase='verify';observeNavigation=false;mark=reports.length;
 currentApp=await run(launcher,[],join(root,'verify.log'),dirname(launcher));
 const restored=await expectPage('/home',mark);
 check(restored.phase==='verify'&&restored.origin===home&&restored.storage===token&&restored.cookie.includes(token),'persistent cookie and localStorage survive fresh process restart');
 await quit();
 if(windows && renderer==='cef' && process.env.ELECTROBUN_TEST_MIXED_WEBVIEW2){
  const version=process.env.ELECTROBUN_TEST_MIXED_WEBVIEW2.match(/FixedVersionRuntime\.([0-9.]+)\.x64$/)?.[1];
  assert.ok(version,'expected a versioned fixed WebView2 runtime');
  for(const stage of ['seed','verify']){
   const trace=readFileSync(join(root,stage+'.log'),'utf8');
   check(trace.includes('WebView2 runtime='+version+' ') && trace.includes('class=Chrome_WidgetWin_0_EmbeddedBrowserWebView ') && trace.includes('bundledRuntime=1'),
    'uses the fixed WebView2 runtime during '+stage);
  }
 }
 writeFileSync(join(root,'result.json'),JSON.stringify({ok:failures.length===0,failures,reports,requests},null,2));
 console.log('RESULT',JSON.stringify({ok:failures.length===0,failures,root}));
 success=failures.length===0;
 process.exitCode=success?0:1;
}catch(error){console.error(error);process.exitCode=1;}finally{
 if(currentApp)await currentApp.stop();
 for(const server of servers){server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
 console.log('DIAGNOSTICS',root);
 if(success&&process.env.ELECTROBUN_REMOTE_TEMPLATE_KEEP!=='1'){
  // Windows can retain a mapped CEF DLL briefly after a clean launcher exit.
  const cleanup={recursive:true,force:true,maxRetries:windows?20:0,retryDelay:100};
  // The random app identifier owns these profiles across both launches.
  if(windows&&process.env.LOCALAPPDATA)await rm(join(process.env.LOCALAPPDATA,identifier),cleanup);
  await rm(root,cleanup);
 }
}
