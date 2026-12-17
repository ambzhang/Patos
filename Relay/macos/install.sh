#!/bin/sh
set -eu

prefix="$HOME/.local"
name="patos"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix|--command)
            if [ "$#" -lt 2 ]; then
                printf '%s\n' "缺少参数 $1 的值。" >&2
                exit 2
            fi
            if [ "$1" = --prefix ]; then prefix="$2"; else name="$2"; fi
            shift 2
            ;;
        -h|--help)
            printf '%s\n' '用法 ./install.sh [--prefix 安装目录] [--command patos|patos-relay]'
            exit 0
            ;;
        *)
            printf '%s\n' "未知参数 $1" >&2
            exit 2
            ;;
    esac
done

case "$name" in patos|patos-relay) ;; *) printf '%s\n' '命令名须为 patos 或 patos-relay。' >&2; exit 2 ;; esac
[ "$(/usr/bin/uname -s)" = Darwin ] || { printf '%s\n' '此二进制包适用于 macOS。' >&2; exit 1; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
if [ ! -x "$here/patos" ] || [ ! -d "$here/_internal" ]; then
    printf '%s\n' '安装包中找不到 patos 或同目录的 _internal。' >&2
    exit 1
fi

mkdir -p -- "$prefix"
prefix=$(CDPATH= cd -- "$prefix" && pwd -P)
base="$prefix/share/patos-relay"
target="$base/binary/patos"
launcher="$prefix/bin/$name"
previous="$base/current/launch"
mkdir -p -- "$base/binary-releases" "$prefix/bin"
lock="$base/.binary-install.lock"
mkdir -- "$lock" || { printf '%s\n' '另一个 Patos CLI 安装正在运行。' >&2; exit 1; }
stage=""
link=""
cleanup() {
    if [ -n "$stage" ]; then /bin/rm -rf -- "$stage"; fi
    if [ -n "$link" ]; then /bin/rm -f -- "$link"; fi
    rmdir -- "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
if [ -e "$launcher" ] || [ -L "$launcher" ]; then
    current=$(/usr/bin/readlink "$launcher" 2>/dev/null || :)
    if [ "$current" != "$target" ] && [ "$current" != "$previous" ]; then
        printf '%s\n' "$launcher 已有其他命令。可以加 --command patos-relay。" >&2
        exit 1
    fi
fi

if [ -e "$base/binary" ] && [ ! -L "$base/binary" ]; then
    printf '%s\n' "$base/binary 已有其他内容，未覆盖。" >&2
    exit 1
fi
stage=$(/usr/bin/mktemp -d "$base/.install.XXXXXXXX")
/bin/mkdir "$stage/runtime"
/usr/bin/ditto "$here/_internal" "$stage/runtime/_internal"
/usr/bin/install -m 755 "$here/patos" "$stage/runtime/patos"
release=$(/usr/bin/mktemp -d "$base/binary-releases/patos.XXXXXXXX")
/bin/rmdir "$release"
/bin/mv -- "$stage/runtime" "$release"
/bin/ln -s -- "binary-releases/${release##*/}" "$stage/binary"
/bin/mv -fh -- "$stage/binary" "$base/binary"
if [ ! -L "$launcher" ] || [ "$(/usr/bin/readlink "$launcher")" != "$target" ]; then
    link="$prefix/bin/.$name-link.$$"
    /bin/ln -s -- "$target" "$link"
    /bin/mv -fh -- "$link" "$launcher"
    link=""
fi
printf '%s\n' "已安装 $launcher"
"$launcher" relay setup
printf '%s\n' "首次安装或更新后重开 Agent 客户端。只在发起端运行 $launcher start -n 2。"
