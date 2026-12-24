#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "decoder.h"
#include <algorithm>
#include <array>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Buffer = id<MTLBuffer>;
using Pipeline = id<MTLComputePipelineState>;
using std::string;
thread_local string error;
constexpr int layers = 28, vocab = 151936, maxTokens = 8192;
constexpr int headDim = 128, kvHeads = 8, kvPlanes = 2 * kvHeads;
constexpr size_t bytesPerPlane = headDim * sizeof(uint16_t);
// Scratch kept between calls. A longer one-off clip frees its buffers on return.
constexpr uint32_t idleCapacity = 2048, idleRows = 1024;
// Steps per GPU command buffer. 8 to 64 decode equally fast on an M4 Max, and
// a short buffer keeps a slower GPU free to draw between them.
constexpr int batchSteps = 16;
// Prompt rows times layers per prefill command buffer, for the same reason: a
// 150 s clip in one buffer could hold a base M1 past the GPU's time limit.
constexpr uint32_t rowsPerBuffer = 2048;
void require(bool ok, const string &message) {
    if (!ok)
        throw std::runtime_error(message);
}
NSString *ns(const char *s) { return [NSString stringWithUTF8String:s]; }
string describe(NSError *e) {
    const char *text = e.localizedDescription.UTF8String;
    return text ? text : "Metal command failed";
}
// Keep the triggering IDs so the caller can recover this audio span. Require
// eight complete cycles and at least 24 IDs, matching Python's loop_cut.
bool repeating(const int *ids, int n) {
    if (n < 24)
        return false;
    for (int width = 1; width <= 16 && width * 8 <= n; ++width) {
        if (ids[n - 1] != ids[n - 1 - width])
            continue;
        int start = n - width * std::max(8, (24 + width - 1) / width);
        if (start >= 0 && std::equal(ids + start, ids + n - width, ids + start + width))
            return true;
    }
    return false;
}
struct Linear {
    Buffer weight, scales, biases;
};
struct Layer {
    Buffer input, post, qk;
    Linear qkv, out, gate_up, down;
};

// Read only the decoder, coalescing rows of projections with a common input.
// No Python tensor objects or float weight expansion in this path.
struct Snapshot {
    id<MTLDevice> device;
    NSData *file;
    NSDictionary *index;
    size_t start;
    Snapshot(id<MTLDevice> gpu, NSString *path) : device(gpu) {
        file = [NSData
            dataWithContentsOfFile:[path stringByAppendingPathComponent:@"model.safetensors"]
                           options:NSDataReadingMappedIfSafe
                             error:nil];
        require(file.length >= 8, "Missing model.safetensors");
        uint64_t size;
        memcpy(&size, file.bytes, 8);
        require(size <= file.length - 8 && size <= 100000000, "Invalid safetensors header");
        start = size + 8;
        index = [NSJSONSerialization JSONObjectWithData:[file subdataWithRange:NSMakeRange(8, size)]
                                                options:0
                                                  error:nil];
        require([index isKindOfClass:NSDictionary.class], "Invalid safetensors index");
    }
    Buffer tensor(const string &prefix, std::initializer_list<std::pair<string, int>> names,
                  const string &suffix, int cols = 0, bool packed = false) {
        int rows = 0;
        for (const auto &entry : names)
            rows += entry.second;
        size_t stride = (packed ? 4 : 2) * std::max(1, cols);
        Buffer buf = [device newBufferWithLength:stride * rows
                                         options:MTLResourceStorageModeShared];
        require(buf != nil, "Weight allocation failed");
        char *dest = (char *)buf.contents;
        for (const auto &[name, n] : names) {
            string key = prefix + name + "." + suffix;
            NSDictionary *t = index[ns(key.c_str())];
            require([t isKindOfClass:NSDictionary.class], "Missing tensor " + key);
            NSArray *range = t[@"data_offsets"];
            NSArray *shape = cols ? @[ @(n), @(cols) ] : @[ @(n) ];
            require([t[@"dtype"] isEqual:(packed ? @"U32" : @"BF16")] &&
                        [t[@"shape"] isEqual:shape] && [range isKindOfClass:NSArray.class] &&
                        range.count == 2 && [range[0] isKindOfClass:NSNumber.class] &&
                        [range[1] isKindOfClass:NSNumber.class],
                    "Unexpected tensor " + key);
            size_t a = [range[0] unsignedLongLongValue], b = [range[1] unsignedLongLongValue];
            require(a <= b && b <= file.length - start && b - a == stride * n,
                    "Invalid range " + key);
            memcpy(dest, (const char *)file.bytes + start + a, b - a);
            dest += b - a;
        }
        return buf;
    }
    Linear matrix(const string &prefix, std::initializer_list<std::pair<string, int>> names,
                  int width = 2048) {
        return {tensor(prefix, names, "weight", width / 8, true),
                tensor(prefix, names, "scales", width / 64),
                tensor(prefix, names, "biases", width / 64)};
    }
};

