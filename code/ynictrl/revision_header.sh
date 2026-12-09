#!/bin/bash
# 生成 version.h：BUILD_REVISION 取本仓库 git 提交号（8 位），工作区有修改时加 -dirty
# 用法：revision_header.sh [输出文件，默认 build_version.h]
OUT=${1:-build_version.h}
DIR=$(cd "$(dirname "$0")" && pwd)
REV=$(git -C "$DIR" rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
if [ "$REV" != "unknown" ] && [ -n "$(git -C "$DIR" status --porcelain -- . 2>/dev/null)" ]; then
    REV="${REV}-dirty"
fi
TMP=$(mktemp)
{
    echo "#ifndef BUILD_VERSION_H"
    echo "#define BUILD_VERSION_H"
    echo "#define BUILD_REVISION \"$REV\""
    echo "#endif"
} > "$TMP"
# 内容没变就不覆盖，避免每次都重新编译
if cmp -s "$TMP" "$OUT"; then rm -f "$TMP"; else mv "$TMP" "$OUT"; fi
