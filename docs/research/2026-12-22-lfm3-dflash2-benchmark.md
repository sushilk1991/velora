# DFlash2 on Velora’s shipped LFM3 · 22 December 2026

**NO-SHIP. Keep Copy8.** The fastest hybrid cut median meeting latency from 2,279.8 to 998.1 ms. All four DFlash2 configurations changed a meeting summary, increased median light latency and exceeded the 400 MB peak RSS allowance. No app, runtime, pin or download change qualifies.

A is light dictation, B covers rewrite, email and agent prompts, and C is meeting notes. Each worker processed 120 requests twice. All 1,680 requests reached EOS.

The gate required exact scalar token parity, no increase in A median wall time, at least 25% speedup in B or C and at most 400 MB additional peak RSS. Deltas below compare against Copy8. Negative wall deltas mean faster. Exact counts require identical prompt IDs, output IDs and termination against the pinned scalar in the same pass.

| Worker | Exact | A wall Δ | B wall Δ | C wall Δ | Peak RSS MB (Δ) | Load ms (Δ) |
|---|---:|---:|---:|---:|---:|---:|
| Scalar | 240/240 | +14.5% | +99.5% | -12.6% | 2119.34 (-7.23) | 3090.0 (-41.8) |
| Copy8 | 238/240 | +0.0% | +0.0% | +0.0% | 2126.56 (+0.00) | 3131.9 (+0.0) |
| Q4 | 238/240 | +7.9% | +7.3% | -46.5% | 2539.59 (+413.02) | 3206.1 (+74.2) |
| Q8 | 238/240 | +7.2% | -2.9% | -51.2% | 2702.66 (+576.09) | 3579.1 (+447.2) |
| Copy8 → Q4 | 238/240 | +3.8% | -13.3% | -55.1% | 2537.91 (+411.35) | 2984.3 (-147.6) |
| Copy8 → Q8 | 238/240 | +0.7% | -13.4% | -56.2% | 2699.53 (+572.96) | 3127.1 (-4.8) |
| Scalar 1.2 | 240/240 | +44.3% | +185.6% | +0.9% | 1917.62 (-208.95) | 4267.8 (+1135.9) |

## What failed

**The target changed its choice.** On the backup meeting (qualification row 004 plus closing actions, single-pass notes prompt), both scalar runtimes and Copy8 generated 157 tokens. Both draft precisions, alone and with copy first, generated 172. After “Local backup exercise summary” and the start of the next line, token 7 switched from 2013 (“ group”) to 30553 (“ instructor”). The speculative output omitted two unresolved questions about warning order and the budget.

A target-only replay on v1.2.0 forced the same six IDs `13440 32065 6385 13999 833 597` and read logits at the sixth position. Changing batch width alone flipped the argmax. Both real draft runs recorded the wider-batch logits at the first row of the verification block starting at output token 6. This isolates a numerical sensitivity to target batching. It does not identify the responsible Metal kernel.

| Target batch width | Logit 2013 | Logit 30553 | Winner |
|---|---:|---:|---|
| 1 | 24.723043 | 24.716785 | group |
| 2 | 24.722755 | 24.715931 | group |
| 3, 6, 8, 16 | 24.726521 | 24.740376 | instructor |

**Copy8 also diverged once per pass.** In qualification email 069 its 19th token was 73112 instead of 72926. The result added Hindi sentence punctuation. All DFlash2 configurations matched scalar on that email. Each worker repeated its own token sequences on all 120 prompts. The 238/240 scores therefore represent different, reproducible failures.

**Draft acceptance was healthy.** Q4 accepted 3,420 extra tokens over 432 meeting drafts, Q8 accepted 3,436 over 416. Even on the four less verbatim notes (post hoc whitespace-word SequenceMatcher ratio below 0.60), Q4 and Q8 averaged 5.87 and 6.00. There is no evidence of wholesale transfer failure. No base-model comparison was needed to decide this gate.

**Short requests left little time to recover the extra work.** The Q8 hybrid reached the first decision in 48.3 ms versus 43.9 for Copy8. Its light decode median fell from 65.5 to 59.1 ms. The wall difference changed sign across passes. On notes, no transcript is supplied, so the hybrid just ran DFlash2. Differences between hybrid and standalone notes timings reflect run variation. The Q4 log showed 188.8 MiB of draft weights and a 320 MiB draft KV allocation at 32K. Allocations do not equal incremental resident bytes.

