#!/usr/bin/env python3
"""Build the LFM3 v6 corpus from the v4-era replay plus pilot_v6 additions.

Inputs: the replay corpus and its prompt-isolation ledger
(docs/research/2026-11-07-lfm3-english-scale/data-large), the independently approved
number-policy relabels and v6 additions (training/cleanup/data/pilot_v6), and one or more
exclusion holdouts. Replay rows keep their split; additions are curated against the holdout
plus the replay dev split, then split by seeded group hash. Production instruction strings and
anchor system prompts are registered as shared templates, not scenario content. A holdout may
contain private evaluation text: pass it locally and never commit it.
"""
import argparse
import collections
import copy
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from cleanup.curate import curate
from cleanup.data import content_fields, grams, norm, read, validate

SOURCE = 'velora-v6-synthetic'
ENTRY = {'kind': 'synthetic', 'revision': '20261215', 'license': 'CC0-1.0'}


def main():
    ap = argparse.ArgumentParser()
    for name in ('replay', 'replay-ledger', 'additions', 'relabels', 'out'):
        ap.add_argument('--' + name, required=True)
    ap.add_argument('--holdout', action='append', required=True)
    ap.add_argument('--dev-percent', type=int, default=12)
    ap.add_argument('--downweight', help='JSON list of addition ids to thin out of the train split')
    ap.add_argument('--downweight-keep', type=float, default=0.5, help='fraction of --downweight train rows kept')
    a = ap.parse_args()

    ledger = json.loads(Path(a.replay_ledger).read_text())
    ledger.setdefault('sources', {})[SOURCE] = ENTRY
    held = [r for p in a.holdout for r in read(p)]
    stats = collections.Counter()

    relabel = {r['id']: r for r in read(a.relabels)}
    replay = []
    for row in read(a.replay):
        row = copy.deepcopy(row)
        rl = relabel.get(row['id'])
        if rl:
            row['target'] = rl['target']
            row['teacher'] = {'name': f"{row['teacher']['name']} + {rl['teacher']}", 'revision': '2026-12-15'}
            row['quality_review'] = {'status': 'approved', 'reviewer': rl['reviewer'], 'notes': 'v6 number-policy relabel'}
            stats['replay_relabelled'] += 1
        replay.append(row)
    if stats['replay_relabelled'] != len(relabel):
        raise ValueError('relabel ids missing from replay')

    additions = read(a.additions)
    templates = set(ledger.get('shared_instruction_templates', []))
    templates.update(r['instructions'] for r in additions if 'system_prompt' not in r and r['instructions'].strip())
    templates.update(r['system_prompt'] for r in additions if 'system_prompt' in r)
    ledger['shared_instruction_templates'] = sorted(templates)

    held_text = {norm(x) for r in held for _, x in content_fields(r, include_template=True, ledger=ledger)}
    held_grams = set().union(*(grams(x) for r in held for _, x in content_fields(r, include_template=True, ledger=ledger)))
    bad_groups = {r['scenario_group'] for r in replay
                  if any(norm(x) in held_text or grams(x) & held_grams for _, x in content_fields(r, ledger=ledger, include_short_vocabulary=True))}
    replay_kept = [r for r in replay if r['scenario_group'] not in bad_groups]
    stats['replay_excluded_holdout_overlap'] = len(replay) - len(replay_kept)

    dev = [r for r in replay_kept if r['split'] == 'dev']
    curated, report = curate(additions, held + dev, ledger, seed='velora-lfm3-v6-20261215', dev_percent=a.dev_percent)
    for r in curated:
        r['scenario_group'] = 'v6-' + r['scenario_group']
    if a.downweight:
        # Deterministic thinning (v6c): restart/self-correction rows taught over-deletion.
        thin = set(json.loads(Path(a.downweight).read_text()))
        keep = lambda i: int(hashlib.sha256(('downweight:' + i).encode()).hexdigest(), 16) % 1000 < a.downweight_keep * 1000
        before = len(curated)
        curated = [r for r in curated if r['split'] != 'train' or r['id'] not in thin or keep(r['id'])]
        stats['downweight_dropped_train'] = before - len(curated)
    rows = replay_kept + curated
    validate(rows, held, ledger=ledger)

    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    with open(out / 'reviewed.jsonl', 'w') as fh:
        for r in rows:
            fh.write(json.dumps(r, ensure_ascii=False) + '\n')
    (out / 'sources.json').write_text(json.dumps(ledger, indent=1, ensure_ascii=False) + '\n')
    split = collections.Counter((('v6' if r['scenario_group'].startswith('v6-') else 'replay'), r['split']) for r in rows)
    blocks = collections.Counter()
    for r in curated:
        kind = 'anchor' if 'system_prompt' in r else r['quality_review']['notes'].split(';')[0].replace('v6 block ', '')
        blocks[(kind, r['split'])] += 1
    summary = {'counts': dict(stats), 'split': {f'{k[0]}:{k[1]}': n for k, n in sorted(split.items())},
               'curated_blocks': {f'{k[0]}:{k[1]}': n for k, n in sorted(blocks.items())},
               'addition_excluded': dict(collections.Counter(x['reason'] for x in report['excluded'])),
               'shared_instruction_templates': len(templates), 'rows': len(rows)}
    (out / 'stats.json').write_text(json.dumps(summary, indent=1) + '\n')
    print(json.dumps(summary, indent=1))


if __name__ == '__main__':
    main()
