# Synthetic behind-the-mound clip with known velocity, run (HB) and ride (IVB).
import numpy as np, subprocess, math, json, sys, os
W,H=1920,1080; FPS=int(os.environ.get('FPS','240'))
v_mph=float(sys.argv[1]); HB=float(sys.argv[2]); IVB=float(sys.argv[3]); out=sys.argv[4]
X0=float(os.environ.get('X0','1.8')); Y0=float(os.environ.get('Y0','5.8')); EXT=float(os.environ.get('EXT','6.2'))
CAMZ=float(os.environ.get('CAMZ','-16')); CAMY=float(os.environ.get('CAMY','6.5')); F=float(os.environ.get('F','1700')); CAMX=float(os.environ.get('CAMX','0'))
PF=60.5-17/12; g=32.174; k=-math.log(0.92)/55; v0=v_mph*1.4666667
AIMZ=float(os.environ.get('AIMZ','28')); VIEW=os.environ.get('VIEW','pitcher')
if VIEW=='catcher':
    CAMZ=60.5+float(os.environ.get('CAMBACK','14')); AIMZ=float(os.environ.get('AIMZ','30'))
    th=math.atan2(CAMY-3.5,CAMZ-AIMZ)
    fw=np.array([0,-math.sin(th),-math.cos(th)]); up=np.array([0,math.cos(th),-math.sin(th)]); rt=np.array([-1.0,0,0])
else:
    th=math.atan2(CAMY-2.0,AIMZ-CAMZ)
    fw=np.array([0,-math.sin(th),math.cos(th)]); up=np.array([0,math.cos(th),math.sin(th)]); rt=np.array([1.0,0,0])
C=np.array([CAMX,CAMY,CAMZ])
cxp,cyp=W/2,H/2
def proj(P):
    d=np.array(P,float)-C; zc=d@fw; return cxp+F*(d@rt)/zc, cyp-F*(d@up)/zc, zc
# background by ray casting onto the ground plane
yy,xx=np.mgrid[0:H,0:W].astype(np.float32)
dx=(xx-cxp)/F; dy=-(yy-cyp)/F
dirx=dx*rt[0]+dy*up[0]+fw[0]; diry=dx*rt[1]+dy*up[1]+fw[1]; dirz=dx*rt[2]+dy*up[2]+fw[2]
rng=np.random.default_rng(3)
bg=np.zeros((H,W,3),np.float32); bg[:]=(120,150,190)
with np.errstate(divide='ignore',invalid='ignore'):
    t=-CAMY/diry
gx=CAMX+t*dirx; gz=CAMZ+t*dirz; ground=(diry<0)&(gz<95)&(gz>-35)
grass=np.array((70,110,60),np.float32); dirt=np.array((150,115,85),np.float32)
bg[ground]=grass
mound=ground&(np.hypot(gx,gz+0.5)<9); bg[mound]=dirt
home=ground&(np.hypot(gx,gz-60.5)<13); bg[home]=dirt
# mowing stripes
stripe=ground&~mound&~home&((np.floor(gz/8)%2)==0); bg[stripe]=(80,122,66)
# backstop wall at z=95
WZ=95 if VIEW!='catcher' else -35
wall=(~ground)&(dirz*(WZ-CAMZ)>0); tw=(WZ-CAMZ)/np.where(np.abs(dirz)>1e-6,dirz,1); wy=CAMY+tw*diry
bg[wall&(wy<12)]=(45,70,55)
# plate (front edge 17 in at PF, sides, point at 60.5)
pl=ground&(np.abs(gx)<=8.5/12)&(gz>=PF)&(gz<=PF+8.5/12); tri=ground&(gz>PF+8.5/12)&(gz<=60.5)&(np.abs(gx)<=(60.5-gz)); bg[pl|tri]=(235,235,230)
# rubber: 24 x 6 in on top of the 10 in mound
t2=(10/12-CAMY)/diry; rx=CAMX+t2*dirx; rz=CAMZ+t2*dirz
rub=(diry<0)&(np.abs(rx)<=1)&(rz>=-0.5)&(rz<=0); bg[rub]=(240,240,235)
bg+=rng.normal(0,6,(H,W,1)).astype(np.float32)
def disc(img,c,r,col,soft=True):
    x0,x1=int(max(0,c[0]-r-3)),int(min(W,c[0]+r+4)); y0,y1=int(max(0,c[1]-r-3)),int(min(H,c[1]+r+4))
    if x1<=x0 or y1<=y0: return
    d=np.hypot(xx[y0:y1,x0:x1]-c[0],yy[y0:y1,x0:x1]-c[1]); a=np.clip(r+0.5-d,0,1)[...,None]
    img[y0:y1,x0:x1]=img[y0:y1,x0:x1]*(1-a)+np.array(col,np.float32)*a
