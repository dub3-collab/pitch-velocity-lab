const puppeteer=require('puppeteer-core');const clip=process.argv[2];const m=require('./'+clip+'.json');
(async()=>{const b=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',args:['--no-sandbox','--autoplay-policy=no-user-gesture-required']});
const p=await b.newPage();await p.setViewport({width:1300,height:1000});p.on('pageerror',e=>console.log('ERR',e.message));p.on('console',e=>{if(e.type()==='error')console.log('CONSOLE',e.text())});
await p.goto('file:///home/user/pitchvelo/index.html');
await p.evaluate(()=>{localStorage.clear();localStorage.setItem('pitchvelo-setup-v1',JSON.stringify({setup:'radar',dist:60.5}))});
await p.reload();
const fov=2*Math.atan(m.W/2/m.F)*180/Math.PI;
await p.evaluate(f=>{const s=document.getElementById('lens');const o=document.createElement('option');o.value=f;o.textContent='test';s.append(o);s.value=f},fov);
const t0=Date.now();
await (await p.$('#file')).uploadFile('/home/user/test/'+clip);
await p.waitForFunction(()=>JSON.parse(localStorage.getItem('pitchvelo-log-v1')||'[]').length>=1||/No pitch/.test(document.getElementById('toast').textContent),{timeout:600000,polling:500});
const r=await p.evaluate(()=>({toast:document.getElementById('toast').textContent,txt:['rV','rVs','rP','rE','rEs','rPl','rT','rC','rCs','quality','setupNote'].map(i=>document.getElementById(i).textContent),
  hidden:['bTrack','bFindCal','distL','lensL'].map(i=>i+':'+document.getElementById(i).hidden).join(' ')}));
console.log('secs',((Date.now()-t0)/1000).toFixed(1),r.toast,'truth',m.v);console.log(r.txt.join(' | '));console.log(r.hidden);
await p.screenshot({path:'tr.png'});
await b.close()})();
