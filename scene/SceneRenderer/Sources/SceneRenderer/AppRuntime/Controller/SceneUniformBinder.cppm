module;

export module sr.scene_uniform_updater;
import eigen;
import sr.core;
import rstd.cppstd;
import sr.scene;

import sr.pkg.puppet; // WPPuppetLayer

export namespace sr
{

struct SceneUniformInfo {
    bool has_MI { false };
    bool has_M { false };
    bool has_NORMALMODELMATRIX { false };
    bool has_AM { false };
    bool has_MVP { false };
    bool has_MVPI { false };
    bool has_EYEPOSITION { false };
    bool has_EFFECTMODELMATRIX { false };
    bool has_EMVP { false };
    bool has_EMVPI { false };
    bool has_LAYERMODELMATRIX { false };
    bool has_ETVP { false };
    bool has_ETVPI { false };
    bool has_VP { false };

    bool has_BONES { false };
    bool has_BONESALPHA { false };
    bool has_TIME { false };
    bool has_FRAMETIME { false };
    bool has_DAYTIME { false };
    bool has_DAYTIME_LEGACY { false };
    bool has_POINTERPOSITION { false };
    bool has_POINTERPOSITIONLAST { false };
    bool has_PARALLAXPOSITION { false };
    bool has_TEXELSIZE { false };
    bool has_TEXELSIZEHALF { false };
    bool has_SCREEN { false };
    bool has_LP { false };
    bool has_LCR { false };
    bool has_LIGHTDIRECTIONTYPE { false };
    bool has_LIGHTCONEEXPONENT { false };
    bool has_LIGHTCASTSHADOW { false };
    bool has_USERALPHA { false };
    bool has_COLOR4 { false };
    bool has_COLOR { false };
    bool has_ALPHA { false };
    bool has_BRIGHTNESS { false };

    // WE audio-bar shaders. Each pair is a (Left, Right) float[N] array
    // selected by the shader's RESOLUTION combo at compile time.
    bool has_audio_16_l { false }, has_audio_16_r { false };
    bool has_audio_32_l { false }, has_audio_32_r { false };
    bool has_audio_64_l { false }, has_audio_64_r { false };

    struct Tex {
        bool has_resolution { false };
        bool has_mipmap { false };
    };
    std::array<Tex, 12> texs;
};

struct SceneUniformNodeData {
    std::array<float, 2>                       parallaxDepth { 0.0f, 0.0f };
    std::array<float, 2>                       propagatedParallaxDepth { 0.0f, 0.0f };
    bool                                       propagate_parallax_to_children { true };
    std::vector<std::pair<usize, std::string>> renderTargets;
    std::shared_ptr<WPPuppetLayer>             puppet_layer;
    bool                                       use_camera_eye_position { false };
    // Particle generators with the WE world-space flag bake model-space
    // placement into each spawned vertex. Their draw transform must therefore
    // be identity or the layer transform would be applied twice.
    bool                                       vertices_in_world_space { false };
    std::optional<std::array<float, 3>>        eye_position_override;
    bool                                       effect_projection_fullscreen { false };
    SceneNode*                                 effect_projection_node { nullptr };
    const SceneMesh*                           effect_projection_mesh { nullptr };
    bool                                       effect_projection_use_node_geometry_transform { true };
    std::array<float, 2>                       effect_projection_size { 0.0f, 0.0f };
    std::array<float, 2>                       effect_projection_offset { 0.0f, 0.0f };
};

struct SceneCameraParallax {
    bool  enable { false };
    float amount;
    float delay;
    float mouseinfluence;
};

struct SceneCameraShake {
    bool  enable { false };
    float amplitude { 0.0f };
    float speed { 0.0f };
    float roughness { 1.0f };
};

struct SceneNodeRenderTransform {
    Eigen::Matrix4d model { Eigen::Matrix4d::Identity() };
    Eigen::Matrix4d view_projection { Eigen::Matrix4d::Identity() };
    Eigen::Matrix4d model_view_projection { Eigen::Matrix4d::Identity() };
};

class SceneUniformUpdater : public IShaderValueUpdater {
public:
    SceneUniformUpdater(Scene* scene): m_scene(scene) {}
    virtual ~SceneUniformUpdater() {}

    void FrameBegin() override;

    void InitUniforms(SceneNode*, const ExistsUniformOp&) override;
    void UpdateUniforms(SceneNode*, sprite_map_t&, const UpdateUniformOp&, SceneRenderViewKind,
                        SceneRenderAlphaMode, SceneCamera* = nullptr) override;
    void UpdateUniformsFast(SceneNode*, sprite_map_t&, const BuiltinUniformWriter&,
                            SceneUniformPassState&, SceneRenderViewKind = SceneRenderViewKind::Primary,
                            SceneRenderAlphaMode = SceneRenderAlphaMode::Composite,
                            SceneCamera* = nullptr) override;
    void FrameEnd() override;
    bool RequiresContinuousFrames() const override;
    void MouseInput(double, double) override;
    void SetTexelSize(float x, float y) override;

