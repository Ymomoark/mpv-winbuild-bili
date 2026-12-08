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

    # ================= B站客户端瘦身定制 =================
    # 裁剪原则：只删"播放路径之外"的外部依赖；解码器 / 解复用器 / filter / 封装器一律全保留。
    # 每条裁剪必须成对完成，否则 CMake 或 meson 在配置阶段就直接失败：
    #   1) DEPENDS 里删掉包名  2) ffmpeg configure 里删掉 --enable-xxx  3) meson 开关改 disabled
    #
    # 历史教训（前两次 CI 都失败在这里，务必不要再走回头路）：
    #   a) 用 sed 的多行追加（a\）插入文本时，若最后一行以反斜杠结尾，GNU sed 会把它当续行符
    #      吞掉换行，CMake 读到裸 "\" → "Parse error. Function missing ending ')'"。
    #      所以这里绝不往 cmake 里插入任何文本，只做"整行匹配删除"。
    #   b) 用 \b 按单词替换会把 --enable-libsvtav1 削成非法的 --enable-lib，
    #      所以全部用 ^[[:space:]]*...[[:space:]]*$ 整行锚定删除。
    #   c) 不要动 --disable-encoders / --enable-encoder=... 这类编解码器开关：
    #      FFmpeg configure 不校验这些名字，砍错了不会立刻报错，只会在某个功能上
    #      静默失效（如 avif/webp 导出、字幕烧录），排查成本远高于省下的编译时间。

    # 1. mpv 侧：去掉不参与播放的可选依赖
    #    luajit / mujs            -> 不跑内嵌脚本（B站客户端走 IPC 与 libmpv API）
    #    libarchive               -> 不读压缩包
    #    libbluray/dvdnav/dvdread -> 不读光盘
    #    libsixel                 -> 不输出终端图像
    #    openal-soft/rubberband/vapoursynth -> 音频后端与滤镜冗余
    #    libsdl2                  -> 不提供 SDL 视频输出
    sed -i -E '/^[[:space:]]*(luajit|mujs|libarchive|libbluray|libdvdnav|libdvdread|libsixel|openal-soft|rubberband|vapoursynth|libsdl2)[[:space:]]*$/d' packages/mpv.cmake

    # 2. FFmpeg 侧：去掉只有"编码 / 特殊输入"才用得到的外部库
    #    x264/x265/aom/svtav1     -> 只用于编码，解码走 dav1d / 内置解码器
    #    modplug/openmpt          -> 模块音乐
    #    libssh/libsrt            -> 网络协议，B站播放不走这些
    #    zvbi/aribcaption         -> 日本广播字幕
    #    avisynth/vapoursynth     -> 脚本式输入滤镜
    sed -i -E '/^[[:space:]]*(avisynth-headers|libssh|libsrt|libbluray|libdvdnav|libdvdread|libmodplug|libopenmpt|libzvbi|libaribcaption|aom|svtav1|rubberband|openal-soft|vapoursynth|x264|x265)[[:space:]]*$/d' packages/ffmpeg.cmake
    # x265 在 DEPENDS 里是以变量形式引用的
    sed -i -E '/^[[:space:]]*\$\{ffmpeg_x265\}[[:space:]]*$/d' packages/ffmpeg.cmake

    # 3. 同步删掉 ffmpeg configure 里对应的开关（整行锚定，避免误伤 --enable-libass 之类）
    sed -i -E '/^[[:space:]]*--enable-(avisynth|vapoursynth|libbluray|libdvdnav|libdvdread|libmodplug|libopenmpt|librubberband|libaom|libsvtav1|libssh|libsrt|libzvbi|libaribcaption|openal|libx264|libx265)[[:space:]]*$/d' packages/ffmpeg.cmake
    # 引用已删库的 decoder 名会让 configure 报未知 decoder
    sed -i -E '/^[[:space:]]*--disable-decoder=libaom_av1[[:space:]]*$/d' packages/ffmpeg.cmake

    # 4. mpv 的 meson 开关必须跟着改 disabled，否则 meson 找不到依赖直接失败
    #    注意 mpv.cmake 里写的是 -Dsdl2-gamepad=enabled（不是 -Dsdl2=enabled）
    #    LGPL 补丁已改过的几项（dvdnav/rubberband/openal）重复设置无害
    for feat in lua javascript sdl2-gamepad libarchive libbluray dvdnav vapoursynth openal rubberband sixel; do
        sed -i "s/-D${feat}=enabled/-D${feat}=disabled/g" packages/mpv.cmake
    done

    # 5. 配置前置自检：宁可在这里 1 秒失败，也别让 CI 白跑两小时
    if grep -nE '^[[:space:]]*--(enable|disable)-[[:space:]]*$' packages/ffmpeg.cmake; then
        echo "ERROR: 裁剪后残留悬空参数（形如 --enable-），会令 configure 失败，已中止" >&2
        exit 1
    fi
    if ! grep -q -- '--enable-libdav1d' packages/ffmpeg.cmake || ! grep -q -- '--enable-libplacebo' packages/ffmpeg.cmake; then
        echo "ERROR: 关键开关（libdav1d / libplacebo）被误删，已中止" >&2
        exit 1
    fi
    # 单独一行的裸反斜杠 = 上一行后续行被吞，CMake 必然报 Function missing ending ")"
    if grep -nE '^[[:space:]]*\\[[:space:]]*$' packages/ffmpeg.cmake packages/mpv.cmake; then
        echo "ERROR: 检测到孤立反斜杠行，cmake 会解析失败，已中止" >&2
        exit 1
    fi
    # 括号平衡检查：CONFIGURE_COMMAND 的 ( 与 ) 数量必须相等
    for f in packages/ffmpeg.cmake packages/mpv.cmake; do
        o=$(tr -cd '(' < "$f" | wc -c); c=$(tr -cd ')' < "$f" | wc -c)
        if [ "$o" != "$c" ]; then
            echo "ERROR: $f 括号不平衡（$o vs $c），已中止" >&2
            exit 1
        fi
    done
    echo "----- 裁剪后的 ffmpeg 依赖与 configure 参数 -----"
    sed -n '/^ExternalProject_Add(ffmpeg/,/^)/p' packages/ffmpeg.cmake
    echo "----- 裁剪后的 mpv meson 开关 -----"
    grep -n -- '-D[a-z0-9-]*=\(enabled\|disabled\)' packages/mpv.cmake
    echo "------------------------------------------------"

    # CMake 规则已被 sed 改动，强制重新 configure，否则 ninja 不会感知修改。
    # 这里不加 || true：配置一旦失败就要立刻停下，别让后面的 mpv-fullclean 白跑。
    ninja -C $buildroot/build$bit rebuild_cache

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
