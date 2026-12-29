module;

#include "MetalBridge.h"
#include "Utils/Sha.hpp"
#include <spirv_msl.hpp>
#include <algorithm>
#include <cstring>
#include <mutex>
#include <vulkan/vulkan.h>

module sr.vulkan_render;
import sr.core;
import sr.types;
import sr.scene;
import sr.spec_texs;
import sr.vulkan;
import rstd.cppstd;

namespace sr::vulkan {
namespace {

constexpr uint32_t invalid = UINT32_MAX;

template<class T> LMSpan<T> view(const std::vector<T>& data) {
    return {data.data(), data.size()};
}

LMBytes bytes(const void* data, size_t size) {
    return {static_cast<const uint8_t*>(data), size};
}

LMTexture description(uint32_t width, uint32_t height, TextureFormat format, uint32_t levels,
                      TextureSample sample) {
    return {width, height, uint32_t(format), levels, uint32_t(sample.wrapS), uint32_t(sample.wrapT),
            uint32_t(sample.minFilter), uint32_t(sample.magFilter)};
}

struct TransientTargetKey {
    uint32_t      width { 0 };
    uint32_t      height { 0 };
    TextureFormat format { TextureFormat::RGBA8 };
    uint32_t      levels { 1 };
    TextureWrap   wrap_s { TextureWrap::CLAMP_TO_EDGE };
    TextureWrap   wrap_t { TextureWrap::CLAMP_TO_EDGE };
    TextureFilter min_filter { TextureFilter::LINEAR };
    TextureFilter mag_filter { TextureFilter::LINEAR };
    uint32_t      samples { 1 };

    bool operator==(const TransientTargetKey&) const = default;
};

struct TransientTargetSlot {
    TransientTargetKey key;
    uint32_t           id { invalid };
    std::string        owner;
    bool               share_ready { false };
};

struct Images {
    LMContext* context;
    SnapshotImportedTextureProvider provider;
    const Scene* scene { nullptr };
    std::string preserve_direct_src;
    std::unordered_map<std::string, std::vector<uint32_t>> ids;
    std::vector<TransientTargetSlot> transient_pool;
    std::unordered_map<std::string, size_t> transient_by_name;

    void release(std::span<const std::string> names) {
        for (const auto& name : names) {
            auto it = transient_by_name.find(name);
            if (it == transient_by_name.end()) continue;
            auto& slot = transient_pool[it->second];
            if (slot.owner == name) {
                slot.share_ready = true;
                slot.owner.clear();
                ids.erase(name);
            }
            transient_by_name.erase(it);
        }
    }

