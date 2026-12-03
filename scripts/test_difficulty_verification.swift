import Foundation
import CryptoKit

/// Difficulty-system verification harness (compiled against the real
/// `AdaptivePuzzleCoach`, `PuzzleDefense`, `PreparedChallengeGate` and the
/// shipping catalogue; driven by scripts/run_difficulty_verification.py).
///
/// Modes (each writes <out>/<mode>[-tag].jsonl and summary-<mode>[-tag].json):
///   score    <bank> <out>                 score -> level/target/selected rating, ability held fixed
///   learners <bank> <out>                 synthetic learners: fast-correct, improving, fixed strength,
///                                         struggling; success/failure counterfactual; long-session breadth
///   breadth  <bank> <out>                 uniform shape/family draw and stratum reachability
///   deal     <bank> <out>                 deal-puzzle difficulty, frozen draw and schedule
///   bot      <bank> <out> <tier> <spec> <seed> <attempts> <probe> <fairy> <variants>
///                                         coach-in-the-loop learner whose every answer is a real
///                                         bounded-search bot game against the shipping adaptive defender
///
/// Synthetic learners succeed on each try with P = 1/(1+exp((rating-T)/174))
/// (Elo-like logistic, T = the learner's true strength); a miss costs a heart,
/// three misses fail the puzzle exactly as GameModel records it (three
/// mistakes, +1.75 extra penalty, finish(skipped:true)). Bot learners are not
/// logistic: their outcomes are actual games. Ratings are the challenge-v2
/// catalogue scale (provisional, not human Elo); bot tiers are search budgets.
@main struct DifficultyVerification {
    static var checks=0,failures:[String]=[],warnings:[String]=[]
    static func check(_ ok:Bool,_ message:@autoclosure()->String) {
        checks+=1
        if !ok {let m=message();failures.append(m);FileHandle.standardError.write(("FAIL: "+m+"\n").data(using:.utf8)!)}
    }
    static func warn(_ message:String) {warnings.append(message);FileHandle.standardError.write(("WARN: "+message+"\n").data(using:.utf8)!)}
    static func stratum(_ p:TrainingPuzzle)->String {"\(p.columns)x\(p.rows):\(p.mate>0 ? "mate":"improvement")"}
    static func mean(_ v:[Double])->Double {v.isEmpty ? .nan:v.reduce(0,+)/Double(v.count)}
    static func median(_ v:[Double])->Double {
        guard !v.isEmpty else{return .nan};let s=v.sorted();return s.count%2==1 ? s[s.count/2]:(s[s.count/2-1]+s[s.count/2])/2
    }
    static func quantile(_ v:[Double],_ q:Double)->Double {
        guard !v.isEmpty else{return .nan};let s=v.sorted();let x=q*Double(s.count-1);let i=Int(x.rounded(.down));return i+1<s.count ? s[i]+(s[i+1]-s[i])*(x-Double(i)):s[i]
    }
    static func ranks(_ v:[Double])->[Double] {
        let order=v.indices.sorted{v[$0]<v[$1]};var r=[Double](repeating:0,count:v.count);var i=0
        while i<order.count {var j=i;while j+1<order.count && v[order[j+1]]==v[order[i]] {j+=1}
            let avg=Double(i+j)/2+1;for k in i...j {r[order[k]]=avg};i=j+1}
        return r
    }
    static func spearman(_ x:[Double],_ y:[Double])->Double {
        guard x.count==y.count,x.count>2 else{return .nan}
        let rx=ranks(x),ry=ranks(y),mx=mean(rx),my=mean(ry)
        var sxy=0.0,sxx=0.0,syy=0.0
        for i in x.indices {sxy+=(rx[i]-mx)*(ry[i]-my);sxx+=(rx[i]-mx)*(rx[i]-mx);syy+=(ry[i]-my)*(ry[i]-my)}
        return sxx>0 && syy>0 ? sxy/sqrt(sxx*syy):.nan
    }
    static func sigmoid(_ x:Double)->Double {1/(1+exp(-x))}
    static func finite(_ v:Double)->Any {v.isFinite ? v:NSNull()}

    struct SplitMix {
        var state:UInt64
        mutating func next()->UInt64 {state &+= 0x9e3779b97f4a7c15;var z=state;z=(z^(z>>30)) &* 0xbf58476d1ce4e5b9;z=(z^(z>>27)) &* 0x94d049bb133111eb;return z^(z>>31)}
        mutating func uniform()->Double {Double(next()>>11)/9007199254740992.0}
    }

    // MARK: catalogue context
    static var bank:[TrainingPuzzle]=[]
    static var strata:[String:[TrainingPuzzle]]=[:]
    static var ceiling:[String:Double]=[:],floor:[String:Double]=[:]
    static var out=URL(fileURLWithPath:".")

    struct Step:Encodable {
        var learner:String,seed:Int,attempt:Int
        var trueStrength:Double?
        var score:Double,level:Double,ability:Double,evidence:Int,skillWeight:Double,target:Double,targetRating:Double
        var stratum:String,family:String,mateDepth:Int,rating:Double,stratumMax:Double,stratumMin:Double
        var id:String,source:String,tags:[String]
        var review:Bool,deal:Bool,retiredServed:Bool,reattempt:Bool,sourceRepeat:Bool,mirroredRepeat:Bool,recencyViolation:Bool,drawMismatch:Bool
        var predicted:Double,opponent:Double,defense:Double
        var solved:Bool,clean:Bool,mistakes:Int,scoreDelta:Double
        var decisions:Int?,defenseStyles:[String]?
    }
    struct Result {var tries:Int?;var elapsed:Double;var decisions:Int?=nil;var styles:[String]?=nil}

