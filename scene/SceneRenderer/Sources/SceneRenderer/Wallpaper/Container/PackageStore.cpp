module;
#include <cstddef>
#include <cstdint>
module sr.pkg_fs;
import sr.core;
import rstd;
import rstd.cppstd;
import sr.fs;

using namespace sr;
using namespace sr::fs;

extern "C" {
struct ArchiveView {
    const void* owner;
    size_t offset, size;
};
const void* lumen_archive_open(const char*, bool, bool);
void lumen_archive_release(const void*);
const char* lumen_archive_version(const void*);
uint64_t lumen_archive_id(const void*);
const char* lumen_archive_basename(const void*, const char*, size_t);
bool lumen_archive_entry(const void*, const void*, size_t, ArchiveView*);
size_t lumen_view_read(const ArchiveView*, size_t, void*, size_t);
void lumen_view_release(const void*);
}

std::unique_ptr<WPPkgFs> WPPkgFs::Load(std::string_view path, bool assets, bool preload) {
    if (path.empty() || path.find('\0') != std::string_view::npos) return nullptr;
    auto store = std::unique_ptr<WPPkgFs>(new WPPkgFs());
    store->m_archive = lumen_archive_open(std::string(path).c_str(), assets, preload);
    if (!store->m_archive) return nullptr;
    return store;
}

std::unique_ptr<WPPkgFs> WPPkgFs::CreatePkgFs(std::string_view path, bool preload) {
    return Load(path, false, preload);
}

std::unique_ptr<WPPkgFs> WPPkgFs::CreateAssets(std::string_view path) {
    return Load(path, true, false);
}

WPPkgFs::~WPPkgFs() { lumen_archive_release(m_archive); }

std::string_view WPPkgFs::pkg_version_stamp() const noexcept {
    return lumen_archive_version(m_archive);
}

bool WPPkgFs::Contains(RstdPath path) const {
    return lumen_archive_entry(m_archive, path.data(), path.len(), nullptr);
}

std::optional<std::string> WPPkgFs::FindUniqueByBasename(std::string_view name) const {
    if (auto path = lumen_archive_basename(m_archive, name.data(), name.size())) return std::string(path);
    return std::nullopt;
}

std::optional<std::string> WPPkgFs::ImmutableIdentity(RstdPath path) const {
    const uint64_t id = lumen_archive_id(m_archive);
    if (id == 0 || ! Contains(path)) return std::nullopt;
    std::string key = "pkg:" + std::to_string(id) + ":";
    key.reserve(key.size() + path.len());
    const auto* raw = reinterpret_cast<const unsigned char*>(path.data());
    for (size_t i = 0; i < path.len(); ++i) {
        unsigned char c = raw[i];
        if (c == '\\') c = '/';
        else if (c >= 'A' && c <= 'Z') c = static_cast<unsigned char>(c - 'A' + 'a');
        key.push_back(static_cast<char>(c));
    }
    return key;
}

namespace {
class ArchiveStream final : public IBinaryStream {
    ArchiveView view;
    idx position = 0;

public:
    explicit ArchiveStream(ArchiveView value) : view(value) {}
    ~ArchiveStream() override { lumen_view_release(view.owner); }
    usize Read(void* dst, usize size) override {
        const usize count = lumen_view_read(&view, position, dst, size);
        position += static_cast<idx>(count);
        return count;
    }
    char* Gets(char* dst, usize size) override { Read(dst, size); return dst; }
    idx Tell() const override { return position; }
    isize Size() const override { return static_cast<isize>(view.size); }
    bool SeekSet(idx pos) override {
        if (pos < 0 || pos > Size()) return false;
        position = pos;
        return true;
    }
    bool SeekCur(idx delta) override {
        return delta >= -position && delta <= Size() - position && SeekSet(position + delta);
    }
    bool SeekEnd(idx delta) override { return delta <= 0 && SeekSet(Size() + delta); }
    usize Write_impl(const void*, usize) override { return 0; }
};
}

std::shared_ptr<IBinaryStream> WPPkgFs::Open(RstdPath path) {
    ArchiveView view {};
    if (!lumen_archive_entry(m_archive, path.data(), path.len(), &view)) return nullptr;
    return std::make_shared<ArchiveStream>(view);
}
