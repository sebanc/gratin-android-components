#pragma once

#include <drm_fourcc.h>

#include <cstdint>

#include "mg_handle.h"

namespace mg {

// android.hardware.graphics.common.PixelFormat values.
enum : int32_t {
    kRgba8888 = 1,
    kRgbx8888 = 2,
    kRgb888 = 3,
    kRgb565 = 4,
    kBgra8888 = 5,
    kRgbaFp16 = 0x16,
    kBlob = 0x21,
    kImplementationDefined = 0x22,
    kYcbcr420888 = 0x23,
    kRgba1010102 = 0x2b,
    kYcbcrP010 = 0x36,
    kR8 = 0x38,
    kYv12 = 0x32315659,
};

// android.hardware.graphics.common.BufferUsage bits.
constexpr uint64_t kCpuMask = 0xff;
constexpr uint64_t kGpuTexture = 1ULL << 8;
constexpr uint64_t kGpuRenderTarget = 1ULL << 9;
constexpr uint64_t kComposerOverlay = 1ULL << 11;
constexpr uint64_t kComposerClientTarget = 1ULL << 12;
constexpr uint64_t kProtected = 1ULL << 14;
constexpr uint64_t kComposerCursor = 1ULL << 15;
constexpr uint64_t kVideoEncoder = 1ULL << 16;
constexpr uint64_t kCameraMask = 3ULL << 17;

// Mutable metadata, shared between processes through fds[1].
struct SharedMetadata {
    char name[128];
    int32_t dataspace;
    int32_t blend_mode;
    uint32_t has_smpte2086;
    uint32_t has_cta861_3;
    float smpte2086[10];
    float cta861_3[2];
};

// The client reserved region follows the metadata, 64-byte aligned.
constexpr uint64_t kReservedOffset = (sizeof(SharedMetadata) + 63) & ~63ULL;

}  // namespace mg
