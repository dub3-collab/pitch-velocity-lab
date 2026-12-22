import numpy as np, subprocess, math, json, sys
W,H=1920,1080
FPS=int(sys.argv[4]) if len(sys.argv)>4 else 240
v_mph=float(sys.argv[1]) if len(sys.argv)>1 else 88; ext=float(sys.argv[2]) if len(sys.argv)>2 else 6.2
out=sys.argv[3] if len(sys.argv)>3 else 'real.mp4'
R=(160,820); P=(1780,830)   # slight tilt
dx,dy=P[0]-R[0],P[1]-R[1]; D=math.hypot(dx,dy); DISTF=float(__import__('os').environ.get('DISTF','60.5')); ppf=D/DISTF; u=(dx/D,dy/D); n=(-u[1],u[0])
if n[1]>0: n=(-n[0],-n[1])
def px(s,h): return (R[0]+u[0]*s*ppf+n[0]*h*ppf, R[1]+u[1]*s*ppf+n[1]*h*ppf)
v0=v_mph*1.4666667; k=-math.log(0.92)/55; h0=5.9-10/12
rng=np.random.default_rng(2)
yy,xx=np.mgrid[0:H,0:W]
bg=np.zeros((H,W,3),np.float32); bg[:]=(70,95,60)
bg+=rng.normal(0,10,(H,W,1))
bg[:300]=(120,150,185)                        # sky-ish
for x in range(0,W,40): bg[300:620,x:x+3]=(40,40,40)   # fence posts
bg[300:620:30]=(50,50,50)
bg[836:]=(150,112,80); bg[836:]+=rng.normal(0,8,(H-836,W,1))
# rubber (6 in deep, seen edge-on) and plate (17 in deep), both white slivers at ground level
def sliver(s0,s1,hgt,col):
    a_=px(s0,0); b_=px(s1,0)
    x0,x1=int(min(a_[0],b_[0])),int(max(a_[0],b_[0])); yc=(a_[1]+b_[1])/2
    bg[int(yc-hgt*ppf):int(yc+1), x0:x1+1]=col
if DISTF==60.5:
    sliver(-0.5,0,0.12,(238,238,232))
    sliver(60.5-17/12,60.5,0.08,(232,232,228))
# white distractors: bucket, towel on fence, chalk line segment, rosin bag
bg[700:760,700:740]=(235,235,235)
bg[420:470,1300:1420]=(240,240,236)
bg[846:850,300:1500]=(205,205,200)
bg[810:818,40:60]=(225,225,220)
def disc(img,c,r,col):
    x0,x1=int(max(0,c[0]-r-2)),int(min(W,c[0]+r+3)); y0,y1=int(max(0,c[1]-r-2)),int(min(H,c[1]+r+3))
    m=(xx[y0:y1,x0:x1]-c[0])**2+(yy[y0:y1,x0:x1]-c[1])**2<=r*r; img[y0:y1,x0:x1][m]=col
def line(img,a,b,w,col):
    L=int(math.hypot(b[0]-a[0],b[1]-a[1]))+1
    for i in range(0,L,2):
        t=i/L; disc(img,(a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t),w,col)
REL=int(0.25*FPS); TH=0.06; frames=int((0.45+DISTF/100)*FPS); truth=[]
p=subprocess.Popen(['ffmpeg','-y','-loglevel','error','-f','rawvideo','-pix_fmt','rgb24','-s',f'{W}x{H}','-r',str(FPS),'-i','-','-c:v','libx264','-pix_fmt','yuv420p','-crf','24',out],stdin=subprocess.PIPE)
br=ppf*0.121
catch_f=None
for f in range(frames):
    img=bg.copy()
    t=(f-REL)/FPS
    # pitcher body: torso moves forward through release
    bs=1.5+min(max((f-REL+60)/90,0),1)*2.5
    tor=px(bs,4.3); disc(img,tor,1.1*ppf,(25,25,40)); disc(img,px(bs+0.2,6.1),0.45*ppf,(200,160,130))
    line(img,px(bs,0.9),px(bs-1.2,0),0.25*ppf,(30,30,45)); line(img,px(bs,0.9),px(bs+1.8,0.1),0.25*ppf,(30,30,45))
    shoulder=px(bs+0.3,5.4)
    # hand position (s,h)
    if t<0:
        tt=max(t,-TH); hs=ext+v0*tt+v0/(2*TH)*tt*tt; hh=h0+ (-tt/TH)*1.5
        if t<-TH: hs=ext-v0*TH/2 - (-(t+TH))*8; hh=h0+1.5+(-(t+TH))*10
    else:
        hs=ext+ (v0*0.5)*t/(1+40*t); hh=h0-t*25
    hand=px(hs-0.3,hh-0.1)
    line(img,shoulder,hand,0.22*ppf,(35,35,55)); disc(img,hand,0.28*ppf,(205,165,135))
    # catcher + glove
    cs=DISTF+1.8; disc(img,px(cs+1.0,2.2),1.2*ppf,(40,40,60)); disc(img,px(cs+0.8,3.6),0.5*ppf,(40,40,40))
    gs,gh=cs-0.3,2.4
    # ball
    if t<0:
        ball=px(hs,hh); bs_,bh_=hs,hh
    else:
        bs_=ext+math.log(1+k*v0*t)/k; bh_=h0+ (2.4-h0)*min(1,(bs_-ext)/(gs-ext))**2*1.0 if False else h0+float(__import__('os').environ.get('VY','0'))*t-0.5*20*t*t
        ball=px(bs_,bh_)
    if catch_f is None and t>0 and bs_>=gs: catch_f=f
    pop=0 if catch_f is None else max(0,4-(f-catch_f))*0.06
    disc(img,px(gs+pop,gh),0.55*ppf,(110,70,35))
    if catch_f is None:
        # motion blurred ball
        if t>=0:
            step=v0*math.exp(-k*(bs_-ext))/FPS*ppf*(0.4 if FPS>=200 else 0.08)*float(__import__('os').environ.get('BLUR','1'))
            for j in range(4): disc(img,(ball[0]-u[0]*step*(j/3-0.5),ball[1]-u[1]*step*(j/3-0.5)),br,(235,235,228))
            truth.append((f,ball[0],ball[1],bs_,bh_))
        elif hs>ext-1.2: disc(img,ball,br,(235,235,228))
    img+=rng.normal(0,float(__import__('os').environ.get('NOISE','4')),(H,W,1)).astype(np.float32)
    FL=float(__import__('os').environ.get('FLICKER','0'))
    if FL: img*=1+FL*(1 if f%2 else -1)
    SH=float(__import__('os').environ.get('SHAKE','0'))
    if SH: img=np.roll(img,(int(round(rng.normal(0,SH))),int(round(rng.normal(0,SH)))),axis=(0,1))
    p.stdin.write(np.clip(img,0,255).astype(np.uint8).tobytes())
p.stdin.close();p.wait()
json.dump({'truth':truth,'R':R,'P':P,'catch':catch_f,'v':v_mph,'ext':ext,'h':h0+10/12},open(out+'.json','w'))
print('ppf',ppf,'catch',catch_f,'release frame',REL, 'n',len(truth))
