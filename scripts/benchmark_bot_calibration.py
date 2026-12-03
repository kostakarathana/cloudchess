#!/usr/bin/env python3
"""Bot calibration arena: do fixed-strength search bots solve puzzles in rating order?

A stratified sample of the shipping focused catalogue (family x 100-point
rating cell, deterministic hash order, so every shape and rating band is
present) is played by bots of several FIXED strengths:

- native-1 … native-6: the catalogue's own bounded alpha-beta probe
  (`Challenge::Bot`, NativeEngine/PuzzleDifficulty.hpp) at increasing
  depth/node budgets. native-1/2/4 are exactly the three probes whose
  observations are features of the challenge-v2 rating model, so they are NOT
  independent of the ratings; native-3/5/6 are new budgets of the same family.
- fairy-*: Fairy-Stockfish (chess-lab/engines, classical evaluation, one thread,
  fresh hash per move) at fixed depth/node limits. This engine plays no part in
  the rating model and is the independent check.

Bot tiers are reproducible search budgets, not human Elo. Bots receive only the
current position, never the solution or the objective.

Certified mode (default, as scripts/benchmark_progression_bots.py): the exact
shipping prover (`CCPuzzle` guide, 1,000,000-node oracle budget) defends with
its proof line and accepts every proven alternative; a game fails on the first
solver move outside the proven winning set. Play mode (improvement puzzles
only): the shipping play-on rules, i.e. any legal move continues, the shipping
adaptive defender at strength 1 (`defend`) replies, and the horizon decides
with `successGain` 1 (any net material gain).

Each tier gets a logistic fit P(solve) = 1/(1+exp((rating-R50)/s)); R50 is the
tier's effective rating on the catalogue scale. Results, fits and assertions
are written as JSON; the caller renders the report.

Usage:
  benchmark_bot_calibration.py --proof BIN --probe BIN --out results.json
      [--fairy BIN --variants INI] [--per-cell 12] [--workers 6]
"""
import argparse,collections,hashlib,json,math,multiprocessing as mp,os,subprocess,sys,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
BANK=ROOT/'CloudChess/EngineResources/puzzles.json'

NATIVE=[('native-1',1,256),('native-2',2,1400),('native-3',3,3000),('native-4',4,6000),('native-5',5,30000),('native-6',6,150000)]
FAIRY=[('fairy-d1','depth 1'),('fairy-d2','depth 2'),('fairy-d3','depth 3'),('fairy-d4','depth 4'),('fairy-d6','depth 6'),('fairy-d8','depth 8')]
# botSuccess[k] in the catalogue was measured by exactly these probes.
MEASURED={'native-1':0,'native-2':1,'native-4':2}
GUIDE_BUDGET=1000000

def family(p):return f"mate{min(4,p['mate'])}" if p['mate'] else 'improvement'

class Cli:
    def __init__(self,args):
        self.p=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,bufsize=1)
    def call(self,q):
        self.p.stdin.write(json.dumps(q)+'\n');self.p.stdin.flush();s=self.p.stdout.readline()
        if not s:raise RuntimeError('cli exited')
        return json.loads(s)
    def close(self):
        try:self.p.stdin.close()
        except Exception:pass
        self.p.terminate();self.p.wait()

def compact_fen(fen,columns,rows):
    """The prover pads every board into an 8x8 FEN (a1 origin); Fairy-Stockfish
    variants cloudCxR use the compact board. 8x8 keeps orthodox chess."""
    if (columns,rows)==(8,8):return fen
    parts=fen.split();grid=[]
    for rank in parts[0].split('/'):
        row=[]
        for ch in rank:row+=['.']*int(ch) if ch.isdigit() else [ch]
        grid.append(row)
    out=[]
    for y in range(rows-1,-1,-1):
        s='';empty=0
        for ch in grid[7-y][:columns]:
            if ch=='.':empty+=1
            else:
                if empty:s+=str(empty);empty=0
                s+=ch
        if empty:s+=str(empty)
        out.append(s)
    return '/'.join(out)+f' {parts[1]} - - 0 1'

