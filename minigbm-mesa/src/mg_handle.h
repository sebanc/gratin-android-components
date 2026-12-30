/*
 * Buffer handle shared by the allocator, the mapper and Mesa's u_gralloc (C and C++).
 * fds[0] = dma-buf holding every plane, fds[1] = shared metadata (memfd).
 */
#ifndef MG_HANDLE_H
#define MG_HANDLE_H

#include <cutils/native_handle.h>
#include <stdint.h>

#define MG_MAGIC 0x4d47424du
#define MG_MAX_PLANES 4
#define MG_NUM_FDS 2

struct mg_info {
   uint32_t magic;
   uint32_t width, height;
   int32_t hal_format;
   uint32_t drm_format;
   uint32_t num_planes;
   uint32_t pixel_stride;
   uint32_t reserved0;
   uint32_t strides[MG_MAX_PLANES];
   uint32_t offsets[MG_MAX_PLANES];
   uint64_t usage, modifier, size, id, reserved_size;
};

#define MG_NUM_INTS (sizeof(struct mg_info) / sizeof(int))

static inline int mg_read_info(const native_handle_t *h, struct mg_info *info)
{
   if (!h || h->numFds != MG_NUM_FDS || h->numInts != (int)MG_NUM_INTS)
      return 0;
   __builtin_memcpy(info, &h->data[MG_NUM_FDS], sizeof(*info));
   return info->magic == MG_MAGIC;
}

#endif