**Revisit only after** target verification reproduces scalar IDs on near ties, draft memory fits within 400 MB at the production context, and light requests can bypass draft overhead. Recheck the two failing fixtures and repeat the full gate. A better drafter or tree search alone would leave the target parity problem unresolved.

## Request timings

Times are **median / p90 in ms**. Each cell uses its own distribution. Accepted counts extra tokens per verified draft, excluding the already known first token. A dash means no proposals.

| Set | Worker | Exact | Accepted | Decode tok/s | Prefill | Decode | Wall |
|---|---|---:|---:|---:|---:|---:|---:|
| A | Scalar | 198/198 | — | 159.2 | 38.3 / 60.1 | 82.3 / 177.0 | 122.2 / 228.3 |
| A | Copy8 | 198/198 | 4.15 | 225.8 | 43.9 / 61.4 | 65.5 / 102.2 | 106.7 / 155.1 |
| A | Q4 | 198/198 | 5.92 | 218.5 | 51.1 / 83.1 | 60.6 / 128.0 | 115.1 / 199.3 |
| A | Q8 | 198/198 | 6.15 | 229.3 | 53.0 / 82.7 | 60.9 / 121.6 | 114.4 / 203.6 |
| A | Copy8 → Q4 | 198/198 | 5.23 | 244.3 | 49.8 / 66.1 | 59.6 / 110.3 | 110.7 / 170.1 |
| A | Copy8 → Q8 | 198/198 | 5.47 | 255.9 | 48.3 / 68.9 | 59.1 / 100.1 | 107.4 / 164.5 |
| A | Scalar 1.2 | 198/198 | — | 125.7 | 53.5 / 74.0 | 105.0 / 209.2 | 154.0 / 281.3 |
| B | Scalar | 26/26 | — | 146.1 | 138.7 / 205.6 | 1032.3 / 1663.8 | 1158.5 / 1878.1 |
| B | Copy8 | 24/26 | 6.33 | 213.3 | 172.3 / 225.1 | 358.4 / 1604.4 | 580.7 / 1801.6 |
| B | Q4 | 26/26 | 12.86 | 395.6 | 196.4 / 251.4 | 422.9 / 538.4 | 623.3 / 792.7 |
| B | Q8 | 26/26 | 12.86 | 441.7 | 192.4 / 267.5 | 364.2 / 470.6 | 563.7 / 733.1 |
| B | Copy8 → Q4 | 26/26 | 9.04 | 519.0 | 165.9 / 249.4 | 326.5 / 402.5 | 503.3 / 649.7 |
| B | Copy8 → Q8 | 26/26 | 9.10 | 446.9 | 175.3 / 283.5 | 319.5 / 504.3 | 502.9 / 766.3 |
| B | Scalar 1.2 | 26/26 | — | 127.0 | 202.4 / 278.3 | 1453.5 / 1771.5 | 1658.3 / 2053.2 |
| C | Scalar | 16/16 | — | 140.9 | 209.4 / 292.6 | 1780.1 / 2123.7 | 1991.4 / 2350.6 |
| C | Copy8 | 16/16 | — | 118.1 | 306.3 / 340.9 | 2037.9 / 2506.3 | 2279.8 / 2820.0 |
| C | Q4 | 14/16 | 7.92 | 262.5 | 300.7 / 375.5 | 919.9 / 1135.3 | 1219.4 / 1435.9 |
| C | Q8 | 14/16 | 8.26 | 296.2 | 280.8 / 385.1 | 823.2 / 980.1 | 1111.8 / 1323.7 |
| C | Copy8 → Q4 | 14/16 | 7.92 | 306.5 | 257.2 / 317.6 | 794.1 / 1033.8 | 1024.0 / 1323.5 |
| C | Copy8 → Q8 | 14/16 | 8.26 | 303.8 | 267.8 / 377.4 | 763.0 / 1066.4 | 998.1 / 1415.0 |
| C | Scalar 1.2 | 16/16 | — | 126.7 | 289.0 / 370.9 | 2050.2 / 2276.7 | 2300.6 / 2542.9 |

### Wall medians by pass (ms)

