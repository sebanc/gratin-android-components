#!/bin/bash

set -e

# Usage: build.sh ANDROID_BUILD_DIR NDK_DIR API
set -euo pipefail

src=$(cd "$(dirname "$0")" && pwd)
top=$1 ndk=$2 api=$3
toolchain=$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin
cxx=$toolchain/x86_64-linux-android$api-clang++
cc=$toolchain/x86_64-linux-android$api-clang
gfx=$top/out/gfxlibs
obj=$top/build-cache/minigbm-mesa
rm -rf "$obj"
mkdir -p "$obj"/{gen/include,gen/src}

# AIDL NDK bindings from the frozen interface snapshots.
common=$top/hardware/interfaces/common/aidl/aidl_api/android.hardware.common/2
graphics=$top/hardware/interfaces/graphics/common/aidl/aidl_api/android.hardware.graphics.common/7
allocator=$top/hardware/interfaces/graphics/allocator/aidl/aidl_api/android.hardware.graphics.allocator/3
for spec in "$common:2" "$graphics:7" "$allocator:3"; do
	dir=${spec%:*}
	find "$dir" -name '*.aidl' -print0 | xargs -0 "$top/prebuilts/build-tools/linux-x86/bin/aidl" --lang=ndk --structured \
		--stability vintf --min_sdk_version 31 --version "${spec##*:}" --hash "$(cat "$dir/.hash")" \
		-I "$common" -I "$graphics" -I "$allocator" -h "$obj/gen/include" -o "$obj/gen/src"
done

includes=(
	-I"$src/src" -I"$obj/gen/include"
	-I"$top/frameworks/native/libs/binder/ndk/include_cpp"
	-I"$top/frameworks/native/libs/binder/ndk/include_platform"
	-I"$top/hardware/interfaces/graphics/mapper/stable-c/include"
	-I"$top/hardware/interfaces/graphics/mapper/stable-c/implutils/include"
	-I"$top/system/core/libcutils/include"
	-I"$top/system/libbase/include"
	-I"$top/system/logging/liblog/include"
	-I"$gfx/include" -I"$gfx/include/libdrm"
)
flags=(-std=c++20 -O2 -fPIC -fvisibility=hidden -Wall -Werror=return-type "${includes[@]}")

# libbinder_ndk symbols that vendor code gets on the device but the NDK stub lacks.
"$cc" -shared -nostdlib -Wl,-soname,libbinder_ndk.so -o "$obj/libbinder_ndk.so" -x c - <<'STUB'
void AServiceManager_addService(void) {}
void AIBinder_markVintfStability(void) {}
void ABinderProcess_setThreadPoolMaxThreadCount(void) {}
void ABinderProcess_startThreadPool(void) {}
void ABinderProcess_joinThreadPool(void) {}
STUB

"$cxx" "${flags[@]}" -c "$top/system/core/libcutils/native_handle.cpp" -o "$obj/native_handle.o"

gen=()
while IFS= read -r -d '' file; do gen+=("$file"); done < <(find "$obj/gen/src" -name '*.cpp' -print0)

mkdir -p "$gfx/bin/hw" "$gfx/lib64/hw"
"$cxx" "${flags[@]}" -static-libstdc++ -Wl,--no-undefined \
	"$src/src/allocator.cpp" "${gen[@]}" \
	-L"$gfx/lib64" -lgbm_mesa "$obj/libbinder_ndk.so" -lbinder_ndk -llog \
	-o "$gfx/bin/hw/android.hardware.graphics.allocator-service.minigbm"
"$cxx" "${flags[@]}" -shared -static-libstdc++ -Wl,--no-undefined -Wl,-soname,mapper.minigbm.so \
	"$src/src/mapper.cpp" "$obj/native_handle.o" -llog -lbinder_ndk \
	-o "$gfx/lib64/hw/mapper.minigbm.so"
"$toolchain/llvm-strip" "$gfx/bin/hw/android.hardware.graphics.allocator-service.minigbm" \
	"$gfx/lib64/hw/mapper.minigbm.so"
