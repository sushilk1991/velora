from pathlib import Path
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from prepare_lfm3_v7 import V6, contrast, freeze, numeric_contrasts, read
from run_lfm3_v7 import first_difference
from score_lfm3_v7 import canonical, numbers, score, sounds, valid, words


def test_public_population_and_anchor_contract():
    cases, guards = freeze(read(V6 / 'reviewed_additions.jsonl'))
    assert len(cases) == 1859
    assert len({r['id'] for r in guards}) == 443 + 312 + 480 + 707
    assert {r['id'] for r in cases} <= {r['id'] for r in guards}
    for r in cases:
        if r['suite'].startswith('X'):
            assert not r['raw']
            assert valid(r, r['target'])


def test_negative_pairs_reject_only_content_deletion():
    rows = list(contrast())
    assert len(rows) == 256
    for r in rows:
        assert words(r['rejected']) < words(r['target'])
        assert words(r['raw']) - sounds(r['raw']) == words(r['target'])
    assert first_difference([1, 2, 3], [1, 3]) == (1, 2, 3)
    with pytest.raises(ValueError):
        first_difference([1, 3], [1, 3])


def test_occurrences_numbers_and_failed_generations():
    row = dict(id='r', suite='dev', raw='Ah, ah, never never pay twelve.',
               target='Ah, never never pay 12.', quality_review={'notes': 'v6 block N'})
    pred = dict(id='r', answer='Ah, ah, never pay 12.', status='eos')
    result = score([row], [pred], [pred])
    assert result['metrics']['retained'] == [1, 1]
    assert result['missing']['r'] == ['never']
    assert result['metrics']['digits'] == [1, 1]
    assert numbers('2,500 at 10:30 v1.20.0 code 0012') == ['2500', '10:30', '1.20.0', '0012']
    assert sounds('Hmm, ER, आ आदत hammer') == dict(hmm=1, er=1, आ=1)
    pred.update(status='length', answer='')
    result = score([row], [pred], [pred])
    assert result['metrics']['retained'] == [1, 1]
    assert result['metrics']['digits'] == [0, 1]
    assert result['metrics']['dev_drops'] == [4, 4]
    with pytest.raises(ValueError):
        score([row], [], [pred])


def test_numeric_formatting_is_not_content_loss():
    assert canonical('at half past six, forty-two dollars') == canonical('at 6:30, $42')
    assert canonical('००७') == canonical('007') != canonical('7')
    assert canonical('six, not five') != canonical('5')


def test_number_pairs_have_distinct_rejections_and_keep_ranges():
    rows = list(numeric_contrasts())
    assert len({r['id'] for r in rows}) == len(rows) == 576
    assert all(r['target'] != r['rejected'] for r in rows)
    assert numbers(rows[0]['target']) == ['12:45']
    assert numbers(rows[2]['target']) == ['20', '30']
    assert numbers(rows[5]['target']) == ['20', '30']