// Shared with decoder.metal. The execution range is read directly by Metal.
struct Step {
    uint32_t position, capacity, slot, full;
    uint32_t eosCount, invalid;
    MTLIndirectCommandBufferExecutionRange range;
};

struct Decoder {
    static constexpr uint32_t commandCount = 4 + 7 * layers;
    id<MTLIndirectCommandBuffer> commands;
    std::vector<id<MTLResource>> resources;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> queue = [device newCommandQueue];
    Pipeline embed, project, down, norm, attention, gateUp, projectHead, top1;
    Pipeline preProject, preDown, preRope, preAttention, preSwiGLU, join;
    Linear head;
    std::array<Layer, layers> blocks;
    Buffer final_norm, x, normalized, qkv, attn, delta, activation;
    Buffer cache, logits, winners, result, state, stops;
    Buffer partials;
    uint32_t capacity = 0, maxRows = 0, resident = 0;

    Buffer allocate(size_t elements) {
        Buffer buf = [device newBufferWithLength:elements * 2 options:MTLResourceStorageModeShared];
        require(buf != nil, "Metal buffer allocation failed");
        return buf;
    }
    Decoder(NSString *path, NSString *shader) {
        require(queue != nil, "Metal unavailable");
        NSString *source = [NSString stringWithContentsOfFile:shader
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
        require(source != nil, "Cannot read decoder.metal");
        NSError *err = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        // BF16 rounding changes the next token if the compiler reassociates reductions.
        if (@available(macOS 15.0, *)) {
            options.mathMode = MTLMathModeSafe;
        } else {
            options.fastMathEnabled = NO;
        }
        auto lib = [device newLibraryWithSource:source options:options error:&err];
        if (!lib)
            throw std::runtime_error(describe(err));
        // Ask for the threadgroup size used below, and refuse a GPU that cannot
        // run it: an oversized dispatch is undefined. The caller falls back to MLX.
        auto compile = [&](NSString *name, NSUInteger threads) {
            NSError *reason = nil;
            auto fn = [lib newFunctionWithName:name];
            require(fn != nil, "Missing Metal kernel");
            auto desc = [MTLComputePipelineDescriptor new];
            desc.computeFunction = fn;
            desc.supportIndirectCommandBuffers = YES;
            desc.maxTotalThreadsPerThreadgroup = threads;
            auto p = [device newComputePipelineStateWithDescriptor:desc
                                                           options:MTLPipelineOptionNone
                                                        reflection:nil
                                                             error:&reason];
            if (!p)
                throw std::runtime_error(describe(reason));
            require(p.maxTotalThreadsPerThreadgroup >= threads && p.threadExecutionWidth == 32,
                    "Metal kernel does not fit this GPU");
            return p;
        };
        preProject = compile(@"prefill_project", 128);
        preDown = compile(@"prefill_down", 128);
        preRope = compile(@"prefill_rope", 128);
        preAttention = compile(@"prefill_attend", 128);
        preSwiGLU = compile(@"prefill_swiglu", 256);
        join = compile(@"join_segments", 256);
        embed = compile(@"embed", 256);
        project = compile(@"project", 64);
        down = compile(@"down", 64);
        norm = compile(@"norm", 512);
        attention = compile(@"attend", 1024);
        gateUp = compile(@"gate_up", 32);
        projectHead = compile(@"project_head", 256);
        top1 = compile(@"top1", 1024);
        Snapshot weights(device, path);
        head = weights.matrix("model.", {{"embed_tokens", vocab}});
        final_norm = weights.tensor("model.", {{"norm", 2048}}, "weight");
        for (int i = 0; i < layers; ++i) {
            string p = "model.layers." + std::to_string(i) + ".";
            auto &l = blocks[i];
            l.input = weights.tensor(p, {{"input_layernorm", 2048}}, "weight");
            l.post = weights.tensor(p, {{"post_attention_layernorm", 2048}}, "weight");
            l.qk = weights.tensor(p + "self_attn.", {{"q_norm", 128}, {"k_norm", 128}}, "weight");
            l.qkv = weights.matrix(p + "self_attn.",
                                   {{"q_proj", 2048}, {"k_proj", 1024}, {"v_proj", 1024}});
            l.out = weights.matrix(p + "self_attn.", {{"o_proj", 2048}});
            l.gate_up = weights.matrix(p + "mlp.", {{"gate_proj", 6144}, {"up_proj", 6144}});
            l.down = weights.matrix(p + "mlp.", {{"down_proj", 2048}}, 6144);
        }
        // QKV has at most 512 rows across K partitions, including tile padding.
        partials = allocate(2 * 4096 * 512);
        logits = allocate(vocab);
        winners = allocate(2 * (vocab / 16));
        state = allocate(sizeof(Step) / sizeof(uint16_t));
        stops = allocate(2 * vocab);
        result = allocate(2 * (maxTokens + 1)); // one int32 per input and the final prediction
    }

    // Re-record one serial step only when a bound buffer needs to grow.
    void reserve(uint32_t needed, uint32_t rows = 1) {
        if (needed <= capacity && rows <= maxRows)
            return;
        uint32_t size = std::max(capacity, (needed + 255) & ~255u);
        bool grow = size > capacity;
        capacity = 0;
        if (rows > maxRows) {
            x = allocate(rows * 2048);
            normalized = allocate(rows * 2048);
            qkv = allocate(rows * 12288);
            attn = allocate(rows * 2048);
            delta = allocate(rows * 2048);
            activation = allocate(rows * 6144);
            maxRows = rows;
        }
        if (grow)
            cache = allocate(size_t(layers) * kvPlanes * headDim * size);

        auto desc = [MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes = MTLIndirectCommandTypeConcurrentDispatch;
        desc.inheritPipelineState = NO;
        desc.inheritBuffers = NO;
        desc.maxKernelBufferBindCount = 7;
        auto icb = [device newIndirectCommandBufferWithDescriptor:desc
                                                  maxCommandCount:commandCount
                                                          options:MTLResourceStorageModeShared];
        require(icb != nil, "Indirect command buffer unavailable");
        uint32_t index = 0;
        resources.clear();
        auto dispatch = [&](Pipeline p, std::initializer_list<Buffer> buffers, int groups,
                            int threads, size_t cacheOffset = 0) {
            auto cmd = [icb indirectComputeCommandAtIndex:index++];
            [cmd setComputePipelineState:p];
            int binding = 0;
            for (Buffer buf : buffers) {
                resources.push_back(buf);
                [cmd setKernelBuffer:buf offset:buf == cache ? cacheOffset : 0 atIndex:binding++];
            }
            [cmd setBarrier];
            [cmd concurrentDispatchThreadgroups:MTLSizeMake(groups, 1, 1)
                          threadsPerThreadgroup:MTLSizeMake(threads, 1, 1)];
        };
        dispatch(embed, {head.weight, head.scales, head.biases, x, delta, result, state}, 8, 256);
        for (int i = 0; i < layers; ++i) {
            auto &l = blocks[i];
            size_t offset = size_t(i) * size * kvPlanes * bytesPerPlane;
            dispatch(norm, {x, delta, l.input, normalized}, 1, 512);
            dispatch(project, {l.qkv.weight, l.qkv.scales, l.qkv.biases, normalized, qkv}, 4096 / 4,
                     64);
            dispatch(attention, {qkv, l.qk, cache, attn, state}, 16, 1024, offset);
            dispatch(project, {l.out.weight, l.out.scales, l.out.biases, attn, delta}, 2048 / 4,
                     64);
            dispatch(norm, {x, delta, l.post, normalized}, 1, 512);
            auto &g = l.gate_up;
            dispatch(gateUp, {g.weight, g.scales, g.biases, normalized, activation}, 6144, 32);
            dispatch(down, {l.down.weight, l.down.scales, l.down.biases, activation, delta},
                     2048 / 4, 64);
        }
        dispatch(norm, {x, delta, final_norm, normalized}, 1, 512);
        dispatch(projectHead,
                 {head.weight, head.scales, head.biases, normalized, winners, logits, state},
                 vocab / 16, 256);
        dispatch(top1, {winners, result, state, stops}, 1, 1024);
        require(index == commandCount, "Unexpected decode command count");
        commands = icb;
        capacity = size;
    }

    // Release oversized scratch on any exit from a call, thrown or not. Every
    // command buffer has completed by then: both callers wait for theirs.
    struct Shrink {
        Decoder &d;
        ~Shrink() {
            if (d.capacity <= idleCapacity && d.maxRows <= idleRows)
                return;
            d.commands = nil;
            d.resources.clear();
            d.cache = d.x = d.normalized = d.qkv = d.attn = d.delta = d.activation = nil;
            d.capacity = d.maxRows = d.resident = 0;
        }
    };

    // Command buffers committed in order on the one queue, so the last finishes
    // last. Waits on any exit: Metal never uses a buffer after a call returns.
    struct Submitted {
        std::vector<id<MTLCommandBuffer>> buffers;
        ~Submitted() {
            if (!buffers.empty())
                [buffers.back() waitUntilCompleted];
        }
        void finish() {
            [buffers.back() waitUntilCompleted];
            for (id<MTLCommandBuffer> cb : buffers)
                if (cb.error)
                    throw std::runtime_error(describe(cb.error));
        }
    };

    void execute(int count) {
        @autoreleasepool {
            auto cb = [queue commandBuffer];
            auto enc = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
            require(cb != nil && enc != nil, "Command encoder unavailable");
            [enc useResources:resources.data()
                        count:resources.size()
                        usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            for (int i = 0; i < count; ++i) {
                if (i)
                    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
                [enc executeCommandsInBuffer:commands
                              indirectBuffer:state
                        indirectBufferOffset:offsetof(Step, range)];
            }
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error)
                throw std::runtime_error(describe(cb.error));
        }
    }

    // Pack narrow projections into enough K partitions to fill the GPU.
    // Each partition spans whole 64-column quantization groups. Matching
    // MLX's float reduction order matters even when the first token agrees.
    static uint32_t partitions(uint32_t rows, uint32_t cols, uint32_t width) {
        uint32_t count = std::max(1u, 512 / ((rows / 32) * (cols / 32)));
        while (width % (count * 64))
            --count;
        return count;
    }

    void copyCache(int length, const uint16_t *input, uint16_t *output) {
        auto base = (uint16_t *)cache.contents;
        for (int i = 0; i < layers * kvPlanes; ++i) {
            auto plane = base + size_t(i) * capacity * headDim;
            size_t offset = size_t(i) * length * headDim;
            if (input)
                memcpy(plane, input + offset, length * bytesPerPlane);
            else
                memcpy(output + offset, plane, length * bytesPerPlane);
        }
    }

    int prefill(const uint16_t *input, int length, int limit, uint16_t *saved, uint16_t *scores) {
        resident = 0;
        // MLX uses different Q4 reductions for 16 or fewer positions. Even
        // a subsecond recording produces 28 positions in a complete prompt.
        require(length >= 17 && length <= 32768, "Expected 17 to 32768 prefill positions");
        require(input && limit > 0 && limit <= maxTokens, "Invalid prefill arguments");
        uint32_t n = length, rows = (n + 31) & ~31u;
        reserve(n + limit, rows);
        memcpy(x.contents, input, n * 4096);
        memset(delta.contents, 0, n * 4096);
        // Matrix tiles include the last partial row block, attention masks it.
        memset((char *)normalized.contents + n * 4096, 0, (rows - n) * 4096);
        *(Step *)state.contents = {n, capacity, 0, scores != nullptr, 0, 0, {0, 0}};

        Submitted submitted;
        id<MTLCommandBuffer> cb = nil;
        id<MTLComputeCommandEncoder> enc = nil;
        auto begin = [&] {
            cb = [queue commandBuffer];
            enc = [cb computeCommandEncoder];
            require(cb != nil && enc != nil, "Command encoder unavailable");
        };
        auto submit = [&] {
            [enc endEncoding];
            [cb commit];
            submitted.buffers.push_back(cb);
        };
        // Growing after a commit could throw and leave that buffer unwaited.
        submitted.buffers.reserve(layers + 1);
        begin();
        size_t offset = 0;
        uint32_t skip = 0, encoded = 0;
        auto dispatch = [&](Pipeline p, std::initializer_list<Buffer> buffers, int groups,
                            int threads, int height = 1, int depth = 1,
                            const uint32_t *shape = nullptr) {
            [enc setComputePipelineState:p];
            int binding = 0;
            for (Buffer buf : buffers) {
                size_t start = buf == cache ? offset : 0;
                if (buf == attn || buf == x || buf == normalized || buf == delta)
                    start = skip * 4096;
                if (p == projectHead && buf == normalized)
                    start = (n - 1) * 4096;
                [enc setBuffer:buf offset:start atIndex:binding++];
            }
            if (shape)
                [enc setBytes:shape length:4 * sizeof(uint32_t) atIndex:binding];
            [enc dispatchThreadgroups:MTLSizeMake(groups, height, depth)
                threadsPerThreadgroup:MTLSizeMake(threads, 1, 1)];
        };
        auto linear = [&](const Linear &l, Buffer in, Buffer out, uint32_t cols,
                          bool wide = false) {
            uint32_t width = wide ? 6144 : 2048;
            uint32_t parts = partitions(rows, cols == 12288 ? 6144 : 2048, width);
            uint32_t depth = cols == 4096 ? partitions(rows, 1024, width) : parts;
            uint32_t count = rows - skip;
            uint32_t shape[] = {cols, count, parts, depth};
            Buffer dest = depth == 1 ? out : partials;
            dispatch(wide ? preDown : preProject, {l.weight, l.scales, l.biases, in, dest},
                     cols / 32, 128, count / 32, depth, shape);
            if (depth > 1)
                dispatch(join, {partials, out}, cols * count / 1024, 256, 1, 1, shape);
        };
        for (int i = 0; i < layers; ++i, encoded += rows) {
            if (encoded >= rowsPerBuffer) {
                submit();
                begin();
                encoded = 0;
            }
            auto &l = blocks[i];
            offset = size_t(i) * capacity * kvPlanes * bytesPerPlane;
            dispatch(norm, {x, delta, l.input, normalized}, n, 512);
            linear(l.qkv, normalized, qkv, 4096);
            // The MLP scratch holds Q until attention consumes it. QKV is
            // then free for the wider gate and up projections.
            dispatch(preRope, {qkv, l.qk, activation, cache, state}, rows * 6, 128);
            dispatch(preAttention, {activation, cache, attn, state}, 16, 128, rows / 32);
            // After the last KV append only the final tile feeds the head.
            // Keep the original K partitions so rounding stays identical.
            if (i + 1 == layers)
                skip = rows - 32;
            linear(l.out, attn, delta, 2048);
            dispatch(norm, {x, delta, l.post, normalized}, n - skip, 512);
            linear(l.gate_up, normalized, qkv, 12288);
            dispatch(preSwiGLU, {qkv, activation}, (rows - skip) * 24, 256);
            linear(l.down, activation, delta, 2048, true);
        }
        dispatch(norm, {x, delta, final_norm, normalized}, n - skip, 512);
        dispatch(projectHead,
                 {head.weight, head.scales, head.biases, normalized, winners, logits, state},
                 vocab / 16, 256);
        dispatch(top1, {winners, result, state, stops}, 1, 1024);
        submit();
        submitted.finish();
        require(!((Step *)state.contents)->invalid, "Invalid predicted token ID");
        if (saved)
            copyCache(length, nullptr, saved);
        if (scores)
            memcpy(scores, logits.contents, vocab * sizeof(uint16_t));
        resident = n;
        return ((int *)result.contents)[1];
    }

    int run(const uint16_t *kv, int length, int token, const int *eos, int count, int *tokens,
            int limit, uint16_t *scores) {
        Shrink shrink{*this};
        if (!kv) {
            require(length == 0 && resident && limit > 0 && uint32_t(limit) <= capacity - resident,
                    "No matching resident prefix");
            length = int(resident);
        }
        require(tokens && eos && count > 0 && count <= vocab && token >= 0 && token < vocab &&
                    length > 0 && length <= 32768 && limit > 0 && limit <= maxTokens,
                "Invalid decode arguments");
        auto stop = [&](int id) { return std::find(eos, eos + count, id) != eos + count; };
        if (stop(token))
            return 0;
        if (kv) {
            resident = 0;
            reserve(length + limit);
            copyCache(length, kv, nullptr);
        }

        auto ids = (int *)result.contents;
        ids[0] = token;
        memcpy(stops.contents, eos, count * sizeof(int));
        auto step = (Step *)state.contents;
        *step = {uint32_t(length), capacity, 0, scores != nullptr, uint32_t(count), 0,
                 {0, commandCount}};
        // The GPU advances once per non-EOS input. After EOS it skips the rest
        // of this batch, preserving the last step's logits even for short calls.
        int n = 0;
        while (n < limit && step->range.length) {
            execute(std::min(batchSteps, limit - n));
            require(!step->invalid, "Invalid predicted token ID");
            require(step->slot > uint32_t(n) && step->slot <= uint32_t(limit),
                    "Invalid decode length");
            // Check every new prefix, including cycles crossing batch boundaries.
            // The given first ID is exempt: it may be the prompt's last token.
            // No per-token GPU synchronization. At most one batch is speculative.
            while (n < int(step->slot)) {
                ++n;
                if (stop(ids[n]) || (!scores && repeating(ids + 1, n - 1))) {
                    step->range.length = 0;
                    break;
                }
            }
        }
        memcpy(tokens, ids, n * sizeof(int));
        if (scores)
            memcpy(scores, logits.contents, vocab * sizeof(uint16_t));
        return n;
    }
};
} // namespace

// No exception may cross the C ABI: the caller is ctypes. catch (...) also
// takes Objective-C exceptions, which share the C++ unwinder on arm64.
template <typename Result, typename Body> Result guarded(Result failure, Body body) {
    @autoreleasepool {
        try {
            return body();
        } catch (const std::exception &e) {
            error = e.what();
        } catch (...) {
            error = "Unexpected native exception";
        }
        return failure;
    }
}

void *qasr_create(const char *path, const char *shader) {
    return guarded<void *>(nullptr, [&]() -> void * {
        require(path && shader, "Missing snapshot or shader path");
        return new Decoder(ns(path), ns(shader));
    });
}
void qasr_destroy(void *ptr) {
    @autoreleasepool {
        delete static_cast<Decoder *>(ptr);
    }
}
const char *qasr_error() { return error.c_str(); }
int qasr_prefill(void *ptr, const uint16_t *input, int length, int limit, uint16_t *kv,
                 uint16_t *logits) {
    return guarded<int>(-1, [&] {
        require(ptr, "Missing decoder");
        return static_cast<Decoder *>(ptr)->prefill(input, length, limit, kv, logits);
    });
}
int qasr_decode(void *ptr, const uint16_t *kv, int length, int token, const int *eos, int count,
                int *tokens, int limit, uint16_t *logits) {
    return guarded<int>(-1, [&] {
        require(ptr, "Missing decoder");
        return static_cast<Decoder *>(ptr)->run(kv, length, token, eos, count, tokens, limit,
                                                logits);
    });
}
