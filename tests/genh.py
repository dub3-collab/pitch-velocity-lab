# Synthetic HANDHELD clip from any angle: a phone held in the hand (tremor + slow drift) filming a pitch.
# usage: python3 genh.py v_mph out.mp4     env: VIEW=side|behind|front|angle|three  FOV=64 (horizontal deg)
#        HAND=1 (shake scale, 0 = tripod)  FPS=240  DIST=60.5  EXT=6.2  EXPO=0.002 (shutter s)  NOISE=3  W=1920 H=1080
import numpy as np, subprocess, math, json, sys, os, cv2
E=os.environ.get
W=int(E('W','1920')); H=int(E('H','1080')); FPS=int(E('FPS','240'))
v_mph=float(sys.argv[1]); out=sys.argv[2]
VIEW=E('VIEW','side'); FOV=float(E('FOV','64')); HAND=float(E('HAND','1')); DIST=float(E('DIST','60.5')); EXT=float(E('EXT','6.2'))
EXPO=float(E('EXPO','0.002')); NOISE=float(E('NOISE','3')); SEED=int(E('SEED','5'))
F=(W/2)/math.tan(math.radians(FOV/2)); cx,cy=W/2,H/2
g=32.174; k=-math.log(0.92)/55; v0=v_mph*1.4666667
rng=np.random.default_rng(SEED)
poses={'side':((-58,5.2,31),(0,4,31)),'behind':((-6,6.5,-16),(0,3.2,36)),'front':((-6,6.5,DIST+16),(0,4.2,DIST*0.42)),
       'angle':((-34,5.5,-9),(0,4,DIST*0.53)),'three':((-38,5,DIST*0.8),(0,4,DIST*0.38))}
C,T=poses[VIEW]; C=np.array(C,float); T=np.array(T,float)
if E('CAM'): C=np.array([float(v) for v in E('CAM').split(',')])
if E('LOOK'): T=np.array([float(v) for v in E('LOOK').split(',')])
fw=T-C; fw/=np.linalg.norm(fw); rt=np.cross(fw,[0,1,0]); rt/=np.linalg.norm(rt); up=np.cross(rt,fw)
R0=np.stack([rt,up,fw])                       # rows: camera x (right), y (up), z (forward)
def rot(yaw,pitch,roll):
    cy_,sy=math.cos(yaw),math.sin(yaw); cp,sp=math.cos(pitch),math.sin(pitch); cr,sr=math.cos(roll),math.sin(roll)
    Ry=np.array([[cy_,0,-sy],[0,1,0],[sy,0,cy_]]); Rx=np.array([[1,0,0],[0,cp,sp],[0,-sp,cp]]); Rz=np.array([[cr,sr,0],[-sr,cr,0],[0,0,1]])
    return Rz@Rx@Ry
# hand tremor: ~8-10 Hz shake plus slow drift, amplitude ~0.25 deg at HAND=1
ph=rng.uniform(0,2*math.pi,9); dr=rng.normal(0,1,3)
def jit(t):
    a=math.radians(0.25)*HAND
    yaw=a*(0.6*math.sin(2*math.pi*9.1*t+ph[0])+0.4*math.sin(2*math.pi*4.7*t+ph[1]))+math.radians(0.8)*HAND*dr[0]*t
    pit=a*(0.6*math.sin(2*math.pi*8.3*t+ph[2])+0.4*math.sin(2*math.pi*5.9*t+ph[3]))+math.radians(0.8)*HAND*dr[1]*t
    rol=a*0.5*(math.sin(2*math.pi*7.7*t+ph[4]))+math.radians(0.5)*HAND*dr[2]*t
    return yaw,pit,rol
def proj(P,Rj):
    d=Rj@(R0@(np.asarray(P,float)-C)); return cx+F*d[0]/d[2], cy-F*d[1]/d[2], d[2]
