"""Freeze the public comparison and build an isolated, conservative v7 corpus."""
import argparse
import hashlib
import json
import re
import sys
from collections import Counter
from pathlib import Path

CLEANUP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CLEANUP))
from cleanup.curate import curate
from cleanup.data import digest, norm, read, validate

V6 = CLEANUP / 'data/pilot_v6'
V7 = CLEANUP / 'data/pilot_v7'
CHALLENGE = CLEANUP.parents[1] / 'docs/research/2026-11-07-lfm3-english-scale/challenge'
SOUNDS = ('ah', 'aa', 'uh', 'um', 'hmm', 'er', 'आ')
HESITATION = re.compile(r"(?<![\w'])\b(?:ah+|aa+|uh+|um+|hmm+|er|आ)\b(?![\w'])", re.I)
NUMBERS = set('zero one two three four five six seven eight nine ten eleven twelve thirteen '
              'fourteen fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty '
              'sixty seventy eighty ninety hundred thousand million billion lakh crore point '
              'oh percent dollars rupees milliseconds gigabytes megabytes'.split())


def block(row):
    return row['quality_review']['notes'].split(';')[0].removeprefix('v6 block ')


def losses(row):
    raw = norm(HESITATION.sub(' ', row['raw'])).split()
    return Counter(w for w in raw if w not in NUMBERS) - Counter(norm(row['target']).split())


def freeze(rows):
    guards = read(CLEANUP / 'evaluation/training_exclusions_v5.jsonl')
    dev = set((V7 / 'dev_ids.txt').read_text().splitlines())
    evaluation = [dict(r, suite='dev') for r in rows if r['id'] in dev]
    evaluation += [dict(r, suite='holdout') for r in guards if 'target' in r]
    evaluation += [dict(r, suite='challenge') for r in read(CHALLENGE / 'fresh-active.jsonl')]
    # The native benchmark reads raw for speculative copying. Explicit prompts
    # bypass raw in render_messages. An empty draft disables copying for anchors.
    evaluation += [dict(r, raw='', suite=r['block']) for r in rows if 'system_prompt' in r]
    if Counter(r['suite'] for r in evaluation) != dict(dev=480, holdout=416, challenge=256,
                                                       XA=217, XE=451, XN=39):
        raise ValueError('unexpected evaluation population')
    if len({r['id'] for r in evaluation}) != len(evaluation) or any(
            r['visibility'] != 'public' for r in evaluation):
        raise ValueError('expected unique public cases')
    return evaluation, guards + read(CHALLENGE / 'fresh-guards.jsonl') + [
        r for r in evaluation if r['suite'] not in ('holdout', 'challenge')]


