import json, sys, validate_model as v, cache_model as cm, train_tuner as t
rules=json.load(open(sys.argv[1] if len(sys.argv)>1 else 'tuner_model.json'))['rules']
tr,ph=v.load_trace()
b=cm.System(mode=0).run(tr); a=cm.System(mode=1, decide=t.make_decide(rules)).run(tr)
pb=v.phase_costs(b,ph); pa=v.phase_costs(a,ph)
TB=TE=AB=AE=0
for p in sorted(pb):
    print(f"{p:2d} cyc {pb[p][0]:6d} -> {pa[p][0]:6d} ({(pa[p][0]/pb[p][0]-1)*100:+6.1f}%)  E {pb[p][1]:8.0f} -> {pa[p][1]:8.0f} ({(pa[p][1]/pb[p][1]-1)*100:+6.1f}%)")
    TB+=pb[p][0];TE+=pb[p][1];AB+=pa[p][0];AE+=pa[p][1]
print(f"total cyc {TB} -> {AB} ({(AB/TB-1)*100:+.1f}%)  E {TE:.0f} -> {AE:.0f} ({(AE/TE-1)*100:+.1f}%)  changes {a.tuner.changes}")
