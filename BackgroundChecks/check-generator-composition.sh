#!/bin/bash
# Run on macOS with Xcode, FFmpeg and Python 3 with NumPy. No GUI or audio playback.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/appStore/testing/Generator Compositing"
py="${PYTHON:-python3}"
command -v ffmpeg >/dev/null
command -v ffprobe >/dev/null
"$py" -B -c 'import numpy'
for src in "testing/Caption Testing/Festive Folding Trimmed.mp4" test_videos/{4K_30fps.MOV,4K_60fps.mov,4K_120fps.MOV}; do
	[[ -r "$root/appStore/$src" ]] || { echo "Missing $src" >&2; exit 1; }
done
mkdir -p "$out"
work="$(mktemp -d "$out/Run.XXXXXXXX")"
cleanup_generator_audit() {
	cd "$root"
	[[ "$work" == "$out"/Run.???????? && -d "$work" && ! -L "$work" ]] || return 1
	rm -rf -- "$work"
}
trap cleanup_generator_audit EXIT
trap 'exit 130' INT TERM
mkdir -p "$work"/{tmp,home,bin}; export TMPDIR="$work/tmp/" LLVM_PROFILE_FILE="$work/tmp/%p.profraw" PYTHONDONTWRITEBYTECODE=1;
(cd "$root/Trimato"; xcodebuild -project Trimato.xcodeproj -scheme Trimato -jobs 3 -configuration Debug -destination generic/platform=macOS -derivedDataPath "$work/Build" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build > "$work/build.log" 2>&1) || { grep -m6 'error:' "$work/build.log"; exit 1; }
products="$work/Build/Build/Products/Debug"
app="$products/Trimato.app/Contents"
bin="$app/MacOS"
audit="$work/Check.app/Contents"
mkdir -p "$audit/MacOS"
if [[ ! -L "$audit/Resources" ]]; then ln -s "$app/Resources" "$audit/Resources"; fi
xcrun swiftc -parse-as-library -module-cache-path "$work/Modules" -I "$products" "$root/BackgroundChecks/GeneratorCompositionCheck.swift" "$bin/Trimato.debug.dylib" -Xlinker -rpath -Xlinker "$bin" -o "$audit/MacOS/check" > "$work/compile.log" 2>&1 || { head -34 "$work/compile.log"; exit 1; }
cd "$work"
export CFFIXED_USER_HOME="$work/home" SWIFT_BACKTRACE=enable=no
ffmpeg -loglevel error -nostdin -f lavfi -i "testsrc2=s=640x360:r=30" -f lavfi -i "aevalsrc=0.4*sin(2*PI*440*t)*lt(mod(t+0.5\,1)\,0.08):s=48000" -t 8 -c:a pcm_s16le -c:v prores_ks -profile:v 1 -color_primaries bt709 -color_trc bt709 -colorspace bt709 pattern.mov
ffmpeg -loglevel error -nostdin -f lavfi -i "color=c=black@0:s=640x360,format=rgba,drawbox=x=50:y=25:w=90:h=65:color=red@1:t=fill:replace=1" -frames:v 1 badge.png
ffmpeg -v error -nostdin -i "$root/appStore/test_videos/4K_120fps.MOV" -vf 'fps=60,scale=640:360,format=yuv422p10le' -an -t 1.2 -c:v prores_ks -profile:v 2 -color_trc arib-std-b67 -colorspace bt2020nc -color_primaries bt2020 true60.mov
"$audit/MacOS/check" "$work" "$root/appStore" >render.log 2>&1 || { tail -14 render.log; exit 1; }
if grep '^ERROR' render.log; then exit 1; fi
"$py" -B -u - <<'PY'
import subprocess as sp, numpy as np, json, pathlib, sys
np.set_printoptions(precision=3)
from functools import lru_cache
P=pathlib.Path
def pipe(path,*opts):
	return sp.check_output(['ffmpeg','-nostdin','-v','error','-xerror','-threads','2','-i',str(path),*opts,'-'])
def info(f):
	return json.loads(sp.check_output(['ffprobe','-v','error','-show_streams','-of','json',str(f)]))['streams']
