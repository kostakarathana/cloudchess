#!/usr/bin/env python3
"""Reproducible verification of the focused-puzzle difficulty system.

Claims checked (owner request, December 2026):
  1. Bots of fixed search strength solve puzzles in rating order (calibration arena
     + coach-in-the-loop bot learners).
  2. The catalogue and the selector offer a wide breadth of puzzles.
  3. Puzzles get continuously harder with success and ease with failure; a
     fixed-strength learner converges near its strength.
  4. A higher score makes puzzles harder with ability held fixed.
  5. Deal puzzles are harder, stay inside the frozen draw, and are scheduled once
     every 10-15 delivered puzzles for free players with an available offer.

Builds the native objects, the exact-prover and bot command-line oracles and
scripts/test_difficulty_verification.swift (against the real coach sources)
into reports/difficulty-verification/, runs every part, and writes
reports/difficulty-verification/summary.json and reports/DIFFICULTY-VERIFICATION.md.
Exits non-zero when any assertion fails. Requires the macOS Stockfish libraries
(scripts/build_native_engine.py --sdk macosx) and, for the independent bot
tiers, Chess Lab's Fairy-Stockfish build (../chess-lab/engines/Fairy-Stockfish).
No app proof/search budget is changed: the 1,000,000-node guide/defend budget is
the shipping play budget and the arena oracle; bot budgets are test tiers.

Usage: python3 scripts/run_difficulty_verification.py [--workers 6] [--per-cell 12] [--bot-attempts 500]
"""
from pathlib import Path
import argparse,collections,concurrent.futures as cf,json,math,statistics as st,subprocess,sys,time
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'reports/difficulty-verification';OUT.mkdir(parents=True,exist_ok=True)
REPORT=ROOT/'reports/DIFFICULTY-VERIFICATION.md'
BANK='CloudChess/EngineResources/puzzles.json'
FAIRY=ROOT.parent/'chess-lab/engines/Fairy-Stockfish/src/stockfish'
VARIANTS=ROOT/'scripts/cloud_variants.ini'
# Bot learners use a subset of the arena tiers (native-3/6 omitted: native-6 costs ~0.6 s per game).
BOT_TIERS=[('native-1','native:1:256'),('native-2','native:2:1400'),('native-4','native:4:6000'),('native-5','native:5:30000'),
           ('fairy-d1','fairy:depth 1'),('fairy-d2','fairy:depth 2'),('fairy-d4','fairy:depth 4'),('fairy-d8','fairy:depth 8')]

def run(command,**kwargs):return subprocess.run(command,cwd=ROOT,check=True,**kwargs)
def run_retry(command,attempts=3,wait=60):
    """App sources may be mid-edit by the owner; retry a failed compile after a pause."""
    for i in range(attempts):
        r=subprocess.run(command,cwd=ROOT,capture_output=True,text=True)
        if r.returncode==0:return
        print(r.stderr[-3000:]);print(f'compile failed (attempt {i+1}/{attempts}); retrying in {wait}s',flush=True)
        if i+1<attempts:time.sleep(wait)
    sys.exit('compilation failed')

