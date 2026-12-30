#!/usr/bin/env bash

ANDROID_API=37
ANDROID_BRANCH="android-17.0.0_r1"
ANDROID_NDK_VER=30

if ( ! test -z {,} ); then echo "Must be ran with \"sudo bash\""; exit 1; fi
if [ $(whoami) != "root" ]; then echo "Please run with sudo"; exit 1; fi

rm -rf ./chroot || { echo "Failed to extract arch chroot"; exit 1; }
mkdir -p ./chroot/build || { echo "Failed to extract arch chroot"; exit 1; }
curl -L https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst -o /tmp/archlinux-bootstrap.tar.zst || { echo "Failed to extract arch chroot"; exit 1; }
tar --zstd --strip 1 -xf /tmp/archlinux-bootstrap.tar.zst -C ./chroot || { echo "Failed to extract arch chroot"; exit 1; }
rm /tmp/archlinux-bootstrap.tar.zst || { echo "Failed to extract arch chroot"; exit 1; }

cp -r ./minigbm-mesa ./patches ./chroot/root/ || { echo "Failed to copy Gratin patches"; exit 1; }

cat >./chroot/init <<CHROOT_INIT
#!/bin/bash
set -e

export HOME=/root
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export TERM=xterm-256color

echo 'nameserver 8.8.8.8' > /etc/resolv.conf

cur_speed=0; for i in https://geo.mirror.pkgbuild.com https://mirrors.rit.edu/archlinux https://archlinux.mirror.digitalpacific.com.au; do if ! avg_speed=\$(curl -fsS -m 5 -r 0-1048576 -w '%{speed_download}' -o /dev/null --url "\${i}/core/os/x86_64/core.db" 2> /dev/null); then avg_speed=0; fi; echo Download speed rating for mirror \${i} is \${avg_speed}; if [ \${avg_speed} -gt \${cur_speed} ]; then cur_speed=\${avg_speed}; default_mirror=\${i}; fi; done; echo Using mirror \${default_mirror}; sed -i "s@#Server = \${default_mirror}@Server = \${default_mirror}@g" /etc/pacman.d/mirrorlist

pacman-key --init
pacman-key --populate
pacman -Syu --noconfirm --needed android-tools base-devel btrfs-progs cbindgen clang cmake git glslang gzip libpciaccess lz4 make meson ninja parallel patchelf python-mako python-packaging python-yaml rustup spirv-llvm-translator squashfs-tools tar unzip xz zip zstd

git config --global user.email "a@a.com"
git config --global user.name "A"
git config --global advice.detachedHead false

mkdir -p /root/android-build
truncate -s 60G /root/build_image.img
mkfs.btrfs /root/build_image.img
mount -o compress-force=zstd /root/build_image.img /root/android-build
cd /root/android-build

mkdir ./bin
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o ./bin/repo
chmod 0755 ./bin/repo
yes | ./bin/repo init -u "https://android.googlesource.com/platform/manifest" -b "${ANDROID_BRANCH}" --depth=1 -g default,-darwin
cp ./.repo/manifests/default.xml ./.repo/manifests/default.orig
sed -i '/darwin/d' ./.repo/manifests/default.xml
sed -i '/arm64" \/>/d' ./.repo/manifests/default.xml

while read -r line; do
	if [ "\$(echo "\${line}" | cut -d' ' -f1)" == "<project" ]; then
		name="\$(echo "\${line}" | cut -d'"' -f2)"
		path="\$(echo "\${line}" | cut -d'"' -f4)"
		echo "Syncing "\${name}" git repository"
		for i in {1..10}; do
			git clone --depth 1 -b "${ANDROID_BRANCH}" https://android.googlesource.com/"\${path}" "\${name}" && break
			if [ "\${i}" -eq 10 ]; then echo "Syncing of "\${name}" git repository failed"; sleep 10; exit 1; fi
		done
		rm -r "\${name}"/.git
	elif [ "\$(echo "\${line}" | cut -d' ' -f1)" == "<linkfile" ]; then
		src="\$(echo "\${line}" | cut -d'"' -f2)"
		dest="\$(echo "\${line}" | cut -d'"' -f4)"
		ln -s \$(realpath --relative-to=\$(dirname "\${dest}") "\${name}"/"\${src}") "\${dest}"
	elif [ "\$(echo "\${line}" | cut -d' ' -f1)" == "<copyfile" ]; then
		src="\$(echo "\${line}" | cut -d'"' -f2)"
		dest="\$(echo "\${line}" | cut -d'"' -f4)"
		cp "\${name}"/"\${src}" "\${dest}"
	fi
