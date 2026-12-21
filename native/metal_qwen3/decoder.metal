#include <metal_stdlib>
using namespace metal;

// The checkpoint packs eight unsigned nibbles per uint, low nibble first.
kernel void embed(device const uint *w, device const bfloat *s, device const bfloat *b,
                  device bfloat *x, device const uint *ids, constant uint &slot, uint i [[thread_position_in_grid]]) {
    // The slot may hold a token the host has not checked yet (the next step is
    // queued before the previous one is read back). Never index past the table.
    uint j = min(ids[slot], 151935u) * 2048 + i;
    uint q = (w[j / 8] >> (4 * (j % 8))) & 15;
    x[i] = bfloat(q) * s[j / 64] + b[j / 64];
}

// Each lane handles 16 contiguous inputs and reuses them for four outputs.
// Accumulate the affine bias once per lane instead of dequantizing a matrix.
template<int K>
inline void gemv(device const ushort4 *w, device const bfloat *s, device const bfloat *b,
                 device const bfloat4 *x, device bfloat *y, uint row, uint lane) {
    float acc[4] = {};
    for (uint i = lane; i < K / 16; i += 32) {
        float4 inputs[4];
        float sum = 0;
        for (int j = 0; j < 4; ++j) {
            float4 a = float4(x[i * 4 + j]);
            sum += a.x + a.y + a.z + a.w;
            inputs[j] = a * float4(1, 1.f/16, 1.f/256, 1.f/4096);
        }
        for (int r = 0; r < 4; ++r) {
            uint offset = (row + r) * (K / 16) + i;
            ushort4 p = w[offset];
            float dotp = 0;
            for (int j = 0; j < 4; ++j) {
                float4 a = inputs[j];
                dotp += a.x * (p[j] & 15) + a.y * (p[j] & 240)
                      + a.z * (p[j] & 3840) + a.w * (p[j] & 61440);
            }
            acc[r] += float(s[offset / 4]) * dotp + sum * float(b[offset / 4]);
        }
    }
    for (int r = 0; r < 4; ++r) {
        float v = simd_sum(acc[r]);
        if (lane == 0) y[row+r] = bfloat(v);
    }
}

#define MATVEC(NAME, K) \
kernel void NAME(device const ushort4 *w, device const bfloat *s, device const bfloat *b, \
                 device const bfloat4 *x, device bfloat *y, uint i [[thread_position_in_grid]]) { \
    gemv<K>(w,s,b,x,y,4 * (i/32),i%32); \
}
MATVEC(project, 2048)
MATVEC(down, 6144)

// Fold the residual into the following RMSNorm, preserving both BF16 roundings.
kernel void norm(device bfloat4 *x, device const bfloat4 *res, device const bfloat4 *w,
                 device bfloat4 *y, constant uint &add,
                 uint i [[thread_position_in_threadgroup]]) {
    threadgroup float partial[16];
    bfloat4 a = x[i];
    if (add) {
        a += res[i];
        x[i] = a;
    }
    float4 v = float4(a);
    float sum = simd_sum(dot(v,v));
    if (i%32 == 0) partial[i/32] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = simd_sum(i%32 < 16 ? partial[i%32] : 0.f);
    y[i] = bfloat4(v * precise::rsqrt(total / 2048 + 1e-6f)) * w[i];
}