# background: ray cast once on a canvas with a margin, then shifted/rotated per frame for the shake
M=160; BW,BH=W+2*M,H+2*M
yy,xx=np.mgrid[0:BH,0:BW].astype(np.float32)
dx=(xx-M-cx)/F; dy=-(yy-M-cy)/F
D=dx[...,None]*rt+dy[...,None]*up+fw
dirx,diry,dirz=D[...,0],D[...,1],D[...,2]
bg=np.zeros((BH,BW,3),np.float32)
az=np.arctan2(dirx,dirz); el=diry/np.hypot(dirx,dirz)
sky=np.stack([150+40*el*0+0*az,175+0*az,205+0*az],-1); bg[:]=sky
# far skyline: trees/buildings of varying height by azimuth (texture for steadying the picture)
hgt=0.05+0.04*np.sin(az*7)+0.03*np.sin(az*23+1)+0.02*np.sin(az*61+2)
far=el<hgt; bg[far]=np.stack([60+30*np.sin(az*40),85+25*np.sin(az*31+1),60+20*np.sin(az*17)],-1)[far]
with np.errstate(divide='ignore',invalid='ignore'):
    t=-C[1]/diry
gx=C[0]+t*dirx; gz=C[2]+t*dirz; ground=(diry<0)&(np.hypot(gx,gz-30)<160)
bg[ground]=(70,110,60)
stripe=ground&((np.floor((gz+gx*0.3)/9)%2)==0); bg[stripe]=(82,124,68)
mound=ground&(np.hypot(gx,gz+0.5)<9); bg[mound]=(150,115,85)
home=ground&(np.hypot(gx,gz-DIST)<13); bg[home]=(150,115,85)
plate=ground&(np.abs(gx)<0.7)&(gz>DIST-1.4)&(gz<DIST); bg[plate]=(232,232,228)
rub=ground&(np.abs(gx)<1)&(gz>-0.5)&(gz<0); bg[rub]=(238,238,232)
# fence around the field at radius 150 (posts give vertical texture)
bg+=rng.normal(0,7,(BH,BW,1)).astype(np.float32)
bg=np.clip(bg,0,255).astype(np.uint8)
noise=[rng.normal(0,NOISE,(H,W,1)).astype(np.int16) for _ in range(6)]
# ball flight
X0,Y0=1.8,5.8; ZC=DIST+1.0; XT,YT=-0.2,2.4
Tc=(math.exp(k*(ZC-EXT))-1)/(k*v0)
vx=(XT-X0)/Tc; vy=(YT-Y0+0.5*g*Tc*Tc)/Tc
def ballpos(t):
    z=EXT+math.log(1+k*v0*t)/k; return (X0+vx*t, Y0+vy*t-0.5*g*t*t, z)
REL=int(0.2*FPS); frames=REL+int((Tc+0.12)*FPS)
yb,xb=np.mgrid[0:H,0:W]
def disc(img,c,r,col,alpha=1.0):
    x0,x1=int(max(0,c[0]-r-2)),int(min(W,c[0]+r+3)); y0,y1=int(max(0,c[1]-r-2)),int(min(H,c[1]+r+3))
    if x1<=x0 or y1<=y0: return
    d=np.hypot(xb[y0:y1,x0:x1]-c[0],yb[y0:y1,x0:x1]-c[1]); a=(np.clip(r+0.5-d,0,1)*alpha)[...,None]
    img[y0:y1,x0:x1]=img[y0:y1,x0:x1]*(1-a)+np.array(col,np.float32)*a
def ell(img,c,rx,ry,col):
    x0,x1=int(max(0,c[0]-rx)),int(min(W,c[0]+rx+1)); y0,y1=int(max(0,c[1]-ry)),int(min(H,c[1]+ry+1))
    if x1<=x0 or y1<=y0: return
    m=((xb[y0:y1,x0:x1]-c[0])/max(rx,1))**2+((yb[y0:y1,x0:x1]-c[1])/max(ry,1))**2<=1; img[y0:y1,x0:x1][m]=col
p=subprocess.Popen(['ffmpeg','-y','-loglevel','error','-f','rawvideo','-pix_fmt','rgb24','-s',f'{W}x{H}','-r',str(FPS),'-i','-',
                    '-c:v','libx264','-pix_fmt','yuv420p','-crf',E('CRF','20'),out],stdin=subprocess.PIPE)
