#define LOG_TAG "minigbm_mesa"

#include <aidl/android/hardware/graphics/allocator/AllocationError.h>
#include <aidl/android/hardware/graphics/allocator/BnAllocator.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <gbm.h>
#include <log/log.h>
#include <sys/mman.h>
#include <sys/system_properties.h>

#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <string>

#include "mg_common.h"

using aidl::android::hardware::common::NativeHandle;
using aidl::android::hardware::graphics::allocator::AllocationError;
using aidl::android::hardware::graphics::allocator::AllocationResult;
using aidl::android::hardware::graphics::allocator::BnAllocator;
using aidl::android::hardware::graphics::allocator::BufferDescriptorInfo;

namespace {

// What to ask GBM for. Formats that GBM can't allocate are laid out by hand in a linear R8 bo.
struct Spec {
    uint32_t drm_format;
    uint32_t bytes_per_pixel;  // of plane 0
    bool emulated;
};

bool GetSpec(int32_t format, uint64_t usage, Spec* out) {
    switch (format) {
        case mg::kRgba8888: *out = {DRM_FORMAT_ABGR8888, 4, false}; break;
        case mg::kRgbx8888: *out = {DRM_FORMAT_XBGR8888, 4, false}; break;
        case mg::kBgra8888: *out = {DRM_FORMAT_ARGB8888, 4, false}; break;
        case mg::kRgb565: *out = {DRM_FORMAT_RGB565, 2, false}; break;
        case mg::kRgbaFp16: *out = {DRM_FORMAT_ABGR16161616F, 8, false}; break;
        case mg::kRgba1010102: *out = {DRM_FORMAT_ABGR2101010, 4, false}; break;
        case mg::kR8: *out = {DRM_FORMAT_R8, 1, false}; break;
        case mg::kRgb888: *out = {DRM_FORMAT_BGR888, 3, true}; break;
        case mg::kBlob: *out = {DRM_FORMAT_R8, 1, true}; break;
        case mg::kYcbcr420888: *out = {DRM_FORMAT_NV12, 1, true}; break;
        case mg::kYcbcrP010: *out = {DRM_FORMAT_P010, 2, true}; break;
        case mg::kYv12: *out = {DRM_FORMAT_YVU420, 1, true}; break;
        case mg::kImplementationDefined:
            if (usage & (mg::kCameraMask | mg::kVideoEncoder))
                *out = {DRM_FORMAT_NV12, 1, true};
            else
                *out = {DRM_FORMAT_XBGR8888, 4, false};
            break;
        default: return false;
    }
    return true;
}

uint32_t Align(uint32_t value, uint32_t alignment) {
    return (value + alignment - 1) / alignment * alignment;
}

class Allocator final : public BnAllocator {
  public:
    explicit Allocator(gbm_device* gbm) : mGbm(gbm) {}

    // Only the pre-AIMapper path uses the opaque descriptor.
    ndk::ScopedAStatus allocate(const std::vector<uint8_t>&, int32_t,
                                AllocationResult*) override {
        return Error(AllocationError::UNSUPPORTED);
    }

