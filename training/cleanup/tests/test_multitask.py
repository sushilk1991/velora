"""Explicit task prompts preserve bytes, loss boundaries and data isolation."""
import copy
import json
import pytest
from cleanup import SYSTEM_PROMPT, render_messages
from cleanup.data import connected_components, validate
from cleanup.training import encode_example
from test_pipeline import row, HOLDOUT


def task():
    value = row()
    for field in ('raw', 'mode', 'language'):
        value.pop(field)
    return dict(value, system_prompt='Edit only.\n Preserve whitespace.',
                user_content='  Café\nनीला  ', target='Edited.\n')


def test_legacy_render_bytes():
    value = row()
    payload = {'mode':'default', 'language':'en', 'romanize':False,
               'instructions':'', 'vocabulary':[], 'transcript':'hello world'}
    assert render_messages(value) == [{'role':'system', 'content':SYSTEM_PROMPT},
                                     {'role':'user', 'content':json.dumps(payload, ensure_ascii=False)}]


def test_exact_explicit_messages_and_answer_eos_boundary():
    value = task()
    expected = [{'role':'system', 'content':value['system_prompt']},
                {'role':'user', 'content':value['user_content']}]
    assert render_messages(value) == expected
    class Tokenizer:
        eos_token_id = 99
        def apply_chat_template(self, messages, **kwargs):
            assert messages == expected
            assert kwargs == dict(tokenize=True, add_generation_prompt=True, enable_thinking=False)
            return [1, 2, 3]
        def encode(self, text, **kwargs):
            assert text == value['target'] and kwargs == {'add_special_tokens':False}
            return [4, 5]
    assert encode_example(Tokenizer(), value, 6) == ([1, 2, 3, 4, 5, 99], 3)
    validate([value], HOLDOUT)


def test_curator_accepts_explicit_only_schema_and_deduplicates_contract():
    from cleanup.curate import curate
    value = task()
    ledger = {'duplicate_policy':'same-component-contract', 'allowed_licenses':['CC0'],
              'sources':{'synthetic':{'kind':'synthetic','revision':'1','license':'CC0'}}}
    other = dict(value, id='copy')
    kept, report = curate([value, other], HOLDOUT, ledger)
    assert len(kept) == 1 and kept[0]['user_content'] == value['user_content']
    assert report['excluded'] == [{'id':'copy','reason':'duplicate task contract and pair'}]


@pytest.mark.parametrize('options', [dict(system_prompt='x'), dict(user_content='x'),
    dict(system_prompt=None, user_content='x'), dict(system_prompt='x', user_content=3)])
def test_partial_or_malformed_prompt_fails_closed(options):
    value = dict(row(), **options)
    with pytest.raises(ValueError, match='both be strings'): render_messages(value)
    with pytest.raises(ValueError, match='both be strings'): validate([value], HOLDOUT)


@pytest.mark.parametrize('field', ['system_prompt', 'user_content'])
def test_explicit_fields_cannot_hide_holdout_or_cross_split(field):
    value = task()
    held = [{'id':'h', 'raw':'eight unique words from the frozen external evaluation corpus'}]
    value[field] = 'prefix '+held[0]['raw']+' suffix'
    with pytest.raises(ValueError, match='holdout contamination'): validate([value], held)
    other = copy.deepcopy(value)
    other.update(id='b', scenario_group='b', split='dev', target='Different result.')
    assert len(connected_components([value, other])) == 1
    with pytest.raises(ValueError, match='duplicate|contamination'): validate([value, other], [{'id':'h','raw':'unrelated sentinel'}])
