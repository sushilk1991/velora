#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "decoder.h"
#include <algorithm>
#include <array>
#include <stdexcept>
#include <string>

namespace {
using Buffer = id<MTLBuffer>;
using Pipeline = id<MTLComputePipelineState>;
using Encoder = id<MTLComputeCommandEncoder>;
using std::string;
thread_local string error;
constexpr int layers = 28, vocab = 151936, maxTokens = 8192;
constexpr int headDim = 128, kvHeads = 8, kvPlanes = 2 * kvHeads;
// top1 writes one validity flag per step after the token IDs (FLAG_BASE in decoder.metal).
constexpr int flagBase = maxTokens + 1;
// KV positions kept between decodes. A longer one-off decode frees its cache on return.
constexpr uint32_t idleCapacity = 2048;
constexpr size_t bytesPerPlane = headDim * sizeof(uint16_t);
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

struct Decoder {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> queue = [device newCommandQueue];
    Pipeline embed, project, down, norm, rotate, attention, swiglu, top1;
    Linear head;
    std::array<Layer, layers> blocks;
    Buffer final_norm, x, normalized, qkv, query, attn, delta, gate, activation, logits, result;
    Buffer cache;
    uint32_t capacity = 0;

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
        auto compile = [&](NSString *name) {
            NSError *reason = nil;
            auto fn = [lib newFunctionWithName:name];
            require(fn != nil, "Missing Metal kernel");
            auto p = [device newComputePipelineStateWithFunction:fn error:&reason];
            if (!p)
                throw std::runtime_error(describe(reason));
            return p;
        };
        embed = compile(@"embed");
        project = compile(@"project");
        down = compile(@"down");
        norm = compile(@"norm");
        rotate = compile(@"rotate_kv");
        attention = compile(@"attend");
        swiglu = compile(@"swiglu");
        top1 = compile(@"top1");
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
        x = allocate(2048);
        normalized = allocate(2048);
        qkv = allocate(4096);
        query = allocate(2048);
        attn = allocate(2048);
        delta = allocate(2048);
        gate = allocate(12288);
        activation = allocate(6144);
        logits = allocate(vocab);
        // One int32 per input and the final prediction, then one flag per step.
        result = allocate(2 * (flagBase + maxTokens));
    }

