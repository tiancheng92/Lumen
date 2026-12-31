#pragma once
#include <cstddef>
#include <cstdint>

// Borrowed for one call. Rust owns the GPU resources, including all outstanding submissions.
template <typename T> struct LMSpan {
    const T* ptr;
    size_t len;
};
using LMBytes = LMSpan<uint8_t>;

struct LMTexture {
    uint32_t width, height, format, levels;
    uint32_t wrap_s, wrap_t, min_filter, mag_filter;
};
struct LMMip {
    int32_t width, height;
    LMBytes bytes;
};
struct LMStream {
    uint32_t stride, instanced, immutable;
    size_t capacity;
    LMBytes bytes;
};
struct LMAttribute {
    uint32_t location, stream, offset, format;
};
struct LMSample {
    uint32_t binding, vertex, fragment, slot;
    LMSpan<uint32_t> images;
};
struct LMPass {
    LMBytes vertex, fragment;
    LMSpan<LMStream> streams;
    LMSpan<LMAttribute> attributes;
    LMSpan<LMSample> samples;
    size_t uniform_size, index_capacity;
    LMBytes indices;
    uint32_t target, load, transparent, sample_count;
    uint32_t blend, alpha_write, alpha_one, cull;
    uint32_t depth, clear_depth, depth_test, depth_write, static_indices;
};
struct LMFrame {
    LMSpan<LMBytes> streams;
    LMBytes indices;
    const void* ranges;
    size_t range_count, count, instances;
    uint32_t active[13];
};
struct LMOutput {
    void* texture;
    void* queue;
    const uint8_t* pixels;
    uint32_t width, height;
};

extern "C" {
struct LMContext;
LMContext* lumen_metal_create(void* layer, uint32_t* samples);
void lumen_metal_destroy(LMContext*);
bool lumen_metal_wait(LMContext*);
// The callback borrows a command buffer and a CAMetalDrawable just before presentation.
void lumen_metal_observe(void (*probe)(const void*, const void*));
void lumen_metal_reset(LMContext*, bool keep_textures);
uint32_t lumen_metal_reuse(LMContext*, const LMBytes* key);
size_t lumen_metal_reuse_shared(LMContext*, const LMBytes* source_key, uint32_t* out_ids, size_t cap);
bool lumen_metal_register_source(LMContext*, const LMBytes* source_key, const LMSpan<uint32_t>* ids);
uint32_t lumen_metal_texture(LMContext*, const LMTexture*, const LMMip* levels, const LMBytes* key = nullptr);
bool lumen_metal_atlas(LMContext*, uint32_t id, const LMBytes*, uint32_t row, uint32_t x,
                       uint32_t y, uint32_t width, uint32_t height);
// The returned uniform storage belongs to the graph. Write only after wait and before render.
bool lumen_metal_pass(LMContext*, const LMPass*, uint8_t** uniforms);
bool lumen_metal_copy(LMContext*, uint32_t src, uint32_t dst);
bool lumen_metal_prepare(LMContext*);
bool lumen_metal_render(LMContext*, const LMFrame*, size_t count, const float* background,
                        bool capture, double presentation_time, LMOutput*);
bool lumen_metal_add_mirror(LMContext*, uint32_t id, void* layer, bool paused,
                            void (*wake)(void*), void* wake_ctx);
bool lumen_metal_remove_mirror(LMContext*, uint32_t id);
bool lumen_metal_set_mirror_paused(LMContext*, uint32_t id, bool paused);
void lumen_metal_set_leader_paused(LMContext*, bool paused);
void lumen_metal_trim_caches();
}
