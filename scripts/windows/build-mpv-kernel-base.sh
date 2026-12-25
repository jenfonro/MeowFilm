#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/build-mpv-kernel-common.sh"

mkdir -p "$build_dir" "$prefix"
cmake_build zlib -DZLIB_SOURCE="$(cygpath -m "$source_dir/zlib")"
cmake_build bzip2 -DBZIP2_SOURCE="$(cygpath -m "$source_dir/bzip2")"
cmake_build xz -DXZ_NLS=OFF -DXZ_TOOL_XZ=OFF -DXZ_TOOL_XZDEC=OFF \
    -DXZ_TOOL_LZMADEC=OFF -DXZ_TOOL_LZMAINFO=OFF -DXZ_DOC=OFF
cmake_build xml -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_TESTS=OFF \
    -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_ICONV=OFF -DLIBXML2_WITH_ZLIB=OFF \
    -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_ICU=OFF -DLIBXML2_WITH_HTTP=OFF \
    -DLIBXML2_WITH_MODULES=OFF -DLIBXML2_WITH_CATALOG=OFF
cmake_build spirv-cross -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_STATIC=ON \
    -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF -DSPIRV_CROSS_ENABLE_GLSL=ON \
    -DSPIRV_CROSS_ENABLE_HLSL=ON -DSPIRV_CROSS_ENABLE_C_API=ON \
    -DSPIRV_CROSS_ENABLE_MSL=OFF -DSPIRV_CROSS_ENABLE_CPP=OFF \
    -DSPIRV_CROSS_ENABLE_REFLECT=OFF -DSPIRV_CROSS_ENABLE_UTIL=OFF
# mpv v0.42.0 requires the shared-library dependency name. Its D3D11 graph
# compiles libplacebo's shaders internally, then links the C API statically.
spirv_pc="$prefix/lib/pkgconfig/spirv-cross-c.pc"
sed -i '/^Libs.private:/d' "$spirv_pc"
printf '%s\n' 'Libs.private: -lspirv-cross-hlsl -lspirv-cross-glsl -lspirv-cross-core' >> "$spirv_pc"
cp "$spirv_pc" "$prefix/lib/pkgconfig/spirv-cross-c-shared.pc"
sed -i 's/^Name:.*/Name: spirv-cross-c-shared/' "$prefix/lib/pkgconfig/spirv-cross-c-shared.pc"
sed -i 's/-lspirv-cross-c$/-lspirv-cross-c/' "$prefix/lib/pkgconfig/spirv-cross-c.pc"
spirv_sdk="$prefix/lib/pkgconfig/spirv-cross-c-shared.pc"
sdk_prefix=$(cygpath -m "$prefix")
sed -i "s|^prefix=.*|prefix=$sdk_prefix|; s|^exec_prefix=.*|exec_prefix=\${prefix}|; s|^libdir=.*|libdir=\${prefix}/lib|" "$spirv_sdk"

shaderc_build="$build_dir/shaderc"
"$MFK_CMAKE" -S "$(cygpath -m "$source_dir/shaderc")" -B "$(cygpath -m "$shaderc_build")" \
    -G Ninja "-DCMAKE_MAKE_PROGRAM=$MFK_NINJA" \
    "-DCMAKE_C_COMPILER=$MFK_CC" "-DCMAKE_CXX_COMPILER=$MFK_CXX" \
    "-DCMAKE_RC_COMPILER=$MFK_WINDRES" "-DCMAKE_INSTALL_PREFIX=$(cygpath -m "$prefix")" \
    -DCMAKE_INSTALL_LIBDIR=lib "-DCMAKE_PREFIX_PATH=$(cygpath -m "$prefix")" \
    -DCMAKE_BUILD_TYPE="$configuration" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
    -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON \
    -DSHADERC_SKIP_EXECUTABLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
    -DSHADERC_ENABLE_HLSL=ON -DSHADERC_SKIP_INSTALL=ON -DSPIRV_SKIP_TESTS=ON \
    -DSPIRV_TOOLS_BUILD_STATIC=ON -DBUILD_SHARED_LIBS=OFF \
    -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_WERROR=OFF -DSPIRV_COLOR_TERMINAL=OFF \
    -DGLSLANG_ENABLE_INSTALL=OFF -DENABLE_OPT=OFF \
    "-DSPIRV-Headers_SOURCE_DIR=$(cygpath -m "$source_dir/spirv-headers")" \
    -DSHADERC_SPIRV_TOOLS_DIR="$(cygpath -m "$source_dir/spirv-tools")" \
    -DSHADERC_SPIRV_HEADERS_DIR="$(cygpath -m "$source_dir/spirv-headers")" \
    -DSHADERC_GLSLANG_DIR="$(cygpath -m "$source_dir/glslang")" \
    '-DCMAKE_C_FLAGS=-D_WIN32_WINNT=0x0A00' '-DCMAKE_CXX_FLAGS=-D_WIN32_WINNT=0x0A00' \
    '-DCMAKE_EXE_LINKER_FLAGS=-static -static-libgcc -static-libstdc++'
