#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// One serial decoder per worker: never call into one handle from two threads
// at once. All pointers except the handle are borrowed.
// Weights and compiled kernels are retained until qasr_destroy.
// Use the Qwen3-ASR-1.7B-4bit affine G64 snapshot. Paths are UTF-8.
// Creation returns NULL on error. qasr_error returns the calling thread's
// last error string, valid until that thread's next failing call.
// qasr_destroy(NULL) is a no-op. No call lets an exception cross this ABI.
void *qasr_create(const char *snapshot, const char *shader_path);
const char *qasr_error(void);
void qasr_destroy(void *decoder);

// Prefill a prompt from contiguous BF16 [prompt_length, 2048] embeddings.
// Use 17..32768 positions and reserve 1..8192 further steps. Returns the next
// token or -1 on error. Optional outputs receive a copy of the KV below and
// 151936 BF16 logits.
// The prefix stays resident for qasr_decode until another prefill or KV
// import, or until a decode releases it (see below).
int qasr_prefill(void *decoder, const uint16_t *embeddings, int prompt_length, int limit,
                 uint16_t *kv, uint16_t *logits);

// KV is contiguous BF16 [28, 2, 8, prompt_length, 128], K then V.
// 1 <= prompt_length <= 32768, 1 <= limit <= 8192. Provide at least one EOS ID.
// For a resident prefix pass NULL and 0 instead of KV and prompt_length.
// `first` is the token after that prefix: the one selected at prefill, or the
// prompt's own last token when it was held back. Reserve limit int32s in tokens.
// Returns the token count (including first, excluding EOS)
// or -1 on error. Optional logits receive 151936 BF16s from the last step.
// Normal generation also stops on a short exact cycle after first (>=8 copies,
// >=24 IDs). The triggering IDs are included for recovery. Logit probes are
// unchanged.
// A step whose logits are not finite, or whose token is outside the
// vocabulary, fails with "Invalid predicted token ID" instead of continuing.
// The same holds for qasr_prefill. Every queued GPU command has finished when
// a call returns, on success or error. Scratch above 2048 KV positions or 1024
// prefill rows is released before qasr_decode returns, with its prefix.
int qasr_decode(void *decoder, const uint16_t *kv, int prompt_length, int first, const int *eos,
                int eos_count, int *tokens, int limit, uint16_t *logits);
#ifdef __cplusplus
}
#endif
