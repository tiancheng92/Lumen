module;

#include "Utils/Sha.hpp"
#include <algorithm>
#include <mutex>

module sr.vulkan_render;
import sr.core;
import sr.types;
import rstd.cppstd;
import sr.vulkan;
import sr.scene;

namespace sr::vulkan
{

namespace
{

ShaderReflectionKey MakeShaderReflectionKey(const SceneShader& shader) {
    return ShaderReflectionKey {
        .shader    = &shader,
        .shader_id = shader.id,
        .code_hash = SceneShaderCodeHash(shader),
    };
}

CachedShaderReflection MakeCachedReflection(std::vector<Uni_ShaderSpv> spvs,
                                            ShaderReflected            reflected) {
    CachedShaderReflection out;
    out.stages.reserve(spvs.size());
    for (auto& spv : spvs) {
        if (! spv) continue;
        out.stages.push_back(CachedShaderStage {
            .entry_point = spv->entry_point,
            .stage       = spv->stage,
            .spirv       = std::move(spv->spirv),
        });
    }
    out.reflected = std::move(reflected);
    auto table    = std::make_shared<HashMap<ShaderReflected::BlockedUniform>>();
    for (const auto& block : out.reflected.blocks)
        for (const auto& [name, uniform] : block.member_map) table->try_emplace(name, uniform);
    out.uniform_table = std::move(table);
    return out;
}

struct GlobalShaderReflectionCache {
    std::mutex mutex;
    std::unordered_map<std::string,
                       std::pair<std::uint64_t, std::shared_ptr<const CachedShaderReflection>>>
                  entries;
    std::uint64_t clock { 0 };
};

GlobalShaderReflectionCache& SharedReflectionCache() {
    static GlobalShaderReflectionCache cache;
    return cache;
}

constexpr std::size_t kMaxGlobalReflections = 512;

std::string MakeGlobalReflectionKey(const SceneShader& shader) {
    std::string key;
    key.reserve(shader.codes.size() * 48);
    key += std::to_string(shader.codes.size());
    for (const auto& code : shader.codes) {
        key.push_back(':');
        key += std::to_string(code.size());
        key.push_back(':');
        key += utils::genSha1(std::span<const char>(
            reinterpret_cast<const char*>(code.data()), code.size() * sizeof(unsigned int)));
    }
    return key;
}

} // namespace

std::size_t ShaderReflectionKeyHash::operator()(const ShaderReflectionKey& key) const {
    std::size_t seed { 0 };
    utils::hash_combine(seed, key.shader);
    utils::hash_combine(seed, key.shader_id);
    utils::hash_combine(seed, key.code_hash);
    return seed;
}

const CachedShaderReflection* ShaderReflectionCache::Query(const SceneShader& shader) {
    auto key = MakeShaderReflectionKey(shader);
    if (auto it = m_entries.find(key); it != m_entries.end()) {
        return it->second.get();
    }

    const auto global_key = MakeGlobalReflectionKey(shader);
    {
        auto& global = SharedReflectionCache();
        std::lock_guard lock(global.mutex);
        if (auto it = global.entries.find(global_key); it != global.entries.end()) {
            it->second.first = ++global.clock;
            auto shared      = it->second.second;
            auto [local_it, _] = m_entries.emplace(std::move(key), std::move(shared));
            return local_it->second.get();
        }
    }

    std::vector<Uni_ShaderSpv> spvs;
    ShaderReflected            reflected;
    if (! GenReflect(shader.codes, spvs, reflected)) return nullptr;

    auto shared = std::make_shared<const CachedShaderReflection>(
        MakeCachedReflection(std::move(spvs), std::move(reflected)));
    {
        auto& global = SharedReflectionCache();
        std::lock_guard lock(global.mutex);
        if (global.entries.size() >= kMaxGlobalReflections &&
            ! global.entries.contains(global_key)) {
            auto oldest = std::min_element(global.entries.begin(),
                                           global.entries.end(),
                                           [](const auto& a, const auto& b) {
                                               return a.second.first < b.second.first;
                                           });
            if (oldest != global.entries.end()) global.entries.erase(oldest);
        }
        global.entries.insert_or_assign(global_key, std::make_pair(++global.clock, shared));
    }

    auto [it, inserted] = m_entries.emplace(std::move(key), std::move(shared));
    (void)inserted;
    return it->second.get();
}

void ShaderReflectionCache::Clear() { m_entries.clear(); }

void ShaderReflectionCache::TrimGlobalCache() {
    auto& global = SharedReflectionCache();
    std::lock_guard lock(global.mutex);
    global.entries.clear();
}

std::vector<Uni_ShaderSpv> CloneShaderSpvs(const CachedShaderReflection& cached) {
    std::vector<Uni_ShaderSpv> out;
    out.reserve(cached.stages.size());
    for (const auto& stage : cached.stages) {
        auto spv         = std::make_unique<ShaderSpv>();
        spv->entry_point = stage.entry_point;
        spv->stage       = stage.stage;
        spv->spirv       = stage.spirv;
        out.push_back(std::move(spv));
    }
    return out;
}

} // namespace sr::vulkan
