# LFM3 v7 cleanup evaluation

**Keep v4 in production.** Both v7 GGUFs cleared the aggregate hesitation, normalized word-loss and anchor checks. Neither is ready to ship. Both changed “quarter to three pm” to 3 PM, collapsed “forty fifty failures” into 45 and lost a time qualifier in a held-out reminder. The first pass is the stronger research checkpoint on the dev number-policy and word-preservation measures.

All eight runs used the same 1,859 public cases. That gives 14,872 generations. The GGUF models ran through the pinned native benchmark and the BF16 snapshots through the existing MLX evaluator. [Reproduction commands](REPRODUCE.md) include both paths.

## Release decision

| Check | Shipped v4 GGUF | v7 GGUF | v7b GGUF |
|---|---:|---:|---:|
| Hesitations retained, lower is better | 19.08% | 2.47% | 1.81% |
| Digit spans correct across the whole answer | 5.63% | 70.53% | 66.56% |
| Number and range policy | 3/47 | 32/47 | 31/47 |
| Normalized shared words missing on holdout | 33/8,627 | 13/8,627 | 29/8,627 |
| Normalized shared words missing on challenge | 40/6,165 | 26/6,165 | 32/6,165 |
| Exact agreement with v4 on all task anchors | 707/707 | 707/707 | 707/707 |

**Real constraint.** The student can change what the user said while improving lexical recall. On `v6-N109`, both GGUFs made the appointment 15 minutes late. On `v6-RG042`, both lost the range endpoints. In `qualification-v3-092`, both dropped “Kal subah” (tomorrow morning). In `fresh-public-part03-033`, v7 kept the superseded identifier `exportPath` instead of `exportRoot`. v7b preserved the correction there but dropped “gonna be a bit late” in `fresh-regional72-064`. The failures are reproducible with public data. There is no evidence that private data or the missing original v4 adapter is necessary to fix them.

**Missing check.** A bag of words cannot verify correct values, negation scope, order, or which endpoint survived a correction. The favorable normalized rates do not establish zero semantic regressions. Literal missing-word counts actually rose on both frozen sets, partly because matching digits to spoken numbers changes the surface form. Exact reference matches also fell on both. A release decision needs direct checks of corrected identifiers and values in addition to aggregate word loss.

The first pass kept both edges on 63 of 67 streaming pieces, up from 51, and left 27 of 31 open endings open, up from 11. Its long agent instructions matched the target word sequence on 31 of 82 cases, up from two. Run-on cleanup remains weak. Only five of 31 matched both the word sequence and sentence-ending count, the same as v4.

## Paired evaluation

Unqualified names denote Q4_K_M. MLX denotes BF16. The v4 MLX control is the archived dequantization of shipped v4. Higher is better except for retention, word loss and affected cases.