def picture(path):
	return np.frombuffer(pipe(path,'-pix_fmt','rgba','-f','rawvideo'),np.uint8).reshape(360,640,4)
def audio(path):
	return np.frombuffer(pipe(path,'-vn','-ac','1','-ar','48000','-f','f32le'),np.float32)
def movie(name):
	for ext in ['.mp4','.mov']:
		if P(name+ext).exists():return name+ext
	raise ValueError(name)
@lru_cache(maxsize=3)
def frames(name):
	return np.frombuffer(pipe(movie(name),'-an','-vf','fps=30','-pix_fmt','rgb24','-f','rawvideo'),np.uint8).reshape(-1,360,640,3)
def delta(a,b):
	return np.abs(a.astype(np.int16)-b)
def compare(a,b,mask):
	diff=delta(a,b)
	ink=(mask[:,:,3]>230) & (mask[:,:,:3].mean(2)>160)
	clear=mask[:,:,3]==0
	return round(diff[clear].mean(),2),round(diff[ink].mean(),2),round(delta(a,mask[:,:,:3])[ink].mean(),2)
issues=[]
def check(ok,msg):
	if not ok:
		print('CHECK',msg,flush=True)
		issues.append(msg)
masks=[picture('mask-%d.png'%i) for i in range(8)]
total=0
files=sorted([p for p in P().iterdir() if p.suffix in ['.mp4','.mov'] and p.stem not in ('pattern','true60')])
check(len(files)==101,'incomplete comparison set')
for path in files:
	n=path.stem
	streams=info(path)
	v=next(s for s in streams if s['codec_type']=='video')
	num=int(v['nb_frames'])
	total+=num
	check(v['width']==640 and v['height']==360,n+' resolution')
	if n.startswith('hdr'):
		check(v['color_transfer']=='arib-std-b67' and v['color_primaries']=='bt2020' and '10' in v['pix_fmt'],n+' HDR')
	elif not n.startswith('hdr'):
		check(any(s['codec_type']=='audio' for s in streams),n+' audio')
	if n.startswith('burn-'):
		codec='prores' if 'proRes' in n else 'hevc' if 'hevc' in n else 'h264'
		check(v['codec_name']==codec,n+' codec')
	# Decode every picture at its original cadence, independent of comparison sampling.
	data=np.frombuffer(pipe(path,'-an','-vf','scale=160:90:flags=area','-fps_mode','passthrough','-pix_fmt','gray','-f','rawvideo'),np.uint8).reshape(-1,90,160)
	check(len(data)==num,n+' decode')
	avg=data.mean((1,2))
	flat=data.std((1,2))<1
	if n not in ['fills','fillOverlay']:
		check(not flat.any(),n+' flat frames '+str(np.flatnonzero(flat)[:10]))
	check(avg.max()<249,n+' white')
	print('VIDEO',n,num,v.get('profile'),v['avg_frame_rate'],round(avg.min(),1),round(avg.max(),1),'repeat',int((np.diff(data,axis=0)==0).all((1,2)).sum()),flush=True)
print('TOTAL',len(files),total)
for case in ['sdr','zoom']:
	a=frames(case+'-titles')
	b=frames(case+'-clean')
	for i,m in enumerate(masks):
		t=i*30+15
		readings=[compare(a[t],b[t],m)]
		alpha=m[:,:,3:4]/255
		edges=(m[:,:,3]>10)&(m[:,:,3]<240)
		expected=m[:,:,:3]*alpha+b[t]*(1-alpha)
		check(edges.any() and abs(expected[edges]-a[t][edges]).mean()<35,case+' alpha edges '+str(i))
		for channel in ['preview','still']:
			readings.append(compare(*(picture('%s-%s-%s-%d.png'%(case,z,channel,i))[:,:,:3] for z in ['titles','clean']),m))
		print('TEMPLATE',case,i,readings)
		check(all(c<8 and ink>5 and err<90 for c,ink,err in readings),case+' template '+str(i))
	outside=[delta(x[:140:4,::4],y[:140:4,::4]).mean() for x,y in zip(a,b)]
	print('OUTSIDE',case,max(outside))
	check(max(outside)<10,case+' outside')
	x=audio(movie(case+'-titles'))
	y=audio(movie(case+'-clean'))
	l=min(len(x),len(y))
	correlation=np.corrcoef(x[:l],y[:l])[0,1]
	print('AUDIO',case,len(x),len(y),correlation)
	check(correlation>.99 and abs(l-384000)<2048,case+' sound')
	if case=='sdr':
		attacks=np.where(abs(x)>.1)[0]
		attacks=attacks[np.r_[True,np.diff(attacks)>4800]]
		print('PULSES',attacks/48000)
		check(len(attacks)==8 and max(abs(attacks/48000-np.arange(8)-.5))<.01,'audio timing')
		check(np.all((np.diff(a[:,:120:4,::4],axis=0)!=0).any((1,2,3))),'moving background')
