module;

export module sr.pkg_fs;
import sr.core;
import rstd;
import rstd.cppstd;

export import sr.fs;

export namespace sr::fs
{
class WPPkgFs final : public Fs {
public:
    static std::unique_ptr<WPPkgFs> CreatePkgFs(std::string_view path, bool preload = false);
    static std::unique_ptr<WPPkgFs> CreateAssets(std::string_view path);
    ~WPPkgFs() override;

    using Fs::Contains;
    using Fs::Open;
    using Fs::OpenW;
    bool Contains(RstdPath path) const override;
    std::shared_ptr<IBinaryStream> Open(RstdPath path) override;
    std::shared_ptr<IBinaryStreamW> OpenW(RstdPath) override { return nullptr; }
    std::optional<std::string> FindUniqueByBasename(std::string_view name) const override;
    std::optional<std::string> ImmutableIdentity(RstdPath path) const override;
    std::string_view pkg_version_stamp() const noexcept;

private:
    WPPkgFs() = default;
    WPPkgFs(const WPPkgFs&) = delete;
    WPPkgFs& operator=(const WPPkgFs&) = delete;
    static std::unique_ptr<WPPkgFs> Load(std::string_view path, bool assets, bool preload);
    const void* m_archive {};
};
} // namespace sr::fs