def main():
    ap=argparse.ArgumentParser();ap.add_argument('--workers',type=int,default=6);ap.add_argument('--per-cell',type=int,default=12);ap.add_argument('--bot-attempts',type=int,default=500)
    args=ap.parse_args();timings={};started=time.time()
    # 1. Native objects (same flags as the other regression runners) and oracles.
    t=time.time()
    flags=['xcrun','clang++','-std=c++17','-O3','-fobjc-arc','-DIS_64BIT','-DUSE_NEON=8','-DUSE_POPCNT','-DNNUE_EMBEDDING_OFF']
    jobs=[[*flags,*extra,'-c',f'NativeEngine/{source}.mm','-o',str(OUT/(name+'.o'))] for source,name,extra in [('ChessBridge','bridge',['-DCC_DUAL_ENGINE']),('ChessBridgeDotprod','dotprod',['-DNDEBUG','-march=armv8.2-a+dotprod','-DUSE_NEON_DOTPROD']),('PuzzleBridge','puzzle',['-DNDEBUG'])]]
    with cf.ThreadPoolExecutor(3) as ex:list(ex.map(run,jobs))
    cli=OUT/'proof_cli.mm'
    cli.write_text('''#import "ChessBridge.h"
#include <iostream>
uint64_t CCBackgroundEpoch(void){return 0;}
int main(){std::string line;while(std::getline(std::cin,line)){@autoreleasepool {
NSData *data=[[NSString stringWithUTF8String:line.c_str()] dataUsingEncoding:NSUTF8StringEncoding];
NSDictionary *result=CCPuzzle([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]);
NSData *output=[NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
std::cout<<std::string((const char*)output.bytes,output.length)<<std::endl;
}}}
''')
    run(['xcrun','clang++','-std=c++17','-O3','-fobjc-arc','-framework','Foundation','-I','NativeEngine',str(cli),str(OUT/'puzzle.o'),'-o',str(OUT/'proof')])
    run(['xcrun','clang++','-std=c++17','-O3','-fobjc-arc','-framework','Foundation','-I','NativeEngine','NativeEngine/difficulty_cli.mm','-o',str(OUT/'difficulty-cli')])
    timings['native']=time.time()-t
    # 2. Harness against the real coach sources.
    t=time.time()
    link=[*[str(OUT/(n+'.o')) for n in ['bridge','dotprod','puzzle']],'NativeEngine/lib/macosx/libStockfish.a','NativeEngine/lib/macosx/libStockfishDotprod.a','-lc++','-lsqlite3']
    sources=[f'CloudChess/{s}.swift' for s in ['NativeProfiles','PuzzleCoach','ModeDifficulty','ChallengeModes','CollectionCatalog','BoardGeometry']]
    run_retry(['swiftc','-O','-D','DEBUG','-parse-as-library','-import-objc-header','NativeEngine/CloudChess-Bridging-Header.h',*sources,'scripts/test_difficulty_verification.swift',*link,'-o',str(OUT/'verification')])
    timings['harnessCompile']=time.time()-t
    fairy=FAIRY.exists()
    if not fairy:print('Fairy-Stockfish not found; independent tiers are skipped',flush=True)
    # 3. Selection modes in parallel with the calibration arena.
    t=time.time();exits={}
    def mode(m):
        with (OUT/f'{m}.log').open('w') as log:
            r=subprocess.run([str(OUT/'verification'),m,BANK,str(OUT)],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
        return m,r.returncode,time.time()-t
    def arena():
        cmd=[sys.executable,'-I','scripts/benchmark_bot_calibration.py','--proof',str(OUT/'proof'),'--probe',str(OUT/'difficulty-cli'),'--per-cell',str(args.per_cell),'--workers',str(max(1,args.workers-2)),'--out',str(OUT/'arena.json')]
        if fairy:cmd+=['--fairy',str(FAIRY),'--variants',str(VARIANTS)]
        with (OUT/'arena.log').open('w') as log:r=subprocess.run(cmd,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
        return 'arena',r.returncode,time.time()-t
    with cf.ThreadPoolExecutor(5) as ex:
        for name,code,sec in ex.map(lambda f:f(),[lambda m=m:mode(m) for m in ['learners','deal','score','breadth']]+[arena]):
            exits[name]=code;timings[name]=sec;print(f'{name}: exit {code} after {sec:.0f}s',flush=True)
    # 4. Coach-in-the-loop bot learners.
    t=time.time()
    tiers=[(n,s) for n,s in BOT_TIERS if fairy or n.startswith('native')]
    def bot(job):
        name,spec,seed=job
        with (OUT/f'bot-{name}-{seed}.log').open('w') as log:
            r=subprocess.run([str(OUT/'verification'),'bot',BANK,str(OUT),name,spec,str(seed),str(args.bot_attempts),str(OUT/'difficulty-cli'),str(FAIRY),str(VARIANTS)],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
        return name,seed,r.returncode
    with cf.ThreadPoolExecutor(args.workers) as ex:
        for name,seed,code in ex.map(bot,[(n,s,seed) for n,s in tiers for seed in range(3)]):exits[f'bot-{name}-{seed}']=code
    timings['botLearners']=time.time()-t
    timings['total']=time.time()-started
    summarize(args,tiers,exits,timings,fairy)

# ------------------------------------------------------------------ analysis
def load(name):return json.loads((OUT/name).read_text())
def pct(v):return f'{100*v:.1f}%'
def num(v,d=0):return '—' if v is None or (isinstance(v,float) and not math.isfinite(v)) else f'{v:,.{d}f}'
def spearman(x,y):
    def rank(v):
        o=sorted(range(len(v)),key=lambda i:v[i]);r=[0.0]*len(v);i=0
        while i<len(o):
            j=i
            while j+1<len(o) and v[o[j+1]]==v[o[i]]:j+=1
            for k in range(i,j+1):r[o[k]]=(i+j)/2+1
            i=j+1
        return r
    rx,ry=rank(x),rank(y);mx,my=sum(rx)/len(rx),sum(ry)/len(ry)
    sxy=sum((a-mx)*(b-my) for a,b in zip(rx,ry));sxx=sum((a-mx)**2 for a in rx);syy=sum((b-my)**2 for b in ry)
    return sxy/math.sqrt(sxx*syy) if sxx>0 and syy>0 else float('nan')

def catalogue():
    bank=json.loads((ROOT/BANK).read_text());rows=[];tags=collections.Counter();checks=[];fam=lambda p:'mate' if p['mate'] else 'improvement'
    strata=collections.defaultdict(list)
    for p in bank:
        strata[(p['columns'],p['rows'],fam(p))].append(p);tags.update(p['tags'])
    for (c,r,f),items in sorted(strata.items()):
        rs=sorted(p['rating'] for p in items);q=st.quantiles(rs,n=10)
        depth=collections.Counter(min(4,p['mate']) for p in items) if f=='mate' else {}
        rows.append(dict(stratum=f'{c}x{r}:{f}',count=len(items),sources=len({p['source'] for p in items}),min=rs[0],p10=q[0],p50=q[4],p90=q[8],max=rs[-1],
                         depth={f'mate{k}':v for k,v in sorted(depth.items())},tags=len({t for p in items for t in p['tags']})))
    sources={f:len({p['source'] for p in bank if fam(p)==f}) for f in ('mate','improvement')}
    checks.append((len(rows)==50,f'catalogue covers 50 strata ({len(rows)})'))
    checks.append((min(r['count'] for r in rows)>=32,f"every stratum holds at least 32 puzzles (min {min(r['count'] for r in rows)})"))
    checks.append((min(r['p90']-r['p10'] for r in rows)>=300,f"every stratum spans at least 300 points between p10 and p90 (min {min(r['p90']-r['p10'] for r in rows):.0f})"))
    checks.append((all(r['sources']==r['count'] for r in rows),'every puzzle in a stratum has its own source'))
    return dict(puzzles=len(bank),sources=len({p['source'] for p in bank}),familySources=sources,strata=rows,tags=dict(tags.most_common()),motifTags=len([t for t in tags if not t.startswith(('plan:','phase:'))])),checks

def summarize(args,tiers,exits,timings,fairy):
    arena=load('arena.json');learners=load('summary-learners.json');deal=load('summary-deal.json');score=load('summary-score.json');breadth=load('summary-breadth.json')
    cat,catchecks=catalogue()
    bots={}
    for name,spec in tiers:
        runs=[load(f'summary-bot-{name}-{s}.json') for s in range(3)]
        late=[r['lateRating'] for r in runs]
        bots[name]=dict(spec=spec,late=st.mean(late),lateSE=st.stdev(late)/math.sqrt(len(late)),lateClean=st.mean(r['lateClean'] for r in runs),overallClean=st.mean(r['overallClean'] for r in runs),
                        lateAtCeiling=st.mean(r['lateAtCeiling'] for r in runs),lateAbility=st.mean(r['lateAbility'] for r in runs),lateLevel=st.mean(r['lateLevel'] for r in runs),lateDefense=st.mean(r['lateDefense'] for r in runs),
                        latePredicted=st.mean(r['latePredicted'] for r in runs),lateMateRating=st.mean(r['lateMateRating'] for r in runs),lateImprovementRating=st.mean(r['lateImprovementRating'] for r in runs),
                        lateMateClean=st.mean(r['lateMateClean'] for r in runs),lateImprovementClean=st.mean(r['lateImprovementClean'] for r in runs),earlyRating=st.mean(r['earlyRating'] for r in runs),
                        failures=sum(len(r['failures']) for r in runs),seconds=sum(r['seconds'] for r in runs),styles=dict(sum((collections.Counter(r['defenseStyles']) for r in runs),collections.Counter())))
    # Bot-learner claims (1 and 3): ordering, non-trivial plateau, agreement with the arena.
    botchecks=[]
    for family in ([n for n,_ in BOT_TIERS if n.startswith('native')],[n for n,_ in BOT_TIERS if n.startswith('fairy')]):
        fam=[n for n in family if n in bots]
        for a,b in zip(fam,fam[1:]):
            tol=25+2*math.hypot(bots[a]['lateSE'],bots[b]['lateSE'])
            botchecks.append((bots[b]['late']>=bots[a]['late']-tol,f"bot learner {b} plateau {bots[b]['late']:.0f} must not fall below {a} {bots[a]['late']:.0f} (tolerance {tol:.0f})"))
        if len(fam)>=2:botchecks.append((bots[fam[-1]]['late']-bots[fam[0]]['late']>=300,f"bot learner {fam[-1]} plateau must exceed {fam[0]} by at least 300 ({bots[fam[-1]]['late']:.0f} vs {bots[fam[0]]['late']:.0f})"))
    for n,b in bots.items():
        if b['lateAtCeiling']<0.5:botchecks.append((0.25<=b['lateClean']<=0.85,f"bot learner {n}: late clean success {b['lateClean']:.2f} must be neither trivial nor impossible (0.25…0.85)"))
    paired=[(arena['results'][n]['fit']['R50'],bots[n]['late']) for n in bots if n in arena['results'] and arena['results'][n]['fit'] and 0.05<arena['results'][n]['solved']<0.95]
    rho=spearman([a for a,_ in paired],[b for _,b in paired]) if len(paired)>=4 else float('nan')
    botchecks.append((rho>=0.8,f'arena effective ratings and bot-learner plateaus must rank tiers alike (Spearman {rho:.3f} over {len(paired)} tiers)'))
    botfail=[m for ok,m in botchecks if not ok];catfail=[m for ok,m in catchecks if not ok]
    lf=learners['failures']
    claims={
     '1':dict(title='Bots of a fixed strength solve puzzles in rating order',failures=arena['failures']+[m for m in botfail if 'arena' in m or 'plateau must' in m]),
     '2':dict(title='Wide breadth of puzzles',failures=catfail+breadth['failures']+[m for m in lf if m.startswith('breadth:')]),
     '3':dict(title='Puzzles get continuously harder (and ease with failure)',failures=[m for m in lf if m.startswith('progression:')]+[m for m in botfail if 'clean success' in m]),
     '4':dict(title='A higher score makes puzzles harder (ability fixed)',failures=score['failures']),
     '5':dict(title='Deal puzzles: harder, inside the draw, scheduled every 10–15 for free players',failures=deal['failures'],warnings=deal['warnings']),
    }
    other=[m for m in lf if not m.startswith(('breadth:','progression:'))]
    if other:claims['3']['failures']+=other
    checks=arena['checks']+learners['checks']+deal['checks']+score['checks']+breadth['checks']+len(catchecks)+len(botchecks)+sum(load(f'summary-bot-{n}-{s}.json')['checks'] for n,_ in tiers for s in range(3))
    failures=sum(len(c['failures']) for c in claims.values())+sum(b['failures'] for b in bots.values())
    summary=dict(date=time.strftime('%Y-%m-%d'),timings=timings,exits=exits,fairy=fairy,checks=checks,failures=failures,claims=claims,catalogue=cat,bots=bots,botArenaSpearman=rho,
                 arena={k:v for k,v in arena.items() if k!='results'},arenaResults=arena['results'])
    (OUT/'summary.json').write_text(json.dumps(summary,indent=1,sort_keys=True))
    write_report(summary,arena,learners,deal,score,breadth,cat,bots,args)
    for k,c in claims.items():print(f"claim {k}: {'PASS' if not c['failures'] else 'FAIL'} ({len(c['failures'])} failures) {c['title']}")
    for k,c in claims.items():
        for m in c['failures']:print(f'  [{k}] {m}')
        for m in c.get('warnings',[]):print(f'  [{k}] WARNING {m}')
    print(f"checks={checks} failures={failures} total={timings['total']:.0f}s -> {REPORT}")
    sys.exit(1 if failures else 0)

def write_report(S,arena,learners,deal,score,breadth,cat,bots,args):
    T=S['timings'];res=arena['results'];L=[]
    def verdict(k):
        c=S['claims'][k]
        if not c['failures']:return 'PASS'+(' (with warnings)' if c.get('warnings') else '')
        return f"FAIL ({len(c['failures'])} check{'s' if len(c['failures'])>1 else ''})"
    nat=[n for n in res if n.startswith('native')];fai=[n for n in res if n.startswith('fairy')]
    fx=learners['fixed'];ss=deal['sameState'];fs=deal['freeSchedule'];cfx=learners['counterfactual']
    sessions=learners['sessions']
    L+=['# Difficulty verification','',
        f"Generated by `python3 scripts/run_difficulty_verification.py` on {S['date']} in {T['total']:.0f} s on this Mac (native build {T['native']:.0f} s, harness compile {T['harnessCompile']:.0f} s, selection modes and arena in parallel {max(T.get(m,0) for m in ['learners','deal','score','breadth','arena']):.0f} s, bot learners {T['botLearners']:.0f} s). "
        f"{S['checks']:,} checks, {S['failures']} failures. Raw data: `reports/difficulty-verification/` (`summary.json`, `arena.json[l]`, `summary-*.json`, `*.jsonl`).",'',
        'All ratings are the `challenge-v2` catalogue scale (provisional, clamped 400–3000, trained on human-rated Lichess puzzles and extrapolated to mini boards; not human Elo). '
        'Bot tiers are reproducible search budgets, not Elo identities: an "effective rating" below is the catalogue rating a tier solves half the time against the exact defender. '
        'No shipping proof/search budget was changed; the 1,000,000-node guide/defend budget is the one the app uses for play.','',
        '## Verdicts','','| # | claim | verdict | key numbers |','|---|---|---|---|']
    n1=res['native-1'];n6=res['native-6']
    ok=[n for n in nat+fai if res[n]['fit'] and 0.05<res[n]['solved']<0.95]
    eff=', '.join(n+' '+format(res[n]['fit']['R50'],'.0f') for n in ok)
    key1=f"effective ratings {eff}; rating AUC {min(res[n]['auc'] for n in nat+fai if res[n]['auc'] and 0.05<res[n]['solved']<0.95):.2f}–{max(res[n]['auc'] for n in nat+fai if res[n]['auc'] and 0.05<res[n]['solved']<0.95):.2f}; bot-learner plateaus rank like the arena (Spearman {S['botArenaSpearman']:.2f}); but improvement puzzles are solved at a flat ~80% by every tier above native-1"
    f15=sessions['fixed-1500 seed 0']['first500'];ff=sessions['fast-correct seed 0']['first500']
    key2=f"{cat['puzzles']:,} puzzles, {cat['sources']:,} sources, 50 strata, {cat['motifTags']} motif tags; uniform draw (χ² {breadth['chiSquareShapes']:.1f}, df 24); but distinct sources in a 500-puzzle session only {pct(f15['unseenSourceShare'])} (1500-strength) and {pct(ff['unseenSourceShare'])} (perfect player)"
    key3=f"fixed learners settle at T{fx['1200']['lateOffset']:+.0f} (T=1200) and T{fx['1600']['lateOffset']:+.0f} (T=1600) with clean success {fx['1200']['lateClean']:.2f}/{fx['1600']['lateClean']:.2f} vs target ≈{fx['1200']['lateTarget']:.2f}; improving learner Spearman {learners['improvingSpearman']:.2f}; success→next pick +{cfx['meanDiff']:.0f} vs failure"
    sc=score['table'];s1100=[r for r in sc if r['ability']==1100 and r['evidence']==0][0]
    key4=f"level strictly rises with score for every fixed ability; ability 1100: mean pick {s1100['means'][0]:.0f} at 0 points → {s1100['means'][score['scores'].index(1e6) if 1e6 in score['scores'] else 12]:.0f} at 1M → {s1100['means'][-1]:.0f} (ceiling)"
    key5=f"same state: deal median +{ss['medianDiffWithHeadroom']:.0f} with headroom (predicted success {ss['meanDealPredicted']:.2f} vs {ss['meanOrdinaryPredicted']:.2f}), 0 at the catalogue ceiling; cycles {min(int(k) for k in fs['gapHistogram'])}–{max(int(k) for k in fs['gapHistogram'])}; {len(deal['warnings'])} warnings"
    for k,keyn in [('1',key1),('2',key2),('3',key3),('4',key4),('5',key5)]:L.append(f"| {k} | {S['claims'][k]['title']} | **{verdict(k)}** | {keyn} |")
    L+=['','Failed checks:','']
    any_fail=False
    for k,c in S['claims'].items():
        for m in c['failures']:L.append(f'- [{k}] {m}');any_fail=True
    if not any_fail:L.append('- none')
    L+=['','Warnings (design risks, not counted as failures):','']+[f'- [5] {w}' for w in deal['warnings']]+([] if deal['warnings'] else ['- none'])
    L+=['','## Reproduce','','```','python3 scripts/run_difficulty_verification.py            # everything below, ~3–4 min',
        'python3 scripts/benchmark_bot_calibration.py --help       # arena alone (needs the proof/difficulty CLIs built by the runner)',
        f'reports/difficulty-verification/verification <score|learners|breadth|deal> {BANK} reports/difficulty-verification',
        '```','',f"Defaults: arena {arena['sample']} puzzles ({args.per_cell} per family × 100-point rating cell, all {arena['shapes']} shapes), {len(res)} tiers, certified mode plus play mode for improvements; bot learners {len(bots)} tiers × 3 seeds × {args.bot_attempts} puzzles; synthetic learners 3 seeds each.",'']
    # ---------------------------------------------------------------- claim 1
    L+=['## 1. Bot calibration','',
        'Each bot sees only the position. Certified mode: the exact shipping prover (`CCPuzzle` guide) defends with its proof line and accepts every proven alternative; a game fails at the first solver move outside the proven winning set (same protocol as `benchmark_progression_bots.py`). '
        '`native-1/2/4` are exactly the three probes whose observations are features of the rating model (so they are not independent of the ratings); `native-3/5/6` are new budgets of the same alpha-beta family; `fairy-*` is Fairy-Stockfish (classical eval, one thread, fresh hash) at fixed depth, an engine the rating model never saw.','',
        f"Sample: {arena['sample']} puzzles, ratings {arena['ratingRange'][0]:.0f}–{arena['ratingRange'][1]:.0f}, families {', '.join(f'{k} {v}' for k,v in sorted(arena['families'].items()))}. {arena['games']:,} games in {arena['seconds']:.0f} s, {arena['unknown']} unknown proofs.",'',
        '| tier | budget | mean depth | solved | effective rating R50 ± se | logistic scale | rating AUC | within-family AUC | McFadden R² | Hosmer–Lemeshow (df 8) |','|---|---|---|---|---|---|---|---|---|---|']
    specs={t['name']:t['spec'] for t in arena['tiers']}
    for n in nat+fai:
        r=res[n];f=r['fit']
        L.append(f"| {n} | {specs[n]} | {r['meanDepth']:.1f} | {pct(r['solved'])} | "+(f"{f['R50']:.0f} ± {f['R50se']:.0f} | {f['scale']:.0f} | {r['auc']:.3f} | {num(r['withinFamilyAUC'],3)} | {f['mcfaddenR2']:.3f} | {f['hosmerLemeshow']:.1f} |" if f else '— | — | — | — | — | — |'))
    L+=['','Solve rate by puzzle rating (200-point bins; n per bin in the header):','']
    bins=[b['lo'] for b in res['native-1']['bins']]
    L+=['| tier | '+' | '.join(f"{b}–{b+199} (n={next(x['n'] for x in res['native-1']['bins'] if x['lo']==b)})" for b in bins)+' |','|---|'+'---|'*len(bins)]
    for n in nat+fai:L.append(f'| {n} | '+' | '.join(pct(next((x['solved'] for x in res[n]['bins'] if x['lo']==b),float('nan'))) for b in bins)+' |')
    L+=['','"A bot of effective rating X solves puzzles below X and fails puzzles above X" (bands relative to each tier\'s own R50):','','| tier | R50 | solved, rated >200 below | within ±200 | >200 above |','|---|---|---|---|---|']
    for n in nat+fai:
        b=res[n].get('bands')
        if b:L.append(f"| {n} | {res[n]['fit']['R50']:.0f} | {pct(b['below']['solved']) if b['below']['n'] else '—'} (n={b['below']['n']}) | {pct(b['near']['solved']) if b['near']['n'] else '—'} (n={b['near']['n']}) | {pct(b['above']['solved']) if b['above']['n'] else '—'} (n={b['above']['n']}) |")
    L+=['','Per family (solve rate, and AUC of "lower rating ⇒ solved" inside the family, where mate depth is fixed):','','| tier | '+' | '.join(['mate1','mate2','mate3','mate4+','improvement'])+' |','|---|---|---|---|---|---|']
    for n in nat+fai:
        fam=res[n]['families'];L.append(f'| {n} | '+' | '.join(f"{pct(fam[f]['solved'])} / {num(fam[f]['aucLowerRatingSolved'],2)}" if f in fam else '—' for f in ['mate1','mate2','mate3','mate4','improvement'])+' |')
    L+=['','One scale across the two families? Logistic fits on mate puzzles (all depths) and improvement puzzles separately (descriptive, added after the first full run; an R50 above the improvement maximum of ~2014, or a scale above ~350, means the curve is too flat to locate):','',
        '| tier | mate solved | mate R50 ± se (scale) | mate AUC | improvement solved | improvement R50 ± se (scale) | improvement AUC |','|---|---|---|---|---|---|---|']
    for n in nat+fai:
        g=res[n].get('familyGroups',{});m=g.get('mate',{});i=g.get('improvement',{})
        def fitcell(x):
            f=x.get('fit')
            return f"{f['R50']:.0f} ± {f['R50se']:.0f} ({f['scale']:.0f})" if f and abs(f['R50'])<5000 else 'flat (no fit)'
        L.append(f"| {n} | {pct(m.get('solved',float('nan')))} | {fitcell(m)} | {num(m.get('auc'),2)} | {pct(i.get('solved',float('nan')))} | {fitcell(i)} | {num(i.get('auc'),2)} |")
    L+=['','Stored `botSuccess` (the catalogue\'s soft success probabilities of the same probes over the reference line\'s first three decisions) against the arena outcome of the identical probe:','','| probe | mean stored | arena solved | AUC of stored value for arena outcome | Spearman(stored, rating) |','|---|---|---|---|---|']
    for n in ['native-1','native-2','native-4']:
        s=res[n]['storedBotSuccess'];L.append(f"| {n} (botSuccess[{s['index']}]) | {s['mean']:.3f} | {pct(res[n]['solved'])} | {s['aucForArena']:.3f} | {s['spearmanWithRating']:.3f} |")
    if 'improvementPlayMode' in res['native-1']:
        L+=['','Improvement puzzles under the shipping play rules (adaptive defender at strength 1, any net gain at the horizon) versus the certified objective (full certified gain, first non-winning move fails):','','| tier | certified solved | play-rule solved | play-only wins | certified-only wins |','|---|---|---|---|---|']
        for n in nat+fai:
            p=res[n]['improvementPlayMode'];L.append(f"| {n} | {pct(p['certifiedSolved'])} | {pct(p['solved'])} | {p['playOnlyWins']} | {p['certifiedOnlyWins']} |")
    L+=['','### Coach-in-the-loop bot learners','',
        'Each tier plays the real coach for '+str(args.bot_attempts)+' puzzles (3 seeds): `candidates` → `begin` → a real game under the shipping play-on rules against the adaptive defender at the frozen strength (`defend`, seeded per session and ply, 1M budget, guide fallback) → `finish`. A deterministic bot repeats its moves after the free rewind, so its first miss is recorded as a failed puzzle (three hearts). Plateau = last 150 puzzles.','',
        '| tier | arena R50 | plateau served rating ± se | first 50 | plateau clean success (mate / improvement) | coach-predicted | at stratum ceiling | mate / improvement plateau rating | defender strength | level / ability estimate |','|---|---|---|---|---|---|---|---|---|---|']
    for n,b in bots.items():
        f=res.get(n,{}).get('fit');L.append(f"| {n} | {num(f['R50']) if f else '—'} | {b['late']:.0f} ± {b['lateSE']:.0f} | {b['earlyRating']:.0f} | {b['lateClean']:.2f} ({b['lateMateClean']:.2f} / {b['lateImprovementClean']:.2f}) | {b['latePredicted']:.2f} | {pct(b['lateAtCeiling'])} | {b['lateMateRating']:.0f} / {b['lateImprovementRating']:.0f} | {b['lateDefense']:.2f} | {b['lateLevel']:.0f} / {b['lateAbility']:.0f} |")
    L+=['',f"Spearman between arena R50 and bot-learner plateau over non-saturated tiers: {S['botArenaSpearman']:.3f}."]
    # ---------------------------------------------------------------- claim 2
    L+=['','## 2. Breadth','',f"Catalogue: {cat['puzzles']:,} focused puzzles, {cat['sources']:,} distinct sources (mate {cat['familySources']['mate']:,}, improvement {cat['familySources']['improvement']:,}), {len(cat['tags'])} tags of which {cat['motifTags']} are motif tags (fork types, pins, discovered/double check, promotion, under-promotion, quiet moves, sacrifices …). Every stratum item has its own source; reflections (up to four per source) are not counted as separate puzzles.",'',
        '| stratum | puzzles | min | p10 | median | p90 | max | mate depths 1/2/3/4+ | distinct tags |','|---|---|---|---|---|---|---|---|---|']
    for r in cat['strata']:L.append(f"| {r['stratum']} | {r['count']} | {r['min']:.0f} | {r['p10']:.0f} | {r['p50']:.0f} | {r['p90']:.0f} | {r['max']:.0f} | {'/'.join(str(r['depth'].get(f'mate{k}',0)) for k in range(1,5)) if r['depth'] else '—'} | {r['tags']} |")
    L+=['',f"Uniform draw: {breadth['draws']:,} draws of the shipping `prepareFocusedSelection` reached all 25 shapes and all 50 strata; χ² {breadth['chiSquareShapes']:.1f} (df 24, 0.1% critical 51.2) for shapes and {breadth['chiSquareStrata']:.1f} (df 49, critical 85.4) for shape × family; the family alternated on {breadth['alternations']:,}/{breadth['draws']-1:,} draws. Every stratum returned candidates inside the draw for a new player, a 1M-point player, a 3000-rated player at 1e9 points, a 350-rated player, and with every source of the stratum retired (starvation guard).",'',
        'Long sessions through the real coach (first 500 picks; "distinct sources" counts mirrored reflections of one source once):','',
        '| session | picks | distinct sources | source repeats (mate / improvement) | mirrored repeats (full reward) | non-review exact repeats | reviews | min / median gap between repeats | strata seen | distinct tags | motif entropy (bits) | mean rating |','|---|---|---|---|---|---|---|---|---|---|---|---|']
    for name,d in sessions.items():
        for label,x in [('first 500',d['first500']),('whole session',d['all'])]:
            L.append(f"| {name} ({label}) | {x['picks']} | {x['uniqueSources']} ({pct(x['unseenSourceShare'])}) | {pct(x['sourceRepeatRate'])} ({pct(x['mateSourceRepeatRate'])} / {pct(x['improvementSourceRepeatRate'])}) | {x['mirroredRepeatsFullReward']} | {pct(x['exactRepeatRate'])} | {pct(x['reviewRate'])} | {num(x['minSourceGap'])} / {num(x['medianSourceGap'])} | {x['strataSeen']} | {x['distinctTags']} | {x['motifEntropyBits']:.2f} | {x['meanRating']:.0f} |")
    # ---------------------------------------------------------------- claim 3
    fc=learners['fastCorrect'];im=learners['improving'];sg=learners['struggling']
    L+=['','## 3. Continuous progression','',
        'Synthetic learners answer through the real coach: each try succeeds with P = 1/(1+e^((rating−T)/174)), a miss costs a heart, three misses fail the puzzle exactly as GameModel records it (three mistakes, +1.75 penalty, `finish(skipped:true)`); solves take the catalogue\'s expected time (normal pace), except the fast-correct learner (4 s). Note the coach targets *clean* (first-try) success.','',
        f"**Fast and always correct** (3 seeds × 400): first five picks average {learners['fastFirstFive']:.0f}, picks 25–99 average {learners['fastSettled']:.0f}. 25-puzzle block means: {', '.join(f'{x:.0f}' for x in fc['blockRating'])}; mean gap to the stratum ceiling per block: {', '.join(f'{x:.0f}' for x in fc['blockGapToCeiling'])}. The level keeps rising ({fc['blockLevel'][0]:.0f} → {fc['blockLevel'][-1]:.0f}) after the catalogue is exhausted; the served rating then drifts slowly down because the top items of each stratum have been used (seen-variant penalty).",'',
        f"**Improving learner** (T rises 700 → 2400 over 800 puzzles, 3 seeds): Spearman(block T, block served rating) {learners['improvingSpearman']:.3f}.",'',
        '| block | '+' | '.join(str(i+1) for i in range(0,len(im['blockRating']),4))+' |','|---|'+'---|'*len(range(0,len(im['blockRating']),4)),
        '| true strength | '+' | '.join(f"{im['blockTrueStrength'][i]:.0f}" for i in range(0,len(im['blockRating']),4))+' |',
        '| served rating | '+' | '.join(f"{im['blockRating'][i]:.0f}" for i in range(0,len(im['blockRating']),4))+' |',
        '| ability estimate | '+' | '.join(f"{im['blockAbility'][i]:.0f}" for i in range(0,len(im['blockRating']),4))+' |',
        '| clean success | '+' | '.join(f"{im['blockClean'][i]:.2f}" for i in range(0,len(im['blockRating']),4))+' |','',
        '**Fixed true strength** (3 seeds × 600; "late" = last 200):','',
        '| T | plateau served (200–399 / 400–599) | offset | clean success | solved within 3 hearts | mean target | coach-predicted success | level | ability estimate | score (late mean) | picks at stratum floor / ceiling |','|---|---|---|---|---|---|---|---|---|---|---|']
    for t in ['800','1200','1600','2000']:
        d=fx[t];L.append(f"| {t} | {d['middleRating']:.0f} / {d['lateRating']:.0f} | {d['lateOffset']:+.0f} | {d['lateClean']:.3f} | {d['lateSolved']:.3f} | {d['lateTarget']:.3f} | {d['latePredicted']:.3f} | {d['lateLevel']:.0f} | {d['lateAbility']:.0f} | {st.mean(d['blockScore'][-8:]):,.0f} | {pct(d['lateAtFloor'])} / {pct(d['lateAtCeiling'])} |")
    L+=['',f"**Struggling learner** (80 correct answers, then T=800 for 320; 3 seeds): block means {', '.join(f'{x:.0f}' for x in sg['blockRating'])}; peak {learners['strugglePeak']:.0f} → last 100 picks {learners['struggleEnd']:.0f}; half of the drop happened within {learners['struggleBlocksToHalfDrop']} block(s) of 25 after the switch. Late clean success {learners['struggleLateClean']:.2f}; the 0.78 relief target was in force for {pct(learners['struggleLateReliefShare'])} of late picks; score fell from {max(sg['blockScore']):,.0f} to {sg['blockScore'][-1]:,.0f} (block means).",'',
        f"**Counterfactual** ({cfx['states']} states sampled from the improving and fixed learners): the same state finished as a clean success versus a three-heart failure, then the same next draw. Next pick after success minus after failure: mean {cfx['meanDiff']:+.0f}, median {cfx['medianDiff']:+.0f}; equal in {cfx['equal']} states (catalogue floor/ceiling), lower after success in {cfx['successLower']}."]
    # ---------------------------------------------------------------- claim 4
    L+=['','## 4. Score → difficulty (ability held fixed)','',
        'Fresh coach per point; ability mean fixed, evidence 0 (skill weight 0.25) or 40 (0.48); each of the 50 strata forced in turn; first candidate recorded. Mean pick is over the 50 strata.','']
    idx=[i for i,s in enumerate(score['scores']) if s in (0,1e4,1e5,1e6,1e7,1e8,1e9) or abs(math.log10(max(s,1))-6.5)<1e-9]
    L+=['| ability / evidence | '+' | '.join(f"{score['scores'][i]:,.0f}" for i in idx)+' | points for +100 level | points to reach the ceiling |','|---|'+'---|'*len(idx)+'---|---|']
    for r in score['table']:
        L.append(f"| {r['ability']:.0f} / {r['evidence']} level | "+' | '.join(f"{r['levels'][i]:.0f}" for i in idx)+f" | {num(r['scoreForLevelPlus100'])} | |")
        L.append(f"| {r['ability']:.0f} / {r['evidence']} mean pick | "+' | '.join(f"{r['means'][i]:.0f}" for i in idx)+f" | | {num(r['scoreForCeiling'])} |")
    L+=['',f"Mean stratum ceiling: {score['meanStratumCeiling']:.0f}. Per-stratum drops of more than 25 below the ceiling: {sum(r['stratumDropsBelowCeiling'] for r in score['table'])}. Level also rises strictly with ability at a fixed score (checked 400–3000)."]
    # ---------------------------------------------------------------- claim 5
    rows=[r for r in ss['rows'] if not r['ordinaryReview']]
    by=collections.defaultdict(list)
    for r in rows:by[r['state']].append(r)
    L+=['','## 5. Deal puzzles','',
        f"Same coach state with and without `dealPending` ({ss['states']} states from six learner trajectories, {ss['comparable']} without an ordinary review pick; {ss['reviewsBypassed']} states where the ordinary pick was a review that the deal correctly skipped):",'',
        '| states from | n | ordinary target | ordinary pick | deal pick | median difference | equal (ceiling) | deal easier |','|---|---|---|---|---|---|---|---|']
    for k,v in by.items():
        d=sorted(x['deal']-x['ordinary'] for x in v)
        L.append(f"| {k} | {len(v)} | {st.mean(x['ordinaryTarget'] for x in v):.2f} | {st.mean(x['ordinary'] for x in v):.0f} | {st.mean(x['deal'] for x in v):.0f} | {st.median(d):+.0f} | {sum(1 for x in d if x==0)} | {sum(1 for x in d if x<0)} |")
    L+=['',f"Overall: mean {ss['meanDiff']:+.0f}, median {ss['medianDiff']:+.0f} (p10 {ss['p10Diff']:+.0f}, p90 {ss['p90Diff']:+.0f}); with ≥200 points of headroom below the stratum ceiling ({ss['withHeadroom']} states) median {ss['medianDiffWithHeadroom']:+.0f}. Coach-predicted success in those states {ss['meanDealPredicted']:.2f} (deal) vs {ss['meanOrdinaryPredicted']:.2f}. Frozen defender strength {ss['meanDealDefense']:.2f} vs {ss['meanOrdinaryDefense']:.2f}. Every deal pick matched the frozen shape/family draw, the draw was identical with and without the deal, and `begin` set `session.deal` and cleared `dealPending`.",'',
        f"Schedule (free player with the offer available, {fs['deliveries']:,} deliveries): {fs['deals']} deals; first deal is delivery #{fs['firstDeal']}; cycle lengths {', '.join(f'{k}: {v}' for k,v in sorted(fs['gapHistogram'].items(),key=lambda kv:int(kv[0])))} (mean {fs['meanGap']:.2f}). Premium: 0 deals in 400 deliveries and the cycle never advanced. Offer unavailable for 40 deliveries: no deal; deals at deliveries {', '.join(str(x) for x in deal['edgeCases']['gatedDeals'])} after it became available. A repeated `noteDelivered` for one session counted once.",'',
        f"Outcomes for a 1400-strength free learner: deal clean success {fs['dealClean']:.2f} vs ordinary {fs['ordinaryClean']:.2f} (coach-predicted {fs['dealMeanPredicted']:.2f} vs {fs['ordinaryMeanPredicted']:.2f}); solved within three hearts {fs['dealSolved']:.2f} vs {fs['ordinarySolved']:.2f}; mean rating {fs['dealMeanRating']:.0f} vs {fs['ordinaryMeanRating']:.0f}; mean score change per puzzle {fs['dealMeanScoreDelta']:+,.0f} vs {fs['ordinaryMeanScoreDelta']:+,.0f} points.",'',
        f"PreparedChallengeGate: {deal['gate']['ordinaryPreparedAcceptedForDeal']}/{deal['gate']['tests']} ordinary-target puzzles were accepted for a deal turn and {deal['gate']['dealPreparedAcceptedForOrdinary']}/{deal['gate']['tests']} deal-target puzzles for an ordinary turn (`acceptsComposition(p, from: p)` is always true; the gate only bounds drift relative to the parent, never the current target).",'',
        f"Premium bought while a deal is pending: pending before {deal['edgeCases']['pendingBeforePurchase']}, after a same-session `noteDelivered(free:false)` {deal['edgeCases']['pendingAfterSameSessionPremiumCall']}, next session marked deal {deal['edgeCases']['nextSessionMarkedDealAfterPurchase']}."]
    # ---------------------------------------------------------------- findings
    L+=['','## Weaknesses found (selection logic and catalogue; no app code changed)','']
    gm={n:res[n]['familyGroups'] for n in nat+fai if 'familyGroups' in res[n]}
    impSolved=[gm[n]['improvement']['solved'] for n in gm if n!='native-1']
    mateR=[gm[n]['mate']['fit']['R50'] for n in gm if n!='native-1' and gm[n]['mate'].get('fit')]
    bm=[b['lateMateClean'] for n,b in bots.items() if n!='native-1' and b['lateAtCeiling']<0.2];bi=[b['lateImprovementClean'] for n,b in bots.items() if n!='native-1' and b['lateAtCeiling']<0.2]
    L+=[f"1. **Improvement ratings do not track bot difficulty, and sit high relative to mates.** Every tier from native-2 to fairy-d8 solves {min(impSolved):.0%}–{max(impSolved):.0%} of improvement puzzles while their mate R50 spans {min(mateR):.0f}–{max(mateR):.0f}; inside the improvement family the rating's AUC is only {min(gm[n]['improvement']['auc'] for n in gm):.2f}–{max(gm[n]['improvement']['auc'] for n in gm):.2f} and the per-family curve is too flat to locate for most tiers (R50 ≈ 2000+). In the coach loop the bots solve improvement puzzles {min(bi):.2f}–{max(bi):.2f} clean but mates only {min(bm):.2f}–{max(bm):.2f}. Bots are material searchers, and \"win material in two\" is exactly what material search does well, so this may overstate the problem for people; but on the evidence available the improvement family is rated several hundred points harder than its mate equivalents, and the coach's single ability (plus ±400 tag offsets) does not close the gap.",
        f"2. **Clean success sits below the target band.** Fixed-strength learners settle with clean (first-try) success {fx['1200']['lateClean']:.2f} (T=1200) and {fx['1600']['lateClean']:.2f} (T=1600), while the coach aims at ≈{fx['1200']['lateTarget']:.2f} and, at selection time, expects {fx['1200']['latePredicted']:.2f}/{fx['1600']['latePredicted']:.2f} for the puzzles it serves. Cause: `candidates` ranks against `challengeLevel` = (1−w)·progression(score) + w·ability, and the score term holds the level {fx['1200']['lateLevel']-fx['1200']['lateAbility']:.0f}/{fx['1600']['lateLevel']-fx['1600']['lateAbility']:.0f} points above the ability estimate, which is itself accurate ({fx['1200']['lateAbility']:.0f}/{fx['1600']['lateAbility']:.0f}). The served rating therefore lands slightly *above* true strength ({fx['1200']['lateOffset']:+.0f}/{fx['1600']['lateOffset']:+.0f}) instead of ~170 below it. Penalties hold the score in equilibrium, so it does not run away, but the experienced success is about 45–50%, not the 0.52–0.78 band. Deals inherit the offset (deal clean {fs['dealClean']:.2f} vs expected {fs['dealMeanPredicted']:.2f}). Bot learners agree on mates, where ratings track bot strength (clean {min(bm):.2f}–{max(bm):.2f}); their overall {min(b['lateClean'] for n,b in bots.items() if n!='native-1' and b['lateAtCeiling']<0.2):.2f}–{max(b['lateClean'] for n,b in bots.items() if n!='native-1' and b['lateAtCeiling']<0.2):.2f} (below-ceiling tiers) is inside the band only because improvement puzzles are easy for them (item 1). This is a consequence of the documented design (score as progression pressure), so whether to change it is a product decision.",
        f"3. **Mirrored repeats bypass the seen penalty and are paid in full.** `candidates` penalises `recent.contains(base.id+\"-v\")` only for the randomly drawn reflection `v`, and `begin` sets `reattempt` from the exact variant ID. A previously served source therefore returns as another reflection with no penalty once it leaves the last 12 attempts, and earns full (not half) points. In the first 500 picks: {pct(f15['sourceRepeatRate'])} of a 1500-strength learner's puzzles and {pct(ff['sourceRepeatRate'])} of a perfect player's were previously served sources ({f15['mirroredRepeatsFullReward']} and {ff['mirroredRepeatsFullReward']} mirrored repeats at full reward). Improvement strata (32 sources on 21 of 25 shapes) are hit hardest ({pct(f15['improvementSourceRepeatRate'])}).",
        f"4. **The catalogue ceiling caps progression.** Perfect players reach the ceiling within ~25 puzzles; afterwards the level keeps rising ({fc['blockLevel'][-1]:.0f}) but selection cannot, and the served rating drifts down ({fc['blockRating'][1]:.0f} → {fc['blockRating'][-1]:.0f}) as the top items are used up. Deal puzzles are no harder than ordinary ones at the ceiling (median difference 0 for the fast-correct and 2000-strength states). Improvement maxima are 1580–2014 per shape.",
        f"5. **Deal difficulty depends on call order outside the coach.** `PreparedChallengeGate.revalidate` is target-agnostic (all {deal['gate']['tests']} ordinary-prepared puzzles passed for a deal turn), and a `dealPending` scheduled before a Premium purchase survives into the next session (`noteDelivered` ignores a repeat call for the same session). GameModel is not wired to `noteDelivered` yet; when it is, it must set `dealPending` before preparation starts (or the gate must compare against the deal target) and clear `dealPending` on purchase.",
        f"6. **Deal puzzles cost points on average.** For a 1400-strength free learner a deal changed the score by {fs['dealMeanScoreDelta']:+,.0f} on average versus {fs['ordinaryMeanScoreDelta']:+,.0f} for ordinary puzzles (the three-heart failure charge is 2.5× a larger value). That may be intended, but players are penalised for a puzzle chosen to be failed ~60% of the time.",
        f"7. **Struggling players carry a large score.** After a strong start the score-driven level stays above ability while the banked score is high; each failure at ~1900 costs ≈2.5·1900^1.5 ≈ 207K points, so easing works mainly by draining the score (block means {max(sg['blockScore']):,.0f} → {sg['blockScore'][-1]:,.0f}). It eased within about one block here, but the mechanism is punitive rather than adaptive."]
    L+=['','## Limitations','',
        '- Ratings are a provisional model scale; bot tiers measure search budgets, not people. `native-1/2/4` share the probes that produced the rating features, so their agreement with the ratings is partly by construction; Fairy-Stockfish tiers and `native-3/5/6` are the less circular evidence.',
        '- Bots are deterministic: in the bot-learner loop the first miss stands for three hearts, and hints/undo are never used. Synthetic learners use independent tries with one logistic scale (174) and no hints, undo or time variation beyond fixed paces.',
        '- The arena uses the exact defender (strength 1). In the app the defender is forgiving at low frozen strengths, so in-app success is higher than certified-mode R50 implies; the bot-learner loop includes that effect.',
        '- Production delivers native compositions (re-measured, −175/+250 of the parent) and prepared handoffs; this harness serves bank variants only.',
        '- The deal schedule is tested at the coach API (`noteDelivered`); GameModel does not call it yet, so app-level ordering (preparation, purchase, relaunch, undo of a failed session) is untested.',
        '- Harness history (2026-12-02): thresholds were fixed before the main run, after a 128-puzzle arena pilot that set the saturation cut-offs and the Fairy depth ladder. Three harness checks were corrected after the first full run because they measured the wrong quantity: the target-rating clamp (2830 when the level is 3000), fast-correct rise (the first 25-puzzle block already contains the climb) and exact repeats (now excluding intentional reviews). One ill-posed check (mean late target ≥ 0.70 for the struggling learner) was replaced by the reported relief share. The per-family-group fits and the mate/improvement split of bot-learner success were added after that run as descriptive tables (not asserted).',
        '','## Existing harnesses (run on 2026-12-02 before this verification; static record, not re-run by this script)','',
        '- `python3 scripts/run_difficulty_regressions.py`: 5,489 checks, 0 failures (65 s); refreshed `reports/DIFFICULTY-PROGRESSION.md`.',
        '- `chess-lab/.venv/bin/python scripts/run_focused_regressions.py`: passed (selection 301,562 checks; candidate proofs 15,031; engine 273,072 incl. 10,512 independent rule checks and 128 independent proofs).',
        '- `chess-lab/.venv/bin/python scripts/run_play_on_regressions.py`: Swift parts passed (failure retirement 254, focused puzzles, prepared gate 106,000, shuffle 90,251, skill tracking 110 checks); it then stopped at `test_ad_allowance.swift`, which no longer compiles against the `PuzzleAllowance.swift` rewrite in progress (not part of this task). The remaining Python parts were run directly with the same prover: `test_play_on_puzzles.py` 6,963 checks and `test_adaptive_defense.py` 11,179 checks, both passed.','']
    REPORT.write_text('\n'.join(L))

if __name__=='__main__':main()