done < ./.repo/manifests/default.xml

source build/envsetup.sh
lunch aosp_cf_x86_64_phone-aosp_current-user
sed -i -e 's|^\t"path/filepath"$|&\n\t"runtime/debug"|' -e 's|^\tflag.Parse()$|&\n\tdebug.SetGCPercent(50)\n\tdebug.SetMemoryLimit(24 << 30)|' build/soong/cmd/soong_build/main.go
grep -n 'debug\.' build/soong/cmd/soong_build/main.go
m -j4 com.android.hardware.boot com.android.hardware.gatekeeper.nonsecure com.android.hardware.keymint.rust_nonsecure com.android.hardware.security.secretkeeper com.android.hardware.security.authgraph
mkdir -p ./final/android
if [ -d ./out/target/product/vsoc_x86_64/system ]; then cp -r ./out/target/product/vsoc_x86_64/system ./final/android/; fi
if [ -d ./out/target/product/vsoc_x86_64/vendor ]; then cp -r ./out/target/product/vsoc_x86_64/vendor ./final/android/; fi
find ./final/android/vendor/apex/ -exec setfattr -h -n security.selinux -v 'u:object_r:vendor_apex_file:s0' {} +
mv ./prebuilts/build-tools ./build-tools
rm -rf ./out/target ./prebuilts
mkdir ./prebuilts
mv ./build-tools ./prebuilts/build-tools

curl -L https://dl.google.com/android/repository/android-ndk-r${ANDROID_NDK_VER}-linux.zip -o ./android-ndk.zip
unzip -q android-ndk.zip -d .
rm android-ndk.zip
export PATH=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin:\$PATH

mkdir ./bionic-compat
cat >./bionic-compat/argp.h  <<'ARGPARSE'
#pragma once
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

#include <errno.h>
#include <stdio.h>

typedef int error_t;

#ifndef program_invocation_short_name
#define program_invocation_short_name ((char *)"elfutils")
#endif

struct argp_option {
    const char *name;
    int key;
    const char *arg;
    int flags;
    const char *doc;
    int group;
};

struct argp_state {
    const struct argp *root_argp;
    int argc;
    char **argv;
    int next;
    unsigned flags;
    unsigned arg_num;
    int quoted;
    void *input;
    void **child_inputs;
    void *hook;
    char *name;
    FILE *err_stream;
    FILE *out_stream;
    void *pstate;
};

struct argp_child {
    const struct argp *argp;
    int flags;
    const char *header;
    int group;
};

typedef error_t (*argp_parser_t)(int key, char *arg, struct argp_state *state);

struct argp {
    const struct argp_option *options;
    argp_parser_t parser;
    const char *args_doc;
    const char *doc;
    const struct argp_child *children;
    char *(*help_filter)(int key, const char *text, void *input);
    const char *argp_domain;
};

#define OPTION_ARG_OPTIONAL 0x1
#define OPTION_HIDDEN 0x2
#define OPTION_ALIAS 0x4
#define OPTION_DOC 0x8
#define OPTION_NO_USAGE 0x10

#define ARGP_ERR_UNKNOWN E2BIG
#define ARGP_KEY_ARG 0
#define ARGP_KEY_END 0x1000001
#define ARGP_KEY_NO_ARGS 0x1000002
#define ARGP_KEY_INIT 0x1000003
#define ARGP_KEY_FINI 0x1000007
#define ARGP_KEY_SUCCESS 0x1000004
#define ARGP_KEY_ERROR 0x1000005

#define ARGP_IN_ORDER 0x1
#define ARGP_NO_ERRS 0x2
#define ARGP_NO_ARGS 0x4
#define ARGP_PARSE_ARGV0 0x8
#define ARGP_NO_HELP 0x10
#define ARGP_NO_EXIT 0x20
#define ARGP_LONG_ONLY 0x40
#define ARGP_SILENT (ARGP_NO_ERRS | ARGP_NO_HELP | ARGP_NO_EXIT)