// One SIMD group per query/key head. Split-half RoPE and write the new KV
// position directly into the reserved cache, without reallocating past state.
kernel void rotate_kv(device const bfloat4 *qkv, device const bfloat4 *weights,
                      device bfloat4 *q, device bfloat4 *kv, constant uint2 &pos,
                      uint i [[thread_position_in_grid]]) {
    uint h = i / 32, lane = i % 32;
    float4 x = float4(qkv[i]);
    float inv = precise::rsqrt(simd_sum(dot(x,x)) / 128 + 1e-6f);
    float4 a = float4(bfloat4(x * inv) * weights[(h < 16 ? 0 : 32) + lane]);
    float4 other = simd_shuffle_xor(a, 16);
    uint j = ((h - 16) * pos.y + pos.x) * 32 + lane;
    float4 out;
    for (uint d = 0; d < 4; ++d) {
        float theta = float(pos.x) * exp2(-float((lane%16)*4+d) * (19.931568569324174f/64));
        float sn = fast::sin(theta), cs = fast::cos(theta);
        out[d] = lane < 16 ? a[d]*cs - other[d]*sn : other[d]*sn + a[d]*cs;
    }
    if (h < 16) q[i] = bfloat4(out);
    else {
        kv[j] = bfloat4(out);
        kv[j + 8 * pos.y * 32] = qkv[i + 8*32];
    }
}

// Parallel online softmax. Each SIMD group takes every 32nd position,
// then a transposed reduction combines the 32 independent partials.
kernel void attend(device const bfloat4 *q, device const bfloat4 *kv, device bfloat4 *out,
                   constant uint2 &pos, uint h [[threadgroup_position_in_grid]],
                   uint lane [[thread_index_in_simdgroup]], uint s [[simdgroup_index_in_threadgroup]]) {
    threadgroup float2 parts[32];
    threadgroup float4 tmp[1024];
    float4 query = float4(q[h*32 + lane]) * 0.08838834764831845f;
    float peak = -FLT_MAX, denom = 0;
    float4 value = 0;
    for (uint t = s; t <= pos.x; t += 32) {
        uint idx = (h/2 * pos.y + t)*32 + lane;
        float score = simd_sum(dot(query, float4(kv[idx])));
        float next = max(peak,score);
        float old = fast::exp(peak-next), prob = fast::exp(score-next);
        value = old * value + prob * float4(kv[idx + 8*pos.y*32]);
        denom = old * denom + prob;
        peak = next;
    }
    tmp[lane*32+s] = value;
    if (!lane) parts[s] = float2(peak,denom);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float2 p = parts[lane];
    float ratio = fast::exp(p.x - simd_max(p.x));
    float4 result = simd_sum(tmp[s*32+lane] * ratio) / simd_sum(p.y * ratio);
    if (!lane) out[h*32+s] = bfloat4(result);
}

kernel void swiglu(device const bfloat *projections, device bfloat *out,
                   uint i [[thread_position_in_grid]]) {
    bfloat x = projections[i];
    bfloat e = bfloat(precise::exp(abs(float(x))));
    bfloat p = bfloat(1) / (bfloat(1) + e);
    bfloat sig = bfloat(x < 0 ? p : 1 - p);
    out[i] = (x * sig) * projections[6144 + i];
}

// The host keeps the next step queued, and that step's embed reads this slot
// on the GPU before the CPU sees it. So this always writes a valid token ID.
// When the best logit is not finite (NaN or overflowed logits) it writes token
// 0 and raises the slot's flag, which the host turns into an error.
// FLAG_BASE is maxTokens + 1 in decoder.mm.
#define FLAG_BASE 8193
kernel void top1(device const bfloat *logits, device uint *result, constant uint &slot,
                 uint i [[thread_position_in_threadgroup]]) {
    threadgroup float scores[32];
    threadgroup uint ids[32];
    float best = -INFINITY;
    uint id = 0;
    for (uint j = i; j < 151936; j += 1024) {
        float x = float(logits[j]);
        if (x > best) { best = x; id = j; }
    }
    float m = simd_max(best);
    uint winner = simd_min(best == m ? id : UINT_MAX);
    if (i % 32 == 0) { scores[i/32] = m; ids[i/32] = winner; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < 32) {
        float v = scores[i];
        float top = simd_max(v);
        uint token = simd_min(v == top ? ids[i] : UINT_MAX);
        bool invalid = !isfinite(top) || token >= 151936;
        if (!i) {
            result[slot+1] = invalid ? 0 : token;
            result[FLAG_BASE + slot] = invalid ? 1 : 0;
        }
    }
}
