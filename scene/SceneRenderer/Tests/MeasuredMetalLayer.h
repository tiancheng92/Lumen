// Test builds only. Count presentations (including misses), not timer ticks or submissions.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>

@interface MeasuredMetalLayer : CAMetalLayer {
    std::atomic<double> _target, _start;
}
- (void)recordTick:(double)target;
@end

@implementation MeasuredMetalLayer
- (void)recordTick:(double)target {
    _start.store(CACurrentMediaTime());
    _target.store(target);
}

- (id<CAMetalDrawable>)nextDrawable {
    const double target = _target.load(), start = _start.load(), begin = CACurrentMediaTime();
    id<CAMetalDrawable> drawable = [super nextDrawable];
    if (drawable) {
        const double acquired = CACurrentMediaTime();
        const auto w = drawable.texture.width, h = drawable.texture.height;
        id<MTLDevice> device = self.device;
        [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
            static FILE* log = [] {
                const char* path = std::getenv("LUMEN_SCENE_MEASURE");
                auto file = path ? std::fopen(path, "wx") : nullptr;
                if (file) std::setvbuf(file, nullptr, _IOFBF, 65536);
                return file;
            }();
            if (log) std::fprintf(log, "%.9f %.9f %lu %lu %lu %.9f %.9f %.9f %.9f\n",
                                  frame.presentedTime, CACurrentMediaTime(),
                                  (unsigned long)w, (unsigned long)h, (unsigned long)device.currentAllocatedSize,
                                  target, start, begin, acquired);
        }];
    }
    return drawable;
}
@end
