"""Scratch step: candidates + independent verdicts -> approved v6 additions and relabels (Git inputs).
usage: approve.py CANDS VERDICT_DIR RELABELS ANCHORS OUT_DIR"""
import copy, glob, json, sys
from pathlib import Path
cands, vdir, relabels, anchors, out = sys.argv[1:6]
KEEP = ('id', 'raw', 'target', 'mode', 'language', 'romanize', 'instructions', 'vocabulary', 'scenario_group',
        'source', 'teacher', 'visibility', 'quality_review')
V = {}
for p in sorted(glob.glob(f'{vdir}/*.jsonl')):
    for line in open(p):
        v = json.loads(line); V[v['id']] = v
rev = lambda v: f"{v.get('reviewer', 'muse')} (Muse Code, read-only; run {v.get('run', '?')})"
Path(out).mkdir(parents=True, exist_ok=True)
n = 0
with open(f'{out}/reviewed_additions.jsonl', 'w') as fh:
    for line in open(cands):
        r = json.loads(line); v = V.get(r['id'])
        if not v or v['verdict'] == 'reject' or (v['verdict'] == 'edit' and not v.get('target')):
            continue
        row = {k: copy.deepcopy(r[k]) for k in KEEP}
        if v['verdict'] == 'edit':
            row['target'] = v['target']
        row['quality_review'] = {'status': 'approved', 'reviewer': rev(v), 'notes': f"v6 block {r['block']}; {v['verdict']}: {v.get('reason', '')}"[:200]}
        fh.write(json.dumps(row, ensure_ascii=False) + '\n'); n += 1
    for line in open(anchors):
        fh.write(line); n += 1
m = 0
with open(f'{out}/relabels.jsonl', 'w') as fh:
    for line in open(relabels):
        r = json.loads(line); v = V.get(r['seed'])
        if not v or v['verdict'] not in ('approve', 'edit'):
            continue
        target = v['target'] if v['verdict'] == 'edit' and v.get('target') else r['target']
        fh.write(json.dumps({'id': r['seed'], 'target': target, 'teacher': 'number-policy relabel claude-sonnet-5-5',
                             'reviewer': rev(v), 'verdict': v['verdict']}, ensure_ascii=False) + '\n'); m += 1
print('additions', n, 'relabel verdicts', m)
