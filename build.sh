#!/bin/bash
set -x

main() {
    gitdir=$(pwd)
    clang_root=$(pwd)/clang_root
    buildroot=$(pwd)
    srcdir=$(pwd)/src_packages
    local target=$1
    compiler=$2
    simple_package=$3

    prepare
    if [ "$target" == "32" ]; then
        package "32" 
    elif [ "$target" == "64" ]; then
        package "64"
    elif [ "$target" == "64-v3" ]; then
        package "64-v3"
    elif [ "$target" == "aarch64" ]; then
        package "aarch64"
    elif [ "$target" == "all-64" ]; then
        package "64"
        package "64-v3"
        package "aarch64"
    else [ "$target" == "all" ];
        package "32"
        package "64"
        package "64-v3"
        package "aarch64"
    fi
    rm -rf ./release/mpv-packaging-master
}

package() {
    local bit=$1
    if [ $bit == "32" ]; then
        local arch="i686"
    elif [ $bit == "64" ]; then
        local arch="x86_64"
    elif [ $bit == "64-v3" ]; then
        local arch="x86_64"
        local gcc_arch="-DGCC_ARCH=x86-64-v3"
        local x86_64_level="-v3"
    elif [ $bit == "aarch64" ]; then
        local arch="aarch64"
    fi

    build $bit $arch $gcc_arch
    zip $bit $arch $x86_64_level
    sudo rm -rf $buildroot/build$bit/mpv-*
    sudo chmod -R a+rwx $buildroot/build$bit
}

build() {
    local bit=$1
    local arch=$2
    local gcc_arch=$3
    
    if [ "$compiler" == "clang" ]; then
        clang_option=(-DCMAKE_INSTALL_PREFIX=$clang_root -DMINGW_INSTALL_PREFIX=$buildroot/build$bit/install/$arch-w64-mingw32 -DCLANG_PACKAGES_LTO=ON)
    fi
    cmake -Wno-dev --fresh -DTARGET_ARCH=$arch-w64-mingw32 $gcc_arch -DCOMPILER_TOOLCHAIN=$compiler "${clang_option[@]}" $extra_option -DENABLE_CCACHE=ON -DSINGLE_SOURCE_LOCATION=$srcdir -DRUSTUP_LOCATION=$buildroot/install_rustup -G Ninja -H$gitdir -B$buildroot/build$bit

    ninja -C $buildroot/build$bit download || true

    if [ "$compiler" == "gcc" ] && [ ! -f "$buildroot/build$bit/install/bin/cross-gcc" ]; then
        ninja -C $buildroot/build$bit gcc && rm -rf $buildroot/build$bit/toolchain
    elif [ "$compiler" == "clang" ] && [ ! "$(ls -A $clang_root/bin/clang)" ]; then
        ninja -C $buildroot/build$bit llvm && ninja -C $buildroot/build$bit llvm-clang
    fi

    if [[ ! "$(ls -A $buildroot/install_rustup/.cargo/bin)" ]]; then
        ninja -C $buildroot/build$bit rustup-fullclean
        ninja -C $buildroot/build$bit rustup
    fi
    ninja -C $buildroot/build$bit update

    # ================= B站客户端极致瘦身定制 =================
    # 1. 移除不需要的重量级依赖（光盘库、脚本引擎、离线着色器编译器、冗余编码器）
    # 注意：保留了 dav1d、libplacebo、lcms2、libass、curl、vulkan 及三大硬解头文件
    sed -i -E 's/\b(shaderc|spirv-cross|luajit|mujs|svtav1|aom|libbluray|libdvdnav|libdvdread|libdvdcss|libudfread|vapoursynth|libarchive|libopenmpt|libmodplug|libzvbi|rubberband|uchardet|libsdl2|openal-soft)\b//g' packages/mpv.cmake packages/ffmpeg.cmake

    # 2. 强制关闭 mpv 自身的 Lua、JS、Sixel、SDL2 等无用特性
    # 注意：第一步只删了 DEPENDS 里的包名，meson 的 -Dxxx=enabled 开关必须一并改成 disabled，
    #       否则 ninja 会因为没有对应依赖而配置失败。
    sed -i 's/-Dlua=enabled/-Dlua=disabled/g' packages/mpv.cmake
    sed -i 's/-Djavascript=enabled/-Djavascript=disabled/g' packages/mpv.cmake
    sed -i 's/-Dsdl2=enabled/-Dsdl2=disabled/g' packages/mpv.cmake
    sed -i 's/-Dsixel=enabled/-Dsixel=disabled/g' packages/mpv.cmake
    sed -i 's/-Duchardet=enabled/-Duchardet=disabled/g' packages/mpv.cmake
    sed -i 's/-Dspirv-cross=enabled/-Dspirv-cross=disabled/g' packages/mpv.cmake
    sed -i 's/-Dvapoursynth=enabled/-Dvapoursynth=disabled/g' packages/mpv.cmake
    sed -i 's/-Dlibarchive=enabled/-Dlibarchive=disabled/g' packages/mpv.cmake
    sed -i 's/-Ddvdnav=enabled/-Ddvdnav=disabled/g' packages/mpv.cmake
    sed -i 's/-Drubberband=enabled/-Drubberband=disabled/g' packages/mpv.cmake
    sed -i 's/-Dopenal=enabled/-Dopenal=disabled/g' packages/mpv.cmake

    # 3. 精简 FFmpeg：关闭所有编码器/复用器/设备，仅保留 B 站 DASH/FLV/HLS 常用解码与解复用
    # 锚点同时兼容 GPL(--enable-gpl) 与 LGPL patch(--enable-version3) 两种变体
    sed -i '/--enable-version3/a \
        --disable-encoders \
        --disable-muxers \
        --disable-devices \
        --disable-filters \
        --enable-filter=scale,format,aresample,anull,null \
        --enable-decoder=h264,hevc,av1,vp9,aac,mp3,flac,opus,vorbis,pcm_s16le,pcm_f32le,png,mjpeg,webp \
        --enable-demuxer=mov,matroska,flv,mpegts,hls,mp3,aac,flac,ogg,wav,image2 \' packages/ffmpeg.cmake

    # 4. 关闭 FFmpeg 中对已移除外部库的引用（防止找不到头文件报错）
    sed -i -E 's/--enable-(libsvtav1|libaom|libbluray|libdvdnav|libdvdread|libmodplug|libopenmpt|libzvbi|librubberband|avisynth|vapoursynth|libssh|libsrt|libx264|libx265)//g' packages/ffmpeg.cmake
    # 清理上面按单词替换后残留的悬空空开关（如 "--enable-"），避免 FFmpeg configure 报未知选项
    sed -i -E '/^[[:space:]]*--(enable|disable)-[[:space:]]*$/d' packages/ffmpeg.cmake
    # ========================================================

    # CMake 规则已被 sed 改动，强制重新 configure，否则 ninja 不会感知修改
    ninja -C $buildroot/build$bit rebuild_cache || true

    ninja -C $buildroot/build$bit mpv-fullclean
    
    ninja -C $buildroot/build$bit mpv

    if [ -n "$(find $buildroot/build$bit -maxdepth 1 -type d -name "mpv*$arch*" -print -quit)" ] ; then
        echo "Successfully compiled $bit-bit. Continue"
    else
        echo "Failed compiled $bit-bit. Stop"
        exit 1
    fi
    
    ninja -C $buildroot/build$bit cargo-clean
}