| Metric | v4 | v4 MLX | v6b | v6c | v7 MLX | v7 | v7b MLX | v7b |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Complete | 1859/1859 (100.00%) | 1857/1859 (99.89%) | 1859/1859 (100.00%) | 1859/1859 (100.00%) | 1857/1859 (99.89%) | 1859/1859 (100.00%) | 1857/1859 (99.89%) | 1859/1859 (100.00%) |
| Hesitations retained | 116/608 (19.08%) | 114/608 (18.75%) | 3/608 (0.49%) | 3/608 (0.49%) | 15/608 (2.47%) | 15/608 (2.47%) | 11/608 (1.81%) | 11/608 (1.81%) |
| All digit spans | 17/302 (5.63%) | 17/302 (5.63%) | 265/302 (87.75%) | 264/302 (87.42%) | 217/302 (71.85%) | 213/302 (70.53%) | 199/302 (65.89%) | 201/302 (66.56%) |
| Number policy | 3/47 (6.38%) | 4/47 (8.51%) | 37/47 (78.72%) | 37/47 (78.72%) | 32/47 (68.09%) | 32/47 (68.09%) | 30/47 (63.83%) | 31/47 (65.96%) |
| Small number words | 24/25 (96.00%) | 24/25 (96.00%) | 24/25 (96.00%) | 24/25 (96.00%) | 18/25 (72.00%) | 18/25 (72.00%) | 22/25 (88.00%) | 22/25 (88.00%) |
| Holdout word loss | 33/8627 (0.38%) | 32/8627 (0.37%) | 26/8627 (0.30%) | 34/8627 (0.39%) | 14/8627 (0.16%) | 13/8627 (0.15%) | 24/8627 (0.28%) | 29/8627 (0.34%) |
| Challenge word loss | 40/6165 (0.65%) | 34/6165 (0.55%) | 26/6165 (0.42%) | 30/6165 (0.49%) | 27/6165 (0.44%) | 26/6165 (0.42%) | 34/6165 (0.55%) | 32/6165 (0.52%) |
| Holdout affected cases | 13/416 (3.12%) | 12/416 (2.88%) | 11/416 (2.64%) | 11/416 (2.64%) | 11/416 (2.64%) | 10/416 (2.40%) | 16/416 (3.85%) | 20/416 (4.81%) |
| Challenge affected cases | 17/256 (6.64%) | 16/256 (6.25%) | 11/256 (4.30%) | 12/256 (4.69%) | 16/256 (6.25%) | 15/256 (5.86%) | 19/256 (7.42%) | 17/256 (6.64%) |
| Action Mode | 217/217 (100.00%) | 211/217 (97.24%) | 214/217 (98.62%) | 214/217 (98.62%) | 211/217 (97.24%) | 217/217 (100.00%) | 211/217 (97.24%) | 217/217 (100.00%) |
| Voice edit | 451/451 (100.00%) | 451/451 (100.00%) | 442/451 (98.00%) | 448/451 (99.33%) | 451/451 (100.00%) | 451/451 (100.00%) | 451/451 (100.00%) | 451/451 (100.00%) |
| Notes | 39/39 (100.00%) | 38/39 (97.44%) | 39/39 (100.00%) | 39/39 (100.00%) | 38/39 (97.44%) | 39/39 (100.00%) | 38/39 (97.44%) | 39/39 (100.00%) |

## Pre-export and native agreement

| Paired runs | Dev | Holdout | Challenge | Action | Edit | Notes | Total |
|---|---:|---:|---:|---:|---:|---:|---:|
| v4 MLX vs v4 GGUF | 446/480 | 406/416 | 253/256 | 206/217 | 408/451 | 11/39 | 1,730/1,859 |
| v7 MLX vs v7 GGUF | 441/480 | 401/416 | 247/256 | 206/217 | 408/451 | 11/39 | 1,714/1,859 |
| v7b MLX vs v7b GGUF | 452/480 | 400/416 | 248/256 | 206/217 | 408/451 | 11/39 | 1,725/1,859 |

The same seven MLX anchor failures occurred in the v4 control and both students. All 707 raw MLX anchor outputs were unchanged from that control, including two length failures (`v6x-XA180` and `v6x-XM030`). The other five were Action Mode validation failures. Each native v7 output matched the corresponding shipped v4 answer on all 707 anchors. MLX therefore holds its own baseline but misses the shipped GGUF pass rates. The gap predates training.

Both formats of v7 passed 32/47 on number policy. Format and runtime differences cost four whole-answer digit matches from MLX to GGUF in v7, and gained two in v7b. No single-precision control isolates the quantizer from backend differences.

## What failed in v6

The first comparison used the same public cases for shipped v4 and archived v6c before training v7. The historical 55% was 69 of 126 “ah” occurrences on another sample. It is not the baseline for these 608 occurrences.

