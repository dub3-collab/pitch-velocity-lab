// Radar mode: measure a pitch from any angle with a hand-held phone. No rubber or plate marks.
//  1. Steady the picture: each frame is matched to the one before on textured background patches (shift + roll).
//  2. Find the ball: each frame is compared with a background made from frames before and after it, lined up
//     with the shake taken out. Small bright moving blobs are linked into tracks.
//  3. Size gives depth: the ball is 2.9 in, so its size in pixels and the lens's field of view give its distance.
//     With the direction to each point this gives the ball's path in 3D and its speed from any angle.
//  4. If the throw distance is known, the time from release to the catch gives the speed more exactly, and
//     teaches the size method a correction for this phone (lens and blur) for pitches without a distance.
(function(root){
'use strict';
const BALL_FT=2.9/12, FT_PER_MPH=1.4666667;

function Radar(o){
  this.o=Object.assign({fps:240,F:0,dist:0,ext:6.2,drag:8,scale:1},o);
  const W=o.W,H=o.H;this.W=W;this.H=H;this.w=W>>1;this.h=H>>1;
  const fps=this.o.fps;
  // background frames: a short and a longer gap on both sides (at least 2 frames)
  // long enough that a ball crawling across the picture (filmed from behind or in front) has moved off itself
  const a=Math.max(2,Math.round(0.05*fps)),b=Math.max(a+1,Math.round(0.1*fps));
  this.offs=[-b,-a,a,b];this.lag=b;
  this.fr=new Map();this.cands=new Map();this.chains=[];this.n=0;this.lastW=[0,0,0];
  // half-resolution camera: focal length and centre (full-res pixel X = 2x + 0.5)
  const Fh=this.o.F/2,cxh=(W/2-0.5)/2,cyh=(H/2-0.5)/2;this.K=[Fh,0,cxh,0,Fh,cyh,0,0,1];this.Ki=ainv(this.K);
  this.S=[2,0,0.5,0,2,0.5,0,0,1];this.Si=ainv(this.S);
  this.stats={align:0,alignFail:0};this.As=[];this.keep=o.keep?new Map():null;
}
const P=Radar.prototype;

// 3x3 homographies (row-major, 9 numbers). A turn of the phone moves every pixel by K R K^-1: exactly, even at the
// edges of the picture, where a plain shift would be off by a third for a wide lens.
function amul(A,B){const C=new Array(9);for(let i=0;i<3;i++)for(let j=0;j<3;j++)C[i*3+j]=A[i*3]*B[j]+A[i*3+1]*B[3+j]+A[i*3+2]*B[6+j];return C}
function ainv(m){const a=m[0],b=m[1],c=m[2],d=m[3],e=m[4],f=m[5],g=m[6],h=m[7],i=m[8],A=e*i-f*h,B=-(d*i-f*g),C=d*h-e*g,det=a*A+b*B+c*C;
  return[A/det,-(b*i-c*h)/det,(b*f-c*e)/det,B/det,(a*i-c*g)/det,-(a*f-c*d)/det,C/det,-(a*h-b*g)/det,(a*e-b*d)/det]}
function aap(A,x,y){const w=A[6]*x+A[7]*y+A[8];return[(A[0]*x+A[1]*y+A[2])/w,(A[3]*x+A[4]*y+A[5])/w]}
function rotv(w){const t=Math.hypot(w[0],w[1],w[2]);if(t<1e-12)return[1,0,0,0,1,0,0,0,1];const k=[w[0]/t,w[1]/t,w[2]/t],c=Math.cos(t),s=Math.sin(t),v=1-c;
  return[c+k[0]*k[0]*v,k[0]*k[1]*v-k[2]*s,k[0]*k[2]*v+k[1]*s,k[1]*k[0]*v+k[2]*s,c+k[1]*k[1]*v,k[1]*k[2]*v-k[0]*s,k[2]*k[0]*v-k[1]*s,k[2]*k[1]*v+k[0]*s,c+k[2]*k[2]*v]}
Radar.amul=amul;Radar.ainv=ainv;Radar.aap=aap;

// Add one frame. px: RGBA (4 channels) or RGB (3), full resolution.
P.push=function(px,ch){
  const W=this.W,H=this.H,w=this.w,h=this.h,n=W*H;ch=ch||4;
  const g=new Uint8Array(n),hg=new Uint8Array(w*h),hw=new Uint8Array(w*h);
  for(let i=0,j=0;j<n;i+=ch,j++)g[j]=(px[i]*77+px[i+1]*150+px[i+2]*29)>>8;
  for(let y=0;y<h;y++){const r0=2*y*W,r1=r0+W,o=y*w;
    for(let x=0;x<w;x++){const X=2*x;hg[o+x]=(g[r0+X]+g[r0+X+1]+g[r1+X]+g[r1+X+1]+2)>>2;
      const k=(r0+X)*ch,R=px[k],G=px[k+1],B=px[k+2],mn=Math.min(R,G,B),mx=Math.max(R,G,B);hw[o+x]=mx-mn<60?mn:0}}
  const f=this.n++;let A=[1,0,0,0,1,0,0,0,1];
  const prev=this.fr.get(f-1);
  if(prev){const D=this.align(prev.h,hg);A=amul(prev.A,D)}
  this.fr.set(f,{g,h:hg,w:hw,A});this.As[f]=A;if(this.keep)this.keep.set(f,{h:hg,w:hw});
  const c=f-this.lag;
  if(c>=this.lag){this.detect(c);if(this.o.live)this.check(c)}
  const old=c-this.lag-1;if(this.fr.has(old))this.fr.delete(old);
  if(this.o.live){const old2=c-Math.round(1.5*this.o.fps);this.cands.delete(old2);if(this.keep)this.keep.delete(old2);delete this.As[old2]}
  return f;
};

// Match frame cur to frame prev on textured patches. Returns the affine (half-res) from cur to prev.
P.align=function(prev,cur){
  const w=this.w,h=this.h,S=7,PS=16,cx=w/2,cy=h/2;
  const pts=[];
  // patches on a grid; keep the textured ones
  const GX=10,GY=6,cand=[];
  for(let gy=0;gy<GY;gy++)for(let gx=0;gx<GX;gx++){
    const x0=Math.round((gx+0.5)*w/GX-PS/2),y0=Math.round((gy+0.5)*h/GY-PS/2);
    if(x0<S+2||y0<S+2||x0+PS+S+2>=w||y0+PS+S+2>=h)continue;
    let t=0;for(let y=y0;y<y0+PS;y++){const r=y*w;for(let x=x0;x<x0+PS;x++){t+=Math.abs(cur[r+x]-cur[r+x+1])+Math.abs(cur[r+x]-cur[r+x+w])}}
    cand.push({x0,y0,t:t/(PS*PS)})}
  cand.sort((a,b)=>b.t-a.t);
  // predicted shift: the last turn of the phone, seen at the middle of the picture
  const lw=this.lastW,H0=amul(this.K,amul(rotv(lw),this.Ki)),[qx,qy]=aap(H0,cx,cy),px0=Math.round(qx-cx),py0=Math.round(qy-cy);
  for(const q of cand.slice(0,30)){
    if(q.t<3)break;
    let best=1e18,bx=0,by=0;const E=new Float64Array((2*S+1)*(2*S+1));
    for(let oy=-S;oy<=S;oy++)for(let ox=-S;ox<=S;ox++){
      const dx=px0+ox,dy=py0+oy;let s=0;
      for(let y=q.y0;y<q.y0+PS;y++){const r=y*w,r2=(y+dy)*w+dx;for(let x=q.x0;x<q.x0+PS;x++)s+=Math.abs(cur[r+x]-prev[r2+x])}
      E[(oy+S)*(2*S+1)+ox+S]=s;if(s<best){best=s;bx=ox;by=oy}}
    if(Math.abs(bx)===S||Math.abs(by)===S)continue;
    const at=(ox,oy)=>E[(oy+S)*(2*S+1)+ox+S],sub=(a,b,c)=>{const d=a-2*b+c;return d>0?Math.max(-0.5,Math.min(0.5,(a-c)/(2*d))):0};
    const sx=bx+sub(at(bx-1,by),at(bx,by),at(bx+1,by)),sy=by+sub(at(bx,by-1),at(bx,by),at(bx,by+1));
    const X=q.x0+(PS-1)/2,Y=q.y0+(PS-1)/2;pts.push({X,Y,tx:X+px0+sx,ty:Y+py0+sy})}
  this.stats.align++;
  if(pts.length<4){this.stats.alignFail++;return amul(this.K,amul(rotv(lw),this.Ki))}
  // fit the phone's turn (3 angles) to the patch shifts, ignoring patches on moving things (the pitcher, the ball)
  const pred=(wv,p)=>aap(amul(this.K,amul(rotv(wv),this.Ki)),p.X,p.Y);
  let wv=lw.slice(),inl=pts;
  for(let it=0;it<6;it++){
    const res=pts.map(p=>{const[a,b]=pred(wv,p);return Math.hypot(a-p.tx,b-p.ty)});
    const md=[...res].sort((a,b)=>a-b)[res.length>>1];
    inl=pts.filter((p,i)=>res[i]<Math.max(it<2?1.5:0.6,2.5*md));if(inl.length<3)inl=pts;
    // Gauss-Newton with a numerical Jacobian
    const JtJ=[[0,0,0],[0,0,0],[0,0,0]],Jtr=[0,0,0],e=1e-6;
    for(const p of inl){const[a,b]=pred(wv,p),ra=p.tx-a,rb=p.ty-b,J=[];
      for(let k=0;k<3;k++){const w2=wv.slice();w2[k]+=e;const[a2,b2]=pred(w2,p);J.push([(a2-a)/e,(b2-b)/e])}
      for(let r=0;r<3;r++){Jtr[r]+=J[r][0]*ra+J[r][1]*rb;for(let c=0;c<3;c++)JtJ[r][c]+=J[r][0]*J[c][0]+J[r][1]*J[c][1]}}
    for(let r=0;r<3;r++)JtJ[r][r]+=1e-3;
    const d=solve(JtJ,Jtr);if(!d)break;wv=wv.map((x,k)=>x+d[k]);if(Math.hypot(...d)<1e-7)break}
  this.lastW=wv;
  return amul(this.K,amul(rotv(wv),this.Ki));
};
function solve(M,v){const n=v.length,A=M.map((r,i)=>[...r,v[i]]);
  for(let i=0;i<n;i++){let p=i;for(let r=i+1;r<n;r++)if(Math.abs(A[r][i])>Math.abs(A[p][i]))p=r;[A[i],A[p]]=[A[p],A[i]];
    if(Math.abs(A[i][i])<1e-12)return null;for(let r=0;r<n;r++){if(r===i)continue;const f=A[r][i]/A[i][i];for(let c=i;c<=n;c++)A[r][c]-=f*A[i][c]}}
  return A.map((r,i)=>r[n]/r[i])}
Radar.solve=solve;

// Live use: after a track ends (and nothing could still join it), read it, report it, and start fresh.
P.check=function(c){
  const fps=this.o.fps,minLen=Math.max(8,Math.round(0.04*fps)),joinWin=Math.round(0.05*fps)+2;
  for(const ch of this.chains){const L=ch.p[ch.p.length-1].f;if(ch.p.length>=minLen&&c-L>4&&!ch.sched){ch.sched=true;this.evalAt=Math.max(this.evalAt||0,L+joinWin+6)}}
  if(this.evalAt&&c>=this.evalAt){
    // wait while the best track (joined across short gaps) is still growing
    const bb=this.best();if(bb&&c-bb.ch.p[bb.ch.p.length-1].f<=4+joinWin){this.evalAt=c+5;return}
    this.evalAt=0;let r=null;
    try{r=this.result()}catch(e){r=null}
    this.chains=this.chains.filter(ch=>c-ch.p[ch.p.length-1].f<=4&&ch.p.length<minLen);
    if(r&&r.vSize>35&&r.vSize<115&&r.span>12&&(!this.lastEnd||r.first>this.lastEnd)){this.lastEnd=r.last;this.count=(this.count||0)+1;if(this.onPitch)this.onPitch(r)}}
  // Every couple of seconds with nothing in flight, make the current view the reference, so a phone that slowly
  // turns over minutes never drifts far from it.
  if(c%Math.round(2*fps)===0&&!this.chains.some(ch=>ch.p.length>=3)){
    const M=this.fr.get(c);if(!M)return;const R=ainv(M.A);
    for(const [f,fr] of this.fr)fr.A=amul(R,fr.A);
    for(const k in this.As)this.As[k]=amul(R,this.As[k]);
    this.chains=[];this.cands.clear()}
};

// Find ball-like moving blobs in frame c.
P.detect=function(c){
  const w=this.w,h=this.h,M=this.fr.get(c);if(!M)return;
  const others=this.offs.map(o=>this.fr.get(c+o));if(others.some(x=>!x))return;
  const Gs=others.map(o=>amul(ainv(o.A),M.A));       // c's pixel -> other frame's pixel
  const d=new Int16Array(w*h),bgA=new Uint8Array(w*h);let sum=0,cnt=0;
  const v=[0,0,0,0];
  for(let y=1;y<h-1;y++){
    for(let k=0;k<4;k++){}
    for(let x=1;x<w-1;x++){
      let ok=true;
      for(let k=0;k<4;k++){const G=Gs[k],iw=1/(G[6]*x+G[7]*y+G[8]),X=(G[0]*x+G[1]*y+G[2])*iw,Y=(G[3]*x+G[4]*y+G[5])*iw;
        if(X<0||Y<0||X>=w-1||Y>=h-1){ok=false;break}
        const x0=X|0,y0=Y|0,fx=X-x0,fy=Y-y0,a=others[k].h,i=y0*w+x0;
        v[k]=(a[i]*(1-fx)+a[i+1]*fx)*(1-fy)+(a[i+w]*(1-fx)+a[i+w+1]*fx)*fy}
      if(!ok)continue;
      // median of 4 = mean of the middle two
      let a0=v[0],a1=v[1],a2=v[2],a3=v[3],t;
      if(a0>a1){t=a0;a0=a1;a1=t}if(a2>a3){t=a2;a2=a3;a3=t}
      const lo=Math.max(a0,a2),hi=Math.min(a1,a3),bg=(lo+hi)/2;
      const i=y*w+x,dv=M.h[i]-bg;d[i]=dv;bgA[i]=bg;sum+=Math.abs(dv);cnt++}}
  const th=Math.max(10,(sum/Math.max(1,cnt))*6+4);
  const seen=new Uint8Array(w*h),q=new Int32Array(w*h),out=[];
  for(let i=0;i<w*h;i++){if(d[i]<th||seen[i])continue;
    let qn=0,n=0,sx=0,sy=0,sw=0,x0=1e9,x1=-1,y0=1e9,y1=-1,wh=0,pk=0;q[qn++]=i;seen[i]=1;
    while(qn){const j=q[--qn],x=j%w,y=(j/w)|0,wt=d[j];n++;sx+=x*wt;sy+=y*wt;sw+=wt;wh+=M.w[j];if(wt>pk)pk=wt;
      if(x<x0)x0=x;if(x>x1)x1=x;if(y<y0)y0=y;if(y>y1)y1=y;
      if(n>4000)continue;
      for(const nj of [j-1,j+1,j-w,j+w])if(nj>=0&&nj<w*h&&!seen[nj]&&d[nj]>=th*0.6){seen[nj]=1;q[qn++]=nj}}
    const bw=x1-x0+1,bh=y1-y0+1;
    if(n>1500||bw>70||bh>70)continue;
    if(n>6&&n/(bw*bh)<0.3)continue;
    if(Math.max(bw,bh)>4.5*Math.min(bw,bh)+2)continue;
    const xi=sx/sw,yi=sy/sw,[xr,yr]=aap(M.A,xi,yi);
    out.push({f:c,xi,yi,x:xr,y:yr,n,pk,white:wh/n})}
  out.sort((a,b)=>b.pk*Math.sqrt(b.n)-a.pk*Math.sqrt(a.n));if(out.length>40)out.length=40;
  for(const o of out)this.measure(o,M,others,Gs);
  this.cands.set(c,out);
  this.link(c,out);
};

// Ball size on the full-resolution frame from its brightness: the light it adds over the background, divided by
// how much brighter the ball is than the background, is its area. This holds even when blur smears it.
P.measure=function(o,M,others,Gs){
  const W=this.W,H=this.H,cx=2*o.xi+0.5,cy=2*o.yi+0.5,r0=Math.sqrt(o.n/Math.PI)*2;
  const R=Math.max(4,r0*1.4+3),Rr=R+2.5;
  const GF=Gs.map(G=>amul(this.S,amul(G,this.Si)));
  let fl=0,na=0,ring=0,nr=0,ringB=0,mx=0;const core=[],pix=[];
  const xa=Math.max(1,Math.floor(cx-Rr)),xb=Math.min(W-2,Math.ceil(cx+Rr)),ya=Math.max(1,Math.floor(cy-Rr)),yb=Math.min(H-2,Math.ceil(cy+Rr));
  const v=[0,0,0,0];
  for(let y=ya;y<=yb;y++)for(let x=xa;x<=xb;x++){
    const r=Math.hypot(x-cx,y-cy);if(r>Rr)continue;
    let ok=true;
    for(let k=0;k<4;k++){const G=GF[k],iw=1/(G[6]*x+G[7]*y+G[8]),X=(G[0]*x+G[1]*y+G[2])*iw,Y=(G[3]*x+G[4]*y+G[5])*iw;
      if(X<0||Y<0||X>=W-1||Y>=H-1){ok=false;break}
      const x0=X|0,y0=Y|0,fx=X-x0,fy=Y-y0,a=others[k].g,i=y0*W+x0;
      v[k]=(a[i]*(1-fx)+a[i+1]*fx)*(1-fy)+(a[i+W]*(1-fx)+a[i+W+1]*fx)*fy}
    if(!ok)continue;
    let a0=v[0],a1=v[1],a2=v[2],a3=v[3],t;
    if(a0>a1){t=a0;a0=a1;a1=t}if(a2>a3){t=a2;a2=a3;a3=t}
    const bg=(Math.max(a0,a2)+Math.min(a1,a3))/2,val=M.g[y*W+x],dv=val-bg;
    if(r<=R){fl+=dv;na++;core.push(val);if(dv>mx)mx=dv;pix.push(x,y,dv)}else{ring+=dv;ringB+=bg;nr++}}
  const ringM=nr?ring/nr:0;o.flux=Math.max(0.5,fl-ringM*na);o.bgL=nr?ringB/nr:0;
  core.sort((a,b)=>b-a);const kk=Math.max(1,Math.round(core.length*0.04));let cs=0;for(let i=0;i<kk;i++)cs+=core[i];
  o.core=cs/kk;o.cx=cx;o.cy=cy;o.contr=mx;
  {const pp=new Float32Array(pix.length);for(let i=0;i<pix.length;i+=3){pp[i]=pix[i]-cx;pp[i+1]=pix[i+1]-cy;pp[i+2]=pix[i+2]-ringM}o.pix=pp}
  // spread of the ball's light (second moments), for its width across the direction it moves
  let sw=0,mx_=0,my_=0;for(let i=0;i<pix.length;i+=3){const wv=pix[i+2]-ringM;if(wv<=0)continue;sw+=wv;mx_+=wv*pix[i];my_+=wv*pix[i+1]}
  if(sw>0){mx_/=sw;my_/=sw;let a=0,b=0,c=0;for(let i=0;i<pix.length;i+=3){const wv=pix[i+2]-ringM;if(wv<=0)continue;const dx=pix[i]-mx_,dy=pix[i+1]-my_;a+=wv*dx*dx;b+=wv*dx*dy;c+=wv*dy*dy}
    o.mxx=a/sw;o.mxy=b/sw;o.myy=c/sw;o.fx=mx_;o.fy=my_}
};

// Link blobs into tracks (in steadied coordinates).
P.link=function(c,cs){
  const used=new Set();
  const act=this.chains.filter(ch=>!ch.closed&&c-ch.p[ch.p.length-1].f<=4);
  const pairs=[];
  for(const ch of act){const L=ch.p[ch.p.length-1],gap=c-L.f;let px,py,tol;
    if(ch.p.length>=2){const Q=ch.p[Math.max(0,ch.p.length-3)],dt=L.f-Q.f,vx=(L.x-Q.x)/dt,vy=(L.y-Q.y)/dt;
      px=L.x+vx*gap;py=L.y+vy*gap;tol=1.5+0.35*Math.hypot(vx,vy)*gap+0.3*Math.sqrt(L.n)}
    else{px=L.x;py=L.y;tol=30*gap}
    cs.forEach((o,k)=>{const dd=Math.hypot(o.x-px,o.y-py);if(dd<tol)pairs.push({ch,k,dd:dd/tol})})}
  pairs.sort((a,b)=>a.dd-b.dd);const took=new Set();
  for(const p of pairs){if(took.has(p.ch)||used.has(p.k))continue;took.add(p.ch);used.add(p.k);p.ch.p.push(cs[p.k])}
  for(const ch of this.chains)if(!ch.closed&&c-ch.p[ch.p.length-1].f>4)ch.closed=true;
  cs.forEach((o,k)=>{if(!used.has(k))this.chains.push({p:[o]})});
  if(this.chains.length>600)this.chains=this.chains.filter(ch=>ch.p.length>2||c-ch.p[ch.p.length-1].f<=4);
};

// Pick the pitch: a long, smooth, white track that moves (across the picture or toward/away from the camera).
P.best=function(){
  const fps=this.o.fps,minLen=Math.max(8,Math.round(0.04*fps));let best=null;
  // join tracks broken where the ball passed something (a body, a glove) or was too faint for a few frames
  // (on copies, so live tracks keep growing untouched until the pitch is read)
  const long=this.chains.filter(c=>c.p.length>=5).sort((a,b)=>a.p[0].f-b.p[0].f).map(c=>({p:c.p.slice(),dead:false}));
  for(let changed=true;changed;){changed=false;
    for(const A of long){if(A.dead)continue;const pa=A.p.slice(-14),t0=pa[0].f,T=pa.map(q=>q.f-t0);
      const fx=polyfit(T,pa.map(q=>q.x),pa.length>=6?2:1),fy=polyfit(T,pa.map(q=>q.y),pa.length>=6?2:1),fa=A.p[A.p.length-1].f;
      const st=Math.hypot(pa[pa.length-1].x-pa[0].x,pa[pa.length-1].y-pa[0].y)/Math.max(1,fa-t0);
      let bestB=null;
      // B may also overlap A's end (two tracks on the same ball for a few frames): use B's part after A
      for(const B of long){if(B===A||B.dead||B.p[0].f<=A.p[0].f)continue;const q=B.p.find(x=>x.f>fa);if(!q)continue;const fb=q.f;
        if(fb>fa+Math.round(0.05*fps)+2||B.p[0].f<fa-12)continue;
        const dd=Math.hypot(polyval(fx,fb-t0)-q.x,polyval(fy,fb-t0)-q.y),tol=3+0.3*st*(fb-fa);
        if(dd<tol&&(!bestB||dd<bestB.dd))bestB={B,dd}}
      if(bestB){A.p=A.p.concat(bestB.B.p.filter(x=>x.f>fa));bestB.B.dead=true;changed=true}}}
  for(const ch of long){if(ch.dead)continue;const p=ch.p;if(p.length<minLen)continue;
    const t0=p[0].f;let rs=0;
    for(let s0=0;s0<p.length;s0+=20){const seg=p.slice(s0,Math.min(p.length,s0+20));if(seg.length<5){continue}
      const T=seg.map(q=>q.f-t0),fx=polyfit(T,seg.map(q=>q.x),2),fy=polyfit(T,seg.map(q=>q.y),2);
      seg.forEach((q,i)=>{rs+=(polyval(fx,T[i])-q.x)**2+(polyval(fy,T[i])-q.y)**2})}
    const rms=Math.sqrt(rs/p.length),fx=null,fy=null;
    const disp=Math.hypot(p[p.length-1].x-p[0].x,p[p.length-1].y-p[0].y);
    const fl=p.map(q=>q.flux).sort((a,b)=>a-b),grow=Math.sqrt(Math.max(fl[fl.length-1],1)/Math.max(fl[0],1));
    if(disp<8&&grow<1.5)continue;
    if(rms>1.5+0.02*disp)continue;
    const wh=p.reduce((s,q)=>s+q.white,0)/p.length;
    const sc=p.length*(0.3+wh/255)/(1+rms);
    if(!best||sc>best.sc)best={ch,sc,rms,disp,fx,fy,t0}}
  return best;
};

function polyfit(T,Y,deg,Wt){const n=deg+1,M=Array.from({length:n},()=>new Array(n).fill(0)),v=new Array(n).fill(0);
  T.forEach((t,i)=>{const w=Wt?Wt[i]:1,pw=[];for(let k=0;k<n;k++)pw.push(t**k);for(let a=0;a<n;a++){v[a]+=w*pw[a]*Y[i];for(let b=0;b<n;b++)M[a][b]+=w*pw[a]*pw[b]}});
  return solve(M,v)||new Array(n).fill(0)}
function polyval(c,t){let s=0;for(let k=c.length-1;k>=0;k--)s=s*t+c[k];return s}
Radar.polyfit=polyfit;Radar.polyval=polyval;

// Find the white ball near a predicted (steadied) spot in frame f. Returns its steadied position or null.
P.findWhite=function(f,px,py,rad,thr){
  const fr=this.keep&&this.keep.get(f),A=this.As[f];if(!fr||!A)return null;
  const w=this.w,h=this.h,[x,y]=aap(ainv(A),px,py);
  const x0=Math.max(0,Math.floor(x-rad)),x1=Math.min(w-1,Math.ceil(x+rad)),y0=Math.max(0,Math.floor(y-rad)),y1=Math.min(h-1,Math.ceil(y+rad));
  if(x1<=x0||y1<=y0)return null;
  const ww=x1-x0+1,seen=new Uint8Array(ww*(y1-y0+1));let best=null;
  for(let yy=y0;yy<=y1;yy++)for(let xx=x0;xx<=x1;xx++){const li=(yy-y0)*ww+xx-x0;if(seen[li]||fr.w[yy*w+xx]<thr)continue;
    const st=[li];seen[li]=1;let n=0,sx=0,sy=0;
    while(st.length){const j=st.pop(),jx=j%ww+x0,jy=((j/ww)|0)+y0;n++;sx+=jx;sy+=jy;
      for(const[nx,ny]of[[jx-1,jy],[jx+1,jy],[jx,jy-1],[jx,jy+1]]){if(nx<x0||ny<y0||nx>x1||ny>y1)continue;const nj=(ny-y0)*ww+nx-x0;if(seen[nj]||fr.w[ny*w+nx]<thr)continue;seen[nj]=1;st.push(nj)}}
    const cx=sx/n,cy=sy/n,dd=Math.hypot(cx-x,cy-y);if(n>this.maxBallArea)continue;
    if(!best||dd<best.dd)best={dd,cx,cy,n}}
  if(!best)return null;const [rx,ry]=aap(A,best.cx,best.cy);return{x:rx,y:ry,dd:best.dd,n:best.n};
};

// Ball diameter (full-res px) for each track point. Across the line of travel, the light summed along the line has
// a peak of (contrast x diameter) and a total of (contrast x area), so diameter = 4 x total / (pi x peak), whatever
// the blur. The ball's contrast is then taken as the track's median, which steadies the noisy single readings.
P.sizes=function(p){
  const dirs=p.map((q,i)=>{const a=p[Math.max(0,i-2)],c=p[Math.min(p.length-1,i+2)];const dx=c.x-a.x,dy=c.y-a.y,l=Math.hypot(dx,dy);return l>0.5?[dx/l,dy/l]:null});
  const conts=[];
  p.forEach((q,i)=>{if(!q.pix)return;const[ux,uy]=dirs[i]||[1,0],nx=-uy,ny=ux;
    const R=Math.ceil(Math.sqrt(q.pix.length/3/Math.PI))+2,prof=new Float64Array(2*R+3);
    for(let j=0;j<q.pix.length;j+=3){const u=q.pix[j]*nx+q.pix[j+1]*ny+R+1,b0=Math.floor(u),fr=u-b0;if(b0<0||b0+1>=prof.length)continue;prof[b0]+=q.pix[j+2]*(1-fr);prof[b0+1]+=q.pix[j+2]*fr}
    let bi=1;for(let j=1;j<prof.length-1;j++)if(prof[j]>prof[bi])bi=j;
    const a=prof[bi-1],bb=prof[bi],c=prof[bi+1],den=a-2*bb+c,pk=den<0?bb-(a-c)*(a-c)/(8*den):bb;
    let tot=0;for(const v of prof)tot+=v;
    if(pk<=0||tot<=0)return;const d=4*tot/(Math.PI*pk);q.dProf=d;if(d>2)conts.push({i,c:pk/d,d})});
  // contrast changes as the ball crosses different backgrounds: use a running median along the track
  return p.map((q,i)=>{const near=conts.filter(c=>Math.abs(c.i-i)<=15).map(c=>c.c);
    const con=near.length>=4?median(near):conts.length?median(conts.map(c=>c.c)):Math.max(6,q.core-q.bgL);
    return 2*Math.sqrt(q.flux/Math.max(4,con)/Math.PI)*this.o.scale});
};
P.to3d=function(p,dias){const F=this.o.F,cx=this.W/2,cy=this.H/2,fps=this.o.fps,t0=p[0].f;
  return p.map((q,i)=>{const X=2*q.x+0.5,Y=2*q.y+0.5,xn=(X-cx)/F,yn=-(Y-cy)/F,z=F*BALL_FT/dias[i];
    const z2=this.o.zOverride?this.o.zOverride(q.f,z):z;
    return{t:(q.f-t0)/fps,f:q.f,dia:dias[i],z:z2,P:[xn*z2,yn*z2,z2],n:norm([xn,yn,1])}})};
P.fitPts=function(pts){const k=this.k;let fit=fit3d(pts,k,null,this.o.F);
  for(let it=0;it<2;it++){const res=pts.map(q=>{const e=sub(evalFit(fit,q.t,k),q.P);return Math.abs(dot(e,q.n))/q.z});
    const sg=median(res)*1.4826+1e-4;pts.forEach((q,i)=>q.out=res[i]>3.5*sg);fit=fit3d(pts.filter(q=>!q.out),k,null,this.o.F)}
  return fit};
// where the fitted path puts the ball in frame f: steadied half-res position and diameter
P.project=function(fit,t){const P_=evalFit(fit,t,this.k),F=this.o.F;
  return{x:(this.W/2+F*P_[0]/P_[2]-0.5)/2,y:(this.H/2-F*P_[1]/P_[2]-0.5)/2,dia:F*BALL_FT/P_[2]}};

// Turn the chosen track into speed.
P.result=function(){
  const b=this.best();if(!b)return null;
  const o=this.o,fps=o.fps,k=-Math.log(1-o.drag/100)/55;this.k=k;let p=b.ch.p.slice();
  // 1. The end: a ball that suddenly slows (in the glove) is the catch, not flight.
  const steps=[];for(let i=1;i<p.length;i++)steps.push(Math.hypot(p[i].x-p[i-1].x,p[i].y-p[i-1].y)/(p[i].f-p[i-1].f));
  let rest=null;
  // (it must stay slow from there to the end of the track, for at least two frames)
  for(let i=Math.max(8,p.length>>1);i<p.length;i++){const ref=median(steps.slice(i-8,i-1));
    if(ref>1.2&&steps[i-1]<0.65*ref&&p.length-i>=2&&steps.slice(i-1).every(st=>st<0.65*ref)){rest=p[i];p=p.slice(0,i);break}}
  // 2. Sizes and the 3D path.
  let dias=this.sizes(p);
  // (off by default here: in tests on the browser path it cut good flight more often than it removed the glove)
  // The end, again, in 3D: after the catch the ball (in the glove, or whatever the track picked up next) leaves
  // the flight path. Fit the first part and cut where two points in a row are off it.
  const minLen=Math.max(8,Math.round(0.04*fps));
  if(!rest&&p.length>=20&&this.o.trim){const n0=Math.max(minLen,Math.floor(p.length*0.6)),fh=this.fitPts(this.to3d(p.slice(0,n0),dias.slice(0,n0))),t0=p[0].f;
    let bad=0;for(let i=n0;i<p.length;i++){const pr=this.project(fh,(p[i].f-t0)/fps),off=Math.hypot(pr.x-p[i].x,pr.y-p[i].y),tol=2.5+0.15*pr.dia+0.05*(i-n0);
      if(off>tol||Math.abs(dias[i]/pr.dia-1)>0.5)bad++;else bad=0;
      if(bad===3){rest=p[i-2];p=p.slice(0,i-2);dias=dias.slice(0,i-2);break}}}
  let pts=this.to3d(p,dias),fit=this.fitPts(pts);
  const wh=median(p.slice(0,12).map(q=>q.white));this.maxBallArea=Math.max(12,3*median(p.map(q=>q.n)));
  const t0f=p[0].f;
  // 3. The release: follow the white ball back toward the hand while it stays on the fitted path.
  let S=p[0].f,back=0;
  if(this.keep){const S0=S;for(let f=S0-1;f>=S0-12;f--){const pr=this.project(fit,(f-t0f)/fps),pn=this.project(fit,(f+1-t0f)/fps),st=Math.hypot(pr.x-pn.x,pr.y-pn.y);
      const r=this.findWhite(f,pr.x,pr.y,2.5+0.4*st+0.3*pr.dia,Math.max(60,wh*0.7));
      if(!r||r.dd>1.0+0.25*pr.dia+0.1*st*(S-f))break;back++;S=f}}
  // 4. The catch: if the ball wasn't seen stopping, look a few frames past the end.
  let E=p[p.length-1].f,tCatchF=E+0.5;
  if(rest){const L=p[p.length-1],st=Math.hypot(L.x-rest.x,L.y-rest.y),ref=median(steps.slice(-8));tCatchF=L.f+Math.min(1,st/Math.max(0.5,ref))}
  else if(this.keep){for(let f=E+1;f<=E+5;f++){const pr=this.project(fit,(f-t0f)/fps),pn=this.project(fit,(f-1-t0f)/fps),st=Math.hypot(pr.x-pn.x,pr.y-pn.y);
      const r=this.findWhite(f,pr.x,pr.y,2+0.3*st+0.3*pr.dia,Math.max(60,wh*0.7));
      if(!r||r.dd>1.0+0.25*pr.dia+0.15*st)break;E=f;tCatchF=f+0.5}}
  const tRelF=S-0.5;
  const v0=Math.hypot(...fit.V);
  const tRel=(tRelF-t0f)/fps,tCatch=(tCatchF-t0f)/fps;
  const vRel=v0/(1+k*v0*tRel);
  const P0=evalFit(fit,tRel,k),P1=evalFit(fit,tCatch,k);
  const span=Math.hypot(...sub(P1,P0));
  const r={vSize:vRel/FT_PER_MPH,span,ballPts:pts.length,first:S,last:E,relF:tRelF,catchF:tCatchF,back,rest:!!rest,rms:b.rms,
    zFirst:pts[0].z,zLast:pts[pts.length-1].z,fit,pts,P0,P1,tRel,tCatch,ballL:0,ballC:0};
  // 5. Known distance: time from release to catch, with drag.
  if(o.dist>0){const D=o.dist-o.ext+1,T=tCatch-tRel,vT=(Math.exp(k*D)-1)/(k*T);
    r.vTof=vT/FT_PER_MPH;r.D=D;r.T=T;r.ratio=span/D;
    r.tofOk=r.ratio>0.75&&r.ratio<1.3}
  r.distEst=span+o.ext-1;
  r.v=r.tofOk?r.vTof:r.vSize;
  return r;
};
function median(a){const s=[...a].sort((x,y)=>x-y),m=s.length>>1;return s.length?(s.length%2?s[m]:(s[m-1]+s[m])/2):0}
function norm(v){const l=Math.hypot(...v);return v.map(x=>x/l)}
function dot(a,b){return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]}
function sub(a,b){return[a[0]-b[0],a[1]-b[1],a[2]-b[2]]}
function tau(t,v,k){return v>0?Math.log(1+k*v*t)/(k*v):t}
function evalFit(f,t,k){const s=tau(t,f.v,k);return[0,1,2].map(i=>f.P0[i]+f.V[i]*s+0.5*f.A[i]*t*t)}
function fit3d(pts,k,_,F){
  // unknowns: P0(3) V(3) A(3). Each point: weight matrix nn'/sz^2 + (I-nn')/sp^2
  let v=0,last=null;for(let it=0;it<4;it++){
    const M=Array.from({length:9},()=>new Array(9).fill(0)),b=new Array(9).fill(0);
    for(const q of pts){const s=tau(q.t,v,k),c=[1,s,0.5*q.t*q.t],n=q.n,sz=Math.max(0.05,q.z*0.06),sp=Math.max(0.01,q.z*1.0/F);
      const Wm=[[0,0,0],[0,0,0],[0,0,0]];for(let i=0;i<3;i++)for(let j=0;j<3;j++)Wm[i][j]=n[i]*n[j]/(sz*sz)+((i===j?1:0)-n[i]*n[j])/(sp*sp);
      for(let a=0;a<3;a++)for(let i=0;i<3;i++){const ra=a*3+i;for(let bb=0;bb<3;bb++)for(let j=0;j<3;j++){M[ra][bb*3+j]+=c[a]*c[bb]*Wm[i][j]}
        for(let j=0;j<3;j++)b[ra]+=c[a]*Wm[i][j]*q.P[j]}}
    // keep the curve gentle: a weak prior pulling A toward zero (gravity and spin bend the path only a little),
    // and no bending along the line of travel (drag is already in tau), so A can't trade off against the speed
    for(let i=0;i<3;i++)M[6+i][6+i]+=1e-3;
    if(last){const u=norm(last.V);for(let i=0;i<3;i++)for(let j=0;j<3;j++)M[6+i][6+j]+=1e4*u[i]*u[j]}
    const s=solve(M,b);if(!s)break;
    const fit={P0:s.slice(0,3),V:s.slice(3,6),A:s.slice(6,9),v};v=Math.hypot(...fit.V);fit.v=v;
    if(it===3)return fit;
    last=fit}
  return last;
}
Radar.median=median;
root.Radar=Radar;
})(typeof window!=='undefined'?window:module.exports);