def ell(img,c,rx_,ry_,col):
    x0,x1=int(max(0,c[0]-rx_)),int(min(W,c[0]+rx_)); y0,y1=int(max(0,c[1]-ry_)),int(min(H,c[1]+ry_))
    if x1<=x0 or y1<=y0: return
    m=((xx[y0:y1,x0:x1]-c[0])/rx_)**2+((yy[y0:y1,x0:x1]-c[1])/ry_)**2<=1; img[y0:y1,x0:x1][m]=col
def thick(img,a,b,w,col):
    L=int(math.hypot(b[0]-a[0],b[1]-a[1]))+1
    for i in range(0,L,3): t=i/L; disc(img,(a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t),w,col,False)
# flight
dA=PF-EXT; T=(math.exp(k*dA)-1)/(k*v0)
ax=2*(HB/12)/T**2; ay=2*(IVB/12)/T**2
XT=float(os.environ.get('XT','-0.2')); YT=float(os.environ.get('YT','2.3'))
vx=(XT-X0-0.5*ax*T*T)/T; vy=(YT-Y0-0.5*(ay-g)*T*T)/T
REL=60; frames=REL+int((T+0.25)*FPS)
if os.environ.get('DRY'): frames=1
truth=dict(v=v_mph,hb=HB,ivb=IVB,x0=X0,y0=Y0,ext=EXT,T=T,rel=REL)
# catch depth (glove a foot behind the back of the plate)
ZC=61.5; Tc=(math.exp(k*(ZC-EXT))-1)/(k*v0)
p=subprocess.Popen(['ffmpeg','-y','-loglevel','error','-f','rawvideo','-pix_fmt','rgb24','-s',f'{W}x{H}','-r',str(FPS),'-i','-','-c:v','libx264','-pix_fmt','yuv420p','-crf','18',out],stdin=subprocess.PIPE)
pts=[]
for f in range(frames):
    img=bg.copy(); t=(f-REL)/FPS
    gp=proj((XT+0.1,YT+0.1,ZC))
    def catcher():
        cat=proj((0,1.6,63.0)); ell(img,(cat[0],cat[1]),F*1.1/cat[2],F*1.7/cat[2],(35,35,45))
        hd=proj((0,3.4,63.3)); disc(img,(hd[0],hd[1]),F*0.45/hd[2],(30,30,35),False)
    def glove(): disc(img,(gp[0],gp[1]),F*0.45/gp[2],(105,70,40),False)
    def ball():
        if 0<=t<Tc:
            z=EXT+math.log(1+k*v0*t)/k; X=X0+vx*t+0.5*ax*t*t; Y=Y0+vy*t+0.5*(ay-g)*t*t
            b=proj((X,Y,z)); disc(img,(b[0],b[1]),F*0.1208/b[2],(236,236,230)); pts.append((f,b[0],b[1],z,X,Y))
        elif t>=Tc: disc(img,(gp[0],gp[1]),F*0.1208/gp[2]*0.8,(200,200,195))
    def pitcher():
        prog=min(max((t+0.25)/0.3,0),1); bz=1.0+prog*3.0
        torso=proj((0.6,4.3,bz)); ell(img,(torso[0],torso[1]),F*0.75/torso[2],F*1.3/torso[2],(30,30,40))
        head=proj((0.7,6.0,bz)); disc(img,(head[0],head[1]),F*0.4/head[2],(25,25,30),False)
        legs=proj((0.4,1.4,bz-0.3)); ell(img,(legs[0],legs[1]),F*0.6/legs[2],F*1.4/legs[2],(30,30,40))
        sh=proj((1.2,5.4,bz))
        if t<0: hz=EXT+t*40; hp=(X0-0.2*t*10,Y0+min(1.0,-t*4),max(bz,hz))
        else: hp=(X0-1.5*min(1,t/0.15),Y0-3*min(1,t/0.15),EXT+1.5*min(1,t/0.15))
        hpx=proj(hp); thick(img,sh,hpx,F*0.18/hpx[2],(30,30,40))
        if t<0:
            disc(img,(hpx[0],hpx[1]),F*0.1208/hpx[2],(236,236,230)); disc(img,(hpx[0]+F*0.1/hpx[2],hpx[1]),F*0.12/hpx[2],(30,30,40),False)
    order=[catcher,glove,ball,pitcher] if VIEW!='catcher' else [pitcher,glove,ball,catcher]
    for fn in order: fn()
    img+=rng.normal(0,3,(H,W,1)).astype(np.float32)
    p.stdin.write(np.clip(img,0,255).astype(np.uint8).tobytes())
p.stdin.close(); p.wait()
rl,rr=proj((-1,10/12,0)),proj((1,10/12,0)); pl_,pr=proj((-8.5/12,0,PF)),proj((8.5/12,0,PF))
truth['taps']=dict(rubber=[[rl[0],rl[1]],[rr[0],rr[1]]],plate=[[pl_[0],pl_[1]],[pr[0],pr[1]]])
truth['pts']=pts
json.dump(truth,open(out+'.json','w'))
print(json.dumps({k:v for k,v in truth.items() if k!='pts'}))