for name in ['fills','fillOverlay']:
	a=frames(name)
	for group in [a[15::30]]+[[picture('%s-%s-%d.png'%(name,k,i))[:,:,:3] for i in range(4)] for k in ['preview','still']]:
		black,red,g,title=group
		print('FILL',name,black.mean(),red.mean((0,1)),g[:,5].mean(0),g[:,-6].mean(0),title.mean())
		check(black.mean()<5 and red[:,:,0].mean()>240 and red[:,:,1:].mean()<10 and g[:,5,0].mean()>230 and g[:,-6,2].mean()>230 and title.max()>235 and title.mean()<4,name+' fills')
	check(delta(a[60],a[89]).mean()<1,name+' gradient movement')
for f in ['silence.wav','fills.mp4']:
	s=audio(f)
	check(abs(s).max()==0 and abs(len(s)-192000)<2048,'silence '+f)
for name in [p.stem for p in files if p.stem.startswith('burn-') or p.stem.endswith('-burn')]+['stack','cuts','fade','crossDissolve','wipeLeft','timed']:
	hdr=name.startswith('hdr')
	ref=name.replace('-burn','-clean') if name.endswith('-burn') else name+'-clean' if name in ['cuts','stack'] else name.replace('burn-','base-') if name.startswith('burn-') else 'sdr-clean'
	a,b=frames(name),frames(ref)
	l=min(len(a),len(b))
	d=delta(a[:l],b[:l])
	outer=d[:,:140:3,::3].mean((1,2,3))
	center=d[:,155:205,255:385].mean((1,2,3))
	bottom=d[:,300:350,210:430].mean((1,2,3))
	left=d[:,300:355,:150].mean((1,2,3))
	right=d[:,300:355,490:].mean((1,2,3))
	t=l//2
	print('COMPOSITE',name,'outside/title/caption/left/right',*[round(float(x),2) for x in [outer.max(),center[t],bottom[t],left[t],right[t]]],flush=True)
	check(outer.max()<8,name+' background')
	if name in ['crossDissolve','wipeLeft']:
		print('TRANSITION',name,left[::6].round(2),right[::6].round(2))
		check(left[6]>right[6]+2 and right[-6]>left[-6]+2,name+' sides')
	elif name=='fade' or name=='timed':
		print('VISIBILITY',name,center[::5].round(2))
		check(center[0]<2 and center[t]>6 and center[-1]<3,name+' visibility')
	elif name=='stack':
		check(left[t]>2 and center[t]>5,name+' layers')
		m=picture('custom.png')
		core=(m[:,:,3]>250)&(m[:,:,2]>180)
		print('CUSTOM',np.median(a[t][core],axis=0),np.median(m[core,:3],axis=0))
	else:
		check(center[t]>2 and bottom[t]>2,name+' missing title or caption')
		print('BOUNDARY',name,bottom[:3].round(2),bottom[-3:].round(2))
		if name.startswith('burn-'):
			# Within the same movie, compare the caption area with the static background before the caption.
			during=delta(a[t,300:350,210:430],a[1,300:350,210:430]).mean()
			after=delta(a[-2,300:350,210:430],a[1,300:350,210:430]).mean()
			check(during>5 and after<1,name+' caption timing')
		else:check(bottom[1]<bottom[t]*.6 and bottom[-2]<bottom[t]*.6,name+' caption timing')