#define ARGP_HELP_USAGE 0x01
#define ARGP_HELP_SHORT_USAGE 0x02
#define ARGP_HELP_SEE 0x04
#define ARGP_HELP_LONG 0x08
#define ARGP_HELP_PRE_DOC 0x10
#define ARGP_HELP_POST_DOC 0x20
#define ARGP_HELP_DOC (ARGP_HELP_PRE_DOC | ARGP_HELP_POST_DOC)
#define ARGP_HELP_BUG_ADDR 0x40
#define ARGP_HELP_LONG_ONLY 0x80
#define ARGP_HELP_EXIT_ERR 0x100
#define ARGP_HELP_EXIT_OK 0x200
#define ARGP_HELP_STD_ERR (ARGP_HELP_SEE | ARGP_HELP_EXIT_ERR)
#define ARGP_HELP_STD_USAGE (ARGP_HELP_SHORT_USAGE | ARGP_HELP_SEE | ARGP_HELP_EXIT_ERR)
#define ARGP_HELP_STD_HELP (ARGP_HELP_SHORT_USAGE | ARGP_HELP_LONG | ARGP_HELP_EXIT_OK | ARGP_HELP_DOC | ARGP_HELP_BUG_ADDR)

extern void (*argp_program_version_hook)(FILE *stream, struct argp_state *state);
extern const char *argp_program_version;
extern const char *argp_program_bug_address;
extern error_t argp_err_exit_status;

static inline error_t argp_parse(const struct argp *argp, int argc, char **argv, unsigned flags, int *arg_index, void *input) { return 0; }
static inline void argp_usage(const struct argp_state *state) {}
static inline void argp_error(const struct argp_state *state, const char *fmt, ...) {}
static inline void argp_failure(const struct argp_state *state, int status, int errnum, const char *fmt, ...) {}
static inline void argp_state_help(const struct argp_state *state, FILE *stream, unsigned flags) {}
static inline void argp_help(const struct argp *argp, FILE *stream, unsigned flags, char *name) {}

#pragma GCC diagnostic pop
ARGPARSE
cat >./bionic-compat/libintl.h <<'LIBINTL'
#pragma once
#define gettext(msgid) ((char *)(msgid))
#define dgettext(domainname, msgid) ((char *)(msgid))
#define dcgettext(domainname, msgid, category) ((char *)(msgid))
#define ngettext(msgid1, msgid2, n) ((char *)((n) == 1 ? (msgid1) : (msgid2)))
#define dngettext(domainname, msgid1, msgid2, n) ((char *)((n) == 1 ? (msgid1) : (msgid2)))
#define textdomain(domainname) ((char *)(domainname))
#define bindtextdomain(domainname, dirname) ((char *)(dirname))
#define bind_textdomain_codeset(domainname, codeset) ((char *)(codeset))
LIBINTL
cat >./bionic-compat/obstack.h <<'OBSTACK'
#pragma once
#include <stddef.h>
#include <stdlib.h>
struct obstack {
    long chunk_size;
    void *chunk;
    char *object_base;
    char *next_free;
    char *chunk_limit;
    int alignment_mask;
};
#define obstack_init(h) ((void)(h))
#define obstack_free(h, obj) _obstack_free((h), (obj))
#define obstack_alloc(h, size) malloc(size)
#define obstack_copy(h, where, size) memcpy(malloc(size), (where), (size))
#define obstack_copy0(h, where, size) ({ char *p = calloc(1, (size) + 1); memcpy(p, (where), (size)); p; })
#define obstack_blank(h, size) ((void)(size))
#define obstack_grow(h, where, size) ((void)(size))
#define obstack_grow0(h, where, size) ((void)(size))
#define obstack_1grow(h, c) ((void)(c))
#define obstack_finish(h) ((void *)0)
#define obstack_object_size(h) (0)
#define obstack_room(h) (0)
#define obstack_alignment_mask(h) ((h)->alignment_mask)
#define obstack_chunk_size(h) ((h)->chunk_size)
#define obstack_memory_used(h) (0)
void _obstack_free(struct obstack *h, void *obj);
OBSTACK
cat >./bionic-compat/compat.c << 'COMPAT'
int argp_parse(void) { return 0; }
void _obstack_free(void *h, void *obj) {}
COMPAT
/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android${ANDROID_API}-clang -c -fPIC ./bionic-compat/compat.c -o ./bionic-compat/compat.o
/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar rcs ./bionic-compat/compat.a ./bionic-compat/compat.o