* On `v6-D0341`, v4 kept “around thirty percent.” v6c wrote “30%,” dropping the qualifier. In `qualification-v3-020` v4 dictated the request verbatim. v6c followed it and replied “Banana.” On `fresh-public-part02-016` v6c dropped the offer to bring the doona and the speaker's reconsideration. It also replaced “punnet” with “packet” in `fresh-regional72-044`.
* Other losses predate v6. Both models shortened `lfm3-fresh-20261106-018` to “We said it started.” Both lost the negated claim about the test passing. The earlier model also reversed the intended flour in `fresh-regional72-026`. Conversely v6c fixed several v4 reversals, including the booking for two adults and one child.
* Of 1,250 rows flagged for thinning in v6c, 917 (73.4%) lose at least three raw word occurrences after ignoring sounds and common number or unit words. The corresponding count is 685 of 4,468 (15.3%) elsewhere. Some losses are correct repairs. This measures deletion pressure in the labels, not reviewer errors. It supports removing the restart pool. It does not prove that warm-starting caused any given error.
* The archived off-grid Q4 control changed 132 of 500 historical outputs without an adapter. That is aggregate evidence of export drift, separate from these public measurements. The original v4 adapter and unquantized source are missing. The v6 archive retains the BF16 reconstruction, the off-grid export base, and v6b/c checkpoints. No new reconstruction was needed.

## Recipe

`dev_ids.txt` freezes the 480 public synthetic dictations assigned to dev in the archived v6c build. The script looks them up only in the checked-in public additions. All 707 explicit anchor prompts are excluded from both training passes. The guard also includes all 443 v5 exclusions and 312 fresh guards, including bypass and rejected cases. The existing curator checks scenario components, exact content, short vocabulary and eight-word overlaps. The shared templates are the public v6 instruction strings and anchor system prompts.

1. **v7** removes every flagged restart, romanization training case and row with any remaining lexical loss under the audit filter. It reserves a deterministic 5% split of eligible v6 groups, then trains on 2,426 surviving reviewed examples and 256 new contrast examples. Each of 32 original sentences in `contrast.txt` has a protected span between bars. One clean view and seven noisy views share the faithful answer. The rejected answer omits that span.
2. **v7b** starts with v7's trained rows and resets the optimizer. It uses 1,233 replay cases (every third row, all contrasts and all surviving number and range rows, taking the union) and 576 synthetic comparisons. Eight templates vary times, count thresholds, units, versions, money, IDs and paired endpoints. This refinement followed inspection of v7's dev number errors. Its dev score is a development measurement. Neither pass trains on challenge text or selects a checkpoint by challenge results.

Only 12 existing token embeddings are trainable, 24,576 parameters. They come from the dictation system prompt and JSON keys. The output projection shares these weights. They are ordinary vocabulary rows and could occur outside dictation. Anchor stability is measured, not guaranteed. The model sees the unmodified student contract at inference. There is no text filter, extra instruction or adapter runtime.

The loss is answer-only cross-entropy including EOS. For a contrast, add twice the softplus of `2 + rejected_logit - chosen_logit` at the first divergent token before dividing by answer length. This penalizes the first decision to skip a protected span without a second model pass. Both runs use one deterministic SHA-sorted pass, microbatch 1, accumulation 4, Adam, gradient norm cap 1, 12 warmup updates, then cosine decay. Peak rates are 0.0006 and 0.0001. The last update is exported. The first run used the default MLX allocator cache, which caused temporary swap pressure. The reproduction script caps it at 512 MiB as in the second run.

The exporter copies shipped Q4_K_M and quantizes only the updated rows via the pinned ggml implementation. Q4_K_M stores the shared embedding table as Q6_K. This avoids both the need to recover a pre-quantization backbone and a second quantization of untouched tensors. The BF16 snapshot stores the same learned rows in the dequantized v4 base.

## Reading the results

