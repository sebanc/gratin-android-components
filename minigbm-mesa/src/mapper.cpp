#define LOG_TAG "minigbm_mesa"

#include <aidl/android/hardware/graphics/common/BlendMode.h>
#include <aidl/android/hardware/graphics/common/ChromaSiting.h>
#include <aidl/android/hardware/graphics/common/PlaneLayoutComponentType.h>
#include <cstring>  // IMapperMetadataTypes.h needs memcpy

#include <android/hardware/graphics/mapper/IMapper.h>
#include <android/hardware/graphics/mapper/utils/IMapperMetadataTypes.h>
#include <android/hardware/graphics/mapper/utils/IMapperProvider.h>
#include <linux/dma-buf.h>
#include <log/log.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/mman.h>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "mg_common.h"

using namespace ::android::hardware::graphics::mapper;
using aidl::android::hardware::graphics::common::BlendMode;
using aidl::android::hardware::graphics::common::BufferUsage;
using aidl::android::hardware::graphics::common::ChromaSiting;
using aidl::android::hardware::graphics::common::Cta861_3;
using aidl::android::hardware::graphics::common::Dataspace;
using aidl::android::hardware::graphics::common::ExtendableType;
using aidl::android::hardware::graphics::common::PixelFormat;
using aidl::android::hardware::graphics::common::PlaneLayout;
using aidl::android::hardware::graphics::common::PlaneLayoutComponent;
using aidl::android::hardware::graphics::common::PlaneLayoutComponentType;
using aidl::android::hardware::graphics::common::Rect;
using aidl::android::hardware::graphics::common::Smpte2086;
using aidl::android::hardware::graphics::common::StandardMetadataType;
using aidl::android::hardware::graphics::common::XyColor;

namespace {

constexpr char kStandardName[] = "android.hardware.graphics.common.StandardMetadataType";

struct Buffer {
    mg_info info;
    int fd;
    mg::SharedMetadata* meta = nullptr;
    size_t meta_size;
    void* data = MAP_FAILED;
    int locks = 0;