    void SetNodeData(void*, const SceneUniformNodeData&);
    std::shared_ptr<WPPuppetLayer> PuppetLayerForNode(void*) const;
    // Replicate the uniform record from src to dst. Used when scripts clone
    // a SceneNode at parse time so the clones pick up the template data.
    void CopyNodeData(void* src, void* dst);
    void SetCameraParallax(const SceneCameraParallax& value) { m_parallax = value; }
    void SetCameraShake(const SceneCameraShake& value) { m_cameraShake = value; }
    void SetCameraParallaxEnabled(bool value) override { m_parallax.enable = value; }
    void SetCameraParallaxAmount(float value) override { m_parallax.amount = value; }
    void SetCameraParallaxDelay(float value) override {
        m_parallax.delay   = std::max(value, 0.0f);
        m_mouseDelayedTime = std::min(m_mouseDelayedTime, static_cast<double>(m_parallax.delay));
    }
    void SetCameraParallaxMouseInfluence(float value) override {
        m_parallax.mouseinfluence = value;
    }
    void SetCameraShakeEnabled(bool value) override { m_cameraShake.enable = value; }
    void SetCameraShakeAmplitude(float value) override { m_cameraShake.amplitude = value; }
    void SetCameraShakeSpeed(float value) override { m_cameraShake.speed = value; }
    void SetCameraShakeRoughness(float value) override { m_cameraShake.roughness = value; }

    // Push the current 64-bin spectrum snapshot. Renderer calls this once
    // per frame before drawFrame. Used to fill `g_AudioSpectrum{16,32,64}{Left,Right}`
    // shader uniforms in UpdateUniforms.
    void SetAudioSpectrum(std::span<const float, 64> left,
                          std::span<const float, 64> right) override;

    void SetScreenSize(i32 w, i32 h) override {
        m_screen_size = { (float)w, (float)h };
        ++m_static_generation;
    }

    std::optional<SceneNodeRenderTransform>
    NodeRenderTransform(SceneNode* node,
                        SceneRenderViewKind view = SceneRenderViewKind::Primary);

    std::optional<SceneNodeRenderTransform>
    NodeScreenTransform(SceneNode* node,
                        SceneRenderViewKind view = SceneRenderViewKind::Primary);

private:
    std::optional<SceneNodeRenderTransform>
    NodeTransform(SceneNode* node, SceneRenderViewKind view, bool screen_camera,
                  bool apply_geometry_transform, SceneCamera* camera_override = nullptr);

    struct PlanarUvCacheEntry {
        const void*                     vertex_data { nullptr };
        uint64_t                        data_generation { 0 };
        std::size_t                     vertex_count { 0 };
        std::optional<Eigen::Matrix4d>  transform;
    };
    std::optional<Eigen::Matrix4d> CachedPlanarUvToMeshLocal(const SceneMesh& mesh);
    std::optional<Eigen::Matrix4d>
    ResolveEffectProjectionLocal(SceneNode* source, const SceneUniformNodeData* node_data,
                                 bool has_explicit_source);

    template<typename Writer>
    void UpdateUniformsImpl(SceneNode* pNode, sprite_map_t& sprites, const Writer& updateOp,
                            SceneUniformPassState* pass_state, SceneRenderViewKind render_view,
                            SceneRenderAlphaMode alpha_mode, SceneCamera* camera_override);

    bool                 m_dynamic_uniforms { false };
    uint64_t             m_static_generation { 1 };
    Scene*               m_scene;
    SceneCameraParallax  m_parallax;
    SceneCameraShake     m_cameraShake;
    double               m_dayTime { 0.0f };
    std::array<float, 2> m_texelSize { 1.0f / 1920.0f, 1.0f / 1080.0f };

    std::array<float, 2> m_pointerPos { 0.5f, 0.5f };
    std::array<float, 2> m_pointerPosLast { 0.5f, 0.5f };
    std::array<float, 2> m_parallaxMousePos { 0.5f, 0.5f };
    std::array<float, 2> m_parallaxMouseInput { 0.5f, 0.5f };
    double               m_mouseDelayedTime { 0.0f };
    bool                 m_hasMouseInput { false };

    std::chrono::time_point<std::chrono::steady_clock> m_last_mouse_input_time;

    std::array<float, 2> m_screen_size { 1920, 1080 };

    // Cached per-frame lighting uniforms computed at most once per frame even
    // when dozens of lit passes sample g_Lights*.
    struct CachedFrameLights {
        static constexpr unsigned kMaxLights = 4;
        bool valid { false };
        std::array<float, kMaxLights * 4> pos {};
        std::array<float, kMaxLights * 4> color_radius {};
        std::array<float, 12>             color_legacy {};
        std::array<float, kMaxLights * 4> direction_type {};
        std::array<float, kMaxLights * 4> cone_exponent {};
        std::array<float, kMaxLights>     cast_shadow {};
    };
    CachedFrameLights m_frame_lights;
    void              EnsureFrameLights();

    // Per-frame visual bands pre-packed in std140 vec4 stride inside SetAudioSpectrum
    // so UpdateUniforms can upload them directly without repacking per pass.
    std::array<float, 16 * 4> m_audio_16_l {};
    std::array<float, 16 * 4> m_audio_16_r {};
    std::array<float, 32 * 4> m_audio_32_l {};
    std::array<float, 32 * 4> m_audio_32_r {};
    std::array<float, 64 * 4> m_audio_64_l {};
    std::array<float, 64 * 4> m_audio_64_r {};

    // Same std140 story for `uniform float g_BonesAlpha[BONECOUNT]`: a scalar
    // array still burns a full 16-byte register per element, so each bone's
    // opacity goes in .x of its own vec4. Sized on demand (bone counts vary per
    // puppet) but reused across frames.
    std::vector<float> m_bone_alpha_pack_scratch;

    Map<void*, SceneUniformNodeData>          m_nodeDataMap;
    Map<void*, SceneUniformInfo>              m_nodeUniformInfoMap;
    Map<const SceneMesh*, PlanarUvCacheEntry> m_planarUvCache;
};

} // namespace sr