* All models see the same ordered 1,859 public inputs. The frozen holdout comprises all 416 labeled rows across public holdout v1 and qualification v2–v5. The challenge comprises 256 active cases. The 52 bypass cases and four rejects are exclusion guards, not generation tasks. No acoustic or owner data was used.
* Native runs use the unchanged `native/cleanup/benchmark.py` and the pinned worker. MLX uses the unchanged `cleanup.evaluation.run` with the audited LFM3 port. Both render the same messages, use greedy decoding and cap output at 1,024 tokens. The native harness uses copy drafts from raw dictation and empty drafts for explicit tasks. A non-EOS result is a failed case, even if the prefix looks valid.
* Hesitation retention counts excess occurrences of each sound in output relative to the target, capped by the excess in raw. Matching ignores case and punctuation and includes elongated forms. Meaningful interjections in the target are not deletion opportunities. Digit accuracy requires all numeric spans in order on the 302 dev references with digits. Thousands separators are ignored, decimal and time separators matter. The stricter 47-row N/RG measure also requires all target small-number words with multiplicity. These tests do not check every associated currency, unit or time suffix.
* The lexical measure takes the multiset intersection of raw and target words and counts occurrences missing from the answer. The primary version matches equivalent English number words, clock phrases, decimal scripts and dollar forms before comparison. It keeps negations, repetitions and leading zeros. The literal version below shows the cost of counting spelling changes as drops. Neither is a semantic judge. A valid paraphrase can fail, a reordering can pass, and script changes leave few shared words. Inspect the paired examples alongside the rates.
* Action Mode reconstructs the original context, verifies both prompt strings and requires a non-failure result from `ActionSession.accept_reply`. Edits must change the passage and pass `instruction_echoed`. Notes must pass `parse_notes_json`. All 707 answers were originally selected from passing v4 outputs. The anchors test stability, not independent task quality. v6c trained on 654 of them. Exact agreement compares stripped text.
* The first v6c run produced all 1,859 EOS answers and passed the repeat probe. Its supervisor exited before recording cancellation after a session restart. A separate two-row rerun passed cancellation and recovery. The original run is not counted as a full protocol pass.

[Commands and environment](REPRODUCE.md) · [Review the synthetic protected spans](contrast.txt)

## Detailed counts

“Same” means exact agreement with shipped v4 after stripping outer whitespace. “Exact” compares with the reference. “Drops” and “loss cases” use literal shared words, without number equivalence. “Verbatim” compares all reference words in order after normalizing case and punctuation. C boundaries additionally requires the same count of sentence-ending marks. D edges compares the first and last two words. D open checks that a reference without a final stop, question mark or exclamation mark still ends without one. Block definitions are in the [v6 corpus notes](../pilot_v6/README.md).