    ~Buffer() {
        if (data != MAP_FAILED) munmap(data, info.size);
        if (meta) munmap(meta, meta_size);
    }
};

PlaneLayoutComponent Component(PlaneLayoutComponentType type, int offset, int size) {
    PlaneLayoutComponent component;
    component.type = {"android.hardware.graphics.common.PlaneLayoutComponentType",
                      static_cast<int64_t>(type)};
    component.offsetInBits = offset;
    component.sizeInBits = size;
    return component;
}

std::vector<PlaneLayout> PlaneLayouts(const mg_info& info) {
    using T = PlaneLayoutComponentType;
    const auto R = T::R, G = T::G, B = T::B, A = T::A, Y = T::Y, CB = T::CB, CR = T::CR;

    struct Plane {
        std::vector<PlaneLayoutComponent> components;
        int bits;
        int subsampling;
    };
    std::vector<Plane> planes;
    switch (info.drm_format) {
        case DRM_FORMAT_ABGR8888:
            planes = {{{Component(R, 0, 8), Component(G, 8, 8), Component(B, 16, 8),
                        Component(A, 24, 8)}, 32, 1}};
            break;
        case DRM_FORMAT_XBGR8888:
            planes = {{{Component(R, 0, 8), Component(G, 8, 8), Component(B, 16, 8)}, 32, 1}};
            break;
        case DRM_FORMAT_ARGB8888:
            planes = {{{Component(B, 0, 8), Component(G, 8, 8), Component(R, 16, 8),
                        Component(A, 24, 8)}, 32, 1}};
            break;
        case DRM_FORMAT_BGR888:
            planes = {{{Component(R, 0, 8), Component(G, 8, 8), Component(B, 16, 8)}, 24, 1}};
            break;
        case DRM_FORMAT_RGB565:
            planes = {{{Component(B, 0, 5), Component(G, 5, 6), Component(R, 11, 5)}, 16, 1}};
            break;
        case DRM_FORMAT_ABGR2101010:
            planes = {{{Component(R, 0, 10), Component(G, 10, 10), Component(B, 20, 10),
                        Component(A, 30, 2)}, 32, 1}};
            break;
        case DRM_FORMAT_ABGR16161616F:
            planes = {{{Component(R, 0, 16), Component(G, 16, 16), Component(B, 32, 16),
                        Component(A, 48, 16)}, 64, 1}};
            break;
        case DRM_FORMAT_R8:
            if (info.hal_format != mg::kBlob) planes = {{{Component(R, 0, 8)}, 8, 1}};
            break;
        case DRM_FORMAT_NV12:
            planes = {{{Component(Y, 0, 8)}, 8, 1},
                      {{Component(CB, 0, 8), Component(CR, 8, 8)}, 16, 2}};
            break;
        case DRM_FORMAT_P010:
            planes = {{{Component(Y, 6, 10)}, 16, 1},
                      {{Component(CB, 6, 10), Component(CR, 22, 10)}, 32, 2}};
            break;
        case DRM_FORMAT_YVU420:
            planes = {{{Component(Y, 0, 8)}, 8, 1},
                      {{Component(CR, 0, 8)}, 8, 2},
                      {{Component(CB, 0, 8)}, 8, 2}};
            break;
    }

    std::vector<PlaneLayout> layouts;
    for (size_t i = 0; i < planes.size(); ++i) {
        PlaneLayout layout;
        layout.components = planes[i].components;
        layout.offsetInBytes = info.offsets[i];
        layout.sampleIncrementInBits = planes[i].bits;
        layout.strideInBytes = info.strides[i];
        layout.widthInSamples = (info.width + planes[i].subsampling - 1) / planes[i].subsampling;
        layout.heightInSamples = (info.height + planes[i].subsampling - 1) / planes[i].subsampling;
        layout.totalSizeInBytes = layout.strideInBytes * layout.heightInSamples;
        layout.horizontalSubsampling = planes[i].subsampling;
        layout.verticalSubsampling = planes[i].subsampling;
        layouts.push_back(std::move(layout));
    }
    return layouts;
}

class Mapper final : public vendor::mapper::IMapperV5Impl {
  public:
    AIMapper_Error importBuffer(const native_handle_t* handle,
                                buffer_handle_t* out) override {
        auto buffer = std::make_unique<Buffer>();
        if (!mg_read_info(handle, &buffer->info)) return AIMAPPER_ERROR_BAD_BUFFER;

        native_handle_t* clone = native_handle_clone(handle);
        if (!clone) return AIMAPPER_ERROR_NO_RESOURCES;

        buffer->fd = clone->data[0];
        buffer->meta_size = mg::kReservedOffset + buffer->info.reserved_size;
        void* meta = mmap(nullptr, buffer->meta_size, PROT_READ | PROT_WRITE, MAP_SHARED,
                          clone->data[1], 0);
        if (meta == MAP_FAILED) {
            native_handle_close(clone);
            native_handle_delete(clone);
            return AIMAPPER_ERROR_NO_RESOURCES;
        }
        buffer->meta = static_cast<mg::SharedMetadata*>(meta);

        std::lock_guard<std::mutex> lock(mLock);
        mBuffers.emplace(clone, std::move(buffer));
        *out = clone;
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error freeBuffer(buffer_handle_t handle) override {
        std::lock_guard<std::mutex> lock(mLock);
        if (!mBuffers.erase(handle)) return AIMAPPER_ERROR_BAD_BUFFER;
        native_handle_close(handle);
        native_handle_delete(const_cast<native_handle_t*>(handle));
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error getTransportSize(buffer_handle_t handle, uint32_t* fds,
                                    uint32_t* ints) override {
        std::lock_guard<std::mutex> lock(mLock);
        if (!Find(handle)) return AIMAPPER_ERROR_BAD_BUFFER;
        *fds = handle->numFds;
        *ints = handle->numInts;
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error lock(buffer_handle_t handle, uint64_t usage, ARect region, int acquire_fence,
                        void** out) override {
        // The fence fd belongs to the mapper from here on.
        const int wait = WaitFence(acquire_fence);

        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer) return AIMAPPER_ERROR_BAD_BUFFER;
        if (wait) return AIMAPPER_ERROR_NO_RESOURCES;
        const mg_info& info = buffer->info;

        // INVALID says nothing about tiling: only trust it for buffers requested for the CPU.
        const bool linear = info.modifier == DRM_FORMAT_MOD_LINEAR ||
                            (info.modifier == DRM_FORMAT_MOD_INVALID && (info.usage & mg::kCpuMask));
        if (!(usage & mg::kCpuMask) || !linear) return AIMAPPER_ERROR_BAD_VALUE;
        if (region.left < 0 || region.top < 0 || region.right < region.left ||
            region.bottom < region.top || region.right > static_cast<int32_t>(info.width) ||
            region.bottom > static_cast<int32_t>(info.height))
            return AIMAPPER_ERROR_BAD_VALUE;

        if (buffer->data == MAP_FAILED) {
            buffer->data = mmap(nullptr, info.size, PROT_READ | PROT_WRITE, MAP_SHARED,
                                buffer->fd, 0);
            if (buffer->data == MAP_FAILED) {
                ALOGE("mmap of dma-buf failed: %s", strerror(errno));
                return AIMAPPER_ERROR_NO_RESOURCES;
            }
        }
        if (!buffer->locks++) Sync(buffer->fd, DMA_BUF_SYNC_START);
        *out = static_cast<uint8_t*>(buffer->data) + info.offsets[0];
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error unlock(buffer_handle_t handle, int* release_fence) override {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer || !buffer->locks) return AIMAPPER_ERROR_BAD_BUFFER;
        if (!--buffer->locks) Sync(buffer->fd, DMA_BUF_SYNC_END);
        *release_fence = -1;
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error flushLockedBuffer(buffer_handle_t handle) override {
        return CycleSync(handle, DMA_BUF_SYNC_END);
    }

    AIMapper_Error rereadLockedBuffer(buffer_handle_t handle) override {
        return CycleSync(handle, DMA_BUF_SYNC_START);
    }

    int32_t getMetadata(buffer_handle_t handle, AIMapper_MetadataType type, void* dest,
                        size_t size) override {
        if (strcmp(type.name, kStandardName)) return -AIMAPPER_ERROR_UNSUPPORTED;
        return getStandardMetadata(handle, type.value, dest, size);
    }

    int32_t getStandardMetadata(buffer_handle_t handle, int64_t type, void* dest,
                                size_t size) override {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer) return -AIMAPPER_ERROR_BAD_BUFFER;
        return Get(*buffer, static_cast<StandardMetadataType>(type), dest, size);
    }

    AIMapper_Error setMetadata(buffer_handle_t handle, AIMapper_MetadataType type,
                               const void* metadata, size_t size) override {
        if (strcmp(type.name, kStandardName)) return AIMAPPER_ERROR_UNSUPPORTED;
        return setStandardMetadata(handle, type.value, metadata, size);
    }

    AIMapper_Error setStandardMetadata(buffer_handle_t handle, int64_t type,
                                       const void* metadata, size_t size) override {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer) return AIMAPPER_ERROR_BAD_BUFFER;
        mg::SharedMetadata* meta = buffer->meta;

        return applyStandardMetadata(
                static_cast<StandardMetadataType>(type), metadata, size,
                [&]<StandardMetadataType T>(auto&& value) -> AIMapper_Error {
                    if constexpr (T == StandardMetadataType::DATASPACE) {
                        meta->dataspace = static_cast<int32_t>(value);
                    } else if constexpr (T == StandardMetadataType::BLEND_MODE) {
                        meta->blend_mode = static_cast<int32_t>(value);
                    } else if constexpr (T == StandardMetadataType::SMPTE2086) {
                        meta->has_smpte2086 = value.has_value();
                        if (value) {
                            const float v[10] = {
                                    value->primaryRed.x,   value->primaryRed.y,
                                    value->primaryGreen.x, value->primaryGreen.y,
                                    value->primaryBlue.x,  value->primaryBlue.y,
                                    value->whitePoint.x,   value->whitePoint.y,
                                    value->maxLuminance,   value->minLuminance};
                            memcpy(meta->smpte2086, v, sizeof(v));
                        }
                    } else if constexpr (T == StandardMetadataType::CTA861_3) {
                        meta->has_cta861_3 = value.has_value();
                        if (value) {
                            meta->cta861_3[0] = value->maxContentLightLevel;
                            meta->cta861_3[1] = value->maxFrameAverageLightLevel;
                        }
                    } else {
                        return AIMAPPER_ERROR_UNSUPPORTED;
                    }
                    return AIMAPPER_ERROR_NONE;
                });
    }

    AIMapper_Error listSupportedMetadataTypes(const AIMapper_MetadataTypeDescription** out,
                                              size_t* count) override {
        static const std::vector<AIMapper_MetadataTypeDescription> descriptions = [] {
            using S = StandardMetadataType;
            std::vector<AIMapper_MetadataTypeDescription> list;
            for (S type : kTypes) {
                const bool settable = type == S::DATASPACE || type == S::BLEND_MODE ||
                                      type == S::SMPTE2086 || type == S::CTA861_3;
                list.push_back({{kStandardName, static_cast<int64_t>(type)}, "", true, settable,
                                {}});
            }
            return list;
        }();
        *out = descriptions.data();
        *count = descriptions.size();
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error dumpBuffer(buffer_handle_t handle, AIMapper_DumpBufferCallback callback,
                              void* context) override {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer) return AIMAPPER_ERROR_BAD_BUFFER;
        Dump(*buffer, callback, context);
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error dumpAllBuffers(AIMapper_BeginDumpBufferCallback begin,
                                  AIMapper_DumpBufferCallback callback, void* context) override {
        std::lock_guard<std::mutex> lock(mLock);
        for (const auto& [handle, buffer] : mBuffers) {
            begin(context);
            Dump(*buffer, callback, context);
        }
        return AIMAPPER_ERROR_NONE;
    }

    AIMapper_Error getReservedRegion(buffer_handle_t handle, void** region,
                                     uint64_t* size) override {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer) return AIMAPPER_ERROR_BAD_BUFFER;
        *size = buffer->info.reserved_size;
        *region = *size ? reinterpret_cast<uint8_t*>(buffer->meta) + mg::kReservedOffset : nullptr;
        return AIMAPPER_ERROR_NONE;
    }

  private:
    using S = StandardMetadataType;
    static constexpr S kTypes[] = {
            S::BUFFER_ID,         S::NAME,          S::WIDTH,
            S::HEIGHT,            S::LAYER_COUNT,   S::PIXEL_FORMAT_REQUESTED,
            S::PIXEL_FORMAT_FOURCC, S::PIXEL_FORMAT_MODIFIER, S::USAGE,
            S::ALLOCATION_SIZE,   S::PROTECTED_CONTENT, S::COMPRESSION,
            S::INTERLACED,        S::CHROMA_SITING, S::PLANE_LAYOUTS,
            S::CROP,              S::DATASPACE,     S::BLEND_MODE,
            S::SMPTE2086,         S::CTA861_3,      S::STRIDE};

    Buffer* Find(buffer_handle_t handle) {
        const auto it = mBuffers.find(handle);
        return it == mBuffers.end() ? nullptr : it->second.get();
    }

    static int WaitFence(int fence) {
        if (fence < 0) return 0;
        pollfd fd = {fence, POLLIN, 0};
        int ret;
        do {
            ret = poll(&fd, 1, 5000);
        } while (ret < 0 && errno == EINTR);
        close(fence);
        return ret == 1 ? 0 : -1;
    }

    static void Sync(int fd, uint64_t phase) {
        dma_buf_sync sync = {phase | DMA_BUF_SYNC_RW};
        int ret;
        do {
            ret = ioctl(fd, DMA_BUF_IOCTL_SYNC, &sync);
        } while (ret < 0 && (errno == EINTR || errno == EAGAIN));
        if (ret) ALOGW("DMA_BUF_IOCTL_SYNC failed: %s", strerror(errno));
    }

    AIMapper_Error CycleSync(buffer_handle_t handle, uint64_t phase) {
        std::lock_guard<std::mutex> lock(mLock);
        Buffer* buffer = Find(handle);
        if (!buffer || !buffer->locks) return AIMAPPER_ERROR_BAD_BUFFER;
        Sync(buffer->fd, phase);
        return AIMAPPER_ERROR_NONE;
    }

    static int32_t Get(const Buffer& buffer, StandardMetadataType type, void* dest, size_t size) {
        const mg_info& info = buffer.info;
        const mg::SharedMetadata& meta = *buffer.meta;

        return provideStandardMetadata(
                type, dest, size,
                [&]<StandardMetadataType T>(auto&& provide) -> int32_t {
                    if constexpr (T == S::BUFFER_ID) {
                        return provide(info.id);
                    } else if constexpr (T == S::NAME) {
                        return provide(std::string(meta.name, strnlen(meta.name, sizeof(meta.name))));
                    } else if constexpr (T == S::WIDTH) {
                        return provide(info.width);
                    } else if constexpr (T == S::HEIGHT) {
                        return provide(info.height);
                    } else if constexpr (T == S::LAYER_COUNT) {
                        return provide(1);
                    } else if constexpr (T == S::PIXEL_FORMAT_REQUESTED) {
                        return provide(static_cast<PixelFormat>(info.hal_format));
                    } else if constexpr (T == S::PIXEL_FORMAT_FOURCC) {
                        return provide(info.drm_format);
                    } else if constexpr (T == S::PIXEL_FORMAT_MODIFIER) {
                        return provide(info.modifier);
                    } else if constexpr (T == S::USAGE) {
                        return provide(static_cast<BufferUsage>(info.usage));
                    } else if constexpr (T == S::ALLOCATION_SIZE) {
                        return provide(info.size);
                    } else if constexpr (T == S::PROTECTED_CONTENT) {
                        return provide(0);
                    } else if constexpr (T == S::COMPRESSION) {
                        return provide(ExtendableType{
                                "android.hardware.graphics.common.Compression", 0});
                    } else if constexpr (T == S::INTERLACED) {
                        return provide(ExtendableType{
                                "android.hardware.graphics.common.Interlaced", 0});
                    } else if constexpr (T == S::CHROMA_SITING) {
                        return provide(ExtendableType{
                                "android.hardware.graphics.common.ChromaSiting",
                                static_cast<int64_t>(ChromaSiting::NONE)});
                    } else if constexpr (T == S::PLANE_LAYOUTS) {
                        return provide(PlaneLayouts(info));
                    } else if constexpr (T == S::CROP) {
                        std::vector<Rect> crops;
                        for (const PlaneLayout& plane : PlaneLayouts(info)) {
                            Rect crop;
                            crop.left = crop.top = 0;
                            crop.right = plane.widthInSamples;
                            crop.bottom = plane.heightInSamples;
                            crops.push_back(crop);
                        }
                        return provide(crops);
                    } else if constexpr (T == S::DATASPACE) {
                        return provide(static_cast<Dataspace>(meta.dataspace));
                    } else if constexpr (T == S::BLEND_MODE) {
                        return provide(static_cast<BlendMode>(meta.blend_mode));
                    } else if constexpr (T == S::SMPTE2086) {
                        std::optional<Smpte2086> value;
                        if (meta.has_smpte2086) {
                            const float* v = meta.smpte2086;
                            value.emplace();
                            value->primaryRed = XyColor{v[0], v[1]};
                            value->primaryGreen = XyColor{v[2], v[3]};
                            value->primaryBlue = XyColor{v[4], v[5]};
                            value->whitePoint = XyColor{v[6], v[7]};
                            value->maxLuminance = v[8];
                            value->minLuminance = v[9];
                        }
                        return provide(value);
                    } else if constexpr (T == S::CTA861_3) {
                        std::optional<Cta861_3> value;
                        if (meta.has_cta861_3) {
                            value.emplace();
                            value->maxContentLightLevel = meta.cta861_3[0];
                            value->maxFrameAverageLightLevel = meta.cta861_3[1];
                        }
                        return provide(value);
                    } else if constexpr (T == S::STRIDE) {
                        return provide(info.pixel_stride);
                    } else {
                        return -AIMAPPER_ERROR_UNSUPPORTED;
                    }
                });
    }

    static void Dump(const Buffer& buffer, AIMapper_DumpBufferCallback callback, void* context) {
        for (S type : kTypes) {
            const int32_t size = Get(buffer, type, nullptr, 0);
            if (size <= 0) continue;
            std::vector<uint8_t> data(size);
            Get(buffer, type, data.data(), data.size());
            callback(context, {kStandardName, static_cast<int64_t>(type)}, data.data(),
                     data.size());
        }
    }

    std::mutex mLock;
    std::unordered_map<buffer_handle_t, std::unique_ptr<Buffer>> mBuffers;
};

}  // namespace

extern "C" __attribute__((visibility("default"))) uint32_t ANDROID_HAL_MAPPER_VERSION =
        AIMAPPER_VERSION_5;

extern "C" __attribute__((visibility("default"))) AIMapper_Error AIMapper_loadIMapper(
        AIMapper** out) {
    static vendor::mapper::IMapperProvider<Mapper> provider;
    return provider.load(out);
}
