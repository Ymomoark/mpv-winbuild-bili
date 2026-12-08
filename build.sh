#!/usr/bin/env bash
# B 站客户端用 libmpv；在 mpv-winbuild-cmake 仓库根目录运行。
# 示例：bash build.sh -t 64 -c clang -s true
set -Eeuo pipefail
[[ "${TRACE:-0}" != 1 ]] || set -x

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# 在 CMake 的 CONFIGURE_COMMAND 末尾插入参数，不使用 shell 续行反斜杠。
# 重复执行先移除自己上次的块；锚点缺失或不唯一时不覆盖文件。
insert_profile_block() {
    local file=$1 marker=$2 arg line profile tmp
    shift 2
    printf -v profile '        # BEGIN %s\n' "$marker"
    for arg in "$@"; do
        printf -v line '        %s\n' "$arg"
        profile+=$line
    done
    profile+="        # END $marker"
    tmp=$(mktemp "${file}.bili.XXXXXX")
    if ! awk -v begin="# BEGIN $marker" -v end="# END $marker" -v profile="$profile" '
        {
            text = $0
            sub(/^[[:space:]]*/, "", text)
            sub(/[[:space:]]*$/, "", text)
        }
        text == begin {
            if (inside || blocks++) bad = 1
            inside = 1
            next
        }
        text == end {
            if (!inside) bad = 1
            inside = 0
            next
        }
        inside { next }
        /^[[:space:]]*BUILD_COMMAND([[:space:]]|$)/ {
            print profile
            anchors++
        }
        { print }
        END { if (bad || inside || anchors != 1) exit 1 }
    ' "$file" > "$tmp"; then
        rm -f -- "$tmp"
        fail "$file 的 BUILD_COMMAND 锚点或裁剪块异常，请先检查上游规则"
    fi
    if cmp -s "$file" "$tmp"; then
        rm -f -- "$tmp"
    else
        mv -- "$tmp" "$file"
    fi
}