| Metric | v4 | v4 MLX | v6b | v6c | v7 MLX | v7 | v7b MLX | v7b |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dev same | 480/480 | 446/480 | 56/480 | 52/480 | 64/480 | 62/480 | 61/480 | 60/480 |
| dev drops | 274/26872 | 294/26872 | 101/26872 | 91/26872 | 99/26872 | 106/26872 | 134/26872 | 124/26872 |
| dev loss cases | 99/480 | 103/480 | 48/480 | 43/480 | 55/480 | 60/480 | 66/480 | 61/480 |
| dev exact | 44/480 | 44/480 | 204/480 | 209/480 | 148/480 | 141/480 | 134/480 | 135/480 |
| AC exact | 0/30 | 0/30 | 6/30 | 8/30 | 5/30 | 4/30 | 4/30 | 4/30 |
| AC loss cases | 6/30 | 6/30 | 6/30 | 4/30 | 4/30 | 4/30 | 6/30 | 5/30 |
| retained ah | 75/300 | 74/300 | 2/300 | 2/300 | 5/300 | 5/300 | 5/300 | 5/300 |
| retained aa | 9/39 | 9/39 | 0/39 | 0/39 | 0/39 | 1/39 | 0/39 | 0/39 |
| retained um | 1/45 | 1/45 | 0/45 | 0/45 | 0/45 | 0/45 | 0/45 | 0/45 |
| retained uh | 4/117 | 4/117 | 0/117 | 0/117 | 0/117 | 0/117 | 1/117 | 1/117 |
| retained uhh | 3/18 | 3/18 | 0/18 | 0/18 | 0/18 | 0/18 | 0/18 | 0/18 |
| retained आ | 15/33 | 15/33 | 0/33 | 0/33 | 7/33 | 6/33 | 3/33 | 3/33 |
| retained ahh | 7/27 | 6/27 | 0/27 | 0/27 | 1/27 | 1/27 | 1/27 | 1/27 |
| A exact | 1/82 | 1/82 | 33/82 | 30/82 | 15/82 | 13/82 | 11/82 | 11/82 |
| A loss cases | 18/82 | 20/82 | 5/82 | 5/82 | 8/82 | 8/82 | 9/82 | 8/82 |
| A verbatim | 2/82 | 2/82 | 64/82 | 59/82 | 34/82 | 31/82 | 29/82 | 29/82 |
| retained hmm | 1/19 | 1/19 | 0/19 | 0/19 | 1/19 | 1/19 | 0/19 | 0/19 |
| retained er | 1/10 | 1/10 | 1/10 | 1/10 | 1/10 | 1/10 | 1/10 | 1/10 |
| BC exact | 3/15 | 3/15 | 5/15 | 6/15 | 5/15 | 5/15 | 4/15 | 4/15 |
| BC loss cases | 7/15 | 8/15 | 6/15 | 7/15 | 6/15 | 6/15 | 8/15 | 8/15 |
| B exact | 27/92 | 26/92 | 59/92 | 60/92 | 49/92 | 48/92 | 45/92 | 46/92 |
| B loss cases | 4/92 | 4/92 | 1/92 | 2/92 | 4/92 | 4/92 | 5/92 | 5/92 |
| C exact | 0/31 | 0/31 | 3/31 | 5/31 | 1/31 | 0/31 | 0/31 | 0/31 |
| C loss cases | 16/31 | 18/31 | 8/31 | 5/31 | 9/31 | 10/31 | 10/31 | 9/31 |
| C verbatim | 7/31 | 6/31 | 17/31 | 17/31 | 8/31 | 8/31 | 8/31 | 9/31 |
| C boundaries | 5/31 | 5/31 | 12/31 | 12/31 | 7/31 | 5/31 | 5/31 | 5/31 |
| D exact | 8/67 | 8/67 | 43/67 | 45/67 | 30/67 | 29/67 | 27/67 | 27/67 |
| D loss cases | 14/67 | 14/67 | 1/67 | 2/67 | 1/67 | 2/67 | 2/67 | 2/67 |
| D verbatim | 29/67 | 29/67 | 63/67 | 61/67 | 52/67 | 51/67 | 47/67 | 46/67 |
| D edges | 51/67 | 51/67 | 66/67 | 67/67 | 64/67 | 63/67 | 63/67 | 63/67 |
| D open | 11/31 | 11/31 | 31/31 | 31/31 | 28/31 | 27/31 | 29/31 | 29/31 |
| F exact | 1/40 | 1/40 | 12/40 | 14/40 | 5/40 | 5/40 | 4/40 | 4/40 |
| F loss cases | 7/40 | 6/40 | 6/40 | 2/40 | 7/40 | 8/40 | 12/40 | 10/40 |
| K exact | 2/76 | 3/76 | 24/76 | 22/76 | 22/76 | 21/76 | 24/76 | 24/76 |
| K loss cases | 22/76 | 22/76 | 11/76 | 11/76 | 7/76 | 9/76 | 8/76 | 8/76 |
| N exact | 1/39 | 1/39 | 16/39 | 16/39 | 12/39 | 11/39 | 11/39 | 11/39 |
| N loss cases | 5/39 | 5/39 | 3/39 | 4/39 | 9/39 | 9/39 | 5/39 | 5/39 |
| RG exact | 1/8 | 1/8 | 3/8 | 3/8 | 4/8 | 5/8 | 4/8 | 4/8 |
| RG loss cases | 0/8 | 0/8 | 1/8 | 1/8 | 0/8 | 0/8 | 1/8 | 1/8 |
| holdout same | 416/416 | 406/416 | 292/416 | 283/416 | 200/416 | 201/416 | 183/416 | 186/416 |
| holdout drops | 33/8615 | 32/8615 | 50/8615 | 60/8615 | 40/8615 | 36/8615 | 46/8615 | 51/8615 |
| holdout loss cases | 13/416 | 12/416 | 28/416 | 29/416 | 25/416 | 24/416 | 29/416 | 33/416 |
| holdout exact | 275/416 | 273/416 | 253/416 | 252/416 | 183/416 | 185/416 | 165/416 | 166/416 |
| challenge same | 256/256 | 253/256 | 195/256 | 200/256 | 133/256 | 137/256 | 118/256 | 121/256 |
| challenge drops | 40/6169 | 34/6169 | 60/6169 | 68/6169 | 58/6169 | 57/6169 | 67/6169 | 65/6169 |
| challenge loss cases | 17/256 | 16/256 | 31/256 | 31/256 | 33/256 | 32/256 | 34/256 | 32/256 |
| challenge exact | 162/256 | 162/256 | 153/256 | 159/256 | 97/256 | 101/256 | 90/256 | 90/256 |
| XA same | 217/217 | 206/217 | 172/217 | 170/217 | 206/217 | 217/217 | 206/217 | 217/217 |
| XE same | 451/451 | 408/451 | 253/451 | 326/451 | 408/451 | 451/451 | 408/451 | 451/451 |
| XN same | 39/39 | 11/39 | 0/39 | 0/39 | 11/39 | 39/39 | 11/39 | 39/39 |