    /// One learner session through the real coach: candidates -> begin -> (deal
    /// schedule) -> answer -> finish, exactly the shipping order of operations.
    static func simulate(_ name:String,seed:Int,attempts:Int,deals:Bool=false,strength:((Int)->Double?)?=nil,
                         start:AdaptivePuzzleCoach?=nil,startAttempt:Int=0,
                         answer:(Int,TrainingPuzzle,PuzzleSession,inout SplitMix)->Result,
                         snapshot:((Int,AdaptivePuzzleCoach)->Void)?=nil)->([Step],AdaptivePuzzleCoach) {
        var coach=start ?? {var c=AdaptivePuzzleCoach();c.sequence=UInt64(seed)&*0x2545F4914F6CDD1D;return c}()
        var rng=SplitMix(state:UInt64(seed)&+0xD1B54A32D192ED03)
        var steps:[Step]=[],presentedSources=Set<String>(),presentedIDs=Set<String>()
        for record in coach.attempts {presentedSources.insert(record.source ?? "");presentedIDs.insert(record.puzzle)}
        for attempt in startAttempt..<(startAttempt+attempts) {
            snapshot?(attempt,coach)
            let picks=coach.candidates(bank)
            guard let p=picks.first else{check(false,"\(name) seed \(seed): empty candidates at attempt \(attempt)");break}
            let level=coach.challengeLevel(.tactics),targetRating=coach.targetRating(for:.tactics),target=coach.target
            let review=coach.reviews.contains{$0.puzzle.id==p.id},deal=coach.dealPending==true
            let recency = !p.repeatKeys.isDisjoint(with:coach.recencyPuzzleKeys)
            let mismatch = !(coach.focusedSelection?.matches(p) ?? false)
            let retired=coach.retired(p),predicted=coach.probability(p,level:level)
            let totalBefore=coach.scoring?.total ?? 0
            let sourceRepeat=presentedSources.contains(p.source),mirrored=sourceRepeat && !presentedIDs.contains(p.id)
            coach.begin(p)
            coach.session?.id="\(name)-\(seed)-\(attempt)"
            if deals {coach.noteDelivered(free:true,offerAvailable:true)}
            let session=coach.session!
            let result=answer(attempt,p,session,&rng)
            coach.session?.elapsed=result.elapsed
            if let tries=result.tries {coach.session?.mistakes=tries-1;_ = coach.finish(now:0)}
            else {coach.session?.mistakes=3;coach.session?.extraPenalty=1.75;_ = coach.finish(skipped:true,now:0)}
            presentedSources.insert(p.source);presentedIDs.insert(p.id)
            let k=stratum(p)
            steps.append(Step(learner:name,seed:seed,attempt:attempt,trueStrength:strength?(attempt),score:totalBefore,level:level,ability:coach.attempts.isEmpty ? coach.ability.mean:coach.ability.mean,
                              evidence:coach.ability.evidence,skillWeight:coach.skillWeight,target:target,targetRating:targetRating,stratum:k,family:p.mate>0 ? "mate":"improvement",mateDepth:p.mate,rating:p.rating,
                              stratumMax:ceiling[k] ?? .nan,stratumMin:floor[k] ?? .nan,id:p.id,source:p.source,tags:p.tags,review:review,deal:deal,retiredServed:retired,reattempt:session.reattempt==true,
                              sourceRepeat:sourceRepeat,mirroredRepeat:mirrored,recencyViolation:recency,drawMismatch:mismatch,predicted:predicted,opponent:session.opponentElo ?? .nan,defense:session.defenseStrength,
                              solved:result.tries != nil,clean:result.tries==1,mistakes:result.tries.map{$0-1} ?? 3,scoreDelta:(coach.scoring?.total ?? 0)-totalBefore,decisions:result.decisions,defenseStyles:result.styles))
        }
        return (steps,coach)
    }
    /// Independent tries at P(T, rating); normal pace (not the fast-clean 0.52 path).
    static func logistic(_ strength:@escaping (Int)->Double,scale:Double=174)->(Int,TrainingPuzzle,PuzzleSession,inout SplitMix)->Result {
        return {attempt,p,_,rng in
            let probability=sigmoid((strength(attempt)-p.rating)/scale)
            for tries in 1...3 where rng.uniform()<probability {return Result(tries:tries,elapsed:p.seconds*Double(tries))}
            return Result(tries:nil,elapsed:p.seconds*3)
        }
    }
    static func fastCorrect(_:Int,_:TrainingPuzzle,_:PuzzleSession,_:inout SplitMix)->Result {Result(tries:1,elapsed:4)}

