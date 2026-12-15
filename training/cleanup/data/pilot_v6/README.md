# pilot_v6: LFM3 v6 additions (2026-12-15)

Targets for the v6 student: the model removes hesitations itself (ah, aa, uh, um, hmm, er and the Devanagari filler आ; no regex pre-pass). It writes digits for versions, percentages, times, money, dates, units, identifiers and counts of 10 or more, and keeps small casual counts as words. It keeps meta-instructions in long agent-directed dictations verbatim, punctuates run-ons without rewording, and keeps both ends of mid-thought streaming pieces. It keeps "actually", "in fact", "I mean" and "like" when they carry meaning (negations, instructions), and keeps both endpoints of spoken ranges.

All rows are public synthetic data. No owner recordings, transcripts or dictionary terms were used, and owner terms were excluded from the synthetic vocabulary pool.

## Files

- `reviewed_additions.jsonl`: 6,425 approved rows, split assigned by `prepare_lfm3_v6.py`.
  - 5,718 dictation rows in the production student contract. Instructions and vocabulary were rendered by `engine/src/velora_engine` (`run_gate` → `build_native_context` → `_student_user`) for synthetic apps, modes, vocabularies and soft corrections.
  - 707 self-replay anchors as explicit `system_prompt`/`user_content` rows: 217 Action Mode first turns, 451 voice edits and 39 meeting-notes requests. The inputs are synthetic. The answers come from shipped v4 and were kept only when the production validator accepted them (`ActionSession.accept_reply`, `instruction_echoed`, `parse_notes_json`); edit answers that return the passage unchanged are dropped too. They hold v4's other tasks steady. They are not quality labels.
- `relabels.jsonl`: 462 replay rows (data-large) whose targets were rewritten to the digits policy.
- `downweight_v6c.json`: ids of 1,250 restart/self-correction rows in blocks A, B, BC, C, D and F; `--downweight` keeps a deterministic half of those in train.
- `stats.json`: counts from the corpus build.
- `authoring/`: teacher specs, reviewer rubrics, ASR-surface augmentation (`assemble.py`), anchor builder (`anchors.py`) and the approval step (`approve.py`).

## Provenance and review

- **Author:** `claude-sonnet-5-5`. It wrote clean (raw, target) pairs per block spec. `assemble.py` then deterministically inserted Qwen3-ASR surface artifacts into the raw: hesitations, standalone "Ah." and stray segmenter periods. Seeds were derived from sha256 of the row seed.
- **Reviewer:** Meta Muse Code (`--role worker --read-only`). It saw RAW, TARGET and automated hints, and returned approve, edit (with full target) or reject. The run id is recorded per row.
- **Canaries:** each packet carried 3 corrupted copies of its own rows: a dropped sentence, a changed digit, an inserted "ah", or an inserted word. The reviewer flagged 312 of 312.
- **Relabels:** the same author applied only the number rule to existing targets, and the same reviewer checked the diffs.

| Block | Purpose | Authored | Approved | Edited |
|---|---|---|---|---|
| A | long agent-directed dictations, meta-instructions kept | 1,650 | 1,643 | 7 |
| B | hesitations | 850 | 849 | 1 |
| BC | real interjections kept (contrast) | 110 | 109 | 1 |
| C | under-punctuated run-ons | 550 | 550 | 0 |
| D | mid-thought streaming pieces | 550 | 547 | 3 |
| F | Hinglish / Devanagari / romanize | 328 | 327 | 1 |
| N | number policy | 300 | 300 | 0 |
| K | keep-content traps ("I mean", "like", distant repeats, "don't X, just Y", refinements, odd words) | 950 | 948 | 2 |
| AC | "actually" / "in fact" / "I mean" / "like" carrying meaning, weighted to negations and instructions | 320 | 320 | 1 |
| RG | ranges keep both endpoints in one form | 110 | 110 | 0 |
| R | number relabels of replay rows (changed targets) | 462 | 439 | 23 |

No row was rejected. Seven additions were excluded by curation for holdout overlap.