class Fairy:
    def __init__(self,binary,variants):
        self.p=subprocess.Popen([binary,'load',variants],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,bufsize=1)
        self.send('uci');self.until('uciok')
        for c in ('setoption name Threads value 1','setoption name Hash value 16','setoption name Use NNUE value false'):self.send(c)
        self.variant=None
    def send(self,c):self.p.stdin.write(c+'\n');self.p.stdin.flush()
    def until(self,prefix):
        lines=[]
        for line in self.p.stdout:
            line=line.strip();lines.append(line)
            if line.startswith(prefix):return lines
        raise RuntimeError('Fairy-Stockfish exited')
    def best(self,fen,columns,rows,limit):
        variant='chess' if (columns,rows)==(8,8) else f'cloud{columns}x{rows}'
        if variant!=self.variant:
            # Recreate the worker: Fairy's material/pawn caches omit variant identity.
            self.send('setoption name UCI_Variant value '+variant);self.send('setoption name Threads value 1');self.variant=variant
        self.send('ucinewgame');self.send('setoption name Clear Hash');self.send('isready');self.until('readyok')
        self.send('position fen '+compact_fen(fen,columns,rows));self.send('go '+limit)
        lines=self.until('bestmove');depth=0
        for l in lines:
            if ' depth ' in l and l.startswith('info'):
                try:depth=max(depth,int(l.split(' depth ')[1].split()[0]))
                except ValueError:pass
        return lines[-1].split()[1],depth
    def close(self):
        try:self.send('quit');self.p.wait(timeout=5)
        except Exception:self.p.kill()

def request(p,op,moves,**kw):
    d=dict(action='puzzle',operation=op,initial=p['fen'],columns=p['columns'],rows=p['rows'],mate=p['mate'],gain=p['gain'],plies=p['plies'],moves=moves)
    d.update(kw);return d

ENG={}
def init(args):
    ENG['proof']=Cli([args['proof']]);ENG['probe']=Cli([args['probe']])
    ENG['fairy']=Fairy(args['fairy'],args['variants']) if args.get('fairy') else None

def choose(tier,p,fen,history):
    """The bot sees only the position. Native ties use a seeded hash, never UCI order."""
    name,spec=tier
    if name.startswith('native'):
        _,depth,budget=spec
        r=ENG['probe'].call(dict(fen=fen,columns=p['columns'],rows=p['rows'],botDepth=depth,budget=budget))
        if 'error' in r or r.get('depth',0)<=0:raise RuntimeError(f'probe failed {r}')
        best=max(r['scores']);choices=[m for m,s in zip(r['moves'],r['scores']) if s==best]
        index=int(hashlib.sha256((p['id']+str(len(history))).encode()).hexdigest()[:8],16)%len(choices)
        return choices[index],r['depth']
    return ENG['fairy'].best(fen,p['columns'],p['rows'],spec)

def certified_game(p,tier,cache):
    history=[];solver='white' if p['fen'].split()[1]=='w' else 'black';depths=[];decisions=0
    while len(history)<=p['plies']:
        key=tuple(history)
        if key not in cache:cache[key]=ENG['proof'].call(request(p,'guide',history,budget=GUIDE_BUDGET))
        g=cache[key]
        if 'error' in g:return 'unknown',decisions,depths
        if g['solved']:return 'solved',decisions,depths
        if g['turn']!=solver:
            if not g.get('line'):return 'unknown',decisions,depths
            history.append(g['line'][0]);continue
        move,depth=choose(tier,p,g['fen'],history);depths.append(depth);decisions+=1
        if move not in g['legal']:raise RuntimeError(f"illegal bot move {tier[0]} {p['id']} {move}")
        if move not in g['winning']:return 'failed',decisions,depths
        history.append(move)
    return 'unknown',decisions,depths

def play_game(p,tier,cache):
    """Shipping play-on rules for improve-in-x: the horizon decides, any net gain wins."""
    history=[];solver='white' if p['fen'].split()[1]=='w' else 'black';depths=[];decisions=0
    while True:
        key=('pos',)+tuple(history)
        if key not in cache:cache[key]=ENG['proof'].call(request(p,'position',history,successGain=1))
        s=cache[key]
        if 'error' in s:return 'unknown',decisions,depths
        if s['solved']:return 'solved',decisions,depths
        if s['result'] is not None or len(history)>=p['plies']:return 'failed',decisions,depths
        if s['turn']==solver:
            move,depth=choose(tier,p,s['fen'],history);depths.append(depth);decisions+=1
            if move not in s['legal']:raise RuntimeError(f"illegal bot move {tier[0]} {p['id']} {move}")
            history.append(move)
        else:
            key=('def',)+tuple(history)
            if key not in cache:cache[key]=ENG['proof'].call(request(p,'defend',history,successGain=1,strength=1,seed=7,budget=GUIDE_BUDGET))
            d=cache[key]
            if 'error' in d:return 'unknown',decisions,depths
            history.append(d['reply'])