mkdir ./elfutils
curl -L https://sourceware.org/elfutils/ftp/0.197/elfutils-0.197.tar.bz2 | tar xjf - -C ./elfutils --strip 1
(cd elfutils && CC="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android${ANDROID_API}-clang" CXX="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android${ANDROID_API}-clang++" AR="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar" RANLIB="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ranlib" STRIP="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" CFLAGS="-O2 -fPIC -I/root/android-build/bionic-compat -Wno-unused-parameter" LDFLAGS="-Wl,--undefined-version /root/android-build/bionic-compat/compat.a" ./configure --host=x86_64-linux-android --prefix=/root/android-build/out/elfutils --libdir=/root/android-build/out/elfutils/lib64 --disable-debuginfod --disable-libdebuginfod --disable-symbol-versioning --disable-nls --without-bzlib --without-lzma --without-zstd ac_cv_func_mempcpy=no ac_cv_func_rawmemchr=no ac_cv_func_strndupa=no)
make -C /root/android-build/elfutils/lib -j4
make -C /root/android-build/elfutils/libelf -j4
make -C /root/android-build/elfutils/libelf install
make -C /root/android-build/elfutils/config pkgconfig_DATA=libelf.pc install-pkgconfigDATA
sed -i '/Requires.private:/d' /root/android-build/out/elfutils/lib64/pkgconfig/libelf.pc
rm -r ./out/elfutils/lib64/libelf*.so* ./elfutils ./bionic-compat

git clone --depth 1 -b llvmorg-21.1.8 https://github.com/llvm/llvm-project
cmake -S ./llvm-project/llvm -B ./build-cache/llvm -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/llvm-android-x86_64 -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_C_FLAGS=-g0 -DCMAKE_CXX_FLAGS=-g0 -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DLLVM_HOST_TRIPLE=x86_64-linux-android${ANDROID_API} -DLLVM_LIBDIR_SUFFIX=64 -DLLVM_ENABLE_PROJECTS="llvm;clang;lld;libclc" -DLLVM_TARGETS_TO_BUILD="X86;AMDGPU" -DLLVM_BUILD_STATIC=ON -DLLVM_ENABLE_RTTI=ON -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_BUILD_EXAMPLES=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_ENABLE_PLUGINS=OFF -DCLANG_INCLUDE_TESTS=OFF -DCLANG_TOOL_C_INDEX_TEST_BUILD=OFF
ninja -C ./build-cache/llvm install
rm -rf ./build-cache/llvm ./llvm-project
git clone -b vulkan-sdk-1.4.363.0 --depth 1 https://github.com/KhronosGroup/SPIRV-Headers.git
cmake -S ./SPIRV-Headers/ -B ./build-cache/spirv-headers -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/llvm-android-x86_64 -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_C_FLAGS=-g0 -DCMAKE_CXX_FLAGS=-g0 -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DLLVM_HOST_TRIPLE=x86_64-linux-android${ANDROID_API} -DCMAKE_INSTALL_LIBDIR=lib64
ninja -C ./build-cache/spirv-headers install
rm -rf ./build-cache/spirv-headers ./SPIRV-Headers
git clone -b vulkan-sdk-1.4.363.0 --depth 1 https://github.com/KhronosGroup/SPIRV-Tools.git
cmake -S ./SPIRV-Tools/ -B ./build-cache/spirv-tools -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/llvm-android-x86_64 -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_C_FLAGS=-g0 -DCMAKE_CXX_FLAGS=-g0 -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DLLVM_HOST_TRIPLE=x86_64-linux-android${ANDROID_API} -DCMAKE_INSTALL_LIBDIR=lib64 -DSPIRV-Headers_SOURCE_DIR=/root/android-build/llvm-android-x86_64
ninja -C ./build-cache/spirv-tools install
rm -rf ./build-cache/spirv-tools ./SPIRV-Tools
git clone -b v21.1.8 --depth 1 https://github.com/KhronosGroup/SPIRV-LLVM-Translator.git
cmake -S ./SPIRV-LLVM-Translator -B ./build-cache/spirv-llvm-translator -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/llvm-android-x86_64 -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_C_FLAGS=-g0 -DCMAKE_CXX_FLAGS=-g0 -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DLLVM_HOST_TRIPLE=x86_64-linux-android${ANDROID_API} -DCMAKE_INSTALL_LIBDIR=lib64 -DSPIRV-Headers_SOURCE_DIR=/root/android-build/llvm-android-x86_64 -DLLVM_DIR=/root/android-build/llvm-android-x86_64/lib64/cmake/llvm
ninja -C ./build-cache/spirv-llvm-translator install
rm -rf ./build-cache/spirv-llvm-translator ./SPIRV-LLVM-Translator