apply_slim_profile() {
    local ffmpeg=packages/ffmpeg.cmake mpv=packages/mpv.cmake f feat
    local removed_mpv='luajit|mujs|libarchive|libbluray|libdvdnav|libdvdread|libsixel|openal-soft|rubberband|vapoursynth|libsdl2'
    # libvpl 必须保留：h264_qsv/hevc_qsv/av1_qsv 解码器的依赖是 libmfx/libvpl，
    # 删掉会让白名单里的 QSV 解码器被静默丢弃，Intel 核显本将失去硬解。
    local removed_ffmpeg='avisynth-headers|libssh|libsrt|libbluray|libdvdnav|libdvdread|libmodplug|libopenmpt|libzvbi|libaribcaption|aom|svtav1|rubberband|openal-soft|vapoursynth|x264|x265|libjxl|libplacebo|lame|libvpx|libzimg|libmysofa|libbs2b|speex|vorbis|opus|libass|lcms2|libva'
    local removed_switches='avisynth|vapoursynth|libbluray|libdvdnav|libdvdread|libmodplug|libopenmpt|librubberband|libaom|libsvtav1|libssh|libsrt|libzvbi|libaribcaption|openal|libx264|libx265|libjxl|libshaderc|libplacebo|libmp3lame|libvpx|libzimg|libmysofa|libbs2b|libspeex|libvorbis|libopus|libass|lcms2|vaapi|libfreetype|libfribidi|libfontconfig|libharfbuzz|libuavs3d|libdavs2|nvenc|amf|cuda-llvm'

    for f in "$ffmpeg" "$mpv" packages/libplacebo.cmake; do
        [[ -f "$f" ]] || fail "找不到 $f；请在 mpv-winbuild-cmake 仓库根目录运行"
    done
    # 先检查锚点，避免上游规则变化时静默漏加参数。
    for f in "$ffmpeg" "$mpv"; do
        [[ $(grep -cE '^[[:space:]]*BUILD_COMMAND([[:space:]]|$)' "$f") == 1 ]] ||
            fail "$f 的 BUILD_COMMAND 锚点不唯一"
    done

    # 1. 保留 mpv 的 libass / libplacebo / curl 与 Windows 渲染、硬解后端。
    # shaderc 用于运行时生成的内置着色器，spirv-cross 用于 D3D11；都不能盲删。
    sed -i -E "/^[[:space:]]*(${removed_mpv})[[:space:]]*$/d" "$mpv"

    # 2. 移除 FFmpeg 的编码库、特殊输入和不再使用的软件滤镜依赖。
    # mpv 自己仍链接 libass/lcms2/libplacebo；移除的是 FFmpeg 侧的副本依赖。
    # 保留 libwebp 供截图，libsoxr 供重采样，libxml2 供 DASH，保留原网络/TLS依赖。
    sed -i -E "/^[[:space:]]*(${removed_ffmpeg})[[:space:]]*$/d" "$ffmpeg"
    sed -i -E '/^[[:space:]]*\$\{ffmpeg_(x265|uavs3d|davs2)\}[[:space:]]*$/d' "$ffmpeg"
    sed -i -E '/^[[:space:]]*\$\{ffmpeg_(uavs3d|davs2)_cmd\}[[:space:]]*$/d' "$ffmpeg"
    sed -i -E "/^[[:space:]]*--enable-(${removed_switches})[[:space:]]*$/d" "$ffmpeg"
    sed -i -E '/^[[:space:]]*--disable-decoder=libaom_av1[[:space:]]*$/d' "$ffmpeg"

    # 3. curl 关闭 libssh，并删掉只为它服务的补丁。
    # 该补丁只在 libssh/scp.h 中加一行 include；curl.cmake 没有 GIT_TAG，
    # 每次都是上游最新 master，而补丁里的 index 行绑定旧 blob，上游一动
    # 就退化成 "sha1 information is lacking" + "could not build fake ancestor"。
    # 客户端只用 HTTP(S)/DASH，不需要 SSH/SCP/SFTP，去掉 libssh 后补丁也就没用了。
    # 与上游一致：ffmpeg.cmake 等包同样是无 PATCH_COMMAND、无 patch 文件的形态。
    local curl_cmake=packages/curl.cmake
    local pkg_list=packages/CMakeLists.txt
    [[ -f "$curl_cmake" ]] || fail "找不到 $curl_cmake"
    [[ -f "$pkg_list" ]] || fail "找不到 $pkg_list"
    sed -i -E '/^[[:space:]]*libssh[[:space:]]*$/d' "$curl_cmake"
    sed -i -E 's/-DCURL_USE_LIBSSH=ON/-DCURL_USE_LIBSSH=OFF/' "$curl_cmake"
    sed -i -E '/^[[:space:]]*PATCH_COMMAND .*curl-\*\.patch[[:space:]]*$/d' "$curl_cmake"
    # libssh 自此没有任何依赖者，从包列表移除，连下载和编译都省掉。
    sed -i -E '/^[[:space:]]*libssh[[:space:]]*$/d' "$pkg_list"
    rm -f -- packages/curl-*.patch

    # 4. 先关闭整类组件，再开启白名单。单独 --enable-decoder 并不能裁掉其他解码器。
    # AV1 原生 decoder 给硬解使用，libdav1d decoder 给软件回退使用，二者分别保留。
    # E-AC-3 用于杜比音频；额外保留常见音频、外挂字幕、封面和截图功能。
    # 不关闭 hwaccels / protocols / parsers / bitstream filters，保留硬解和网络依赖选择。
    local -a ffmpeg_flags=(
        --disable-programs
        --disable-debug
        --disable-avdevice
        --disable-devices
        --disable-encoders
        --enable-encoder=png,mjpeg,libwebp
        --disable-muxers
        --enable-muxer=spdif,image2,webp,apng
        --disable-decoders
        --enable-decoder=h264,hevc,av1,libdav1d,vp8,vp9,h264_qsv,hevc_qsv,av1_qsv,vp9_qsv,h264_cuvid,hevc_cuvid,av1_cuvid,vp9_cuvid,aac,aac_latm,mp3,mp3float,flac,alac,opus,vorbis,ac3,eac3,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le,pcm_s16be,pcm_s24be,pcm_s32be,pcm_f32be,pcm_f64be,pcm_u8,png,apng,mjpeg,webp,bmp,gif,ass,ssa,subrip,webvtt,movtext,text
        --disable-demuxers
        --enable-demuxer=mov,matroska,flv,live_flv,mpegts,hls,dash,mp3,aac,flac,ogg,wav,h264,hevc,av1,obu,ivf,image2,image2pipe,image_png_pipe,image_jpeg_pipe,image_webp_pipe,image_bmp_pipe,gif,apng,ass,srt,webvtt
        --disable-filters
        --enable-filter=scale,format,aformat,aresample,anull,null,atempo,volume,pan,transpose,hflip,vflip,crop,pad,yadif,bwdif,setpts,trim,fps
    )
    insert_profile_block "$ffmpeg" BILI_FFMPEG_SLIM "${ffmpeg_flags[@]}"

    # 5. 禁止自动捡回上次构建已安装的可选库。
    for feat in lua javascript sdl2-gamepad libarchive libbluray dvdnav vapoursynth openal rubberband sixel; do
        sed -i "s/-D${feat}=enabled/-D${feat}=disabled/g" "$mpv"
    done
    insert_profile_block "$mpv" BILI_MPV_SLIM \
        -Ddvda=disabled -Dsdl2-audio=disabled -Dsdl2-video=disabled -Dlibavdevice=disabled -Dzimg=disabled

    # 6. 自检。当前 mpv 的 libplacebo 是必需依赖，并没有通用的 -Dlibplacebo=enabled 开关。
    for feat in libdav1d libwebp; do
        grep -qE "^[[:space:]]*--enable-${feat}[[:space:]]*$" "$ffmpeg" ||
            fail "FFmpeg 的 --enable-$feat 被误删"
    done
    for feat in libplacebo libass curl; do
        grep -qE "^[[:space:]]*${feat}[[:space:]]*$" "$mpv" ||
            fail "mpv 的关键依赖 $feat 被误删"
    done
    for feat in shaderc spirv-cross; do
        grep -qE "^[[:space:]]*${feat}[[:space:]]*$" packages/libplacebo.cmake ||
            fail "libplacebo 的 $feat 依赖缺失，不能保证 Vulkan / D3D11 渲染"
    done
    grep -q -- '-Dvulkan=enabled' "$mpv" || fail 'mpv Vulkan 未启用'
    grep -q -- '-Dlibcurl=enabled' "$mpv" || fail 'mpv curl 未启用'
    grep -q -- '-Dd3d11=enabled' packages/libplacebo.cmake || fail 'libplacebo D3D11 未启用'
    # curl 侧：libssh 依赖与补丁都必须消失，否则又会撞上 sha1/fake ancestor。
    grep -qE "^[[:space:]]*libssh[[:space:]]*$" "$curl_cmake" && fail 'curl 的 libssh 依赖未移除'
    grep -qE "^[[:space:]]*libssh[[:space:]]*$" "$pkg_list" && fail '包列表里仍有 libssh'
    grep -q -- 'CURL_USE_LIBSSH=OFF' "$curl_cmake" || fail 'curl 未关闭 libssh'
    grep -qE 'PATCH_COMMAND .*curl-\*\.patch' "$curl_cmake" && fail 'curl 的 PATCH_COMMAND 未移除'
    [[ -z $(find packages -maxdepth 1 -name 'curl-*.patch' -print -quit) ]] ||
        fail 'curl 补丁文件仍然存在'
    if grep -nE '^[[:space:]]*--(enable|disable)-[[:space:]]*$' "$ffmpeg"; then
        fail '裁剪后残留悬空的 FFmpeg 参数'
    fi
    if grep -nE '^[[:space:]]*\\[[:space:]]*$' "$ffmpeg" "$mpv"; then
        fail '检测到孤立反斜杠；CMake 参数不能使用 shell 续行符'
    fi
    local opens closes
    for f in "$ffmpeg" "$mpv"; do
        opens=$(tr -cd '(' < "$f" | wc -c)
        closes=$(tr -cd ')' < "$f" | wc -c)
        [[ "$opens" == "$closes" ]] || fail "$f 括号不平衡（$opens vs $closes）"
    done
    printf '%s\n' '----- 裁剪后的 FFmpeg 规则 -----'
    sed -n '/^ExternalProject_Add(ffmpeg/,/^)/p' "$ffmpeg"
    printf '%s\n' '----- 裁剪后的 mpv Meson 开关 -----'
    grep -nE -- '-D[a-z0-9-]+=(enabled|disabled)' "$mpv"
}