    ndk::ScopedAStatus allocate2(const BufferDescriptorInfo& info, int32_t count,
                                 AllocationResult* result) override {
        if (!Supported(info)) return Error(AllocationError::UNSUPPORTED);
        if (count < 0) return Error(AllocationError::BAD_DESCRIPTOR);

        for (int32_t i = 0; i < count; ++i) {
            NativeHandle handle;
            if (!AllocateOne(info, &handle, &result->stride)) {
                result->buffers.clear();
                return Error(AllocationError::NO_RESOURCES);
            }
            result->buffers.push_back(std::move(handle));
        }
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus isSupported(const BufferDescriptorInfo& info, bool* out) override {
        *out = Supported(info);
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus getIMapperLibrarySuffix(std::string* out) override {
        *out = "minigbm_mesa";
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus isMultiViewSupported(const std::vector<BufferDescriptorInfo>&, int32_t,
                                            bool* out) override {
        *out = false;
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus allocateMultiView(const std::vector<BufferDescriptorInfo>&, int32_t,
                                         AllocationResult*) override {
        return Error(AllocationError::UNSUPPORTED);
    }

  private:
    static ndk::ScopedAStatus Error(AllocationError error) {
        return ndk::ScopedAStatus::fromServiceSpecificError(static_cast<int32_t>(error));
    }

    static bool Supported(const BufferDescriptorInfo& info) {
        const auto usage = static_cast<uint64_t>(info.usage);
        const auto format = static_cast<int32_t>(info.format);
        Spec spec;
        if (!GetSpec(format, usage, &spec)) return false;
        if (info.width <= 0 || info.height <= 0 || info.layerCount != 1) return false;
        if (info.reservedSize < 0 || !info.additionalOptions.empty()) return false;
        if (usage & mg::kProtected) return false;
        if (format == mg::kBlob) return info.height == 1 && info.width <= 16384 * 16384;
        return info.width <= 16384 && info.height <= 16384;
    }

    bool AllocateOne(const BufferDescriptorInfo& desc, NativeHandle* out, int32_t* out_stride) {
        const auto usage = static_cast<uint64_t>(desc.usage);
        const uint32_t width = desc.width, height = desc.height;
        Spec spec;
        GetSpec(static_cast<int32_t>(desc.format), usage, &spec);

        uint32_t flags = 0;
        if (usage & (mg::kGpuRenderTarget)) flags |= GBM_BO_USE_RENDERING;
        if (usage & (mg::kComposerOverlay | mg::kComposerClientTarget | mg::kComposerCursor))
            flags |= GBM_BO_USE_SCANOUT;
        // The mapper mmaps the dma-buf, so CPU buffers have to be linear.
        if ((usage & (mg::kCpuMask | mg::kCameraMask | mg::kVideoEncoder)) || spec.emulated)
            flags |= GBM_BO_USE_LINEAR;

        uint32_t bo_width = width, bo_height = height, bo_format = spec.drm_format;
        if (spec.emulated) {
            bo_format = GBM_FORMAT_R8;
            if (static_cast<int32_t>(desc.format) == mg::kBlob) {
                bo_width = width <= 4096 * 16384 ? 4096 : 16384;
                bo_height = (width + bo_width - 1) / bo_width;
            } else {
                // 768 keeps RGB888 strides a multiple of 3 as well as of 256.
                bo_width = Align(width * spec.bytes_per_pixel,
                                 spec.bytes_per_pixel == 3 ? 768 : 256);
                if (spec.drm_format != DRM_FORMAT_BGR888) bo_height = height + (height + 1) / 2;
            }
        }

        mg_info info = {};
        info.magic = MG_MAGIC;
        info.width = width;
        info.height = height;
        info.hal_format = static_cast<int32_t>(desc.format);
        info.drm_format = spec.drm_format;
        info.usage = usage;
        info.reserved_size = desc.reservedSize;
        info.id = (static_cast<uint64_t>(getpid()) << 32) | ++mNextId;

        ndk::ScopedFileDescriptor buffer_fd;
        {
            std::lock_guard<std::mutex> lock(mLock);
            gbm_bo* bo = gbm_bo_create(mGbm, bo_width, bo_height, bo_format, flags);
            // Not every driver/format pair can be rendered to or scanned out linearly.
            if (!bo && (flags & GBM_BO_USE_SCANOUT))
                bo = gbm_bo_create(mGbm, bo_width, bo_height, bo_format,
                                   flags &= ~GBM_BO_USE_SCANOUT);
            if (!bo && (flags & GBM_BO_USE_LINEAR))
                bo = gbm_bo_create(mGbm, bo_width, bo_height, bo_format,
                                   flags & ~GBM_BO_USE_RENDERING);
            if (!bo) {
                ALOGE("gbm_bo_create %ux%u format %#x flags %#x failed: %s", bo_width, bo_height,
                      bo_format, flags, strerror(errno));
                return false;
            }

            info.modifier = gbm_bo_get_modifier(bo);
            info.num_planes = std::min(gbm_bo_get_plane_count(bo), MG_MAX_PLANES);
            for (uint32_t p = 0; p < info.num_planes; ++p) {
                info.strides[p] = gbm_bo_get_stride_for_plane(bo, p);
                info.offsets[p] = gbm_bo_get_offset(bo, p);
            }
            buffer_fd.set(gbm_bo_get_fd(bo));
            gbm_bo_destroy(bo);  // the dma-buf keeps the memory alive
        }
        if (buffer_fd.get() < 0) return false;

        const off_t size = lseek(buffer_fd.get(), 0, SEEK_END);
        if (size < 0) return false;
        info.size = size;

        const uint32_t stride = info.strides[0];
        if (spec.emulated) {
            info.modifier = DRM_FORMAT_MOD_LINEAR;
            const uint32_t luma = stride * height;
            if (spec.drm_format == DRM_FORMAT_NV12 || spec.drm_format == DRM_FORMAT_P010) {
                info.num_planes = 2;
                info.strides[1] = stride;
                info.offsets[1] = luma;
            } else if (spec.drm_format == DRM_FORMAT_YVU420) {
                // Android YV12: Y, Cr, Cb with 16-byte aligned chroma strides.
                const uint32_t chroma = Align(stride / 2, 16);
                info.num_planes = 3;
                info.strides[1] = info.strides[2] = chroma;
                info.offsets[1] = luma;
                info.offsets[2] = luma + chroma * ((height + 1) / 2);
            }
        }
        info.pixel_stride = static_cast<int32_t>(desc.format) == mg::kBlob
                                    ? width
                                    : stride / spec.bytes_per_pixel;

        ndk::ScopedFileDescriptor meta_fd(memfd_create("minigbm_mesa", MFD_CLOEXEC));
        const size_t meta_size = mg::kReservedOffset + info.reserved_size;
        if (meta_fd.get() < 0 || ftruncate(meta_fd.get(), meta_size)) return false;

        mg::SharedMetadata meta = {};
        memcpy(meta.name, desc.name.data(), std::min(desc.name.size(), sizeof(meta.name) - 1));
        if (pwrite(meta_fd.get(), &meta, sizeof(meta), 0) != sizeof(meta)) return false;

        out->fds.push_back(std::move(buffer_fd));
        out->fds.push_back(std::move(meta_fd));
        out->ints.resize(MG_NUM_INTS);
        memcpy(out->ints.data(), &info, sizeof(info));
        *out_stride = info.pixel_stride;
        return true;
    }

    gbm_device* const mGbm;
    std::mutex mLock;
    std::atomic<uint32_t> mNextId{0};
};

gbm_device* OpenGbmDevice() {
    // ro.vendor.minigbm_mesa.node selects the GPU on multi-GPU machines.
    char node[PROP_VALUE_MAX] = {};
    __system_property_get("ro.vendor.minigbm_mesa.node", node);

    for (int minor = 128; minor < 192; ++minor) {
        const std::string path = node[0] ? node : "/dev/dri/renderD" + std::to_string(minor);
        const int fd = open(path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) continue;
        if (gbm_device* gbm = gbm_create_device(fd)) {
            ALOGI("using %s (%s)", path.c_str(), gbm_device_get_backend_name(gbm));
            return gbm;
        }
        close(fd);
    }
    return nullptr;
}

}  // namespace

int main() {
    gbm_device* gbm = OpenGbmDevice();
    LOG_ALWAYS_FATAL_IF(!gbm, "no usable DRM render node");

    ABinderProcess_setThreadPoolMaxThreadCount(4);
    auto allocator = ndk::SharedRefBase::make<Allocator>(gbm);
    const std::string name = std::string(Allocator::descriptor) + "/default";
    const binder_status_t status =
            AServiceManager_addService(allocator->asBinder().get(), name.c_str());
    LOG_ALWAYS_FATAL_IF(status != STATUS_OK, "failed to register %s: %d", name.c_str(), status);

    ABinderProcess_startThreadPool();
    ABinderProcess_joinThreadPool();
    return 1;
}