    bool resolve(const TextureRequest& request) {
        if (ids.contains(request.name)) return true;
        if (request.kind != TextureRequestKind::Imported) {
            if (!request.cache_key || request.kind != TextureRequestKind::RenderTarget) return false;
            const auto& key = *request.cache_key;
            uint32_t samples = 1;
            if (scene != nullptr) {
                if (auto rt_it = scene->renderTargets.find(request.name);
                    rt_it != scene->renderTargets.end()) {
                    samples = std::max<uint32_t>(1u, rt_it->second.sample_count);
                }
            }
            const bool aliasable = !request.persist && request.name != SpecTex_Default &&
                                   request.name != preserve_direct_src;
            const TransientTargetKey target_key {
                .width      = static_cast<uint32_t>(key.width),
                .height     = static_cast<uint32_t>(key.height),
                .format     = key.format,
                .levels     = key.mipmap_level,
                .wrap_s     = key.sample.wrapS,
                .wrap_t     = key.sample.wrapT,
                .min_filter = key.sample.minFilter,
                .mag_filter = key.sample.magFilter,
                .samples    = samples,
            };
            if (aliasable) {
                for (size_t i = 0; i < transient_pool.size(); ++i) {
                    auto& slot = transient_pool[i];
                    if (!slot.share_ready || slot.key != target_key) continue;
                    slot.share_ready = false;
                    slot.owner       = request.name;
                    ids[request.name] = { slot.id };
                    transient_by_name[request.name] = i;
                    return true;
                }
            }
            auto desc = description(key.width, key.height, key.format, key.mipmap_level, key.sample);
            auto id = lumen_metal_texture(context, &desc, nullptr);
            if (id == invalid) return false;
            ids[request.name] = { id };
            if (aliasable) {
                const size_t slot_index = transient_pool.size();
                transient_pool.push_back(TransientTargetSlot {
                    .key         = target_key,
                    .id          = id,
                    .owner       = request.name,
                    .share_ready = false,
                });
                transient_by_name[request.name] = slot_index;
            }
            return true;
        }
        auto& result = ids[request.name];
        const auto name = provider.ResolveImportedTextureKey(request);
        const auto key = bytes(name.data(), name.size());
        if (auto id = lumen_metal_reuse(context, &key); id != invalid) {
            result.push_back(id);
            return true;
        }
        const auto source_key = provider.ResolveImmutableTextureKey(request);
        if (source_key) {
            uint32_t reused[256];
            const auto skey = bytes(source_key->data(), source_key->size());
            const size_t count = lumen_metal_reuse_shared(context, &skey, reused, std::size(reused));
            if (count > 0) {
                result.assign(reused, reused + count);
                return true;
            }
        }
        auto image = provider.ParseImportedTexture(request);
        if (!image || image->header.type == ImageType::VIDEO || image->slots.empty()) return false;
        for (auto& slot : image->slots) {
            std::vector<LMMip> mips;
            for (auto& mip : slot.mipmaps) {
                if (!mip.data || mip.size <= 0) return false;
                mips.push_back({mip.width, mip.height, bytes(mip.data.get(), size_t(mip.size))});
            }
            if (mips.empty()) return false;
            auto desc = description(slot.width, slot.height, image->header.format, uint32_t(mips.size()),
                                    image->header.sample);
            auto id = lumen_metal_texture(context, &desc, mips.data(), image->slots.size() == 1 ? &key : nullptr);
            if (id == invalid) return false;
            result.push_back(id);
        }
        if (source_key && image->header.format != TextureFormat::R8) {
            const auto skey = bytes(source_key->data(), source_key->size());
            const auto span = view(result);
            (void)lumen_metal_register_source(context, &skey, &span);
        }
        return true;
    }