main() {
    gitdir=$(pwd)
    clang_root="$gitdir/clang_root"
    buildroot=$gitdir
    srcdir="$gitdir/src_packages"
    local target=$1
    compiler=$2
    simple_package=$3
    case "$target" in
        32|64|64-v3|aarch64|all-64|all) ;;
        *) fail "未知目标架构：$target" ;;
    esac
    [[ "$compiler" == gcc || "$compiler" == clang ]] || fail '编译器必须为 gcc 或 clang'
    [[ "$simple_package" == true || "$simple_package" == false ]] || fail '-s 必须为 true 或 false'
    if [[ "$compiler" == gcc && "$target" =~ ^(aarch64|all-64|all)$ ]]; then
        fail '上游 GCC 工具链不支持 aarch64；请选择 -c clang，或用 -t 64'
    fi
    apply_slim_profile
    prepare
    case "$target" in
        32|64|64-v3|aarch64) package "$target" ;;
        all-64) package 64; package 64-v3; package aarch64 ;;
        all) package 32; package 64; package 64-v3; package aarch64 ;;
    esac
    rm -rf -- "$gitdir/release/mpv-packaging-master"
}

package() {
    local bit=$1 arch gcc_arch='' x86_64_level=''
    case "$bit" in
        32) arch=i686 ;;
        64) arch=x86_64 ;;
        64-v3) arch=x86_64; gcc_arch=-DGCC_ARCH=x86-64-v3; x86_64_level=-v3 ;;
        aarch64) arch=aarch64 ;;
    esac
    build "$bit" "$arch" "$gcc_arch"
    zip "$bit" "$arch" "$x86_64_level"
}

