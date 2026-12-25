"""Paired, fail-closed scoring of the native and MLX public benchmark outputs."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import sys
import unicodedata

from prepare_lfm3_v7 import CLEANUP, HESITATION, block
from cleanup.data import digest, norm, read

sys.path.insert(0, str(CLEANUP.parents[1] / 'engine/src'))
from velora_engine import actions, editing, meeting_notes

EVAL_SHA = '09fcab0311c35d96a0e7db813d2622d046df595675beadd6a666082bf5a58263'
SMALL = set('one two three four five six seven eight nine'.split())


def action_session(row):
    command = row['user_content'].split('"\n\nSCREEN NOW')[0].removeprefix('COMMAND (spoken): "')
    fields = dict(line.split(': ', 1) for line in row['system_prompt'].split('\n\n')[-2].splitlines()
                  if ': ' in line)
    context = actions.ActionContext(transcript=command, frontmost_app=fields['Frontmost app'],
                                    running_apps=fields['Open apps'].split(', '),
                                    frontmost_window=fields.get('Frontmost window title', ''),
                                    default_browser=fields['Default browser'])
    session = actions.ActionSession(command, context)
    if session.system_prompt() != row['system_prompt'] or session.first_message() != row['user_content']:
        raise ValueError('action context drift: ' + row['id'])
    return session


def valid(row, text):
    if row['suite'] == 'XA':
        session = action_session(row)
        try:
            return 'fail' not in session.accept_reply(text)
        except actions.PlanError:
            return False
    if row['suite'] == 'XE':
        instruction = row['system_prompt'].split('The spoken edit instruction for this passage is: ')[1]
        instruction = instruction.split('\nApply that instruction')[0]
        original = row['user_content']
        return (' '.join(original.split()) != ' '.join(text.split())
                and not editing.instruction_echoed(original, instruction, text))
    return meeting_notes.parse_notes_json(text) is not None


def words(text):
    return Counter(norm(text).split())


# Use the same representation on source, reference and answer. Keep zero
# padding significant for identifiers. Only the audit metric sees these edits.
CARDINALS = 'zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen'.split()
TENS = 'twenty thirty forty fifty sixty seventy eighty ninety'.split()


def canonical(text):
    text = ''.join(str(unicodedata.decimal(c)) if c.isdecimal() else c for c in text)
    text = re.sub(r'\$(\d+)', r'\1 dollars', text)
    tokens = norm(text).split()
    result = Counter()
    i = 0
    while i < len(tokens):
        w = tokens[i]
        if tokens[i:i+2] == ['half', 'past'] and i + 2 < len(tokens) and tokens[i+2] in CARDINALS:
            result['30'] += 1
            i += 2
            w = tokens[i]
        if w in TENS:
            value = 10 * (TENS.index(w) + 2)
            if i + 1 < len(tokens) and tokens[i+1] in SMALL:
                i += 1
                value += CARDINALS.index(tokens[i])
            w = str(value)
        elif w in CARDINALS:
            w = str(CARDINALS.index(w))
        result[w] += 1
        i += 1
    return result


def sounds(text):
    return Counter(w for w in norm(text).split() if HESITATION.fullmatch(w))


def numbers(text):
    # Keep separators inside times and versions. Ignore thousands grouping.
    return re.findall(r'\d+(?:[.:]\d+)*', re.sub(r'(?<=\d),(?=\d{3}\b)', '', text))


def score(rows, preds, reference):
    metrics = {}
    missing = {}

    def add(key, n, total=1):
        pair = metrics.setdefault(key, [0, 0])
        pair[0] += int(n)
        pair[1] += total

    if [p['id'] for p in preds] != [r['id'] for r in rows]:
        raise ValueError('incomplete or reordered predictions')
    for row, p, ref in zip(rows, preds, reference, strict=True):
        suite = row['suite']
        ok = p.get('status', p.get('finish_reason')) in ('eos', 'stop') and bool(p['answer'].strip())
        text = p['answer'].strip() if ok else ''
        add('finished', ok)
        add(suite + '_same', ok and text == ref['answer'].strip())
        target = row['target']
        if suite in ('XA', 'XE', 'XN'):
            add(suite, ok and valid(row, text))
            continue
        raw = row['raw']
        # Score multiplicity, including repeated clauses and short negations.
        # A proxy only: reorderings and equivalent spellings need separate review.
        required = words(raw) & words(target)
        lost = required - words(text)
        add(suite + '_drops', lost.total(), required.total())
        add(suite + '_loss_cases', bool(lost))
        add(suite + '_exact', text == target.strip())
        if lost:
            missing[row['id']] = list(lost.elements())
        if suite != 'dev':
            shared = canonical(raw) & canonical(target)
            dropped = shared - canonical(text)
            add(suite + '_normalized_drops', dropped.total(), shared.total())
            add(suite + '_normalized_cases', bool(dropped))
            continue
        kind = block(row)
        add(kind + '_exact', text == target.strip())
        add(kind + '_loss_cases', bool(lost))
        if kind in ('A', 'C', 'D'):
            tokens = norm(text).split()
            gold = norm(target).split()
            add(kind + '_verbatim', tokens == gold)
            if kind == 'D':
                add('D_edges', tokens[:2] == gold[:2] and tokens[-2:] == gold[-2:])
                if not target.endswith(('.', '?', '!')):
                    add('D_open', ok and not text.endswith(('.', '?', '!')))
            if kind == 'C':
                add('C_boundaries', tokens == gold and
                    len(re.findall(r'[.?!](?:\s|$)', text)) == len(re.findall(r'[.?!](?:\s|$)', target)))
        expected = sounds(target)
        remove = sounds(raw) - expected
        kept = (sounds(text) - expected) & remove if ok else remove
        add('retained', kept.total(), remove.total())
        for w, count in remove.items():
            add('retained_' + w, kept[w], count)
        if numbers(target):
            add('digits', numbers(text) == numbers(target))
        if kind in ('N', 'RG'):
            small = Counter(w for w in norm(target).split() if w in SMALL)
            if small:
                add('small', not (small - words(text)))
            add('number_policy', ok and numbers(text) == numbers(target) and not (small - words(text)))
    return dict(metrics=metrics, missing=missing)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('data', type=Path)
    ap.add_argument('predictions', type=Path, nargs='+', help='reference first')
    args = ap.parse_args()
    if digest(args.data) != EVAL_SHA:
        raise ValueError('unexpected benchmark')
    rows = read(args.data)
    reference = read(args.predictions[0])
    for path in args.predictions:
        meta = json.loads(Path(str(path) + '.meta.json').read_text())
        if meta['data_sha256'] != EVAL_SHA or meta['max_tokens'] != 1024 or meta['temperature'] != 0:
            raise ValueError('incompatible benchmark settings')
        result = score(rows, read(path), reference)
        result.update(predictions_sha256=digest(path), reference_sha256=digest(args.predictions[0]))
        path.with_suffix('.scores.json').write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
        print(path.stem, result['metrics'])


if __name__ == '__main__':
    main()
