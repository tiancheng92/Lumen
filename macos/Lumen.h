#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uintptr_t count;
    uintptr_t errors;
    uintptr_t revision;
    bool scanning;
} LumenStatus;

bool lumen_start(const char *folders_json, const char *data_directory, bool rebuild);
bool lumen_catalog(const char *catalog_json);
LumenStatus lumen_status(void);
void lumen_request(uint64_t ticket);
// Flattened x/y/width/height, display first, then up to 65,536 windows. Returns 0...1 or -1 on invalid input.
double lumen_window_coverage(const double *rects, uintptr_t length);
// Unknown measurements are NaN. Rates use seconds, CPU uses one core = 100%.
typedef struct {
    double cpu, memory, power, download, upload, readRate, writeRate, wakeups;
    double threads, received, sent, readBytes, writtenBytes;
    double fastCPU, otherCPU, gpu; // Per-process GPU time in ms/s, device utilization in %.
} LumenUsage;
typedef struct {
    int32_t pid, parent, owner;
    uint32_t uid;
    uint64_t start, coalition, measured, ticks, fastTicks, energy, reads, writes, interrupts;
    LumenUsage usage, total;
} LumenResource;
// The disjoint buffers stay with the caller. UINT64_MAX means an unreadable counter.
bool lumen_resources(LumenResource *rows, uintptr_t count, const LumenResource *previous,
                     uintptr_t previousCount, uint64_t now, double nanosecondsPerTick);
char *lumen_calculate(const char *query);
char *lumen_format_json(const char *input, bool pretty, bool *valid);
char *lumen_search(const char *query, uint8_t scope, uintptr_t limit, uint64_t ticket);
char *lumen_uninstall_scan(const char *request);
typedef struct ClipQuery ClipQuery;
typedef struct { uint64_t bits[4]; } LumenClipMask;
// UTF-8 may contain NUL. Release each nonempty result exactly once, with its original length.
typedef struct { uint8_t *bytes; uintptr_t length; } LumenClipText;
LumenClipText lumen_clip_text(const uint8_t *bytes, uintptr_t length, bool lowercase);
void lumen_clip_text_free(LumenClipText text);
LumenClipMask lumen_clip_mask(const uint8_t *bytes, uintptr_t length);
bool lumen_clip_candidate(LumenClipMask mask, const ClipQuery *query);
ClipQuery *lumen_clip_query(const char *text);
bool lumen_clip_matches(const uint8_t *bytes, uintptr_t length, const ClipQuery *query);
void lumen_clip_query_free(ClipQuery *query);
// A private, tightly packed 32-bit copy for screen text recognition.
bool lumen_filter_watermarks(uint8_t *pixels, int32_t width, int32_t height);
// Packed 8-bit gray, top row first. Positive = scroll distance, 0 = unchanged, -1 = no reliable overlap.
int32_t lumen_scroll_match(const uint8_t *previous, const uint8_t *next, int32_t width, int32_t height,
                           int32_t *top, int32_t *bottom);
void lumen_free(char *result);