"$MFK_CMAKE" --build "$(cygpath -m "$shaderc_build")" --target shaderc_combined --parallel "$jobs"
mkdir -p "$prefix/lib" "$prefix/include/shaderc" "$prefix/lib/pkgconfig" "$prefix/share/licenses/freetype"
cp -a "$source_dir/spirv-headers/include/." "$prefix/include/"
cp -a "$source_dir/vulkan-headers/include/." "$prefix/include/"
cp "$shaderc_build/libshaderc/libshaderc_combined.a" "$prefix/lib/"
cp "$source_dir/shaderc/libshaderc/include/shaderc/"*.h "$prefix/include/shaderc/"
cp "$source_dir/shaderc/libshaderc/include/shaderc/shaderc.hpp" "$prefix/include/shaderc/"
cat > "$prefix/lib/pkgconfig/shaderc.pc" <<EOF
prefix=$(cygpath -m "$prefix")
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: shaderc
Description: Static Shaderc SPIR-V compiler
Version: 2025.5
Libs: -L\${libdir} -lshaderc_combined
Cflags: -I\${includedir}
EOF

# Emit pkg-config metadata for the static SPIRV libraries consumed by glslang.
for library in SPIRV-Tools SPIRV-Tools-opt; do
    cat > "$prefix/lib/pkgconfig/$library.pc" <<EOF
prefix=$(cygpath -m "$prefix")
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: $library
Description: Static SPIRV-Tools component
Version: 2025.5
Libs: -L\${libdir} -l$library
Cflags: -I\${includedir}
EOF
done
cp "$source_dir/freetype/docs/FTL.TXT" "$prefix/share/licenses/freetype/"

meson_build dav1d -Denable_tools=false -Denable_examples=false -Denable_tests=false -Denable_docs=false
meson_build freetype -Dharfbuzz=disabled -Dzlib=system -Dbzip2=enabled \
    -Dbrotli=disabled -Dpng=disabled -Dtests=disabled
meson_build fribidi -Ddocs=false -Dbin=false -Dtests=false
meson_build harfbuzz -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled \
    -Dicu=disabled -Dgraphite2=disabled -Dfreetype=disabled -Dintrospection=disabled \
    -Ddocs=disabled -Dtests=disabled -Dutilities=disabled
cmake_build unibreak -DUNIBREAK_SOURCE="$(cygpath -m "$source_dir/unibreak")"
meson_build ass -Ddirectwrite=enabled -Dfontconfig=disabled -Dcoretext=disabled \
    -Dlibunibreak=enabled -Dasm=enabled -Dtest=disabled -Dcompare=disabled \
    -Dprofile=disabled -Dfuzz=disabled -Dcheckasm=disabled
meson_build placebo -Dd3d11=enabled -Ddovi=enabled -Dshaderc=enabled -Dglslang=disabled \
    -Dlibdovi=disabled -Dvulkan=disabled -Dopengl=disabled -Dgl-proc-addr=disabled \
    -Dlcms=disabled -Dunwind=disabled -Dxxhash=disabled -Ddemos=false \
    -Dtests=false -Dbench=false -Dfuzz=false
# libplacebo's MinGW UCRT shim is generated but not installed upstream.
cp "$build_dir/placebo/src/ucrt_math.lib" "$prefix/lib/ucrt_math.lib"
MFK_PC_PREFIX=$(cygpath -m "$prefix") MFK_PC_BUILD=$(cygpath -m "$build_dir/placebo") \
    "$MFK_PYTHON" -B -c \
    'import os,pathlib; p=pathlib.Path(os.environ["MFK_PC_PREFIX"])/"lib/pkgconfig/libplacebo.pc"; s=p.read_text(); old=os.environ["MFK_PC_BUILD"]; s=s.replace(old+"/src/ucrt_math.lib", os.environ["MFK_PC_PREFIX"]+"/lib/ucrt_math.lib"); p.write_text(s, newline="\n")'
for component in D3D11 DOVI SHADERC; do
    grep -Eq "^#define PL_HAVE_${component}([[:space:]]+1)?$" "$prefix/include/libplacebo/config.h"
done
meson_cmd introspect --targets "$(cygpath -m "$build_dir/placebo")" |
    "$MFK_PYTHON" -B -c 'import json,sys; rows=json.load(sys.stdin); assert any(row.get("name") == "placebo" for row in rows)'

pkg_config --static --exists libplacebo libass libunibreak dav1d libxml-2.0 zlib bzip2 liblzma shaderc spirv-cross-c-shared
