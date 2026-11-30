"""Threshold × patience sweep of one score engine over the key sets, and what its false accepts are (cached traces only)."""
import sys, numpy as np, collections
from lab.evaluate import load_index, score_set, events_from_scores
from lab.engines import RUNS
model = sys.argv[1]
def trace(n): return np.load(RUNS/'scores'/model/f'{n}.npy')
def rec(n, thr, p):
    o = score_set(load_index(n), events_from_scores(trace(n), thr, p)); return o.hits / o.clips
for patience in (1,2,3):
  for thr in [float(x) for x in sys.argv[2].split(',')]:
    neg = score_set(load_index('neg-test+ood-clean'), events_from_scores(trace('neg-test+ood-clean'), thr, patience))
    es = len(events_from_scores(trace('stream-speech-es'), thr, patience)); en = len(events_from_scores(trace('stream-speech-en'), thr, patience)); tv=len(events_from_scores(trace('stream-tv-es'), thr, patience))
    print(f"p{patience} thr {thr}: test {rec('pos-test-clean',thr,patience):.3f} quiet {rec('pos-test-quiet',thr,patience):.3f} far {rec('pos-test-far',thr,patience):.3f} ood {rec('pos-ood-clean',thr,patience):.3f} | neg clips {neg.clip_false_accepts} | es {es/6.34:.2f}/h en {en/6.03:.2f}/h tv {tv/1.06:.1f}/h", flush=True)
thr = float(sys.argv[3]) if len(sys.argv) > 3 else 0.99
o = score_set(load_index('neg-test+ood-clean'), events_from_scores(trace('neg-test+ood-clean'), thr, 1))
print({k:v for k,v in o.per_group.items() if k.startswith('category')})
idx = load_index('neg-test+ood-clean'); ev = np.array(events_from_scores(trace('neg-test+ood-clean'), thr, 1))
c = collections.Counter()
for clip in idx['clips']:
    if np.any((ev>=clip['offset'])&(ev<=clip['offset']+clip['duration']+0.6)): c[clip['text'][:28]]+=1
print(c.most_common(30))