    uint32_t target(const std::optional<TextureRequest>& request) {
        if (!request || !resolve(*request)) return invalid;
        return ids.at(request->name).front();
    }
};

uint32_t vertexFormat(VkFormat format) {
    switch (format) {
        case VK_FORMAT_R32_SFLOAT: return 1;
        case VK_FORMAT_R32G32_SFLOAT: return 2;
        case VK_FORMAT_R32G32B32_SFLOAT: return 3;
        case VK_FORMAT_R32G32B32A32_SFLOAT: return 4;
        case VK_FORMAT_R32_SINT: return 5;
        case VK_FORMAT_R32G32_SINT: return 6;
        case VK_FORMAT_R32G32B32_SINT: return 7;
        case VK_FORMAT_R32G32B32A32_SINT: return 8;
        case VK_FORMAT_R32_UINT: return 9;
        case VK_FORMAT_R32G32_UINT: return 10;
        case VK_FORMAT_R32G32B32_UINT: return 11;
        case VK_FORMAT_R32G32B32A32_UINT: return 12;
        default: return 0;
    }
}

struct MslCache {
    std::mutex mutex;
    std::unordered_map<std::string, std::pair<uint64_t, std::shared_ptr<const std::string>>> entries;
    uint64_t clock { 0 };
};

MslCache& SharedMslCache() {
    static MslCache cache;
    return cache;
}

constexpr size_t kMaxMslCacheEntries = 512;

// Keep the original SPIR-V and its uniform layout. Only resource indices change.
std::shared_ptr<const std::string> translate(const CachedShaderStage& stage, const ShaderReflected& ref,
                                             bool tide_opt) {
    std::string cache_key = utils::genSha1(std::span<const char>(
        reinterpret_cast<const char*>(stage.spirv.data()),
        stage.spirv.size() * sizeof(uint32_t)));
    cache_key.push_back('|');
    cache_key += stage.entry_point;
    cache_key.push_back('|');
    cache_key.push_back(tide_opt ? '1' : '0');
    for (uint32_t i = 0; i < WE_GLTEX_NAMES.size(); ++i) {
        auto it = ref.binding_map.find(WE_GLTEX_NAMES[i]);
        if (it == ref.binding_map.end()) continue;
        cache_key.push_back(',');
        cache_key += std::to_string(i);
        cache_key.push_back('=');
        cache_key += std::to_string(it->second.binding);
    }
    {
        auto& cache = SharedMslCache();
        std::lock_guard lock(cache.mutex);
        if (auto it = cache.entries.find(cache_key); it != cache.entries.end()) {
            it->second.first = ++cache.clock;
            return it->second.second;
        }
    }
    namespace cross = SPIRV_CROSS_NAMESPACE;
    cross::CompilerMSL compiler(stage.spirv);
    auto options = compiler.get_msl_options();
    options.platform = cross::CompilerMSL::Options::macOS;
    options.set_msl_version(3, 1);
    options.pad_fragment_output_components = true;
    compiler.set_msl_options(options);
    const auto model = compiler.get_execution_model();
    compiler.rename_entry_point(stage.entry_point, "main0", model);
    for (uint32_t i = 0; i < WE_GLTEX_NAMES.size(); ++i) {
        auto it = ref.binding_map.find(WE_GLTEX_NAMES[i]);
        if (it == ref.binding_map.end()) continue;
        cross::MSLResourceBinding binding {};
        binding.stage = model;
        binding.binding = it->second.binding;
        binding.msl_texture = binding.msl_sampler = i;
        binding.count = 1;
        compiler.add_msl_resource_binding(binding);
    }
    std::string source = compiler.compile();
    // Move the tide mask ahead of wave sampling only for the verified single-sample shader.
    if (tide_opt &&
        utils::genSha1(std::span<const char>(source)) == "a68c7ab55b36493033e577064e74478a316db655") {
        const auto branch = source.find("    if (k == 0.0)");
        std::rotate(source.begin() + source.find("    float time ="), source.begin() + branch,
                    source.begin() + source.find('}', branch) + 2);
        // Keep the original float rounding across the new branch. The barrier slows MSAA.
        source.insert(source.find("float dist ="), "volatile ");
    }
    auto shared = std::make_shared<const std::string>(std::move(source));
    {
        auto& cache = SharedMslCache();
        std::lock_guard lock(cache.mutex);
        if (cache.entries.size() >= kMaxMslCacheEntries && ! cache.entries.contains(cache_key)) {
            auto oldest = std::min_element(cache.entries.begin(),
                                           cache.entries.end(),
                                           [](const auto& a, const auto& b) {
                                               return a.second.first < b.second.first;
                                           });
            if (oldest != cache.entries.end()) cache.entries.erase(oldest);
        }
        cache.entries.insert_or_assign(std::move(cache_key), std::make_pair(++cache.clock, shared));
    }
    return shared;
}

struct Material {
    CustomShaderPass* pass;
    SceneMaterial* material;
    const CachedShaderReflection* shader;
    std::span<uint8_t> uniforms;
    std::vector<LMBytes> streams;