## Rebuild

```sh
python training/cleanup/scripts/prepare_lfm3_v6.py \
  --replay docs/research/2026-11-07-lfm3-english-scale/data-large/reviewed.jsonl \
  --replay-ledger docs/research/2026-11-07-lfm3-english-scale/data-large/sources-prompt-isolation.json \
  --additions training/cleanup/data/pilot_v6/reviewed_additions.jsonl \
  --relabels training/cleanup/data/pilot_v6/relabels.jsonl \
  --downweight training/cleanup/data/pilot_v6/downweight_v6c.json \
  --holdout PUBLIC_HOLDOUT.jsonl [--holdout PRIVATE_EVAL_TEXT.jsonl] --out RUN/
```

`PUBLIC_HOLDOUT` is the id-deduplicated union of `evaluation/training_exclusions_v5.jsonl` and the `challenge/` sets. The original build also passed a local, uncommitted holdout of all owner-derived evaluation text. That holdout removed 2 replay groups and 7 additions; without it the rebuild differs by those rows. The build from these files has 13,487 rows (train 11,527, dev 1,960; the down-weight drops 560 train rows) and `reviewed.jsonl` SHA-256 `c2b2fb1d0b675abb68999f250aeeff16c8e043f4a1eb9c7797becb70c37ae0ef`; v6c trained on exactly this corpus. The earlier v6b run trained before three personal first names were replaced with invented ones in 812 rows (each had happened to match a private dictionary term); its exact corpus (`0c78af1b5d5ca07c3f8459a534022922adad6d4c8d37dbc2fc7413f411e688e7`) is archived privately with the weights. Action Mode anchors keep the shipped Action prompt verbatim, including its example contact name. The ledger registers every production instruction string and anchor system prompt as a shared template, so it is large (about 6.5 MB) and is generated rather than committed.

Block K was added after the first training run (without K). That run removed hesitations but deleted clauses after "I mean" and "like" and between distant repeats on private evaluation takes. Blocks AC and RG, the 152 extra edit anchors and the down-weight were added for v6c, after v6b's judged meaning errors involved "actually" clauses and range endpoints, and v6b returned more edit passages unchanged than v4.

## Training

`scripts/run_lfm3_v6.py train` on mlx-lm 0.32.2: LoRA rank 16, scale 8 on all 24 layers, learning rate 1e-5 with 20 warmup updates and cosine decay, batch 1 with gradient accumulation 4, clip 1, seed 42, max sequence 4,096 (nothing skipped), one pass (11,540 micro-batches). Checkpoints were selected by the lowest full-dev loss (1,926 rows), with v4 itself as iteration 0: v4 0.1112, then 0.0551, 0.0488, 0.0469 and 0.0466. The last checkpoint was selected. That was v6b. v6c used the same recipe on the v6c corpus (11,528 micro-batches, dev 1,960 rows): v4 0.113, then 0.055, 0.050, 0.048 and 0.047, and the last checkpoint was selected again.

## Weights

v4's adapter and fused source are lost. Training warm-starts from the dequantized v4 GGUF (`scripts/dequantize_lfm3_gguf.py`, `scripts/run_lfm3_v6.py`). Export must not fuse into those on-grid weights, because re-quantizing to Q4_K_M snaps the LoRA delta back to v4: the median delta is 2.5% of a Q4 step.

Export instead goes through an off-grid reconstruction:

```
W_hat = base8 + (v4_deq - Q4_K_M(base8)_deq)
```

Here `base8` is the dequantized `LiquidAI/LFM3-1.7B-MLX-8bit` (`scripts/dequantize_lfm3_mlx8.py`), which is v4's own pre-LoRA base; `scripts/offgrid_lfm3_v4.py` computes `W_hat`. Q4_K_M of `W_hat` alone matched v4 on 116 of 120 public dev rows. Fuse with `scripts/fuse_lfm3_lora_f32.py`, then convert to f32 GGUF and run `llama-quantize` Q4_K_M at the pinned llama.cpp.
