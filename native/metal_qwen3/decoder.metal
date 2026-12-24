#include <metal_stdlib>
#include <metal_simdgroup_matrix>
using namespace metal;

// Shared with Step in decoder.mm. Only the final reduction advances the cursor.
struct Step {
    uint position, capacity, slot, full;
    uint eosCount, invalid;
    uint2 range;
};

// Eight unsigned nibbles per uint, low nibble first. Start with a zero residual.
kernel void embed(device const uint *w, device const bfloat *s, device const bfloat *b,
                  device bfloat *x, device bfloat *delta, device const uint *ids,
                  constant Step &step, uint i [[thread_position_in_grid]]) {
    uint j = ids[step.slot] * 2048 + i;
    uint q = (w[j / 8] >> (4 * (j % 8))) & 15;
    x[i] = bfloat(q) * s[j / 64] + b[j / 64];
    delta[i] = 0;
}

// Each lane handles 16 contiguous inputs. Pair two rows per SIMD group,
// adjacent except for the gate and up projections, which are 6144 rows apart.
template <int K, int stride = 1>
inline bfloat2 gemv(device const ushort4 *w, device const bfloat *s, device const bfloat *b,
                    device const bfloat4 *x, uint row, uint lane) {
    float acc[2] = {};
    for (uint i = lane; i < K / 16; i += 32) {
        float4 inputs[4];
        float sum = 0;
        for (int j = 0; j < 4; ++j) {
            float4 a = float4(x[i * 4 + j]);
            sum += a.x + a.y + a.z + a.w;
            inputs[j] = a * float4(1, 1.f / 16, 1.f / 256, 1.f / 4096);
        }
        for (int r = 0; r < 2; ++r) {
            uint offset = (row + r * stride) * (K / 16) + i;
            ushort4 p = w[offset];
            float dotp = 0;
            for (int j = 0; j < 4; ++j) {
                float4 a = inputs[j];
                dotp += a.x * (p[j] & 15) + a.y * (p[j] & 240) + a.z * (p[j] & 3840) +
                        a.w * (p[j] & 61440);
            }
            acc[r] += float(s[offset / 4]) * dotp + sum * float(b[offset / 4]);
        }
    }
    return bfloat2(bfloat(simd_sum(acc[0])), bfloat(simd_sum(acc[1])));
}

#define MATVEC(NAME, K)                                                                            \
    kernel void NAME(device const ushort4 *w, device const bfloat *s, device const bfloat *b,      \
                     device const bfloat4 *x, device bfloat2 *y,                                   \
                     uint i [[thread_position_in_grid]]) {                                         \
        bfloat2 v = gemv<K>(w, s, b, x, 2 * (i / 32), i % 32);                                     \
        if (i % 32 == 0) y[i / 32] = v;                                                            \
    }
MATVEC(project, 2048)
MATVEC(down, 6144)

inline bfloat swiglu(bfloat gate, bfloat up) {
    bfloat e = bfloat(precise::exp(abs(float(gate))));
    bfloat p = bfloat(1) / (bfloat(1) + e);
    bfloat sig = bfloat(gate < 0 ? p : 1 - p);
    return (gate * sig) * up;
}

kernel void gate_up(device const ushort4 *w, device const bfloat *s, device const bfloat *b,
                    device const bfloat4 *x, device bfloat *y, uint i [[thread_position_in_grid]]) {
    bfloat2 v = gemv<2048, 6144>(w, s, b, x, i / 32, i % 32);
    if (i % 32 == 0) y[i / 32] = swiglu(v.x, v.y);
}

// Preserve both BF16 roundings before the next projection.
kernel void norm(device bfloat4 *x, device const bfloat4 *res, device const bfloat4 *w,
                 device bfloat4 *y, uint i [[thread_position_in_threadgroup]],
                 uint t [[threadgroup_position_in_grid]]) {
    x += t * 512;
    res += t * 512;
    y += t * 512;
    threadgroup float partial[16];
    bfloat4 a = x[i] + res[i];
    x[i] = a;
    float4 v = float4(a);
    float sum = simd_sum(dot(v, v));
    if (i % 32 == 0) partial[i / 32] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = simd_sum(i % 32 < 16 ? partial[i % 32] : 0.f);
    y[i] = bfloat4(v * precise::rsqrt(total / 2048 + 1e-6f)) * w[i];
}