zip() {
    local bit=$1
    local arch=$2
    local x86_64_level=$3

    mv $buildroot/build$bit/mpv-* $gitdir/release
    if [ "$simple_package" != "true" ]; then
        cd $gitdir/release/mpv-packaging-master
        cp -r ./mpv-root/* ../mpv-$arch$x86_64_level*
    fi
    cd $gitdir/release
    for dir in ./mpv*$arch$x86_64_level*; do
        if [ -d $dir ]; then
            7z a -m0=lzma2 -mx=9 -ms=on $dir.7z $dir/* -x!*.7z
            rm -rf $dir
        fi
    done
    cd ..
}

download_mpv_package() {
    local package_url="https://codeload.github.com/zhongfly/mpv-packaging/zip/master"
    if [ -e mpv-packaging.zip ]; then
        echo "Package exists. Check if it is newer.."
        remote_commit=$(git ls-remote https://github.com/zhongfly/mpv-packaging.git master | awk '{print $1;}')
        local_commit=$(unzip -z mpv-packaging.zip | tail +2)
        if [ "$remote_commit" != "$local_commit" ]; then
            wget -qO mpv-packaging.zip $package_url
        fi
    else
        wget -qO mpv-packaging.zip $package_url
    fi
    unzip -o mpv-packaging.zip
}

prepare() {
    mkdir -p ./release
    if [ "$simple_package" != "true" ]; then
        cd ./release
        download_mpv_package
        cd ./mpv-packaging-master
        cd ../..
    fi
}

while getopts t:c:s:e: flag
do
    case "${flag}" in
        t) target=${OPTARG};;
        c) compiler=${OPTARG};;
        s) simple_package=${OPTARG};;
        e) extra_option=${OPTARG};;
    esac
done

main "${target:-all-64}" "${compiler:-gcc}" "${simple_package:-false}"