for mode,expected in {'Normal':[255,0,0],'Add':[255,29,29],'Multiply':[29,0,0],'Screen':[255,29,29],'Overlay':[58,0,0],'Subtract':[0,29,29]}.items():
	for tag in ['clean','burn']:
		img=frames(mode+'-'+tag)[15]
		check(np.max(delta(img[50,70],expected))<10,mode+' '+tag+' blend')
		check(delta(img[:100,170:],frames('zoom-clean')[15,:100,170:]).mean()<4,mode+' clear area')
for p in sorted(P().glob('control-*'))+sorted(P().glob('high-*')):
	if p.suffix not in ['.mov','.mp4']: continue
	prefix,fmt=p.stem.split('-')
	b=frames('plain-'+fmt)
	a=frames(p.stem)
	c=frames(('both-' if prefix=='control' else 'highBurn-')+fmt)
	clean=delta(a[:,:130],b[:,:130]).mean((1,2,3))
	burn=delta(c[:,:130],a[:,:130]).mean((1,2,3))
	print('COLOR',p.stem,'title MAE',round(float(clean.mean()),2),'burn-in MAE',round(float(burn.mean()),2),'minimum',round(float(burn.min()),2))
	check(clean.max()<5,p.stem+' title changed background')
	check(burn.max()<5,p.stem+' burned captions changed background')
	for file in [p.stem,('both-' if prefix=='control' else 'highBurn-')+fmt]:
		s=audio(movie(file))
		pulses=np.where(abs(s)>.1)[0]
		attacks=pulses[np.r_[True,np.diff(pulses)>4800]]
		check(len(attacks)==2 and max(abs(attacks/48000-[.5,1.5]))<.01,file+' audio sync')
for fps in ['30','60','Exact60','120']:
	def levels(suffix):
		y=pipe(movie('hdr'+fps+'-'+suffix),'-vf','extractplanes=y','-f','rawvideo')
		return np.frombuffer(y,'<u2').reshape(-1,360,640)[:,:140,::4]
	b,a=levels('clean'),levels('burn')
	diff=abs(np.percentile(a,[5,50,95,99])-np.percentile(b,[5,50,95,99]))
	print('HLG',fps,diff)
	check(max(diff)<16,'hdr'+fps+' luma')
for name in ['stack','cuts','fade','crossDissolve','wipeLeft','timed']:
	base=name+'-clean' if name in ['stack','cuts'] else 'sdr-clean'
	positions={'stack':[.5,1.5],'cuts':[.5,1.5],'timed':[.3,1,1.7]}.get(name,[.2,1,1.8])
	for i,sec in enumerate(positions):
		preview=picture(name+'-preview-'+str(i)+'.png')[:,:,:3]
		still=picture(name+'-still-'+str(i)+'.png')[:,:,:3]
		index=int(sec*30)
		check(delta(preview[:130],still[:130]).mean()<10,name+' preview vs still')
		check(delta(preview[:130],frames(name)[index,:130]).mean()<15,name+' preview vs export')
check(np.max(abs(np.median(frames('stack')[45][picture('custom.png')[:,:,2]>180],axis=0)-[64,160,224]))<40,'custom color')
check(np.all(np.flatnonzero(delta(frames('timed'),frames('sdr-clean')[:60])[:,155:205,255:385].mean((1,2,3))>7)==np.arange(15,45)),'timed title boundaries')
for name in ['Normal','Screen','Add','Overlay','Multiply','Subtract','hdr30','hdr60','hdrExact60','hdr120']:
	for channel in ['preview','still']:
		a,b=[picture(name+'-'+suffix+'-'+channel+'-0.png')[:,:,:3] for suffix in ['burn','clean']]
		d=delta(a,b)
		check(d[:120].mean()<5 and d[160:200,260:380].mean()>4,name+' '+channel+' title')
		# Playback draws captions in a separate player layer, still export draws them into the image.
		if channel=='still':check(d[300:350,230:410].mean()>5,name+' '+channel+' caption')
print('ISSUES',issues)
sys.exit(bool(issues))
PY