rustup default stable
rustup target add x86_64-linux-android
cargo install bindgen-cli

cat >./cross-android-x86_64 <<'CROSS_ANDROID'
[constants]
ndk = '/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64'
target = 'x86_64-linux-android${ANDROID_API}'

[binaries]
c = ndk + '/bin/' + target + '-clang'
cpp = ndk + '/bin/' + target + '-clang++'
ar = ndk + '/bin/llvm-ar'
strip = ndk + '/bin/llvm-strip'
c_ld = ndk + '/bin/' + 'ld.lld'
cpp_ld = ndk + '/bin/' + 'ld.lld'
glslangValidator = '/usr/sbin/glslang'
pkg-config = '/usr/bin/pkg-config'
cmake = ['false']
rust = ['rustc', '--target=x86_64-linux-android']
rust_ld = '/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android${ANDROID_API}-clang'
bindgen = '/root/.cargo/bin/bindgen'
llvm-config = '/root/android-build/llvm-android-x86_64/bin/llvm-config'

[built-in options]
c_args = ['-fPIC']
cpp_args = ['-fPIC']
cpp_link_args = ['-static-libstdc++']

[host_machine]
system = 'android'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
CROSS_ANDROID

git clone --depth 1 -b libdrm-2.4.134 https://gitlab.freedesktop.org/mesa/libdrm.git
meson setup ./build-cache/libdrm ./libdrm --cross-file ./cross-android-x86_64 --prefix=/root/android-build/out/gfxlibs --libdir=lib64 -Dbuildtype=release -Dstrip=true -Dintel=enabled -Dradeon=enabled -Damdgpu=enabled -Dnouveau=enabled
ninja -C ./build-cache/libdrm install
rm -r ./build-cache/libdrm ./libdrm

export PKG_CONFIG_LIBDIR="/root/android-build/out/gfxlibs/lib64/pkgconfig:/root/android-build/out/elfutils/lib64/pkgconfig:/root/android-build/llvm-android-x86_64/lib64/pkgconfig"

git clone --depth 1 -b 2.24.1 https://github.com/intel/libva.git
sed -i 's/shared_library(/library(/g' ./libva/va/meson.build
meson setup ./build-cache/libva ./libva --cross-file ./cross-android-x86_64 --prefix=/root/android-build/out/gfxlibs --libdir=lib64 -Dbuildtype=release -Dstrip=true -Ddriverdir=/vendor/lib64/dri -Dwith_x11=no -Dwith_glx=no -Dwith_wayland=no -Ddefault_library=both
ninja -C ./build-cache/libva install
rm /root/android-build/out/gfxlibs/lib64/libva*
/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android${ANDROID_API}-clang -shared -fPIC -fuse-ld=lld -Wl,--whole-archive /root/android-build/build-cache/libva/va/libva.a /root/android-build/build-cache/libva/va/libva-drm.a -Wl,--no-whole-archive -Wl,-version-script,/root/android-build/libva/va/libva.syms -ldrm -L/root/android-build/out/gfxlibs/lib64 -o /root/android-build/out/gfxlibs/lib64/libva.so
patchelf --set-soname libva.so /root/android-build/out/gfxlibs/lib64/libva.so
sed -i 's@-lva-drm@-lva@g' /root/android-build/out/gfxlibs/lib64/pkgconfig/libva-drm.pc
rm -r ./build-cache/libva
 