build() {
    local bit=$1 arch=$2 gcc_arch=${3:-}
    local builddir="$buildroot/build$bit"
    local -a clang_option=() arch_option=() extra_options=()
    if [[ "$compiler" == clang ]]; then
        clang_option=("-DCMAKE_INSTALL_PREFIX=$clang_root" "-DMINGW_INSTALL_PREFIX=$builddir/install/$arch-w64-mingw32" -DCLANG_PACKAGES_LTO=ON)
    fi
    [[ -z "$gcc_arch" ]] || arch_option=("$gcc_arch")
    # 保持原 -e 的空白分词语义；包含空格的复杂 CMake 值请直接在此添加数组项。
    [[ -z "${extra_option:-}" ]] || read -r -a extra_options <<< "$extra_option"
    cmake -Wno-dev --fresh "-DTARGET_ARCH=$arch-w64-mingw32" "${arch_option[@]}" \
        "-DCOMPILER_TOOLCHAIN=$compiler" "${clang_option[@]}" "${extra_options[@]}" \
        -DENABLE_CCACHE=ON "-DSINGLE_SOURCE_LOCATION=$srcdir" \
        "-DRUSTUP_LOCATION=$buildroot/install_rustup" -G Ninja -S "$gitdir" -B "$builddir"

    # download 聚合目标可能包含当前架构不适用的包，最终构建目标仍会严格检查下载结果。
    ninja -C "$builddir" download || true
    if [[ "$compiler" == gcc && ! -x "$builddir/install/bin/cross-gcc" ]]; then
        ninja -C "$builddir" gcc
        rm -rf -- "$builddir/toolchain"
    elif [[ "$compiler" == clang && ! -x "$clang_root/bin/clang" ]]; then
        ninja -C "$builddir" llvm
        ninja -C "$builddir" llvm-clang
    fi
    if [[ ! -x "$buildroot/install_rustup/.cargo/bin/rustup" ]]; then
        ninja -C "$builddir" rustup-fullclean
        ninja -C "$builddir" rustup
    fi
    ninja -C "$builddir" update

    # 更新后再次校验配置；重复执行不会叠加裁剪块。
    apply_slim_profile
    ninja -C "$builddir" rebuild_cache
    # 必须重建 FFmpeg。仅清理 mpv 可能仍然链接上一次的全量静态库。
    ninja -C "$builddir" ffmpeg-fullclean
    ninja -C "$builddir" mpv-fullclean
    ninja -C "$builddir" mpv

    [[ -n $(find "$builddir" -maxdepth 2 -type f -path "*/mpv-dev-$arch*/*" -name 'libmpv-2.dll' -print -quit) ]] ||
        fail "$bit 构建后没有找到 libmpv-2.dll"
    printf 'Successfully compiled %s.\n' "$bit"
    # cargo 缓存清理不应影响已经成功生成的播放库。
    ninja -C "$builddir" cargo-clean || printf 'WARNING: cargo-clean 失败，保留缓存。\n' >&2
}