| Worker | A forward / reverse | B forward / reverse | C forward / reverse |
|---|---:|---:|---:|
| Scalar | 107.7 / 142.2 | 1111.2 / 1721.2 | 1876.9 / 2140.2 |
| Copy8 | 100.1 / 113.4 | 577.2 / 584.1 | 2185.6 / 2334.3 |
| Q4 | 138.3 / 108.4 | 632.9 / 613.7 | 1232.8 / 1219.4 |
| Q8 | 126.6 / 104.6 | 635.1 / 540.5 | 1130.1 / 1044.8 |
| Copy8 → Q4 | 123.9 / 101.7 | 580.0 / 501.7 | 1089.5 / 957.6 |
| Copy8 → Q8 | 119.5 / 97.7 | 627.9 / 482.9 | 1249.3 / 905.1 |
| Scalar 1.2 | 164.2 / 146.4 | 1808.6 / 1612.1 | 2431.4 / 2123.6 |

## Full rewrite check

The four long formal dictations retained most of the input wording. A separate single pass used Velora’s Voice Edit template with no dictionary and each of the same four sources. Instructions requested a three-sentence executive update, a professional email, or an assistant prompt. The edit route passes no copy source. A second check used three rough spoken inputs with three custom prompts for the same tasks. Both checks are separate from the frozen comparison. Median word sequence similarity to the input was 0.994 for Edit and 0.361 for Rough (Python SequenceMatcher on whitespace words with autojunk off). Rough elicited substantial rewrites. Every DFlash2 variant diverged on two assistant prompts, at tokens 72 and 10. Q4 acceptance fell from 12.59 on Edit to 2.96 on Rough.

| Set | Worker | Exact | Accepted | Decode tok/s | Prefill | Decode | Wall |
|---|---|---:|---:|---:|---:|---:|---:|
| Edit | Scalar | 12/12 | — | 148.7 | 134.9 / 605.5 | 1353.9 / 1571.3 | 1573.2 / 1933.8 |
| Edit | Copy8 | 12/12 | — | 134.5 | 142.9 / 625.3 | 1416.6 / 1716.8 | 1642.9 / 2098.1 |
| Edit | Q4 | 12/12 | 12.59 | 593.8 | 119.6 / 433.8 | 341.8 / 357.5 | 467.2 / 741.9 |
| Edit | Q8 | 12/12 | 12.91 | 603.2 | 127.2 / 432.9 | 333.9 / 365.4 | 491.8 / 722.3 |
| Edit | Copy8 → Q4 | 12/12 | 12.59 | 585.6 | 120.0 / 452.2 | 343.7 / 360.6 | 475.8 / 793.5 |
| Edit | Copy8 → Q8 | 12/12 | 12.91 | 604.3 | 125.2 / 439.0 | 335.9 / 358.2 | 475.0 / 751.6 |
| Edit | Scalar 1.2 | 12/12 | — | 140.9 | 155.7 / 607.5 | 1407.9 / 1661.9 | 1659.9 / 1950.6 |
| Rough | Scalar | 9/9 | — | 205.0 | 33.6 / 55.4 | 290.1 / 463.8 | 328.7 / 496.8 |
| Rough | Copy8 | 9/9 | — | 183.8 | 46.2 / 58.2 | 293.2 / 569.9 | 333.1 / 616.7 |
| Rough | Q4 | 7/9 | 2.96 | 180.9 | 42.4 / 76.6 | 235.1 / 731.3 | 278.7 / 774.0 |
| Rough | Q8 | 7/9 | 3.04 | 202.6 | 37.4 / 70.5 | 237.7 / 644.1 | 311.2 / 682.1 |
| Rough | Copy8 → Q4 | 7/9 | 2.96 | 197.0 | 38.2 / 69.3 | 229.0 / 694.9 | 274.0 / 734.1 |
| Rough | Copy8 → Q8 | 7/9 | 3.04 | 204.4 | 39.8 / 67.7 | 227.3 / 677.4 | 293.6 / 717.9 |
| Rough | Scalar 1.2 | 9/9 | — | 175.3 | 39.1 / 63.6 | 312.2 / 592.7 | 344.3 / 632.6 |

## How to reproduce

Apple M4 Max, 32 GPU cores, 36 GiB, macOS 27.2.1, AC power. Apple Clang 21.0.0, CMake 4.4.3, Ninja 1.13.2. Release builds with embedded Metal. The verbose smoke run showed MTL0 offloading all 25 target layers and all six draft layers, with target features passed by device buffer.