    // Encode and commit one step. Only committed buffers leave this function,
    // so every buffer a caller holds can be waited on.
    id<MTLCommandBuffer> submit(uint32_t position, int slot) {
        @autoreleasepool {
            auto cb = [queue commandBuffer];
            Encoder enc = [cb computeCommandEncoder];
            require(cb != nil && enc != nil, "Command encoder unavailable");
            auto dispatch = [&](Pipeline p, std::initializer_list<Buffer> buffers, int threads,
                                int group, const void *arg = nullptr, size_t bytes = 4,
                                size_t cache_offset = 0) {
                [enc setComputePipelineState:p];
                int binding = 0;
                for (Buffer buf : buffers) {
                    [enc setBuffer:buf offset:(buf == cache ? cache_offset : 0) atIndex:binding++];
                }
                if (arg)
                    [enc setBytes:arg length:bytes atIndex:binding];
                [enc dispatchThreadgroups:MTLSizeMake(threads / group, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
            };
            auto linear = [&](const Linear &m, Buffer in, Buffer out, int rows, bool wide = false) {
                dispatch(wide ? down : project, {m.weight, m.scales, m.biases, in, out}, rows * 8,
                         64);
            };
            uint32_t pos[] = {position, capacity};
            dispatch(embed, {head.weight, head.scales, head.biases, x, result}, 2048, 256, &slot);
            for (int i = 0; i < layers; ++i) {
                auto &l = blocks[i];
                uint32_t add = i != 0;
                size_t offset = size_t(i) * capacity * kvPlanes * bytesPerPlane;
                dispatch(norm, {x, delta, l.input, normalized}, 512, 512, &add);
                linear(l.qkv, normalized, qkv, 4096);
                dispatch(rotate, {qkv, l.qk, query, cache}, 768, 128, pos, 8, offset);
                dispatch(attention, {query, cache, attn}, 16 * 1024, 1024, pos, 8, offset);
                linear(l.out, attn, delta, 2048);
                add = 1;
                dispatch(norm, {x, delta, l.post, normalized}, 512, 512, &add);
                linear(l.gate_up, normalized, gate, 12288);
                dispatch(swiglu, {gate, activation}, 6144, 256);
                linear(l.down, activation, delta, 2048, true);
            }
            uint32_t add = 1;
            dispatch(norm, {x, delta, final_norm, normalized}, 512, 512, &add);
            linear(head, normalized, logits, vocab);
            dispatch(top1, {logits, result}, 1024, 1024, &slot);
            [enc endEncoding];
            [cb commit];
            return cb;
        }
    }
    // Waits for every committed step on any exit from run(), thrown or not,
    // so Metal never touches these buffers after the call returns.
    struct InFlight {
        id<MTLCommandBuffer> current = nil, next = nil;
        ~InFlight() {
            [current waitUntilCompleted];
            [next waitUntilCompleted];
        }
    };
    // Declared before InFlight in run(): it runs after the GPU is idle.
    struct ShrinkCache {
        Decoder &decoder;
        ~ShrinkCache() {
            if (decoder.capacity > idleCapacity) {
                decoder.cache = nil;
                decoder.capacity = 0;
            }
        }
    };
    int run(const uint16_t *kv, int length, int token, const int *eos, int count, int *tokens,
            int limit, uint16_t *scores) {
        require(kv && tokens && eos && count > 0 && count <= vocab && token >= 0 && token < vocab &&
                    length > 0 && length <= 32768 && limit > 0 && limit <= maxTokens,
                "Invalid decode arguments");
        auto stop = [&](int id) { return std::find(eos, eos + count, id) != eos + count; };
        if (stop(token))
            return 0;
        ShrinkCache shrink{*this};
        if (capacity < uint32_t(length + limit)) {
            uint32_t size = (length + limit + 255) & ~255;
            cache = allocate(size_t(layers) * kvPlanes * headDim * size);
            capacity = size;
        }
        for (int i = 0; i < layers * kvPlanes; ++i)
            memcpy((uint16_t *)cache.contents + size_t(i) * capacity * headDim,
                   kv + size_t(i) * length * headDim, length * bytesPerPlane);
        // Commands share a serial queue. Enqueue the next token before reading EOS.
        // A caller requesting logits needs the last committed step, so don't look ahead.
        int n = 0;
        auto ids = (int *)result.contents;
        auto flags = ids + flagBase;
        ids[0] = token;
        InFlight steps;
        steps.current = submit(length, 0);
        while (true) {
            @autoreleasepool {
                tokens[n++] = token;
                if (n < limit && !scores)
                    steps.next = submit(length + n, n);
                [steps.current waitUntilCompleted];
                if (steps.current.error)
                    throw std::runtime_error(describe(steps.current.error));
                token = ids[n];
                // The queued step already embedded this slot on the GPU (clamped
                // there). Stop here so a bad ID never reaches the host or another step.
                if (flags[n - 1] || token < 0 || token >= vocab)
                    throw std::runtime_error("Invalid predicted token ID");
                if (n == limit || stop(token) || (!scores && repeating(tokens, n))) {
                    [steps.next waitUntilCompleted];
                    if (steps.next.error)
                        throw std::runtime_error(describe(steps.next.error));
                    break;
                }
                steps.current = steps.next;
                steps.next = nil;
                if (!steps.current)
                    steps.current = submit(length + n, n);
            }
        }
        if (scores && n)
            memcpy(scores, logits.contents, vocab * 2);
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
        if (ptr)
            delete static_cast<Decoder *>(ptr);
    }
}
const char *qasr_error() { return error.c_str(); }
int qasr_decode(void *ptr, const uint16_t *kv, int length, int token, const int *eos, int count,
                int *tokens, int limit, uint16_t *logits) {
    return guarded<int>(-1, [&] {
        require(ptr, "Missing decoder");
        return static_cast<Decoder *>(ptr)->run(kv, length, token, eos, count, tokens, limit,
                                                logits);
    });
}