// Split-half RoPE after per-head RMSNorm.
inline bfloat4 rotate(bfloat4 input, bfloat4 weight, uint position, uint lane) {
    float4 x = float4(input);
    float inv = precise::rsqrt(simd_sum(dot(x, x)) / 128 + 1e-6f);
    float4 a = float4(bfloat4(x * inv) * weight);
    float4 other = simd_shuffle_xor(a, 16);
    float4 out;
    for (uint d = 0; d < 4; ++d) {
        float theta =
            float(position) * exp2(-float((lane % 16) * 4 + d) * (19.931568569324174f / 64));
        float sn = fast::sin(theta), cs = fast::cos(theta);
        out[d] = lane < 16 ? a[d] * cs - other[d] * sn : other[d] * sn + a[d] * cs;
    }
    return bfloat4(out);
}

// One group per query head. Both groups sharing a KV head use local copies
// of the new K and V. Only the even head appends them for future steps.
kernel void attend(device const bfloat4 *qkv, device const bfloat4 *weights, device bfloat4 *kv,
                   device bfloat4 *out, constant Step &step,
                   uint h [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
                   uint s [[simdgroup_index_in_threadgroup]]) {
    threadgroup float2 parts[32];
    threadgroup float4 tmp[1024];
    threadgroup bfloat4 current[64];
    uint kh = h / 2, position = step.position, stride = step.capacity * 32;
    bfloat4 v = qkv[(24 + kh) * 32 + lane];
    if (s < 2) {
        uint i = (s ? 16 + kh : h) * 32 + lane;
        bfloat4 r = rotate(qkv[i], weights[s * 32 + lane], position, lane);
        current[s * 32 + lane] = r;
        if (s && !(h & 1)) {
            uint j = kh * stride + position * 32 + lane;
            kv[j] = r;
            kv[j + 8 * stride] = v;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Online softmax over 32 stripes, then a transposed reduction.
    float4 query = float4(current[lane]) * 0.08838834764831845f;
    float peak = -FLT_MAX, denom = 0;
    float4 value = 0;
    for (uint t = s; t <= position; t += 32) {
        uint idx = kh * stride + t * 32 + lane;
        bfloat4 key = t == position ? current[32 + lane] : kv[idx];
        float score = simd_sum(dot(query, float4(key)));
        float next = max(peak, score);
        float old = fast::exp(peak - next), prob = fast::exp(score - next);
        value = old * value + prob * float4(t == position ? v : kv[idx + 8 * stride]);
        denom = old * denom + prob;
        peak = next;
    }
    tmp[lane * 32 + s] = value;
    if (!lane) parts[s] = float2(peak, denom);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float2 p = parts[lane];
    float ratio = fast::exp(p.x - simd_max(p.x));
    float4 result = simd_sum(tmp[s * 32 + lane] * ratio) / simd_sum(p.y * ratio);
    if (!lane) out[h * 32 + s] = bfloat4(result);
}

// Eight SIMD groups yield one BF16 score and a local ID per 16 tokens.
// Compare after rounding and keep the smallest ID on ties, as in MLX.
kernel void project_head(device const ushort4 *w, device const bfloat *s, device const bfloat *b,
                         device const bfloat4 *x, device uint *blocks, device bfloat2 *logits,
                         constant Step &step, uint i [[thread_position_in_grid]],
                         uint tid [[thread_position_in_threadgroup]]) {
    threadgroup bfloat scores[8];
    threadgroup uint ids[8];
    bfloat2 v = gemv<2048>(w, s, b, x, 2 * (i / 32), i % 32);
    if (tid % 32 == 0) {
        if (step.full) logits[i / 32] = v;
        uint index = v.y > v.x;
        scores[tid / 32] = v[index];
        ids[tid / 32] = 2 * (tid / 32) + index;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        uint best = 0;
        for (int j = 1; j < 8; ++j)
            if (scores[j] > scores[best]) best = j;
        blocks[i / 256] = (uint(as_type<ushort>(scores[best])) << 16) | ids[best];
    }
}

// A best score that is not finite (NaN or overflowed logits) writes token 0,
// which embed can always read, and raises the flag the host turns into an error.
kernel void top1(device const uint *blocks, device uint *result, device Step &step,
                 device const int *eos, uint i [[thread_position_in_threadgroup]]) {
    threadgroup float scores[32];
    threadgroup uint ids[32];
    float best = -INFINITY;
    uint id = 0;
    for (uint j = i; j < 151936 / 16; j += 1024) {
        uint entry = blocks[j];
        float x = float(as_type<bfloat>(ushort(entry >> 16)));
        if (x > best) {
            best = x;
            id = 16 * j + (entry & 15);
        }
    }
    float m = simd_max(best);
    uint winner = simd_min(best == m ? id : UINT_MAX);
    if (i % 32 == 0) {
        scores[i / 32] = m;
        ids[i / 32] = winner;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < 32) {
        float v = scores[i];
        float top = simd_max(v);
        uint token = simd_min(v == top ? ids[i] : UINT_MAX);
        if (!i) {
            bool invalid = !isfinite(top) || token >= 151936;
            if (invalid) {
                token = 0;
                step.invalid = 1;
                step.range.y = 0;
            }
            ++step.position;
            result[++step.slot] = token;
            // Empty ranges make the remaining indirect executions no-ops.
            for (uint j = 0; j < step.eosCount; ++j)
                if (eos[j] == int(token)) step.range.y = 0;
        }
    }
}

// One SIMD lane owns adjacent columns of an 8x8 matrix fragment.
using Tile = simdgroup_float8x8;
inline ushort2 fragment_origin(ushort lane) {
    return ushort2((lane & 8) / 2 + 2 * (lane & 1), (lane & 16) / 4 + ((lane >> 1) & 3));
}

// Fused QKV has two narrower K/V projections. Preserve the number and
// accumulation order of their float partials even when dispatched together.
struct Shape {
    uint cols, rows, parts, kvParts;
};
inline uint partitions(constant Shape &shape, uint col) {
    return shape.cols == 4096 && col >= 2048 ? shape.kvParts : shape.parts;
}

// Four SIMD groups cover a 32x32 tile. Stage one group of 64 input columns
// and its affine Q4 weights at a time.
template <int K>
inline void multiply(device const uint *w, device const bfloat *scale, device const bfloat *bias,
                     device const bfloat4 *x, device bfloat *y, constant Shape &shape,
                     threadgroup bfloat *inputs, threadgroup bfloat *weights, uint3 g, ushort tid) {
    constexpr int pitch = 64;
    ushort2 loc = fragment_origin(tid % 32);
    uint row = g.y * 32, col = g.x * 32;
    uint my = (tid / 64) * 16 + loc.y, nx = (tid / 32 % 2) * 16 + loc.x;
    uint parts = partitions(shape, col);
    if (g.z >= parts) return;
    uint section = K / parts;
    Tile z[2][2];
    for (int a = 0; a < 2; ++a)
        for (int b = 0; b < 2; ++b)
            z[a][b] = make_filled_simdgroup_matrix<float, 8, 8>(0);

    for (uint k = section * g.z; k < section * (g.z + 1); k += 64) {
        // Issue device loads before the barrier protecting the reused tile.
        uint r = tid / 8, d = (tid % 8) * 8;
        uint off = (col + r) * K + k + d;
        uint words[2] = {w[off / 8], w[off / 8 + 16 * K / 8]};
        float sc[2] = {float(scale[off / 64]), float(scale[off / 64 + 16 * K / 64])};
        float bs[2] = {float(bias[off / 64]), float(bias[off / 64 + 16 * K / 64])};
        bfloat4 values[4];
        for (int j = 0; j < 4; j++)
            values[j] = x[((row + tid / 16 + j * 8) * K + k) / 4 + tid % 16];
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int j = 0; j < 2; j++) {
            for (int t = 0; t < 8; t += 4) {
                uint4 q = (uint4(words[j] >> (4 * t)) >> uint4(0, 4, 8, 12)) & 15;
                *(threadgroup bfloat4 *)(weights + (r + j * 16) * pitch + d + t) =
                    bfloat4(float4(q) * sc[j] + bs[j]);
            }
        }
        for (int j = 0; j < 4; j++)
            *(threadgroup bfloat4 *)(inputs + (tid / 16 + j * 8) * pitch + tid % 16 * 4) =
                values[j];
        threadgroup_barrier(mem_flags::mem_threadgroup);
#pragma clang loop unroll(full)
        for (int t = 0; t < 64; t += 8) {
            simdgroup_bfloat8x8 left[2], right[2];
            for (int j = 0; j < 2; ++j) {
                uint p = (my + 8 * j) * pitch + t + loc.x;
                uint q = (nx + 8 * j) * pitch + t + loc.y;
                left[j].thread_elements()[0] = inputs[p];
                left[j].thread_elements()[1] = inputs[p + 1];
                right[j].thread_elements()[0] = weights[q];
                right[j].thread_elements()[1] = weights[q + pitch];
            }
            for (int a = 0; a < 2; ++a)
                for (int b = 0; b < 2; ++b)
                    simdgroup_multiply_accumulate(z[a][b], left[a], right[b], z[a][b]);
        }
    }
    for (int a = 0; a < 2; ++a) {
        for (int b = 0; b < 2; ++b) {
            uint off = (row + my + a * 8) * shape.cols + col + nx + b * 8;
            for (int j = 0; j < 2; ++j) {
                float value = z[a][b].thread_elements()[j];
                if (shape.kvParts == 1)
                    y[off + j] = bfloat(value);
                else
                    ((device float *)y)[g.z * shape.cols * shape.rows + off + j] = value;
            }
        }
    }
}

#define GEMM(NAME, K)                                                                              \
    kernel void NAME(device const uint *w, device const bfloat *scale, device const bfloat *bias,  \
                     device const bfloat4 *x, device bfloat *y, constant Shape &shape,             \
                     uint3 g [[threadgroup_position_in_grid]],                                     \
                     ushort tid [[thread_index_in_threadgroup]]) {                                 \
        threadgroup bfloat inputs[32 * 64], weights[32 * 64];                                      \
        multiply<K>(w, scale, bias, x, y, shape, inputs, weights, g, tid);                         \
    }
GEMM(prefill_project, 2048)
GEMM(prefill_down, 6144)

kernel void join_segments(device const float4 *partial, device bfloat4 *y, constant Shape &shape,
                          uint i [[thread_position_in_grid]]) {
    uint parts = partitions(shape, 4 * i % shape.cols);
    float4 v = partial[i];
    for (uint j = 1; j < parts; ++j)
        v += partial[i + j * shape.cols * shape.rows / 4];
    y[i] = bfloat4(v);
}

kernel void prefill_rope(device const bfloat4 *qkv, device const bfloat4 *weights,
                         device bfloat4 *q, device bfloat4 *kv, constant Step &step,
                         uint i [[thread_position_in_grid]]) {
    uint h = (i / 32) % 24, lane = i % 32, t = i / (24 * 32);
    uint off = t * 1024 + h * 32 + lane;
    bfloat4 r = t >= step.position ? bfloat4(0)
                                   : rotate(qkv[off], weights[(h < 16 ? 0 : 32) + lane], t, lane);
    if (h < 16)
        q[(t * 16 + h) * 32 + lane] = r;
    else {
        uint j = ((h - 16) * step.capacity + t) * 32 + lane;
        kv[j] = r;
        kv[j + 8 * step.capacity * 32] = t >= step.position ? bfloat4(0) : qkv[off + 8 * 32];
    }
}

kernel void prefill_swiglu(device const bfloat *gate, device bfloat *out,
                           uint i [[thread_position_in_grid]]) {
    uint j = i + i / 6144 * 6144;
    out[i] = swiglu(gate[j], gate[j + 6144]);
}

// A SIMD group computes eight query positions against 16 keys at a time.
// Keep the row sum in float and combine fragments in the same order as MLX.
kernel void prefill_attend(device const bfloat *q, device const bfloat *kv, device bfloat *out,
                           constant Step &step, uint2 g [[threadgroup_position_in_grid]],
                           ushort i [[thread_index_in_threadgroup]]) {
    ushort2 loc = fragment_origin(i % 32);
    uint h = g.x, t = g.y * 32 + (i / 32) * 8;
    uint qi = (t + loc.y) * 2048 + h * 128 + loc.x;
    uint base = (h / 2) * step.capacity * 128;
    Tile z[16], a[16];
    for (int d = 0; d < 16; ++d) {
        z[d] = make_filled_simdgroup_matrix<float, 8, 8>(0);
        a[d].thread_elements()[0] = float(q[qi + d * 8]);
        a[d].thread_elements()[1] = float(q[qi + d * 8 + 1]);
    }
    float peak = -FLT_MAX, denom = 0;
    for (uint k = 0; k <= t; k += 16) {
        Tile scores[2];
        for (int f = 0; f < 2; ++f) {
            scores[f] = make_filled_simdgroup_matrix<float, 8, 8>(0);
            for (int d = 0; d < 16; ++d) {
                uint ki = base + (k + f * 8 + loc.x) * 128 + d * 8 + loc.y;
                Tile key;
                key.thread_elements()[0] = float(kv[ki]);
                key.thread_elements()[1] = float(kv[ki + 128]);
                simdgroup_multiply_accumulate(scores[f], a[d], key, scores[f]);
            }
        }
        float next = peak;
        for (int f = 0; f < 2; ++f) {
            float p = -FLT_MAX;
            for (int j = 0; j < 2; ++j) {
                float val = scores[f].thread_elements()[j] * (0.08838834764831845f * M_LOG2E_F);
                if (k + f * 8 + loc.x + j > t + loc.y) val = -FLT_MAX;
                scores[f].thread_elements()[j] = val;
                p = max(p, val);
            }
            p = max(p, simd_shuffle_xor(p, 1));
            next = max(next, max(p, simd_shuffle_xor(p, 8)));
        }
        float old = fast::exp2(peak - next), total = 0;
        for (int f = 0; f < 2; ++f) {
            for (int j = 0; j < 2; ++j)
                scores[f].thread_elements()[j] = fast::exp2(scores[f].thread_elements()[j] - next);
            float p = scores[f].thread_elements()[0] + scores[f].thread_elements()[1];
            p += simd_shuffle_xor(p, 1);
            total += p + simd_shuffle_xor(p, 8);
        }
        denom = denom * old + total;
        peak = next;
        for (int d = 0; d < 16; ++d) {
            for (int j = 0; j < 2; ++j)
                z[d].thread_elements()[j] *= old;
            for (int f = 0; f < 2; ++f) {
                uint vi =
                    base + 8 * step.capacity * 128 + (k + 8 * f + loc.y) * 128 + d * 8 + loc.x;
                Tile value;
                value.thread_elements()[0] = float(kv[vi]);
                value.thread_elements()[1] = float(kv[vi + 1]);
                simdgroup_multiply_accumulate(z[d], scores[f], value, z[d]);
            }
        }
    }
    for (int d = 0; d < 16; ++d)
        for (int j = 0; j < 2; ++j)
            out[qi + d * 8 + j] = bfloat(z[d].thread_elements()[j] / denom);
}