- **Control.** Rebuilt [Velora’s worker](../../native/cleanup/worker.cpp) at `c1e6581` against its verified [source tree](../../native/cleanup/UPSTREAM.json), llama.cpp `4b77dee0524c64b8471869232e2958bd9589607d`. The downloaded archive had a different compressed hash but passed the full pinned tree hash. Timings cover the rebuilt CLI worker.
- **Candidate.** [llama.cpp v1.2.0](https://github.com/ggml-org/llama.cpp/tree/7b923e60af99239b876f33c192b736623ab573cf), verified tree `bc473bfeef897a8669fce79cd671541d5054288e939d36764d62eb26774b98c6`. A scratch worker used upstream `draft-dflash2`, 15 candidates in a single chain after a target anchor, 15 recurrent rollback slots, paired prefix snapshots and greedy target verification. Only verified positions fed the draft cache. In hybrid mode a valid [copy proposal](../../native/cleanup/copy_draft.h) of length 2–8 matching the anchor took priority. Both caches stayed live even on a copy hit. Scalar 1.2 used the same binary with speculation off.
- **Requests.** One native process at a time under `flock`, one request in flight. Context 32,768, bounded SWA, 512 batch and microbatch, four CPU threads, 99 GPU layers requested, prefix cache, thinking off, greedy CPU sampler, trace on, output ceiling 768 (512 on Rough), timeout 60 s. One excluded eight-token warm-up. Run the configurations in the first table from top to bottom, then bottom to top, restarting each worker and keeping request order fixed.
- **Timing.** Wall spans JSONL write to response line, excluding the Python supervisor and app. Prefill runs from worker entry through first target choice including rendering, cache work and synchronization. Decode is remaining worker time through state clear. Rate is total remaining non-EOS tokens divided by total decode seconds. Percentiles use linear interpolation. Load is median spawn to ready with warm OS caches and target SHA verification. RSS is maximum Darwin `wait4` high-water mark across the two processes in decimal MB, not total unified memory. Ordinary desktop activity continued. Treat small timing differences cautiously.

### Frozen inputs

Use [render_messages](../../training/cleanup/cleanup/__init__.py) in file order on [public_holdout_v1](../../training/cleanup/evaluation/public_holdout_v1.jsonl) then [qualification_v4](../../training/cleanup/evaluation/qualification_v4.jsonl). Only public fixtures and synthetic text were used.

- **A · Light.** All 99 non-romanized default rows, raw transcript supplied for copying.
- **B · Rewrite, Email and Prompt.** All five email rows with the built-in email prompt. For each of the first four qualification transcripts, alternate the formal tone instruction in default mode and the Agent prompt with instruction and exact-identifier options. The latter prepends “please turn this into a checklist and flag anything we still need to confirm ” to the transcript. Formal rewrites disable copying, as in [the engine](../../engine/src/velora_engine/server.py).
- **C · Notes.** Append the same closing decisions and assigned actions to those four transcripts. Use the single-pass meeting prompt and two structured summary variants without a copy source. Of 12 inputs in a scalar-only pilot, we kept all eight that produced 150–350 tokens (observed range 157–314). No candidate output informed selection. This measures generation, including outputs that did not follow the requested JSON schema.

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| Shipped `~/.velora/models/lfm3/model.gguf` | 1,099,627,136 | `1b3716520b13517485335da2aefbaeebe5d047173ab12f5b191e129e680eb1fa` |
| DFlash2 Q4_K_M | 206,208,736 | `1cc8d1243dbf03d7c3e11e29293f809db664dc3f54724a3561e2c30373569204` |
| DFlash2 Q8_0 | 368,525,024 | `0de5d36399e7d6a81f7c3329a211b6ff2164adb42638ec32d9c4f87947b505c0` |

Drafters matched the [LiquidAI revision](https://huggingface.co/LiquidAI/LFM3-1.7B-DFlash2-GGUF/tree/d061c25fbbc1c516a1e0ff077e0195bf860d2277) LFS records. Frozen request SHA-256 was `5d75e7834b52355a4429d89649279a85b0e7f8899a26fbd67dfa10dfba64a749`.

The local reproduction kit at `/tmp/velora-dflash2-bench/reproduce.zip` contains the scratch worker patch generator, exact inputs and harness. Extract in a fresh scratch directory and run `W=/path/to/isolated/velora bash repro.sh`. Kit SHA-256 is `e8e55d50e829eb0a6926f1f86fdf37959938dae27734ff9c8f9699063579daec`. The kit and raw measurements are outside Git.
