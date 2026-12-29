#import "VRTranscoder.h"
extern "C" {
#include <libavutil/log.h>
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) return 2;
        av_log_set_level(AV_LOG_QUIET);
        NSURL *source = [NSURL fileURLWithPath:@(argv[1])];
        NSURL *output = [NSURL fileURLWithPath:@(argv[2])];
        if ([NSFileManager.defaultManager fileExistsAtPath:output.path]) return 2;
        return [VRTranscoder transcodeFileAtURL:source toURL:output playback:YES progress:nil error:nil] ? 0 : 1;
    }
}