def run_puzzle(job):
    p,tiers,play=job;out=[];certified={};playing={}
    for tier in tiers:
        t=time.perf_counter();status,decisions,depths=certified_game(p,tier,certified)
        out.append(dict(id=p['id'],tier=tier[0],mode='certified',status=status,decisions=decisions,meanDepth=sum(depths)/len(depths) if depths else 0,seconds=time.perf_counter()-t))
        if play and p['mate']==0:
            t=time.perf_counter();status,decisions,depths=play_game(p,tier,playing)
            out.append(dict(id=p['id'],tier=tier[0],mode='play',status=status,decisions=decisions,meanDepth=sum(depths)/len(depths) if depths else 0,seconds=time.perf_counter()-t))
    return out

# ---------------------------------------------------------------- statistics
def logistic_fit(x,y):
    """ML fit of logit P(solve) = a + b*z, z=(rating-1500)/100 (Newton/IRLS).
    Returns None when the outcomes are (quasi-)separated or constant."""
    n=len(x)
    if n<10 or sum(y) in (0,n):return None
    z=[(v-1500)/100 for v in x];a=math.log((sum(y)+.5)/(n-sum(y)+.5));b=0.0
    for _ in range(100):
        ga=gb=haa=hab=hbb=0.0
        for zi,yi in zip(z,y):
            p=1/(1+math.exp(-max(-35,min(35,a+b*zi))));w=p*(1-p)
            ga+=yi-p;gb+=(yi-p)*zi;haa+=w;hab+=w*zi;hbb+=w*zi*zi
        det=haa*hbb-hab*hab
        if det<=1e-12:return None
        da=(hbb*ga-hab*gb)/det;db=(haa*gb-hab*ga)/det;a+=da;b+=db
        if abs(da)<1e-10 and abs(db)<1e-10:break
    if abs(b)>50:return None
    cov=[[hbb/det,-hab/det],[-hab/det,haa/det]]
    ll=sum(yi*math.log(max(1e-300,1/(1+math.exp(-(a+b*zi)))))+(1-yi)*math.log(max(1e-300,1-1/(1+math.exp(-(a+b*zi))))) for zi,yi in zip(z,y))
    m=sum(y)/n;ll0=n*(m*math.log(m)+(1-m)*math.log(1-m))
    r50=1500-100*a/b if b!=0 else float('nan')
    # Delta-method standard error of R50 = 1500 - 100 a/b.
    ga_,gb_=-100/b,100*a/(b*b)
    se=math.sqrt(max(0,ga_*ga_*cov[0][0]+2*ga_*gb_*cov[0][1]+gb_*gb_*cov[1][1]))
    fitted=[1/(1+math.exp(-(a+b*zi))) for zi in z]
    # Hosmer-Lemeshow over deciles of fitted probability (8 df reference 15.5 at 5%).
    order=sorted(range(n),key=lambda i:fitted[i]);hl=0.0
    for g in range(10):
        idx=order[g*n//10:(g+1)*n//10]
        if not idx:continue
        e=sum(fitted[i] for i in idx);o=sum(y[i] for i in idx);k=len(idx);pb=e/k
        if 0<pb<1:hl+=(o-e)**2/(k*pb*(1-pb))
    return dict(a=a,b=b,slopePer100=b,zSlope=b/math.sqrt(cov[1][1]),scale=-100/b,R50=r50,R50se=se,mcfaddenR2=1-ll/ll0,logLik=ll,hosmerLemeshow=hl)

def auc(scores,labels):
    """P(score of a positive > score of a negative), ties count half."""
    pos=[s for s,l in zip(scores,labels) if l];neg=[s for s,l in zip(scores,labels) if not l]
    if not pos or not neg:return None
    allv=sorted((s,l) for s,l in zip(scores,labels));ranks={};i=0
    while i<len(allv):
        j=i
        while j+1<len(allv) and allv[j+1][0]==allv[i][0]:j+=1
        for k in range(i,j+1):ranks.setdefault(allv[i][0],(i+j)/2+1)
        i=j+1
    rsum=sum(ranks[s] for s in pos)
    return (rsum-len(pos)*(len(pos)+1)/2)/(len(pos)*len(neg))

def spearman(x,y):
    def rank(v):
        o=sorted(range(len(v)),key=lambda i:v[i]);r=[0.0]*len(v);i=0
        while i<len(o):
            j=i
            while j+1<len(o) and v[o[j+1]]==v[o[i]]:j+=1
            for k in range(i,j+1):r[o[k]]=(i+j)/2+1
            i=j+1
        return r
    if len(x)<3:return None
    rx,ry=rank(x),rank(y);mx,my=sum(rx)/len(rx),sum(ry)/len(ry)
    sxy=sum((a-mx)*(b-my) for a,b in zip(rx,ry));sxx=sum((a-mx)**2 for a in rx);syy=sum((b-my)**2 for b in ry)
    return sxy/math.sqrt(sxx*syy) if sxx>0 and syy>0 else None

def sample_bank(bank,per_cell):
    cells=collections.defaultdict(list)
    for p in bank:
        if p.get('challengeType') not in (None,'tactics'):continue
        cells[(family(p),int(p['rating']//100)*100)].append(p)
    out=[]
    for key in sorted(cells):
        out+=sorted(cells[key],key=lambda p:hashlib.sha256(('calibration'+p['id']).encode()).hexdigest())[:per_cell]
    return out

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--proof',required=True);ap.add_argument('--probe',required=True)
    ap.add_argument('--fairy');ap.add_argument('--variants',default=str(ROOT/'scripts/cloud_variants.ini'))
    ap.add_argument('--per-cell',type=int,default=12);ap.add_argument('--workers',type=int,default=max(1,min(6,(os.cpu_count() or 2)-4)))
    ap.add_argument('--out',required=True);ap.add_argument('--no-play',action='store_true')
    args=ap.parse_args()
    bank=json.loads(BANK.read_text());sample=sample_bank(bank,args.per_cell)
    tiers=[(n,('native',d,b)) for n,d,b in NATIVE]+([(n,s) for n,s in FAIRY] if args.fairy else [])
    names=[t[0] for t in tiers]
    start=time.time();rows=[]
    with mp.Pool(args.workers,initializer=init,initargs=(dict(proof=args.proof,probe=args.probe,fairy=args.fairy,variants=args.variants),)) as pool:
        for i,batch in enumerate(pool.imap_unordered(run_puzzle,[(p,tiers,not args.no_play) for p in sample],chunksize=2)):
            rows+=batch
            if (i+1)%100==0:print(f'{i+1}/{len(sample)} puzzles {time.time()-start:.0f}s',flush=True)
    seconds=time.time()-start
    byid={p['id']:p for p in sample}
    for r in rows:
        p=byid[r['id']];r.update(rating=p['rating'],family=family(p),shape=f"{p['columns']}x{p['rows']}",uncertainty=p['uncertainty'],botSuccess=p.get('botSuccess'))
    cert=[r for r in rows if r['mode']=='certified'];play=[r for r in rows if r['mode']=='play']
    unknown=sum(r['status']=='unknown' for r in rows)
    checks=[0];failures=[]
    def check(ok,msg):
        checks[0]+=1
        if not ok:failures.append(msg);print('FAIL: '+msg,flush=True)
    check(unknown<=0.01*len(rows),f'unknown proofs {unknown}/{len(rows)} must be at most 1%')
    bins=list(range(500,2500,100))
    tiers_out={}
    for name in names:
        rs=[r for r in cert if r['tier']==name and r['status']!='unknown']
        x=[r['rating'] for r in rs];y=[1 if r['status']=='solved' else 0 for r in rs]
        rate=sum(y)/max(1,len(y));fit=logistic_fit(x,y)
        binned=[]
        for lo in range(500,2500,200):
            sel=[yy for xx,yy in zip(x,y) if lo<=xx<lo+200]
            fits=[1/(1+math.exp(-(fit['a']+fit['b']*(xx-1500)/100))) for xx in x if lo<=xx<lo+200] if fit else []
            if sel:binned.append(dict(lo=lo,hi=lo+200,n=len(sel),solved=sum(sel)/len(sel),fitted=sum(fits)/len(fits) if fits else None))
        fam={}
        for f in ['mate1','mate2','mate3','mate4','improvement']:
            sel=[(r['rating'],1 if r['status']=='solved' else 0) for r in rs if r['family']==f]
            if sel:
                a=auc([-v for v,_ in sel],[l for _,l in sel])
                fam[f]=dict(n=len(sel),solved=sum(l for _,l in sel)/len(sel),meanRating=sum(v for v,_ in sel)/len(sel),aucLowerRatingSolved=a,fit=logistic_fit([v for v,_ in sel],[l for _,l in sel]))
        # One scale across families? Fit mate (all depths) and improvement separately.
        groups={}
        for g in ('mate','improvement'):
            sel=[(r['rating'],1 if r['status']=='solved' else 0) for r in rs if (r['family']=='improvement')==(g=='improvement')]
            if sel:groups[g]=dict(n=len(sel),solved=sum(l for _,l in sel)/len(sel),meanRating=sum(v for v,_ in sel)/len(sel),fit=logistic_fit([v for v,_ in sel],[l for _,l in sel]),auc=auc([-v for v,_ in sel],[l for _,l in sel]))
        # Within-family discrimination (mate depth fixed): does rating still order difficulty?
        pairs=[(f['n'],f['aucLowerRatingSolved']) for f in fam.values() if f['aucLowerRatingSolved'] is not None]
        withinAUC=sum(n*a for n,a in pairs)/sum(n for n,_ in pairs) if pairs else None
        tier=dict(n=len(rs),solved=rate,meanDepth=sum(r['meanDepth'] for r in rs)/max(1,len(rs)),fit=fit,bins=binned,families=fam,
                  auc=auc([-v for v in x],y),withinFamilyAUC=withinAUC,familyGroups=groups,seconds=sum(r['seconds'] for r in rs))
        if fit and 400<=fit['R50']<=3000:
            r50=fit['R50'];below=[yy for xx,yy in zip(x,y) if xx<r50-200];near=[yy for xx,yy in zip(x,y) if abs(xx-r50)<=200];above=[yy for xx,yy in zip(x,y) if xx>r50+200]
            tier['bands']=dict(below=dict(n=len(below),solved=sum(below)/len(below) if below else None),near=dict(n=len(near),solved=sum(near)/len(near) if near else None),above=dict(n=len(above),solved=sum(above)/len(above) if above else None))
        if name in MEASURED:
            k=MEASURED[name];bs=[r['botSuccess'][k] for r in rs]
            tier['storedBotSuccess']=dict(index=k,mean=sum(bs)/len(bs),aucForArena=auc(bs,y),spearmanWithRating=spearman(x,bs),
                bins=[dict(lo=lo,hi=lo+200,n=len(s),meanStored=sum(b for b,_ in s)/len(s),arena=sum(v for _,v in s)/len(s)) for lo in range(500,2500,200) for s in [[(b,yy) for b,xx,yy in zip(bs,x,y) if lo<=xx<lo+200]] if s])
        if play:
            ps=[r for r in play if r['tier']==name and r['status']!='unknown']
            cs={r['id']:r['status'] for r in rs if r['family']=='improvement'}
            tier['improvementPlayMode']=dict(n=len(ps),solved=sum(r['status']=='solved' for r in ps)/max(1,len(ps)),certifiedSolved=sum(v=='solved' for v in cs.values())/max(1,len(cs)),
                playOnlyWins=sum(1 for r in ps if r['status']=='solved' and cs.get(r['id'])=='failed'),certifiedOnlyWins=sum(1 for r in ps if r['status']=='failed' and cs.get(r['id'])=='solved'))
        tiers_out[name]=tier
        # --- assertions -------------------------------------------------
        if 0.05<rate<0.95:
            check(fit is not None and fit['zSlope']<-3,f'{name}: solve probability must fall with rating (slope z {fit and fit["zSlope"]})')
            check(tier['auc'] is not None and tier['auc']>=0.70,f'{name}: rating must discriminate solved from failed puzzles (AUC {tier["auc"]})')
        if 0.10<rate<0.90:
            pts=[(b['lo'],b['solved']) for b in binned if b['n']>=15]
            rho=spearman([a for a,_ in pts],[s for _,s in pts])
            tier['binSpearman']=rho
            check(rho is not None and rho<=-0.7,f'{name}: binned solve rate must fall with rating (Spearman {rho})')
        if 'bands' in tier:
            b=tier['bands']
            if b['below']['n']>=25 and b['above']['n']>=25:
                check(b['below']['solved']>=0.65,f"{name}: puzzles rated >200 below R50 {fit['R50']:.0f} must be solved at least 65% ({b['below']['solved']:.2f})")
                check(b['above']['solved']<=0.35,f"{name}: puzzles rated >200 above R50 {fit['R50']:.0f} must be solved at most 35% ({b['above']['solved']:.2f})")
        if name in MEASURED:
            s=tier['storedBotSuccess']
            check(s['aucForArena'] is not None and s['aucForArena']>=0.70,f"{name}: stored botSuccess must predict arena outcomes (AUC {s['aucForArena']})")
            check(s['spearmanWithRating'] is not None and s['spearmanWithRating']<0,f"{name}: stored botSuccess must fall with rating (Spearman {s['spearmanWithRating']})")
    # Strength ordering within each engine family.
    for fam_names in ([n for n,_,_ in NATIVE],[n for n,_ in FAIRY] if args.fairy else []):
        if not fam_names:continue
        rates=[tiers_out[n]['solved'] for n in fam_names]
        for i in range(1,len(rates)):
            check(rates[i]>=rates[i-1]-0.01,f'{fam_names[i]} ({rates[i]:.3f}) must solve at least as often as {fam_names[i-1]} ({rates[i-1]:.3f})')
        check(rates[-1]-rates[0]>=0.30,f'{fam_names[-1]} must solve at least 30 points more than {fam_names[0]} ({rates[-1]:.3f} vs {rates[0]:.3f})')
        r50=[(n,tiers_out[n]['fit']['R50'],tiers_out[n]['fit']['R50se']) for n in fam_names if tiers_out[n]['fit'] and 0.05<tiers_out[n]['solved']<0.95]
        for (n0,a,sa),(n1,b,sb) in zip(r50,r50[1:]):
            # Not significantly lower: allow two combined standard errors (same puzzles, so conservative).
            check(b>=a-2*math.hypot(sa,sb),f'{n1} effective rating {b:.0f}±{sb:.0f} must not fall significantly below {n0} {a:.0f}±{sa:.0f}')
        if len(r50)>=2:check(r50[-1][1]-r50[0][1]>=300,f'{r50[-1][0]} effective rating must exceed {r50[0][0]} by at least 300 ({r50[-1][1]:.0f} vs {r50[0][1]:.0f})')
    # Per-rating-bin: stronger tiers never solve clearly less.
    for fam_names in ([n for n,_,_ in NATIVE],[n for n,_ in FAIRY] if args.fairy else []):
        for i in range(1,len(fam_names)):
            for b0,b1 in zip(tiers_out[fam_names[i-1]]['bins'],tiers_out[fam_names[i]]['bins']):
                if b0['n']>=20:check(b1['solved']>=b0['solved']-0.10,f"{fam_names[i]} must not solve >10 points less than {fam_names[i-1]} in {b0['lo']}-{b0['hi']} ({b1['solved']:.2f} vs {b0['solved']:.2f})")
    families=collections.Counter(family(p) for p in sample);shapes=collections.Counter(f"{p['columns']}x{p['rows']}" for p in sample)
    out=dict(sample=len(sample),perCell=args.per_cell,families=families,shapes=len(shapes),ratingRange=[min(p['rating'] for p in sample),max(p['rating'] for p in sample)],
             tiers=[dict(name=n,spec=(f'depth {s[1]}, {s[2]} nodes' if s[0]=='native' else s)) for n,s in tiers],games=len(rows),unknown=unknown,seconds=seconds,workers=args.workers,
             guideBudget=GUIDE_BUDGET,results=tiers_out,checks=checks[0],failures=failures)
    Path(args.out).write_text(json.dumps(out,indent=1,sort_keys=True))
    with open(Path(args.out).with_suffix('.jsonl'),'w') as f:
        for r in rows:f.write(json.dumps(r,sort_keys=True)+'\n')
    print(f"games={len(rows)} unknown={unknown} seconds={seconds:.0f}")
    print(f"{'tier':12s} {'n':>4s} {'solved':>7s} {'R50':>6s} {'±se':>5s} {'scale':>6s} {'AUC':>5s} {'McF':>5s} {'HL':>6s} depth")
    for n in names:
        t=tiers_out[n];f=t['fit']
        print(f"{n:12s} {t['n']:4d} {100*t['solved']:6.1f}% "+(f"{f['R50']:6.0f} {f['R50se']:5.0f} {f['scale']:6.0f} {t['auc']:.3f} {f['mcfaddenR2']:.3f} {f['hosmerLemeshow']:6.1f}" if f else ' '*40)+f" {t['meanDepth']:.1f}")
    print(f'checks={checks[0]} failures={len(failures)}')
    sys.exit(1 if failures else 0)

if __name__=='__main__':main()