pts=[]; cams=[]
for f in range(frames):
    tt=f/FPS; t=(f-REL)/FPS; yaw,pit,rol=jit(tt); Rj=rot(yaw,pit,rol)
    # background: small rotation of the camera = shift + roll of the picture
    Kc=np.array([[F,0,M+cx],[0,-F,M+cy],[0,0,1.0]]); Ko=np.array([[F,0,cx],[0,-F,cy],[0,0,1.0]])
    Hm=Ko@Rj@np.linalg.inv(Kc)
    img=cv2.warpPerspective(bg,Hm,(W,H),flags=cv2.INTER_LINEAR,borderMode=cv2.BORDER_REFLECT).astype(np.float32)
    objs=[]
    # pitcher (moves toward the plate through release)
    prog=min(max((t+0.25)/0.3,0),1); bz=1.0+prog*3.0
    objs.append(('ell',(0.6,4.3,bz),0.75,1.3,(30,30,40))); objs.append(('ell',(0.4,1.4,bz-0.3),0.6,1.4,(32,32,44)))
    objs.append(('disc',(0.7,6.0,bz),0.4,(28,28,34)))
    if t<0: hp=(X0+0.6*min(1,-t*4),Y0+min(1.0,-t*4),EXT+t*35)
    else: hp=(X0-1.5*min(1,t/0.15),Y0-3*min(1,t/0.15),EXT+1.5*min(1,t/0.15))
    objs.append(('disc',hp,0.25,(190,150,120)))
    # catcher + glove
    objs.append(('ell',(0,1.7,DIST+2.6),1.1,1.6,(35,35,45))); objs.append(('disc',(0,3.4,DIST+2.8),0.45,(30,30,35)))
    gp=(XT+0.1,YT+0.1,ZC+0.15); objs.append(('disc',gp,0.45,(105,70,40)))
    ball=None
    if t<0: ball=('ball',(hp[0]+0.05,hp[1]+0.1,hp[2]-0.1),None)
    elif t<Tc: ball=('ball',ballpos(t),t)
    else: ball=('ball',(gp[0],gp[1],gp[2]-0.2),None)
    objs.append(ball)
    def depth(o): return float(Rj@(R0@(np.asarray(o[1],float)-C)))[2] if False else (Rj@(R0@(np.asarray(o[1],float)-C)))[2]
    for o in sorted(objs,key=depth,reverse=True):
        q=proj(o[1],Rj)
        if q[2]<=0.5: continue
        if o[0]=='ell': ell(img,q,F*o[2]/q[2],F*o[3]/q[2],o[4])
        elif o[0]=='disc': disc(img,q,F*o[2]/q[2],o[3])
        else:
            r=F*0.1208/q[2]
            if o[2] is None: disc(img,q,r,(236,236,230))
            else:
                n=7; qq=[proj(ballpos(max(0,o[2]+(i/(n-1)-0.5)*EXPO)),Rj) for i in range(n)]
                x0=int(max(0,min(z[0] for z in qq)-r-2)); x1=int(min(W,max(z[0] for z in qq)+r+3))
                y0=int(max(0,min(z[1] for z in qq)-r-2)); y1=int(min(H,max(z[1] for z in qq)+r+3))
                if x1>x0 and y1>y0:
                    cov=sum(np.clip(r+0.5-np.hypot(xb[y0:y1,x0:x1]-z[0],yb[y0:y1,x0:x1]-z[1]),0,1) for z in qq)/n
                    a_=cov[...,None]; img[y0:y1,x0:x1]=img[y0:y1,x0:x1]*(1-a_)+np.array((236,236,230),np.float32)*a_
                pts.append([f,q[0],q[1],q[2],*o[1]])
    img=img.astype(np.int16)+noise[f%6]
    p.stdin.write(np.clip(img,0,255).astype(np.uint8).tobytes())
    cams.append([yaw,pit,rol])
p.stdin.close(); p.wait()
truth=dict(v=v_mph,view=VIEW,fov=FOV,F=F,W=W,H=H,fps=FPS,rel=REL,dist=DIST,ext=EXT,hand=HAND,catch=REL+Tc*FPS,pts=pts,cams=cams)
json.dump(truth,open(out+'.json','w'))
print(VIEW,'frames',frames,'release',REL,'catch frame %.1f'%(REL+Tc*FPS),'ball px at release %.1f catch %.1f'%(2*F*0.1208/pts[0][3],2*F*0.1208/pts[-1][3]))