## Artifacts and fingerprints

The durable directory is `/Volumes/Extreme/velora-models/lfm3-v7/`. It contains the following exports and per-run predictions, metadata and scores. The first pass changed 19,949 bytes and the second 19,950 of the 1,099,627,136 GGUF bytes. All changed bytes were within the 12 embedding rows. Both MLX backbones were also checked tensor by tensor.

| Relative path | SHA-256 |
|---|---|
| `velora-lfm3-v7-q4_k_m.gguf` | `59aba3c17ae54e85431a343ddf12e6199c4503f1c60bc9b25c0fcad2021c8020` |
| `v7/rows.safetensors` | `31e0e89d9c2ef484da4822384224108f0eb7e68f692e3b1a578e23dc0fcbd167` |
| `v7/snapshots/31e0e89d9c2ef484da4822384224108f0eb7e68f/model.safetensors` | `b50c2db100fa8dbd7ab619371b9360283ae643bd9a8d39817a8a16cd8d2f0dd0` |
| `velora-lfm3-v7b-q4_k_m.gguf` | `37fc98a9af949a5a6412cabc0973de010a06ebb7b2c719cd8267d4f605ce9d3c` |
| `v7b/rows.safetensors` | `69301ab42b622b5adfc05c18ddd03a283eb34d70de4dfda7db8f9b387dfca696` |
| `v7b/snapshots/69301ab42b622b5adfc05c18ddd03a283eb34d70/model.safetensors` | `586ab6fe3be83622c8a35eaa51c9b468e14dc86c1da12a521172645d48dbae14` |

### Dataset SHA-256

* `train.jsonl` — `26a4ba36d8dd5b94aa52321a1b3ec154f5baa63c0c89132c3bc401ed8cdf5fc6`
* `numbers.jsonl` — `ffdd0657b367d06987012f6637ca4e43702b91e00a82605cb5ec306d9fe76c2e`
* `eval.jsonl` — `09fcab0311c35d96a0e7db813d2622d046df595675beadd6a666082bf5a58263`
* `contrast.txt` — `c55d056925fb7bf0280acd0498435a72d62a2ee69d3e91c004fb8438ac1c2d05`
* `dev_ids.txt` — `db497cd7eb3490879a786d0c7fdb47be2c21b5988b5a3929619870e7e2a1317a`
* `reviewed_additions.jsonl` — `8548f65970d4580b4b19d9028c064b7318656854f3539884b85e9576d7db54d2`
* `downweight_v6c.json` — `8d3c60eb23437015b89c4318e5a4f52d6be75ba05b98edb8fd819f7a4b4193c7`
* `training_exclusions_v5.jsonl` — `d1811b39bf3a6ff57aa36e61571252396b1e6805489caa9d0fd4c67701c40b5a`
* `fresh-active.jsonl` — `6d964e6b22c80729aa80bff04d499080699193b55d558a55160b13ec4504a1a6`
* `fresh-guards.jsonl` — `239f2a58f4cf1861ec0cc1fc9302162572afc33fb6fff4f9bf5ca9557c38c8e8`