    bool prepare(Images& images, ShaderReflectionCache& cache, Scene& scene) {
        const auto& d = pass->desc();
        if (!d.node || !d.node->Mesh() || !d.output_request) return false;
        auto& mesh = *d.node->Mesh();
        if (mesh.Primitive() != MeshPrimitive::TRIANGLE || d.submesh_index >= mesh.Submeshes().size())
            return false;
        const auto& part = mesh.Submeshes()[d.submesh_index];
        const auto& slots = mesh.MaterialSlots();
        if (part.material_slot >= slots.size() || !slots[part.material_slot]) return false;
        material = &*slots[part.material_slot];
        if (!material->customShader.shader) return false;
        shader = cache.Query(*material->customShader.shader);
        if (!shader || shader->stages.size() != 2 || shader->reflected.blocks.size() > 1) return false;
        const auto& ref = shader->reflected;
        LMPass p {};
        p.target = images.target(d.output_request);
        if (p.target == invalid) return false;
        std::vector<LMSample> samples;
        for (uint32_t i = 0; i < WE_GLTEX_NAMES.size(); ++i) {
            auto it = ref.binding_map.find(WE_GLTEX_NAMES[i]);
            if (it == ref.binding_map.end()) continue;
            if (i >= d.texture_bindings.size() || d.texture_bindings[i].empty()) return false;
            const auto& input = d.texture_bindings[i];
            auto request = input.request.value_or(MakeImportedTextureRequest(input.name));
            if (!images.resolve(request)) return false;
            auto stages = it->second.stageFlags;
            samples.push_back({i, stages & VK_SHADER_STAGE_VERTEX_BIT, stages & VK_SHADER_STAGE_FRAGMENT_BIT,
                               i, view(images.ids.at(request.name))});
        }
        p.samples = view(samples);
        std::shared_ptr<const std::string> vertex, fragment;
        const bool tide_opt =
            d.samples == VK_SAMPLE_COUNT_1_BIT && material->customShader.shader->name == "effects/tide";
        for (const auto& stage : shader->stages) {
            if (stage.stage == ShaderType::VERTEX) vertex = translate(stage, ref, false);
            else if (stage.stage == ShaderType::FRAGMENT) fragment = translate(stage, ref, tide_opt);
            else return false;
        }
        if (!vertex || vertex->empty() || !fragment || fragment->empty()) return false;
        p.vertex = bytes(vertex->data(), vertex->size());
        p.fragment = bytes(fragment->data(), fragment->size());
        std::vector<LMAttribute> fields;
        std::vector<LMStream> vertices;
        for (uint32_t i = 0; i < part.vertex_arrays.size(); ++i) {
            const auto& v = part.vertex_arrays[i];
            auto offsets = v.GetAttrOffsetMap();
            for (const auto& [name, field] : ref.input_location_map) {
                auto it = offsets.find(name);
                if (it != offsets.end())
                    fields.push_back({field.location, i, uint32_t(it->second.offset), vertexFormat(field.format)});
            }
            const uint32_t immutable = (!mesh.Dynamic() || v.StaticData()) ? 1u : 0u;
            vertices.push_back({uint32_t(v.OneSizeOf()), v.InstanceRate(), immutable, v.CapacitySizeOf(),
                                bytes(v.Data(), v.DataSizeOf())});
        }
        p.attributes = view(fields);
        p.streams = view(vertices);
        if (!part.index_arrays.empty()) {
            const auto& index = part.index_arrays.front();
            p.index_capacity = index.CapacitySizeof();
            p.indices = bytes(index.Data(), index.DataSizeOf());
            p.static_indices = (!mesh.Dynamic() || index.StaticTopology()) ? 1u : 0u;
        }
        if (!ref.blocks.empty()) p.uniform_size = ref.blocks[0].size;
        const auto& output = scene.renderTargets.at(d.output);
        const auto color = pass->blendState(*material);
        p.load = d.color_load_op;
        p.transparent = d.transparent_clear || (output.force_clear && !d.preserve_output);
        p.sample_count = d.samples;
        p.blend = uint32_t(material->blenmode);
        p.alpha_write = (color.colorWriteMask & VK_COLOR_COMPONENT_A_BIT) != 0;
        p.alpha_one = color.srcAlphaBlendFactor == VK_BLEND_FACTOR_ONE;
        p.cull = uint32_t(material->cull_mode);
        p.depth = d.has_depth_attachment;
        p.clear_depth = d.clear_depth;
        p.depth_test = material->depth_test;
        p.depth_write = EffectiveDepthWrite(*material);
        if (mesh.Dynamic()) streams.resize(vertices.size());
        uint8_t* storage = nullptr;
        if (!lumen_metal_pass(images.context, &p, &storage)) return false;
        if (p.uniform_size) {
            if (!storage) return false;
            uniforms = {storage, p.uniform_size};
        }
        return true;
    }