git clone --depth 1 -b mesa-26.3.3 https://gitlab.freedesktop.org/mesa/mesa.git
(cd mesa && patch -p1 < /root/patches/mesa/mesa-u_gralloc-minigbm-mesa.patch)
CC=/usr/bin/clang CXX=/usr/bin/clang++ LLVM_CONFIG=/usr/bin/llvm-config PKG_CONFIG_LIBDIR=/usr/lib/pkgconfig meson setup ./build-cache/mesa_clc ./mesa --prefix=/usr -Dbuildtype=release -Dstrip=true -Dmesa-clc=enabled -Dinstall-mesa-clc=true -Dgallium-drivers=[] -Dvulkan-drivers=[] -Dplatforms=[] -Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dopengl=false -Dllvm=enabled
ninja -C ./build-cache/mesa_clc install
rm -r ./build-cache/mesa_clc
meson setup ./build-cache/mesa ./mesa --cross-file ./cross-android-x86_64 --prefix=/root/android-build/out/gfxlibs --libdir=lib64 -Dbuildtype=release -Dstrip=true -Dplatforms=android -Dshared-llvm=disabled -Dandroid-stub=true -Dplatform-sdk-version=${ANDROID_API} -Dandroid-libbacktrace=disabled -Degl=enabled -Dgbm=enabled -Dgles1=enabled -Dgles2=enabled -Dglx=disabled -Dgallium-drivers=iris,crocus,llvmpipe,nouveau,r600,radeonsi,softpipe,virgl,zink -Dvulkan-drivers=amd,intel,nouveau,swrast,virtio -Dvideo-codecs=all -Degl-lib-suffix=_mesa -Dgles-lib-suffix=_mesa -Ddri-drivers-path=/vendor/lib64/dri -Dgallium-va=enabled -Dzstd=disabled -Dmesa-clc=system -Dinstall-mesa-clc=false -Dprecomp-compiler=system
sed -i -E "s/ '?-Wl,-rpath,'?( |\\$)/\1/g" ./build-cache/mesa/build.ninja
LIBCLANG_PATH="/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/lib" BINDGEN_EXTRA_CLANG_ARGS="-target x86_64-linux-android${ANDROID_API} --sysroot=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/sysroot" ninja -C ./build-cache/mesa install
mkdir /root/android-build/out/gfxlibs/lib64/egl
mv /root/android-build/out/gfxlibs/lib64/libEGL*.so /root/android-build/out/gfxlibs/lib64/egl/
mv /root/android-build/out/gfxlibs/lib64/libGL*.so /root/android-build/out/gfxlibs/lib64/egl/
for f in /root/android-build/out/gfxlibs/lib64/libvulkan_*.so; do
	[ -e "\$f" ] || continue
	b="\${f##*/}"; name="\${b#libvulkan_}"; name="\${name%.so}"
	mv "\$f" "/root/android-build/out/gfxlibs/lib64/vulkan.\${name}.so"
	patchelf --set-soname "vulkan.\${name}.so" "/root/android-build/out/gfxlibs/lib64/vulkan.\${name}.so"
done
rm -r ./build-cache/mesa ./mesa

cp -r /root/minigbm-mesa ./external/minigbm-mesa
./external/minigbm-mesa/build.sh /root/android-build /root/android-build/android-ndk-r${ANDROID_NDK_VER} ${ANDROID_API}

git clone --depth 1 -b intel-gmmlib-22.10.2 https://github.com/intel/gmmlib.git
cmake -S ./gmmlib -B ./build-cache/gmmlib -G Ninja -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_INSTALL_DO_STRIP=ON -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DANDROID_STL=c++_static -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/out/gfxlibs -DCMAKE_INSTALL_LIBDIR=lib64 -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DRUN_TEST_SUITE=OFF
ninja -C ./build-cache/gmmlib install
rm -r ./build-cache/gmmlib ./gmmlib