    static func write<T:Encodable>(_ rows:[T],_ name:String) throws {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys];encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity:"inf",negativeInfinity:"-inf",nan:"nan")
        var text="";for r in rows {text+=String(decoding:try encoder.encode(r),as:UTF8.self)+"\n"}
        try text.write(to:out.appendingPathComponent(name),atomically:true,encoding:.utf8)
    }
    static func writeSummary(_ name:String,_ summary:[String:Any]) throws {
        var s=summary;s["checks"]=checks;s["failures"]=failures;s["warnings"]=warnings
        // JSONSerialization raises on NaN/inf: write them as null.
        func sanitize(_ v:Any)->Any {
            if let d=v as? Double {return d.isFinite ? d:NSNull()}
            if let a=v as? [Any] {return a.map(sanitize)}
            if let m=v as? [String:Any] {return m.mapValues(sanitize)}
            return v
        }
        try JSONSerialization.data(withJSONObject:sanitize(s),options:[.prettyPrinted,.sortedKeys]).write(to:out.appendingPathComponent("summary-\(name).json"))
        print("\(name): checks=\(checks) failures=\(failures.count) warnings=\(warnings.count)")
    }
    /// Non-overlapping block means (rolling evidence that survives the uniform shape draw's noise).
    static func blocks(_ steps:[Step],size:Int=25,_ value:(Step)->Double)->[Double] {
        stride(from:0,to:steps.count-size+1,by:size).map{i in mean(steps[i..<(i+size)].map(value))}
    }

    static func main() throws {
        let args=CommandLine.arguments
        guard args.count>=4 else{print("usage: verification <mode> <puzzles.json> <out> ...");exit(2)}
        bank=try JSONDecoder().decode([TrainingPuzzle].self,from:Data(contentsOf:URL(fileURLWithPath:args[2]))).filter{$0.kind == .tactics}
        out=URL(fileURLWithPath:args[3],isDirectory:true)
        try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
        for p in bank {strata[stratum(p),default:[]].append(p)}
        for (k,v) in strata {ceiling[k]=v.map(\.rating).max()!;floor[k]=v.map(\.rating).min()!}
        check(strata.count==50,"catalogue must cover all 50 shape/family strata (\(strata.count))")
        switch args[1] {
        case "score":try scoreSweep()
        case "learners":try learners()
        case "breadth":try breadth()
        case "deal":try dealChecks()
        case "bot":try botLearner(Array(args.dropFirst(4)))
        default:print("unknown mode \(args[1])");exit(2)
        }
        if !failures.isEmpty {exit(1)}
    }

    // MARK: 4. Score -> difficulty with ability held fixed
    static func scoreSweep() throws {
        var scores:[Double]=[0];for i in 0...24 {scores.append(1000*pow(10,Double(i)/4))}   // 0, 1e3 … 1e9 points
        let abilities=[600.0,1100,1600,2100,2600],evidences=[0,40]
        var rows:[[String:Any]]=[],table:[[String:Any]]=[]
        let ceilingMean=mean(strata.keys.sorted().map{ceiling[$0]!})
        for ability in abilities {for evidence in evidences {
            var levels:[Double]=[],targets:[Double]=[],means:[Double]=[],perStratum:[String:[Double]]=[:]
            for score in scores {
                var ratings:[Double]=[],level=0.0,targetRating=0.0
                for x in 4...8 {for y in 4...8 {for mate in [false,true] {
                    var c=AdaptivePuzzleCoach();c.sequence=7
                    c.ability.mean=ability;c.ability.evidence=evidence;c.scoring=ChallengeScore(total:score,best:score)
                    c.focusedSelection=FocusedPuzzleSelection(columns:x,rows:y,mate:mate)
                    let picks=c.candidates(bank)
                    check(!picks.isEmpty && c.focusedSelection!.matches(picks[0]),"score sweep \(x)x\(y) mate=\(mate) must return a pick inside the frozen draw")
                    guard let p=picks.first else{continue}
                    level=c.challengeLevel(.tactics);targetRating=c.targetRating(for:.tactics)
                    ratings.append(p.rating);perStratum[stratum(p),default:[]].append(p.rating)
                }}}
                levels.append(level);targets.append(targetRating);means.append(mean(ratings))
                rows.append(["ability":ability,"evidence":evidence,"score":score,"level":level,"targetRating":targetRating,"meanPick":mean(ratings),"minPick":ratings.min()!,"maxPick":ratings.max()!])
            }
            let tag="ability \(Int(ability)) evidence \(evidence)"
            for i in 1..<scores.count {
                if levels[i-1]<3000 {check(levels[i]>levels[i-1],"\(tag): level must strictly increase with score (\(scores[i-1]) -> \(scores[i]): \(levels[i-1]) -> \(levels[i]))")}
                else {check(levels[i]==3000,"\(tag): level stays clamped at 3000")}
                // targetRating = level - 240*logit(target) tops out at 2830 when the level is clamped at 3000.
                if levels[i-1]<3000 {check(targets[i]>targets[i-1],"score: \(tag): target rating must strictly increase with score while the level is below 3000")}
                check(means[i]>=means[i-1]-10,"\(tag): mean selected rating must not fall as score rises (\(scores[i-1]) \(means[i-1]) -> \(scores[i]) \(means[i]))")
            }
            var violations=0
            for (k,r) in perStratum {for i in 1..<r.count where r[i-1]<ceiling[k]!-150 && r[i]<r[i-1]-25 {violations+=1}}
            check(violations==0,"\(tag): \(violations) per-stratum drops >25 while below the ceiling")
            check(means.last!>=ceilingMean-100,"\(tag): top score must reach the catalogue ceiling (mean pick \(means.last!) vs mean stratum ceiling \(ceilingMean))")
            // Points needed for the level to rise 100 above its score-0 value (ability fixed).
            let rise=scores.indices.first{levels[$0]>=levels[0]+100}.map{scores[$0]}
            let sat=scores.indices.first{means[$0]>=ceilingMean-50}.map{scores[$0]}
            table.append(["ability":ability,"evidence":evidence,"skillWeight":0.25+0.35*Double(evidence)/Double(evidence+20),"levels":levels,"targets":targets,"means":means,
                          "scoreForLevelPlus100":rise.map{$0 as Any} ?? NSNull(),"scoreForCeiling":sat.map{$0 as Any} ?? NSNull(),"stratumDropsBelowCeiling":violations])
        }}
        // Ability itself (score fixed) also raises difficulty; score is not the only lever.
        var abilityRows:[[String:Any]]=[]
        for score in [0.0,1_000_000] {
            var prev = -1.0
            for ability in stride(from:400.0,through:3000,by:200) {
                var c=AdaptivePuzzleCoach();c.ability.mean=ability;c.ability.evidence=40;c.scoring=ChallengeScore(total:score,best:score)
                let level=c.challengeLevel(.tactics);check(level>prev,"level must increase with ability at score \(score)");prev=level
                abilityRows.append(["score":score,"ability":ability,"level":level])
            }
        }
        try writeSummary("score",["scores":scores,"rows":rows,"table":table,"abilityRows":abilityRows,"meanStratumCeiling":ceilingMean])
    }

    // MARK: 3 (+2). Synthetic learners
    static func learners() throws {
        var all:[Step]=[],summary:[String:Any]=[:],snapshots:[(String,AdaptivePuzzleCoach)]=[]
        // a. Always correct, fast and clean (the 0.52 target path).
        var fast:[[Step]]=[]
        for seed in 0..<3 {let (s,_)=simulate("fast-correct",seed:seed,attempts:400,answer:fastCorrect);fast.append(s);all+=s}
        // b. True strength rises linearly 700 -> 2400 over 800 puzzles.
        var improving:[[Step]]=[]
        let rising:(Int)->Double={700+1700*Double($0)/799}
        for seed in 0..<3 {
            let (s,_)=simulate("improving",seed:seed,attempts:800,strength:rising,answer:logistic(rising),snapshot:{a,c in if seed==0,a%8==0 {snapshots.append(("improving",c))}})
            improving.append(s);all+=s
        }
        // c. Fixed true strength.
        var fixed:[Double:[[Step]]]=[:]
        for t in [800.0,1200,1600,2000] {for seed in 0..<3 {
            let (s,_)=simulate("fixed-\(Int(t))",seed:seed,attempts:600,strength:{_ in t},answer:logistic({_ in t}),snapshot:{a,c in if seed==0,a%12==0 {snapshots.append(("fixed-\(Int(t))",c))}})
            fixed[t,default:[]].append(s);all+=s
        }}
        // d. Struggling: 80 correct answers at a normal pace, then true strength 800.
        var struggle:[[Step]]=[]
        for seed in 0..<3 {
            let (a,coach)=simulate("struggling",seed:seed,attempts:80,answer:{_,p,_,_ in Result(tries:1,elapsed:p.seconds)})
            let (b,_)=simulate("struggling",seed:seed,attempts:320,strength:{_ in 800},start:coach,startAttempt:80,answer:logistic({_ in 800}))
            struggle.append(a+b);all+=a+b
        }
        try write(all,"learners.jsonl")

        func describe(_ runs:[[Step]])->[String:Any] {
            let n=runs[0].count
            let blockRating=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map(\.rating)})}
            let blockLevel=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map(\.level)})}
            let blockGap=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map{$0.rating-$0.stratumMax}})}
            let blockClean=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map{$0.clean ? 1.0:0.0}})}
            let blockTrue=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).compactMap(\.trueStrength)})}
            let blockAbility=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map(\.ability)})}
            let blockScore=(0..<(n/25)).map{b in mean(runs.flatMap{Array($0[(b*25)..<(b*25+25)]).map(\.score)})}
            return ["attempts":n,"seeds":runs.count,"blockRating":blockRating.map(finite),"blockLevel":blockLevel.map(finite),"blockGapToCeiling":blockGap.map(finite),"blockClean":blockClean.map(finite),
                    "blockTrueStrength":blockTrue.map(finite),"blockAbility":blockAbility.map(finite),"blockScore":blockScore.map(finite),
                    "finalAbility":runs.map{$0.last!.ability},"finalScore":runs.map{$0.last!.score+$0.last!.scoreDelta},
                    "solvedRate":mean(runs.flatMap{$0.map{$0.solved ? 1.0:0.0}}),"cleanRate":mean(runs.flatMap{$0.map{$0.clean ? 1.0:0.0}}),
                    "recencyViolations":runs.flatMap{$0}.filter(\.recencyViolation).count,"drawMismatches":runs.flatMap{$0}.filter(\.drawMismatch).count]
        }
        // Invariants on every pick of every learner.
        check(all.filter(\.recencyViolation).isEmpty,"breadth: no pick may repeat one of the last three presentations (\(all.filter(\.recencyViolation).count) violations)")
        check(all.filter(\.drawMismatch).isEmpty,"breadth: every pick must match the frozen shape/family draw (\(all.filter(\.drawMismatch).count) mismatches)")

        // a. fast-correct: rises until the catalogue ceiling, then plateaus there.
        let f=describe(fast);summary["fastCorrect"]=f
        let fr=f["blockRating"] as! [Double],fg=f["blockGapToCeiling"] as! [Double]
        let plateau=fg.firstIndex{$0>=(-100)} ?? fg.count
        check(plateau<fg.count,"progression: fast-correct learners must reach the catalogue ceiling (block gaps \(fg.map{Int($0)}))")
        // Fast clean solves pass 300K points within ~8 puzzles, so compare the first five picks with picks 25-99.
        let firstFive=mean(fast.flatMap{$0.prefix(5).map(\.rating)}),settled=mean(fast.flatMap{$0[25..<100].map(\.rating)})
        summary["fastFirstFive"]=firstFive;summary["fastSettled"]=settled
        summary["fastFirstTen"]=fast.map{$0.prefix(10).map(\.rating)}
        check(settled-firstFive>=600,"progression: fast-correct served rating must rise at least 600 from the first five picks (\(Int(firstFive))) to picks 25-99 (\(Int(settled)))")
        for i in 1...max(1,min(plateau,fr.count-1)) {check(fr[i]>=fr[i-1]-50,"progression: fast-correct: block \(i) mean \(Int(fr[i])) fell more than 50 below block \(i-1) \(Int(fr[i-1])) before the ceiling")}
        let fastTail=fast.flatMap{$0.suffix(200)}
        check(mean(fastTail.map{$0.rating-$0.stratumMax})>=(-120),"progression: fast-correct: last 200 picks must stay within 120 of their stratum ceiling on average (\(mean(fastTail.map{$0.rating-$0.stratumMax})))")
        summary["fastCorrectPlateauBlock"]=plateau

        // b. improving: served difficulty tracks the rising true strength.
        let im=describe(improving);summary["improving"]=im
        let ir=im["blockRating"] as! [Double],it=im["blockTrueStrength"] as! [Double]
        let rho=spearman(it,ir);summary["improvingSpearman"]=rho
        check(rho>=0.9,"progression: improving learner: block served rating must track true strength (Spearman \(rho))")
        check(ir.last!-ir[0]>=700,"progression: improving learner: served rating must rise at least 700 (\(Int(ir[0])) -> \(Int(ir.last!)))")
        let midOffsets=zip(it,ir).filter{$0.0>=900 && $0.0<=1700}.map{$0.1-$0.0}
        summary["improvingMidOffsets"]=midOffsets
        check(midOffsets.allSatisfy{abs($0)<=350},"progression: improving learner: served rating within ±350 of true strength while 900≤T≤1700 (offsets \(midOffsets.map{Int($0)}))")

        // c. fixed strength: converges to a stable band near its strength.
        var fixedSummary:[String:Any]=[:],plateaus:[Double]=[]
        for t in fixed.keys.sorted() {
            let runs=fixed[t]!;var d=describe(runs)
            let late=runs.flatMap{$0.suffix(200)},middle=runs.flatMap{Array($0[200..<400])}
            let lateRating=mean(late.map(\.rating)),midRating=mean(middle.map(\.rating))
            let lateClean=mean(late.map{$0.clean ? 1.0:0.0}),lateSolved=mean(late.map{$0.solved ? 1.0:0.0})
            let lateTarget=mean(late.map(\.target)),latePredicted=mean(late.map(\.predicted))
            let atCeiling=mean(late.map{$0.rating>=$0.stratumMax-50 ? 1.0:0.0}),atFloor=mean(late.map{$0.rating<=$0.stratumMin+50 ? 1.0:0.0})
            d["lateRating"]=lateRating;d["middleRating"]=midRating;d["lateClean"]=lateClean;d["lateSolved"]=lateSolved;d["lateTarget"]=lateTarget;d["latePredicted"]=latePredicted
            d["lateAtCeiling"]=atCeiling;d["lateAtFloor"]=atFloor;d["lateAbility"]=mean(late.map(\.ability));d["lateLevel"]=mean(late.map(\.level));d["lateOffset"]=lateRating-t
            fixedSummary["\(Int(t))"]=d;plateaus.append(lateRating)
            check(abs(lateRating-midRating)<=100,"progression: fixed \(Int(t)): plateau must be stable (attempts 200-399 mean \(Int(midRating)) vs 400-599 mean \(Int(lateRating)))")
            if t==1200 || t==1600 {
                check(lateRating>=t-400 && lateRating<=t+150,"progression: fixed \(Int(t)): late served rating \(Int(lateRating)) must lie in [T-400, T+150]")
                // The coach's own success targets span 0.52 (fast clean) … 0.78 (struggle relief).
                check(lateClean>=0.52 && lateClean<=0.78,"progression: fixed \(Int(t)): late clean (first-try) success \(String(format:"%.3f",lateClean)) must lie in the coach's target band 0.52…0.78 (mean target \(String(format:"%.3f",lateTarget)), coach-predicted \(String(format:"%.3f",latePredicted)))")
            }
        }
        for i in 1..<plateaus.count {check(plateaus[i]>plateaus[i-1]+100,"progression: fixed learners: plateau must rise with true strength (\(plateaus.map{Int($0)}))")}
        summary["fixed"]=fixedSummary

        // d. struggling: difficulty eases after the switch to weak play.
        let st=describe(struggle);summary["struggling"]=st
        let sr=st["blockRating"] as! [Double]
        let peak=sr[2],end=sr.suffix(4).reduce(0,+)/4
        let lateStruggle=struggle.flatMap{$0.suffix(100)}
        summary["strugglePeak"]=peak;summary["struggleEnd"]=end;summary["struggleLateClean"]=mean(lateStruggle.map{$0.clean ? 1.0:0.0})
        summary["struggleLateTarget"]=mean(lateStruggle.map(\.target));summary["struggleLateScore"]=mean(lateStruggle.map(\.score))
        let halfway=sr.indices.dropFirst(3).first{sr[$0]<=peak-(peak-end)/2}
        summary["struggleBlocksToHalfDrop"]=halfway.map{$0-3} as Any
        summary["struggleLateReliefShare"]=mean(lateStruggle.map{$0.target>=0.78 ? 1.0:0.0})
        check(end<=peak-200,"progression: struggling learner: served rating must ease at least 200 after the switch (peak \(Int(peak)), end \(Int(end)))")

        // Counterfactual: identical states, success vs failure, same draw.
        var diffs:[Double]=[],equal=0,lower=0,rows:[[String:Any]]=[]
        for (name,state) in snapshots {
            var c=state
            let picks=c.candidates(bank);guard let p=picks.first else{continue}
            c.begin(p);c.session?.id="cf-\(name)-\(c.total)";c.session?.elapsed=p.seconds
            var win=c,loss=c
            _ = win.finish(now:0)
            loss.session?.mistakes=3;loss.session?.extraPenalty=1.75;_ = loss.finish(skipped:true,now:0)
            let nw=win.candidates(bank).first!,nl=loss.candidates(bank).first!
            check(win.focusedSelection==loss.focusedSelection,"counterfactual forks must share the next draw")
            let d=nw.rating-nl.rating;diffs.append(d);if d==0 {equal+=1};if d<0 {lower+=1}
            rows.append(["learner":name,"total":c.total,"level":c.challengeLevel(.tactics),"afterSuccess":nw.rating,"afterFailure":nl.rating,"levelAfterSuccess":win.challengeLevel(.tactics),"levelAfterFailure":loss.challengeLevel(.tactics)])
        }
        summary["counterfactual"]=["states":diffs.count,"meanDiff":mean(diffs),"medianDiff":median(diffs),"equal":equal,"successLower":lower,"rows":rows]
        check(mean(diffs)>=50,"progression: counterfactual: the next pick after a success must be harder than after a failure on average (\(mean(diffs)))")
        check(Double(lower)<=0.10*Double(diffs.count),"progression: counterfactual: success may give an easier next pick than failure in at most 10% of states (\(lower)/\(diffs.count))")

        // Breadth across a long session (claim 2): fixed 1500 learner, 1,500 puzzles, two seeds; fast-correct 1,000.
        var sessions:[String:Any]=[:]
        var longRuns:[(String,[Step])]=[]
        for seed in 0..<2 {longRuns.append(("fixed-1500 seed \(seed)",simulate("long-1500",seed:seed,attempts:1500,strength:{_ in 1500},answer:logistic({_ in 1500})).0))}
        longRuns.append(("fast-correct seed 0",simulate("long-fast",seed:0,attempts:1000,answer:fastCorrect).0))
        longRuns.append(("struggling seed 0",struggle[0]))
        var longRows:[Step]=[]
        for (name,steps) in longRuns {
            longRows+=steps
            func stats(_ s:ArraySlice<Step>)->[String:Any] {
                let n=Double(s.count)
                var lastSeen:[String:Int]=[:],gaps:[Double]=[]
                for (i,x) in s.enumerated() {if let j=lastSeen[x.source] {gaps.append(Double(i-j))};lastSeen[x.source]=i}
                var tagCounts:[String:Int]=[:];for x in s {for t in x.tags {tagCounts[t,default:0]+=1}}
                let motif=tagCounts.filter{!$0.key.hasPrefix("plan:") && !$0.key.hasPrefix("phase:")}
                let mt=Double(motif.values.reduce(0,+));let entropy=motif.values.reduce(0.0){$0-(Double($1)/mt)*log2(Double($1)/mt)}
                var depth:[String:Int]=[:];for x in s {depth[x.mateDepth==0 ? "improvement":"mate\(min(4,x.mateDepth))",default:0]+=1}
                var perStratumRepeat:[String:Int]=[:];for x in s where x.sourceRepeat {perStratumRepeat[x.stratum,default:0]+=1}
                let worst=perStratumRepeat.sorted{$0.value>$1.value}.prefix(5).map{"\($0.key) \($0.value)"}
                return ["picks":s.count,"uniqueSources":Set(s.map(\.source)).count,"uniqueIDs":Set(s.map(\.id)).count,
                        "sourceRepeatRate":Double(s.filter(\.sourceRepeat).count)/n,"exactRepeatRate":Double(s.filter{$0.reattempt && !$0.review}.count)/n,"reviewRate":Double(s.filter(\.review).count)/n,"unseenSourceShare":Double(Set(s.map(\.source)).count)/n,"mirroredRepeatsFullReward":s.filter{$0.mirroredRepeat && !$0.reattempt}.count,"mirroredRepeatRate":Double(s.filter(\.mirroredRepeat).count)/n,
                        "minSourceGap":gaps.min() ?? NSNull(),"medianSourceGap":gaps.isEmpty ? NSNull():median(gaps),"retiredServed":s.filter(\.retiredServed).count,
                        "strataSeen":Set(s.map(\.stratum)).count,"shapesSeen":Set(s.map{$0.stratum.components(separatedBy:":")[0]}).count,
                        "distinctTags":tagCounts.count,"motifEntropyBits":entropy,"families":depth,"worstRepeatStrata":worst,
                        "improvementSourceRepeatRate":Double(s.filter{$0.family=="improvement" && $0.sourceRepeat}.count)/max(1,Double(s.filter{$0.family=="improvement"}.count)),
                        "mateSourceRepeatRate":Double(s.filter{$0.family=="mate" && $0.sourceRepeat}.count)/max(1,Double(s.filter{$0.family=="mate"}.count)),
                        "meanRating":mean(s.map(\.rating)),"recencyViolations":s.filter(\.recencyViolation).count]
            }
            let first=stats(steps.prefix(500)),full=stats(steps[...])
            sessions[name]=["first500":first,"all":full]
            check((first["strataSeen"] as! Int)==50,"breadth: \(name): all 50 strata must appear within the first 500 picks (\(first["strataSeen"]!))")
            check((full["recencyViolations"] as! Int)==0,"breadth: \(name): last-three exclusion violated")
            check((first["exactRepeatRate"] as! Double)<=0.05,"breadth: \(name): non-review exact-position repeats in the first 500 picks must be at most 5% (\(first["exactRepeatRate"]!))")
            // Breadth as a player experiences it: most puzzles in a 500-puzzle session are new sources (any reflection).
            check((first["unseenSourceShare"] as! Double)>=0.75,"breadth: \(name): at least 75% of the first \(first["picks"]!) picks must be distinct sources counting reflections (\(String(format:"%.3f",first["unseenSourceShare"] as! Double)); improvement repeats \(String(format:"%.2f",first["improvementSourceRepeatRate"] as! Double)), mate repeats \(String(format:"%.2f",first["mateSourceRepeatRate"] as! Double)))")
        }
        try write(longRows,"long-sessions.jsonl")
        summary["sessions"]=sessions
        try writeSummary("learners",summary)
    }

    // MARK: 2. Uniform draw and reachability
    static func breadth() throws {
        var c=AdaptivePuzzleCoach();c.sequence=20261202
        var counts:[String:Int]=[:],shapes:[String:Int]=[:],alternations=0,draws=25_000
        var previous:Bool?=nil
        for _ in 0..<draws {
            c.focusedSelection=nil;c.prepareFocusedSelection();let s=c.focusedSelection!
            counts["\(s.columns)x\(s.rows):\(s.mate ? "mate":"improvement")",default:0]+=1;shapes["\(s.columns)x\(s.rows)",default:0]+=1
            if let previous,previous != s.mate {alternations+=1}
            previous=s.mate;c.previousFocusedMate=s.mate
        }
        let e25=Double(draws)/25,e50=Double(draws)/50
        let chi25=shapes.values.reduce(0.0){$0+pow(Double($1)-e25,2)/e25},chi50=counts.values.reduce(0.0){$0+pow(Double($1)-e50,2)/e50}
        check(shapes.count==25 && counts.count==50,"the draw must reach all 25 shapes and 50 strata (\(shapes.count), \(counts.count))")
        check(chi25<51.18,"shape draw must be uniform (chi-square \(chi25), df 24, 0.1% critical 51.18)")
        check(chi50<85.35,"shape x family draw must be uniform (chi-square \(chi50), df 49, 0.1% critical 85.35)")
        check(alternations==draws-1,"families must alternate on every draw (\(alternations)/\(draws-1))")
        // Every stratum yields candidates inside the draw at low, middle and extreme levels, and when starved.
        var reach:[[String:Any]]=[]
        for x in 4...8 {for y in 4...8 {for mate in [false,true] {
            for (label,score,ability) in [("new",0.0,1100.0),("mid",1_000_000.0,1500.0),("top",1e9,3000.0),("weak",0.0,350.0)] {
                var k=AdaptivePuzzleCoach();k.ability.mean=ability;k.scoring=ChallengeScore(total:score,best:score)
                k.focusedSelection=FocusedPuzzleSelection(columns:x,rows:y,mate:mate)
                let picks=k.candidates(bank)
                check(!picks.isEmpty && picks.allSatisfy{k.focusedSelection!.matches($0)},"\(x)x\(y) mate=\(mate) \(label): candidates must exist inside the draw")
                reach.append(["stratum":"\(x)x\(y):\(mate ? "mate":"improvement")","state":label,"picks":picks.count,"top":picks.first?.rating ?? NSNull()])
            }
            // Starvation: every source of the stratum retired; the guard still serves (retired ranked last).
            var k=AdaptivePuzzleCoach();k.focusedSelection=FocusedPuzzleSelection(columns:x,rows:y,mate:mate)
            k.retiredPuzzleKeys=Set(strata["\(x)x\(y):\(mate ? "mate":"improvement")"]!.flatMap{AdaptivePuzzleCoach.retirementKeys($0)})
            let starved=k.candidates(bank)
            check(!starved.isEmpty && starved.allSatisfy{k.focusedSelection!.matches($0)},"\(x)x\(y) mate=\(mate): a fully retired stratum must still serve inside the draw")
        }}}
        try writeSummary("breadth",["draws":draws,"strataCounts":counts,"shapeCounts":shapes,"chiSquareShapes":chi25,"chiSquareStrata":chi50,"alternations":alternations,"reachability":reach])
    }

    // MARK: 5. Deal puzzles
    static func dealChecks() throws {
        var summary:[String:Any]=[:]
        // (a) Same coach state with and without dealPending.
        var states:[(String,AdaptivePuzzleCoach)]=[]
        for t in [800.0,1200,1600,2000] {for seed in 0..<2 {
            _ = simulate("deal-states-\(Int(t))",seed:seed+10,attempts:240,strength:{_ in t},answer:logistic({_ in t}),snapshot:{a,c in if a%3==0 {states.append(("fixed-\(Int(t))",c))}})
        }}
        _ = simulate("deal-states-fast",seed:10,attempts:240,answer:fastCorrect,snapshot:{a,c in if a%3==0 {states.append(("fast-correct",c))}})
        _ = simulate("deal-states-improving",seed:10,attempts:480,strength:{700+1700*Double($0)/479},answer:logistic({700+1700*Double($0)/479}),snapshot:{a,c in if a%3==0 {states.append(("improving",c))}})
        var rows:[[String:Any]]=[],harder:[Double]=[],headroom:[Double]=[],notHarder=0,easier=0,comparable=0,reviewsBypassed=0
        var gateOrdinaryForDeal=0,gateTests=0,gateDealForOrdinary=0
        for (name,state) in states {
            var ordinary=state,deal=state;ordinary.dealPending=nil;deal.dealPending=true
            let a=ordinary.candidates(bank),b=deal.candidates(bank)
            guard let pa=a.first,let pb=b.first else{check(false,"deal comparison must have candidates");continue}
            check(ordinary.focusedSelection==deal.focusedSelection,"deal and ordinary selection must share the frozen draw")
            check(deal.focusedSelection!.matches(pb),"deal pick must lie inside the frozen shape/family draw")
            let aReview=ordinary.reviews.contains{$0.puzzle.id==pa.id},bReview=deal.reviews.contains{$0.puzzle.id==pb.id}
            check(!bReview,"a deal selection must never insert a review")
            if aReview {reviewsBypassed+=1}
            let levelA=ordinary.challengeLevel(.tactics),levelB=deal.challengeLevel(.tactics)
            check(levelA==levelB,"deal must not change the level")
            let tA=ordinary.targetRating(for:.tactics),tB=deal.targetRating(for:.tactics)
            check(deal.target==AdaptivePuzzleCoach.dealTarget,"deal target must be \(AdaptivePuzzleCoach.dealTarget)")
            check(tB>tA || tA>=3000,"deal target rating \(tB) must exceed the ordinary \(tA)")
            let probA=ordinary.probability(pa,level:levelA),probB=deal.probability(pb,level:levelB)
            var beganA=ordinary,beganB=deal;beganA.begin(pa);beganB.begin(pb)
            check(beganB.session?.deal==true && beganB.dealPending==nil,"begin must mark the deal session and clear dealPending")
            check(beganA.session?.deal==nil,"an ordinary begin must not mark a deal")
            check((beganB.session?.defenseStrength ?? 0)>=(beganA.session?.defenseStrength ?? 1)-1e-9,"a deal's frozen defender must be at least as strong")
            let k=stratum(pa),room=ceiling[k]!-pa.rating
            if !aReview {
                comparable+=1
                let d=pb.rating-pa.rating
                if d < -25 {easier+=1};if d<=0 {notHarder+=1}
                harder.append(d);if room>=200 {headroom.append(d)}
            }
            // PreparedChallengeGate is target-agnostic: an ordinary-prepared puzzle passes for a deal turn.
            if !aReview,!(deal.reviewSlot && deal.reviews.contains{deal.eligibleReview($0)}) {
                gateTests+=1
                if PreparedChallengeGate.revalidate(pa,ability:levelA,age:30,coach:deal,excluded:nil,instruction:nil,parent:pa) != nil {gateOrdinaryForDeal+=1}
                if PreparedChallengeGate.revalidate(pb,ability:levelB,age:30,coach:ordinary,excluded:nil,instruction:nil,parent:pb) != nil {gateDealForOrdinary+=1}
            }
            rows.append(["state":name,"total":state.total,"level":levelA,"ordinaryTarget":ordinary.target,"ordinaryTargetRating":tA,"dealTargetRating":tB,"ordinary":pa.rating,"deal":pb.rating,
                         "stratum":k,"ceiling":ceiling[k]!,"ordinaryReview":aReview,"ordinaryPredicted":probA,"dealPredicted":probB,
                         "ordinaryDefense":beganA.session?.defenseStrength ?? NSNull(),"dealDefense":beganB.session?.defenseStrength ?? NSNull()])
        }
        let nonCeiling=rows.filter{!($0["ordinaryReview"] as! Bool) && ($0["ceiling"] as! Double)-($0["ordinary"] as! Double)>=200}
        summary["sameState"]=["states":rows.count,"comparable":comparable,"meanDiff":mean(harder),"medianDiff":median(harder),"p10Diff":quantile(harder,0.1),"p90Diff":quantile(harder,0.9),
                              "notHarder":notHarder,"easierBy25":easier,"withHeadroom":headroom.count,"medianDiffWithHeadroom":median(headroom),"meanDiffWithHeadroom":mean(headroom),
                              "meanOrdinaryPredicted":mean(nonCeiling.map{$0["ordinaryPredicted"] as! Double}),"meanDealPredicted":mean(nonCeiling.map{$0["dealPredicted"] as! Double}),
                              "reviewsBypassed":reviewsBypassed,"meanOrdinaryDefense":mean(rows.map{$0["ordinaryDefense"] as? Double ?? .nan}),"meanDealDefense":mean(rows.map{$0["dealDefense"] as? Double ?? .nan}),"rows":rows]
        check(Double(easier)<=0.05*Double(comparable),"deal picks may be >25 easier than the ordinary pick in at most 5% of states (\(easier)/\(comparable))")
        check(median(headroom)>=100,"with ≥200 headroom below the stratum ceiling the median deal pick must be ≥100 harder (\(median(headroom)))")
        check(mean(nonCeiling.map{$0["dealPredicted"] as! Double})<=mean(nonCeiling.map{$0["ordinaryPredicted"] as! Double})-0.15,"deal picks must have a predicted success at least 0.15 lower")
        summary["gate"]=["tests":gateTests,"ordinaryPreparedAcceptedForDeal":gateOrdinaryForDeal,"dealPreparedAcceptedForOrdinary":gateDealForOrdinary]
        if gateOrdinaryForDeal>0 {warn("PreparedChallengeGate accepted \(gateOrdinaryForDeal)/\(gateTests) ordinary-difficulty prepared puzzles for a pending deal turn (and \(gateDealForOrdinary)/\(gateTests) deal-difficulty ones for an ordinary turn): the gate never checks the deal target, so deal difficulty relies on dealPending being set before preparation starts")}

        // (b) Schedule over a long free session: one deal every 10–15 delivered puzzles.
        let (freeRun,freeCoach)=simulate("deal-free",seed:3,attempts:3000,deals:true,strength:{_ in 1400},answer:logistic({_ in 1400}))
        let dealIdx=freeRun.indices.filter{freeRun[$0].deal}
        let gaps=zip(dealIdx.dropFirst(),dealIdx).map{$0-$1}
        var gapHistogram:[String:Int]=[:];for g in gaps {gapHistogram["\(g)",default:0]+=1}
        check(dealIdx.first.map{$0+1>=10 && $0+1<=15} ?? false,"the first deal must be the 10th–15th delivered puzzle (\(dealIdx.first.map{$0+1} ?? -1))")
        check(!gaps.isEmpty && gaps.allSatisfy{$0>=10 && $0<=15},"deals must be 10–15 deliveries apart (\(Set(gaps).sorted()))")
        check((10...15).allSatisfy{gapHistogram["\($0)"] ?? 0>0},"every cycle length 10…15 must occur (\(gapHistogram))")
        check(freeRun.filter(\.deal).allSatisfy{$0.review==false},"deal deliveries never carry a review")
        let ds=freeRun.filter(\.deal),os=freeRun.filter{!$0.deal}
        summary["freeSchedule"]=["deliveries":freeRun.count,"deals":dealIdx.count,"firstDeal":dealIdx.first.map{$0+1} ?? NSNull(),"gapHistogram":gapHistogram,"meanGap":mean(gaps.map(Double.init)),
                                 "dealClean":mean(ds.map{$0.clean ? 1.0:0.0}),"ordinaryClean":mean(os.map{$0.clean ? 1.0:0.0}),"dealSolved":mean(ds.map{$0.solved ? 1.0:0.0}),"ordinarySolved":mean(os.map{$0.solved ? 1.0:0.0}),
                                 "dealMeanRating":mean(ds.map(\.rating)),"ordinaryMeanRating":mean(os.map(\.rating)),"dealMeanScoreDelta":mean(ds.map(\.scoreDelta)),"ordinaryMeanScoreDelta":mean(os.map(\.scoreDelta)),
                                 "dealMeanPredicted":mean(ds.map(\.predicted)),"ordinaryMeanPredicted":mean(os.map(\.predicted)),"dealMeanDefense":mean(ds.map(\.defense)),"ordinaryMeanDefense":mean(os.map(\.defense)),
                                 "finalSchedule":["count":freeCoach.dealSchedule?.count ?? -1,"due":freeCoach.dealSchedule?.due ?? -1]]
        check(mean(ds.map{$0.clean ? 1.0:0.0})<mean(os.map{$0.clean ? 1.0:0.0})-0.10,"a 1400-strength free learner must solve deal puzzles clearly less often than ordinary ones")
        try write(freeRun,"deal-free.jsonl")

        // Premium (free=false): never a deal, the count never advances.
        let (paid,paidCoach)=simulate("deal-premium",seed:4,attempts:400,strength:{_ in 1400},answer:logistic({_ in 1400}),snapshot:nil)
        _ = paid
        var premium=AdaptivePuzzleCoach();premium.sequence=99;var premiumDeals=0
        for i in 0..<400 {
            let p=premium.candidates(bank).first!;if premium.dealPending==true {premiumDeals+=1}
            premium.begin(p);premium.session?.id="premium-\(i)";premium.noteDelivered(free:false,offerAvailable:true);_ = premium.finish(now:0)
        }
        check(premiumDeals==0 && premium.dealPending==nil && (premium.dealSchedule?.count ?? 0)==0,"premium players never get a deal and never advance the cycle (\(premiumDeals), count \(premium.dealSchedule?.count ?? -1))")
        _ = paidCoach
        // Free but the offer unavailable: no deal; once available exactly one deal follows, then a normal cycle.
        var gated=AdaptivePuzzleCoach();gated.sequence=5;var gatedDeals:[Int]=[]
        for i in 0..<70 {
            let p=gated.candidates(bank).first!;if gated.dealPending==true {gatedDeals.append(i)}
            gated.begin(p);gated.session?.id="gated-\(i)";gated.noteDelivered(free:true,offerAvailable:i>=40);_ = gated.finish(now:0)
        }
        check(gatedDeals.first==41,"with the offer unavailable no deal may fire; the first delivery after it becomes available schedules one (deals at \(gatedDeals))")
        check(gatedDeals.count>=2 && gatedDeals[1]-gatedDeals[0]>=10 && gatedDeals[1]-gatedDeals[0]<=15,"after a delayed deal the next cycle is again 10–15 (deals at \(gatedDeals))")
        // Idempotent per session.
        var idem=AdaptivePuzzleCoach();idem.sequence=6;idem.begin(idem.candidates(bank).first!);idem.session?.id="idem"
        idem.noteDelivered(free:true,offerAvailable:true);idem.noteDelivered(free:true,offerAvailable:true);idem.noteDelivered(free:true,offerAvailable:true)
        check(idem.dealSchedule?.count==1,"repeated noteDelivered for one session counts once (\(idem.dealSchedule?.count ?? -1))")
        // Edge: Premium bought while a deal is pending. The schedule only recomputes at the next delivery.
        var edge=AdaptivePuzzleCoach();edge.sequence=8;var guardPending=0
        for i in 0..<20 where edge.dealPending != true {
            edge.begin(edge.candidates(bank).first!);edge.session?.id="edge-\(i)";edge.noteDelivered(free:true,offerAvailable:true);_ = edge.finish(now:0);guardPending=i
        }
        let pendingBefore=edge.dealPending==true
        edge.noteDelivered(free:false,offerAvailable:false)   // same session: ignored
        let pendingAfterPurchase=edge.dealPending==true
        edge.begin(edge.candidates(bank).first!);edge.session?.id="edge-after"
        let premiumGotDeal=edge.session?.deal==true
        summary["edgeCases"]=["pendingBeforePurchase":pendingBefore,"pendingAfterSameSessionPremiumCall":pendingAfterPurchase,"nextSessionMarkedDealAfterPurchase":premiumGotDeal,"deliveriesBeforePending":guardPending+1,
                              "gatedDeals":gatedDeals,"premiumDeals":premiumDeals]
        if pendingBefore && pendingAfterPurchase && premiumGotDeal {warn("dealPending survives a Premium purchase made after it was scheduled: noteDelivered ignores a repeat call for the same session, so the next puzzle is still selected at the 0.40 deal target and marked session.deal=true unless GameModel clears dealPending on purchase")}
        try writeSummary("deal",summary)
    }

    // MARK: 1+3. Coach-in-the-loop bot learner
    final class LineProcess {
        let process=Process(),input=Pipe(),output=Pipe();var buffer=Data()
        init(_ path:String,_ arguments:[String]) throws {
            process.executableURL=URL(fileURLWithPath:path);process.arguments=arguments
            process.standardInput=input;process.standardOutput=output;process.standardError=FileHandle.nullDevice
            try process.run()
        }
        func send(_ line:String) {input.fileHandleForWriting.write((line+"\n").data(using:.utf8)!)}
        func readLine()->String {
            while true {
                if let i=buffer.firstIndex(of:10) {let line=String(decoding:buffer[buffer.startIndex..<i],as:UTF8.self);buffer.removeSubrange(buffer.startIndex...i);return line}
                let chunk=output.fileHandleForReading.availableData
                if chunk.isEmpty {fatalError("bot process exited")}
                buffer.append(chunk)
            }
        }
        func until(_ prefix:String)->[String] {var lines:[String]=[];while true {let l=readLine().trimmingCharacters(in:.whitespaces);lines.append(l);if l.hasPrefix(prefix){return lines}}}
    }
    final class Bot {
        let spec:String;var probe:LineProcess?;var fairy:LineProcess?;var variant:String?
        var depth=0,nodes=0,limit=""
        init(spec:String,probe:String,fairy:String,variants:String) throws {
            self.spec=spec;let parts=spec.components(separatedBy:":")
            if parts[0]=="native" {depth=Int(parts[1])!;nodes=Int(parts[2])!;self.probe=try LineProcess(probe,[])}
            else {
                limit=parts[1];let f=try LineProcess(fairy,["load",variants]);self.fairy=f
                f.send("uci");_ = f.until("uciok")
                for c in ["setoption name Threads value 1","setoption name Hash value 16","setoption name Use NNUE value false"] {f.send(c)}
            }
        }
        static func compact(_ fen:String,_ columns:Int,_ rows:Int)->String {
            if columns==8 && rows==8 {return fen}
            let parts=fen.split(separator:" ");var grid:[[Character]]=[]
            for rank in parts[0].split(separator:"/",omittingEmptySubsequences:false) {var row:[Character]=[];for ch in rank {if let n=ch.wholeNumberValue {row+=Array(repeating:".",count:n)} else {row.append(ch)}};grid.append(row)}
            var ranks:[String]=[]
            for y in stride(from:rows-1,through:0,by:-1) {var s="",empty=0;for ch in grid[7-y].prefix(columns) {if ch=="." {empty+=1} else {if empty>0 {s+=String(empty);empty=0};s.append(ch)}};if empty>0 {s+=String(empty)};ranks.append(s)}
            return ranks.joined(separator:"/")+" \(parts[1]) - - 0 1"
        }
        func move(fen:String,columns:Int,rows:Int,id:String,ply:Int)->String {
            if let probe {
                let q:[String:Any]=["fen":fen,"columns":columns,"rows":rows,"botDepth":depth,"budget":nodes]
                probe.send(String(decoding:try! JSONSerialization.data(withJSONObject:q),as:UTF8.self))
                let r=try! JSONSerialization.jsonObject(with:Data(probe.readLine().utf8)) as! [String:Any]
                let moves=r["moves"] as! [String],scores=r["scores"] as! [Int],best=scores.max()!
                let choices=zip(moves,scores).filter{$0.1==best}.map(\.0)
                // Seeded tie-break as in the Python arenas (first 32 bits of SHA-256(id+ply)).
                let digest=Array(SHA256.hash(data:Data((id+String(ply)).utf8)))
                let index=Int((UInt32(digest[0])<<24)|(UInt32(digest[1])<<16)|(UInt32(digest[2])<<8)|UInt32(digest[3]))%choices.count
                return choices[index]
            }
            let f=fairy!,v=columns==8 && rows==8 ? "chess":"cloud\(columns)x\(rows)"
            if v != variant {f.send("setoption name UCI_Variant value "+v);f.send("setoption name Threads value 1");variant=v}
            f.send("ucinewgame");f.send("setoption name Clear Hash");f.send("isready");_ = f.until("readyok")
            f.send("position fen "+Bot.compact(fen,columns,rows));f.send("go "+limit)
            let lines=f.until("bestmove");return String(lines.last!.split(separator:" ")[1])
        }
    }
    static func call(_ request:[String:Any])->[String:Any] {CCPuzzle(request) as? [String:Any] ?? ["error":"bridge"]}
    /// One shipping play-on attempt: any legal move continues, the adaptive defender
    /// (`defend`, frozen strength, seeded per session+ply, 1M budget; guide fallback)
    /// replies, the horizon decides. A deterministic bot repeats its moves after the
    /// free rewind, so its first miss is a failed puzzle.
    static func botGame(_ p:TrainingPuzzle,bot:Bot,session:PuzzleSession)->Result {
        var history:[String]=[],decisions=0,styles:[String]=[]
        let solver=p.white ? "white":"black"
        while true {
            let s=call(p.request("position",moves:history))
            if s["error"] != nil {check(false,"position failed for \(p.id): \(s)");return Result(tries:nil,elapsed:p.seconds,decisions:decisions,styles:styles)}
            if s["solved"] as? Bool==true {return Result(tries:1,elapsed:p.seconds,decisions:decisions,styles:styles)}
            if !(s["result"] is NSNull) || history.count>=p.plies {return Result(tries:nil,elapsed:p.seconds*3,decisions:decisions,styles:styles)}
            let legal=s["legal"] as! [String],fen=s["fen"] as! String
            if s["turn"] as? String==solver {
                let m=bot.move(fen:fen,columns:p.columns,rows:p.rows,id:p.id,ply:history.count)
                check(legal.contains(m),"bot \(bot.spec) played an illegal move \(m) in \(p.id)");history.append(m);decisions+=1
            } else {
                var r=p.request("defend",moves:history)
                r["strength"]=(session.defenseStrength*1000).rounded()/1000;r["seed"]=PuzzleDefense.seed(session:session.id,ply:history.count);r["budget"]=1_000_000
                let d=call(r)
                if let reply=d["reply"] as? String,legal.contains(reply) {history.append(reply);styles.append(d["style"] as? String ?? "")}
                else {
                    var g=p.request("guide",moves:history);g["budget"]=1_000_000
                    guard let reply=(call(g)["line"] as? [String])?.first else{check(false,"no defense for \(p.id)");return Result(tries:nil,elapsed:p.seconds,decisions:decisions,styles:styles)}
                    history.append(reply);styles.append("guide")
                }
            }
        }
    }
    static func botLearner(_ a:[String]) throws {
        guard a.count>=7 else{print("bot needs <tier> <spec> <seed> <attempts> <probe> <fairy> <variants>");exit(2)}
        let tier=a[0],spec=a[1],seed=Int(a[2])!,attempts=Int(a[3])!
        let bot=try Bot(spec:spec,probe:a[4],fairy:a[5],variants:a[6])
        let started=Date()
        let (steps,coach)=simulate("bot-\(tier)",seed:seed,attempts:attempts,answer:{_,p,session,_ in botGame(p,bot:bot,session:session)})
        try write(steps,"bot-\(tier)-\(seed).jsonl")
        let late=steps.suffix(150),early=steps.prefix(50)
        var styles:[String:Int]=[:];for s in steps {for x in s.defenseStyles ?? [] {styles[x,default:0]+=1}}
        let blockRating=blocks(steps){$0.rating},blockClean=blocks(steps){$0.clean ? 1:0}
        check(steps.filter(\.recencyViolation).isEmpty && steps.filter(\.drawMismatch).isEmpty,"bot learner picks respect recency and the frozen draw")
        try writeSummary("bot-\(tier)-\(seed)",["tier":tier,"spec":spec,"seed":seed,"attempts":steps.count,"seconds":Date().timeIntervalSince(started),
            "earlyRating":mean(early.map(\.rating)),"lateRating":mean(late.map(\.rating)),"lateClean":mean(late.map{$0.clean ? 1.0:0.0}),"overallClean":mean(steps.map{$0.clean ? 1.0:0.0}),
            "lateAbility":mean(late.map(\.ability)),"lateLevel":mean(late.map(\.level)),"lateTarget":mean(late.map(\.target)),"lateDefense":mean(late.map(\.defense)),"latePredicted":mean(late.map(\.predicted)),
            "lateGapToCeiling":mean(late.map{$0.rating-$0.stratumMax}),"lateAtCeiling":mean(late.map{$0.rating>=$0.stratumMax-50 ? 1.0:0.0}),
            "lateMateClean":mean(late.filter{$0.family=="mate"}.map{$0.clean ? 1.0:0.0}),"lateImprovementClean":mean(late.filter{$0.family=="improvement"}.map{$0.clean ? 1.0:0.0}),
            "lateMateRating":mean(late.filter{$0.family=="mate"}.map(\.rating)),"lateImprovementRating":mean(late.filter{$0.family=="improvement"}.map(\.rating)),
            "finalScore":coach.scoring?.total ?? 0,"finalAbility":coach.ability.mean,"defenseStyles":styles,"blockRating":blockRating,"blockClean":blockClean])
    }
}