    bool update(LMFrame& frame) {
        const auto& d = pass->desc();
        if (!d.node || !d.node->Mesh()) return false;
        auto& mesh = *d.node->Mesh();
        if (d.submesh_index >= mesh.Submeshes().size()) return false;
        const auto& part = mesh.Submeshes()[d.submesh_index];
        const bool visible = pass->shouldDraw();
        if (d.update_op && (visible || !d.sprites_map.empty())) d.update_op();
        frame = {};
        frame.instances = visible ? (mesh.ParticleInstanced() ? mesh.ParticleInstanceCount() : 1) : 0;
        for (const auto& [slot, sprite] : d.sprites_map)
            if (slot < std::size(frame.active)) frame.active[slot] = std::max(0, sprite.GetCurFrame().imageId);

        if (!part.index_arrays.empty()) {
            const auto& index = part.index_arrays.front();
            frame.count = mesh.Dynamic() ? index.RenderDataCount() : index.DataCount();
            static_assert(sizeof(SceneMesh::DrawRange) == 2 * sizeof(uint32_t));
            frame.ranges = part.draw_ranges.data();
            frame.range_count = part.draw_ranges.size();
            if (mesh.Dynamic() && !index.StaticTopology() && (mesh.DirtyFlags() & SceneMeshDirtyData))
                frame.indices = bytes(index.Data(), index.DataSizeOf());
        } else if (!part.vertex_arrays.empty()) {
            frame.count = part.vertex_arrays.front().VertexCount();
        }
        if (mesh.Dynamic() && (mesh.DirtyFlags() & SceneMeshDirtyData)) {
            if (streams.size() != part.vertex_arrays.size()) return false;
            for (size_t i = 0; i < streams.size(); ++i) {
                const auto& v = part.vertex_arrays[i];
                streams[i] = v.StaticData() ? LMBytes {} : bytes(v.Data(), v.DataSizeOf());
            }
            frame.streams = view(streams);
        }
        return true;
    }
};

} // namespace

struct MetalProgram::State {
    LMContext* context {};
    std::vector<Material> materials;
    std::vector<LMFrame> frames;
    std::unordered_map<std::string, uint32_t> atlases;
    ~State() { lumen_metal_destroy(context); }
};

MetalProgram::MetalProgram(): state(std::make_unique<State>()) {}
MetalProgram::~MetalProgram() = default;

bool MetalProgram::init(void* layer, uint32_t& samples) {
    state->context = lumen_metal_create(layer, &samples);
    return state->context != nullptr;
}

bool MetalProgram::wait() { return lumen_metal_wait(state->context); }

bool MetalProgram::addMirror(uint32_t id, void* layer, bool paused, void (*wake)(void*),
                             void* wake_ctx) {
    return state->context && lumen_metal_add_mirror(state->context, id, layer, paused, wake, wake_ctx);
}

bool MetalProgram::removeMirror(uint32_t id) {
    return state->context && lumen_metal_remove_mirror(state->context, id);
}

bool MetalProgram::setMirrorPaused(uint32_t id, bool paused) {
    return state->context && lumen_metal_set_mirror_paused(state->context, id, paused);
}

void MetalProgram::setLeaderPaused(bool paused) {
    if (state->context) lumen_metal_set_leader_paused(state->context, paused);
}

void MetalProgram::trimCompileCaches() {
    {
        auto& cache = SharedMslCache();
        std::lock_guard lock(cache.mutex);
        cache.entries.clear();
    }
    lumen_metal_trim_caches();
}

void MetalProgram::clear(bool keep_textures) {
    for (auto& mat : state->materials) mat.pass->resetUniforms();
    state->materials.clear();
    state->frames.clear();
    state->atlases.clear();
    lumen_metal_reset(state->context, keep_textures);
}

bool MetalProgram::prepare(Scene& scene, const RenderSceneSnapshot& snapshot,
                           ShaderReflectionCache& cache, std::span<VulkanPass*> passes) try {
    clear(true);
    Images images {state->context, SnapshotImportedTextureProvider(snapshot, scene.imageParser.get()), &scene};
    if (!passes.empty()) {
        if (auto* last_copy = dynamic_cast<CopyPass*>(passes.back());
            last_copy && last_copy->desc().dst == SpecTex_Default) {
            images.preserve_direct_src = last_copy->desc().src;
        }
    }
    auto target = scene.renderTargets.find(std::string(SpecTex_Default));
    if (target == scene.renderTargets.end() ||
        images.target(MakeRenderTargetTextureRequest(target->first, target->second)) != 0) return false;
    state->materials.reserve(passes.size());
    for (auto* pass : passes) {
        if (auto* copy = dynamic_cast<CopyPass*>(pass)) {
            const auto& d = copy->desc();
            auto src = images.target(d.src_request);
            auto dst = images.target(d.dst_request);
            if (!lumen_metal_copy(images.context, src, dst)) return false;
            images.release(copy->releaseTexs());
        } else if (auto* draw = dynamic_cast<CustomShaderPass*>(pass)) {
            auto& mat = state->materials.emplace_back(Material {draw});
            if (!mat.prepare(images, cache, scene)) return false;
            images.release(draw->releaseTexs());
        } else {
            return false;
        }
    }
    if (!lumen_metal_prepare(images.context)) return false;
    for (const auto& [name, ids] : images.ids)
        if (ids.size() == 1) state->atlases.emplace(name, ids.front());
    // Only a fully accepted graph may advance the animation or consume dirty uniforms.
    state->frames.resize(state->materials.size());
    for (auto& mat : state->materials) {
        if (!mat.uniforms.empty()) {
            mat.pass->initUniforms(scene, *mat.material, mat.shader->reflected,
                [buffer = mat.uniforms](size_t offset, std::span<const uint8_t> data) {
                    if (offset <= buffer.size() && data.size() <= buffer.size() - offset)
                        std::memcpy(buffer.data() + offset, data.data(), data.size());
                }, {}, mat.shader->uniform_table);
        }
        mat.shader = nullptr;
    }
    return true;
} catch (const std::exception&) {
    return false;
}

bool MetalProgram::uploadAtlas(const std::string& key, std::span<const uint8_t> data,
                               uint32_t row, uint32_t x, uint32_t y, uint32_t width, uint32_t height) {
    auto it = state->atlases.find(key);
    if (it == state->atlases.end()) return true; // Initial upload will read the live atlas.
    const auto pixels = bytes(data.data(), data.size());
    return lumen_metal_atlas(state->context, it->second, &pixels, row, x, y, width, height);
}

bool MetalProgram::draw(Scene& scene, void* owner, const MetalFrameCB& callback, double presentation_time) {
    if (!wait()) return false;
    for (size_t i = 0; i < state->materials.size(); ++i)
        if (!state->materials[i].update(state->frames[i])) return false;
    LMOutput output {};
    if (!lumen_metal_render(state->context, state->frames.data(), state->frames.size(),
                            scene.clearColor.data(), FinPass::wantsPixels(owner), presentation_time, &output))
        return false;
    if (!output.width) return true; // No drawable available. Preserve pending mesh uploads.
    for (auto& mat : state->materials) {
        auto* mesh = mat.pass->desc().node->Mesh();
        if (mesh->Dynamic()) (void)mesh->ConsumeDirtyFlags(SceneMeshDirtyData);
    }
    if (output.texture && callback)
        callback(output.texture, output.queue, output.width, output.height);
    FinPass::deliverFrame(owner, output.pixels, output.texture, output.width, output.height);
    return true;
}

} // namespace sr::vulkan