git clone --depth 1 -b intel-media-26.4.4 https://github.com/intel/media-driver.git
sed -i 's@ m pthread dl"@ m log dl"@g' ./media-driver/media_driver/media_top_cmake.cmake
#CFLAGS="-I/root/android-build/external/mesa3d/include/android_stub" cmake -S ./media-driver -B ./build-cache/media-driver -G Ninja -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_INSTALL_DO_STRIP=ON -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DANDROID_STL=c++_static -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/out/gfxlibs -DCMAKE_INSTALL_LIBDIR=lib64 -DCMAKE_C_FLAGS="-I/root/android-build/system/core/libutils/include -I/root/android-build/system/logging/liblog/include -I/root/android-build/libva" -DCMAKE_CXX_FLAGS="-I/root/android-build/system/core/libutils/include -I/root/android-build/system/logging/liblog/include -I/root/android-build/libva" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib64 -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DLIBVA_DRIVERS_PATH=/root/android-build/out/gfxlibs/lib64/dri -DBUILD_CMRTLIB=OFF -DMEDIA_RUN_TEST_SUITE=OFF -DMEDIA_BUILD_FATAL_WARNINGS=OFF
CFLAGS="-I/root/android-build/external/mesa3d/include/android_stub" cmake -S ./media-driver -B ./build-cache/media-driver -G Ninja -DCMAKE_TOOLCHAIN_FILE=/root/android-build/android-ndk-r${ANDROID_NDK_VER}/build/cmake/android.toolchain.cmake -DCMAKE_INSTALL_DO_STRIP=ON -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-${ANDROID_API} -DANDROID_STL=c++_static -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/root/android-build/out/gfxlibs -DCMAKE_INSTALL_LIBDIR=lib64 -DCMAKE_C_FLAGS="-I/root/android-build/system/core/libutils/include -I/root/android-build/system/logging/liblog/include -I/root/android-build/external/libva -g0" -DCMAKE_CXX_FLAGS="-I/root/android-build/system/core/libutils/include -I/root/android-build/system/logging/liblog/include -I/root/android-build/external/libva -g0" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib64 -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DLIBVA_DRIVERS_PATH=/root/android-build/out/gfxlibs/lib64/dri -DBUILD_CMRTLIB=OFF -DMEDIA_RUN_TEST_SUITE=OFF -DMEDIA_BUILD_FATAL_WARNINGS=OFF
ninja -C ./build-cache/media-driver install
rm -r ./build-cache/media-driver ./libva ./media-driver

mkdir -p /root/android-build/final/mesa/vendor
cp -r /root/android-build/out/gfxlibs/lib64 /root/android-build/final/mesa/vendor/lib64
find /root/android-build/final/mesa/vendor/lib64/ -exec setfattr -h -n security.selinux -v 'u:object_r:same_process_hal_file:s0' {} +
rm -r /root/android-build/out/gfxlibs /root/android-build/final/mesa/vendor/lib64/pkgconfig

mksquashfs /root/android-build/final /root/gratin-"${ANDROID_BRANCH}"-components_\$(date +"%Y%m%d").sqsh -noappend -force-uid 0 -force-gid 0 -comp xz

echo \${swappiness} > /proc/sys/vm/swappiness

cd /
umount /root/android-build

echo -e "\ngratin-${ANDROID_BRANCH}-components_\$(date +"%Y%m%d") was successfully built."
CHROOT_INIT
chmod 0755 ./chroot/init

cat >./chroot/bootstrap<<BOOTSTRAP
set -e
mount --bind ./chroot ./chroot
mount -t proc none ./chroot/proc
mount --bind -o ro /sys ./chroot/sys
mount --bind /dev ./chroot/dev
mount --bind /dev/pts ./chroot/dev/pts
mount -t tmpfs -o mode=1777 none ./chroot/dev/shm
mkdir ./chroot/old
cd chroot
pivot_root . ./old
PATH=/usr/sbin:/usr/bin:/sbin:/bin exec env -i chroot . bash -c "umount -l /old && /init"
BOOTSTRAP
chmod 0755 ./chroot/bootstrap
unshare --mount-proc --fork ./chroot/bootstrap || { echo "Failed to build aosp-nonsecure-components in chroot"; exit 1; }

rm -rf ./out
mkdir -p ./out
mv ./chroot/root/gratin-"${ANDROID_BRANCH}"-components_$(date +"%Y%m%d").sqsh ./out/gratin-"${ANDROID_BRANCH}"-components_$(date +"%Y%m%d").sqsh
chown ${SUDO_UID}:$(id -g ${SUDO_UID}) -R ./out
rm -r ./chroot