def contrast():
    """Each marked span is required. One clean and seven noisy views per scenario."""
    for i, line in enumerate((V7 / 'contrast.txt').read_text().splitlines()):
        before, keep, after = line.split('|')
        target = before + keep + after
        rejected = ' '.join((before + after).split())
        for j, sound in enumerate(('', *SOUNDS)):
            raw = target
            if sound:
                pos = (i + j) % 4
                if pos == 0:
                    raw = sound.capitalize() + ', ' + target
                else:
                    words = target.split()
                    words.insert(len(words) * pos // 4, sound + (',' if pos == 2 else ''))
                    raw = ' '.join(words)
            yield dict(id=f'v7-{i:02}-{j}', raw=raw, target=target, rejected=rejected,
                       mode='default', language='en', instructions='', vocabulary=[],
                       scenario_group=f'contrast-{i}', visibility='public',
                       source=dict(name='v7-contrast', revision='1', license='CC0-1.0'),
                       teacher=dict(name='synthetic contrast', revision='1'),
                       quality_review=dict(status='approved', reviewer='author span check'))


def numeric_contrasts():
    """Counterexamples for times, paired endpoints, units and small counts."""
    units = 'zero one two three four five six seven eight nine ten eleven twelve'.split()
    tens = 'twenty thirty forty fifty sixty seventy eighty ninety'.split()
    objects = 'cards keys clips folders cables pins lamps badges mugs rolls trays jars'.split()
    for i in range(72):
        hour = i % 12 + 1
        before = (hour - 2) % 12 + 1
        hour_word = units[hour]
        n = 2 + i // 9
        count = units[n]
        item = objects[i % 12]
        left = i % 7
        a, b = tens[left:left+2]
        low, high = 10 * (left + 2), 10 * (left + 3)
        # Triples are spoken, faithful, over-normalized or incomplete.
        examples = [
            (f'We need {count} {item} by quarter to {hour_word}.',
             f'We need {count} {item} by {before}:45.',
             f'We need {count} {item} by {hour}.'),
            (f'Please bring {count} {item} at half past {hour_word} pm.',
             f'Please bring {count} {item} at {hour}:30 PM.',
             f'Please bring {n} {item} at {hour}:30 PM.'),
            (f'I counted {a} {b} {item} and {count} empty boxes.',
             f'I counted {low}–{high} {item} and {count} empty boxes.',
             f'I counted {low} {item} and {count} empty boxes.'),
            (f'Set aside {count} {item} from the batch of {a}.',
             f'Set aside {count} {item} from the batch of {low}.',
             f'Set aside {n} {item} from the batch of {low}.'),
            (f'Leave {count} {item} here for {count} days and order {a} more.',
             f'Leave {count} {item} here for {count} days and order {low} more.',
             f'Leave {count} {item} here for {n} days and order {low} more.'),
            (f'The {count} {item} cost between {a} and {b} dollars.',
             f'The {count} {item} cost between ${low} and ${high}.',
             f'The {count} {item} cost ${high}.'),
            (f'Issue {a} affects version {count} point {hour_word} on {count} machines.',
             f'Issue {low} affects version {n}.{hour} on {count} machines.',
             f'Issue {low} affects version {n}.{hour} on {n} machines.'),
            (f'There are {count} samples measuring {hour_word} centimeters each.',
             f'There are {count} samples measuring {hour} cm each.',
             f'There are {count} samples measuring {hour_word} centimeters each.'),
        ]
        for j, (raw, target, rejected) in enumerate(examples):
            yield dict(id=f'v7b-{i:02}-{j}', raw=raw, target=target, rejected=rejected,
                       mode='default', language='en', instructions='', vocabulary=[],
                       scenario_group=f'numeric-{j}', visibility='public',
                       source=dict(name='v7-contrast', revision='1', license='CC0-1.0'),
                       teacher=dict(name='synthetic contrast', revision='1'),
                       quality_review=dict(status='approved', reviewer='author span check'),
                       split='train')


def prepare(out):
    additions = read(V6 / 'reviewed_additions.jsonl')
    evaluation, held = freeze(additions)
    thin = set(json.loads((V6 / 'downweight_v6c.json').read_text()))
    dev = {r['id'] for r in evaluation}
    candidates = []
    audit = Counter()
    for row in additions:
        if 'raw' not in row:
            continue
        removed = losses(row)
        group = 'restart' if row['id'] in thin else 'other'
        audit[group] += 1
        if removed.total() >= 3:
            audit[group + '_3plus'] += 1
        if row['id'] in dev or row['id'] in thin or row['romanize'] or removed:
            continue
        if block(row) in ('B', 'BC', 'N', 'RG', 'K', 'AC', 'D', 'C', 'A', 'F'):
            candidates.append(row)
    ledger = dict(allowed_licenses=['CC0-1.0'], isolate_prompt_fields=True,
                  duplicate_policy='same-component-contract',
                  shared_instruction_templates=sorted({r.get('system_prompt') or r.get('instructions')
                                                       for r in additions} - {'', None}),
                  sources={'velora-v6-synthetic': dict(kind='synthetic', revision='20261215',
                                                       license='CC0-1.0'),
                           'v7-contrast': dict(kind='synthetic', revision='1', license='CC0-1.0')})
    # Keep prompt isolation, including short vocabulary, across every split.
    rows, report = curate(candidates + list(contrast()), held, ledger, seed='v7', dev_percent=5)
    rows = [r for r in rows if r['split'] == 'train' or 'rejected' in r]
    for r in rows:
        r['split'] = 'train'
    validate(rows, held, ledger=ledger)
    rows.sort(key=lambda r: hashlib.sha256(r['id'].encode()).digest())
    out.mkdir(parents=True, exist_ok=True)
    # Second pass replays a fixed subset and the full approved number blocks.
    replay = [r for i, r in enumerate(rows) if i % 3 == 0 or 'rejected' in r or block(r) in ('N', 'RG')]
    second = replay + list(numeric_contrasts())
    validate(second, held, ledger=ledger)
    second.sort(key=lambda r: hashlib.sha256(('second:' + r['id']).encode()).digest())
    for name, records in [('eval', evaluation), ('train', rows), ('numbers', second)]:
        dest = out / (name + '.jsonl')
        with dest.open('x') as f:
            for row in records:
                print(json.dumps(row, ensure_ascii=False), file=f)
        print(name, len(records), digest(dest))
    print('audit', dict(audit), 'excluded', len(report['excluded']))
    print('train', Counter('contrast' if 'rejected' in r else block(r) for r in rows))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    prepare(parser.parse_args().out)