strip_package_dlls() {
    local dir=$1 bit=$2 arch=$3 dll before after candidate strip_tool=''
    local -a dlls=() candidates=()
    while IFS= read -r -d '' dll; do
        dlls+=("$dll")
    done < <(find "$dir" -type f -iname '*.dll' -print0)
    [[ ${#dlls[@]} -gt 0 ]] || return 0
    if [[ -n "${STRIP:-}" ]]; then
        # STRIP 是单个工具路径，不接受拼接的 shell 命令。
        candidates=("$STRIP")
    else
        if [[ "$compiler" == clang ]]; then
            candidates+=("$clang_root/bin/llvm-strip")
        fi
        candidates+=("$buildroot/build$bit/install/bin/$arch-w64-mingw32-strip"
            "$buildroot/build$bit/install/bin/llvm-strip" "$arch-w64-mingw32-strip" llvm-strip)
    fi
    for candidate in "${candidates[@]}"; do
        if command -v "$candidate" >/dev/null 2>&1; then
            strip_tool=$candidate
            break
        fi
    done
    [[ -n "$strip_tool" ]] || fail "未找到 $arch 可用的 strip 工具；可用 STRIP=/path/to/llvm-strip 指定"
    for dll in "${dlls[@]}"; do
        before=$(wc -c < "$dll")
        "$strip_tool" --strip-unneeded "$dll"
        after=$(wc -c < "$dll")
        awk -v name="$dll" -v before="$before" -v after="$after" \
            'BEGIN { printf "DLL %s: %d -> %d bytes (%.2f -> %.2f MiB, saved %.2f MiB)\n", name, before, after, before/1048576, after/1048576, (before-after)/1048576 }'
    done
}

zip() (
    local bit=$1 arch=$2 x86_64_level=${3:-} dir base matched
    local -a outputs=()
    shopt -s nullglob
    outputs=("$buildroot/build$bit"/mpv-*)
    [[ ${#outputs[@]} -gt 0 ]] || fail "没有找到 $bit 的打包目录"
    for dir in "${outputs[@]}"; do
        # mpv-prefix 是 ExternalProject 的工作目录，不能当作产品移动。
        [[ -d "$dir" && $(basename "$dir") == *"$arch$x86_64_level"* ]] || continue
        mv -- "$dir" "$gitdir/release/"
    done
    if [[ "$simple_package" != true ]]; then
        cd "$gitdir/release/mpv-packaging-master"
        local -a player_dirs=(../mpv-"$arch$x86_64_level"*)
        [[ ${#player_dirs[@]} == 1 ]] || fail '播放器打包目录不唯一'
        cp -r ./mpv-root/. "${player_dirs[0]}/"
    fi
    cd "$gitdir/release"
    for dir in ./mpv*"$arch$x86_64_level"*; do
        [[ -d "$dir" ]] || continue
        base=${dir#./}
        # PACKAGE_ONLY 为空格分隔的名字白名单；未设置时保持原有全部打包行为。
        # 按 "<name>-" 前缀匹配：直接用 "<name>"* 会让 mpv-dev 误匹配 mpv-debug。
        if [[ -n "${PACKAGE_ONLY:-}" ]]; then
            matched=''
            for name in $PACKAGE_ONLY; do
                if [[ "$base" == "$name"-* ]]; then
                    matched=$name
                    break
                fi
            done
            if [[ -z "$matched" ]]; then
                printf 'Skip archiving %s (PACKAGE_ONLY=%s)\n' "$base" "$PACKAGE_ONLY"
                continue
            fi
        fi
        strip_package_dlls "$dir" "$bit" "$arch"
        # 使用新归档，避免旧 .7z 中残留已移除的文件。压缩成功后才清理产品目录。
        rm -f -- "$dir.tmp.7z"
        7z a -m0=lzma2 -mx=9 -ms=on "$dir.tmp.7z" "$dir/"* '-x!*.7z'
        mv -f -- "$dir.tmp.7z" "$dir.7z"
        rm -rf -- "$dir"
    done
)

download_mpv_package() {
    local package_url=https://codeload.github.com/zhongfly/mpv-packaging/zip/master
    local remote_commit local_commit
    if [[ -e mpv-packaging.zip ]]; then
        remote_commit=$(git ls-remote https://github.com/zhongfly/mpv-packaging.git master | awk '{print $1}')
        local_commit=$(unzip -z mpv-packaging.zip | tail -n +2)
        if [[ "$remote_commit" != "$local_commit" ]]; then
            wget -qO mpv-packaging.zip "$package_url"
        fi
    else
        wget -qO mpv-packaging.zip "$package_url"
    fi
    unzip -o mpv-packaging.zip
}

prepare() (
    mkdir -p "$gitdir/release"
    if [[ "$simple_package" != true ]]; then
        cd "$gitdir/release"
        download_mpv_package
    fi
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    target=64
    compiler=gcc
    simple_package=false
    extra_option=''
    while getopts ':t:c:s:e:' flag; do
        case "$flag" in
            t) target=$OPTARG ;;
            c) compiler=$OPTARG ;;
            s) simple_package=$OPTARG ;;
            e) extra_option=$OPTARG ;;
            *) fail '用法：bash build.sh [-t 32|64|64-v3|aarch64|all-64|all] [-c gcc|clang] [-s true|false] [-e "CMake 参数"]' ;;
        esac
    done
    main "$target" "$compiler" "$simple_package"
fi
