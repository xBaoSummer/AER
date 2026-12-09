#!/usr/bin/env bash
# =============================================================
#  AER 发布流程（固定流程）
#  =============================================================
#  默认流程：同步源码 -> 修正版本常量 -> 提交 -> 打 tag -> 推送
#  可选 --release：额外更新 update.json + 打包 zip + 发布 GitHub Release
#
#  用法：
#    bash sync-release.sh                 # 同步 + 提交 + 打 tag + 推送
#    bash sync-release.sh --release       # 以上 + 发布 Release
#    bash sync-release.sh --dry-run       # 只打印将执行的动作，不修改任何东西
#    bash sync-release.sh -m "自定义提交信息"
#
#  可用环境变量覆盖默认值：
#    AER_SRC    本地源码目录（默认 D:/xBao/Desktop/Module/AER）
#    AER_PROXY  代理地址（默认 http://127.0.0.1:7890，用于 gh）
#    AER_GH_REPO GitHub 仓库（默认 xBaoSummer/AER）
# =============================================================
set -euo pipefail

# ---------- 配置 ----------
SRC="${AER_SRC:-D:/xBao/Desktop/Module/AER}"
PROXY="${AER_PROXY:-http://127.0.0.1:7890}"
GITHUB_REPO="${AER_GH_REPO:-xBaoSummer/AER}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$SCRIPT_DIR"

# 仓库专属文件：同步时不会被删除，也不会被打进模块 zip
PROTECTED=('.git' 'update.json' '.gitignore' '.gitattributes' '.github' 'sync-release.sh')

DRY_RUN=0
DO_RELEASE=0
COMMIT_MSG=""

# ---------- 基础输出 ----------
info()  { printf '\033[36m[信息]\033[0m %s\n' "$*"; }
ok()    { printf '\033[32m[完成]\033[0m %s\n' "$*"; }
warn()  { printf '\033[33m[警告]\033[0m %s\n' "$*"; }
err()   { printf '\033[31m[错误]\033[0m %s\n' "$*" >&2; }

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
}

# ---------- 参数解析 ----------
while [ $# -gt 0 ]; do
  case "$1" in
    --release) DO_RELEASE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -m|--message) shift; COMMIT_MSG="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    *) err "未知参数: $1"; usage; exit 2 ;;
  esac
  shift
done

# ---------- 工具函数 ----------
is_protected() {
  local p="$1" item
  for item in "${PROTECTED[@]}"; do
    [ "$p" = "$item" ] && return 0
    case "$p" in
      "$item"/*) return 0 ;;
    esac
  done
  return 1
}

ghp() {
  env HTTPS_PROXY="$PROXY" HTTP_PROXY="$PROXY" ALL_PROXY="$PROXY" gh "$@"
}

# ---------- 解析版本 ----------
parse_version() {
  [ -d "$SRC" ] || { err "源码目录不存在: $SRC（可用 AER_SRC 覆盖）"; exit 1; }
  [ -f "$SRC/module.prop" ] || { err "未找到 $SRC/module.prop"; exit 1; }
  VERSION="$(sed -n 's/^version=//p' "$SRC/module.prop" | head -1 | tr -d '\r' | tr -d ' ')"
  CODE="$(sed -n 's/^versionCode=//p' "$SRC/module.prop" | head -1 | tr -d '\r' | tr -d ' ')"
  [ -n "$VERSION" ] || { err "module.prop 缺少 version"; exit 1; }
  [ -n "$CODE" ] || { err "module.prop 缺少 versionCode"; exit 1; }
  info "版本: $VERSION (versionCode=$CODE)"
}

# ---------- 同步源码 -> 仓库 ----------
do_sync() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 从 $SRC 同步到 $REPO（排除 .git/.DS_Store）"
    return
  fi
  ( cd "$SRC" && tar -cf - --exclude=.git --exclude=.DS_Store . ) | ( cd "$REPO" && tar -xf - )
  ok "已同步源码到仓库"
}

# ---------- 删除仓库残留（源码里已不存在的文件） ----------
clean_stale() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 以下仓库残留文件将被删除："
    git -C "$REPO" ls-files -z | while IFS= read -r -d '' f; do
      is_protected "$f" && continue
      [ -e "$SRC/$f" ] || echo "  tracked  -> $f"
    done
    git -C "$REPO" ls-files --others --exclude-standard -z | while IFS= read -r -d '' f; do
      is_protected "$f" && continue
      [ -e "$SRC/$f" ] || echo "  untracked -> $f"
    done
    return
  fi
  git -C "$REPO" ls-files -z | while IFS= read -r -d '' f; do
    is_protected "$f" && continue
    [ -e "$SRC/$f" ] && continue
    git -C "$REPO" rm -q -- "$f" && echo "  - 删除已跟踪: $f"
  done
  git -C "$REPO" ls-files --others --exclude-standard -z | while IFS= read -r -d '' f; do
    is_protected "$f" && continue
    [ -e "$SRC/$f" ] && continue
    rm -rf -- "$REPO/$f" && echo "  - 删除未跟踪: $f"
  done
}

# ---------- 修正 webroot/script.js 版本常量 ----------
fix_version_constants() {
  local f="$REPO/webroot/script.js"
  [ -f "$f" ] || { warn "未找到 $f，跳过版本常量修正"; return 0; }
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 修正 $f：APP_VERSION -> '$VERSION'，APP_VERSION_CODE -> $CODE"
    return 0
  fi
  sed -i -E \
    -e "s|^(const APP_VERSION = ')[^']*(';)|\1${VERSION}\2|" \
    -e "s|^(const APP_VERSION_CODE = )[0-9]+(;)|\1${CODE}\2|" \
    -e "s|^(/\* AER )[^ ]+( - Pure MIUIX WebUI Controller)|\1${VERSION}\2|" \
    "$f"
  # 自检
  if grep -qE "const APP_VERSION = '${VERSION}';" "$f" && grep -qE "const APP_VERSION_CODE = ${CODE};" "$f"; then
    ok "版本常量已修正"
  else
    warn "版本常量修正自检未通过，请检查 $f"
  fi
}

# ---------- 更新 update.json ----------
bump_update_json() {
  local zipurl="https://github.com/${GITHUB_REPO}/releases/download/${VERSION}/AER-${VERSION}.zip"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 更新 update.json -> version=$VERSION code=$CODE"
    return 0
  fi
  cat > "$REPO/update.json" <<EOF
{
  "version": "${VERSION}",
  "versionCode": ${CODE},
  "zipUrl": "${zipurl}",
  "changelog": "https://raw.githubusercontent.com/${GITHUB_REPO}/main/CHANGELOG.md"
}
EOF
  ok "update.json 已更新"
}

# ---------- 打包模块 zip ----------
build_zip() {
  local zip_out="${REPO%/*}/AER-${VERSION}.zip"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 打包 -> $zip_out"
    echo "$zip_out"
    return 0
  fi
  python - "$REPO" "$zip_out" <<'PY'
import os, sys, zipfile
repo, out = sys.argv[1], sys.argv[2]
exclude_dirs = {'.git', '.github'}
exclude_files = {'update.json', '.gitignore', '.gitattributes', 'sync-release.sh'}
count = 0
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
    for root, dirs, files in os.walk(repo):
        dirs[:] = [d for d in dirs if d not in exclude_dirs]
        for f in files:
            if f in exclude_files:
                continue
            full = os.path.join(root, f)
            rel = os.path.relpath(full, repo).replace('\\', '/')
            z.write(full, rel)
            count += 1
print("  - 已打包 %d 个文件 -> %s" % (count, out))
PY
  echo "$zip_out"
}

# ---------- 从 CHANGELOG 提取当前版本段落 ----------
get_changelog_section() {
  local f="$REPO/CHANGELOG.md"
  [ -f "$f" ] || return 1
  awk -v v="$VERSION" '
    $0 ~ ("^## " v "( |$)") { found=1; next }
    found && /^## / { exit }
    found { print }
  ' "$f"
}

# =============================================================
#  主流程
# =============================================================
parse_version

info "源码目录: $SRC"
info "仓库目录: $REPO"
[ "$DRY_RUN" = 1 ] && info "== DRY-RUN 模式：不会做任何实际修改 =="

do_sync
clean_stale
fix_version_constants "$VERSION" "$CODE"
if [ "$DO_RELEASE" = 1 ]; then
  bump_update_json "$VERSION" "$CODE"
fi

cd "$REPO"

# 提交
git add -A
if git diff --cached --quiet; then
  info "无变更，跳过提交"
else
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] git commit（信息: ${COMMIT_MSG:-$( [ "$DO_RELEASE" = 1 ] && echo "Release ${VERSION}" || echo "Sync from local source (${VERSION})" )}）"
  else
    msg="${COMMIT_MSG:-$( [ "$DO_RELEASE" = 1 ] && echo "Release ${VERSION}" || echo "Sync from local source (${VERSION})" )}"
    git commit -m "$msg"
    ok "已提交: $msg"
  fi
fi

# 打 tag
if git rev-parse -q --verify "refs/tags/${VERSION}" >/dev/null 2>&1; then
  info "标签 ${VERSION} 已存在，跳过"
else
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] git tag -a ${VERSION} -m 'AER ${VERSION}'"
  else
    git tag -a "${VERSION}" -m "AER ${VERSION}"
    ok "已打 tag: ${VERSION}"
  fi
fi

# 推送
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] git push origin ${BRANCH} && git push origin ${VERSION}"
else
  git push origin "$BRANCH"
  git push origin "${VERSION}"
  ok "已推送分支 ${BRANCH} 与标签 ${VERSION}"
fi

# 发布 Release（可选）
if [ "$DO_RELEASE" = 1 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] 生成 zip 并用 gh release create ${VERSION}"
    exit 0
  fi
  zip_out="$(build_zip "$VERSION")"
  notes="$(get_changelog_section "$VERSION" || true)"
  if ghp release view "${VERSION}" --repo "$GITHUB_REPO" >/dev/null 2>&1; then
    info "Release ${VERSION} 已存在，跳过创建"
  else
    if [ -n "$notes" ]; then
      tmp_notes="$(mktemp)"
      printf '%s\n' "$notes" > "$tmp_notes"
      ghp release create "${VERSION}" "$zip_out" --repo "$GITHUB_REPO" \
        --title "AER ${VERSION}" --notes-file "$tmp_notes"
      rm -f "$tmp_notes"
    else
      ghp release create "${VERSION}" "$zip_out" --repo "$GITHUB_REPO" \
        --title "AER ${VERSION}" --generate-notes
    fi
    ok "Release 已发布: https://github.com/${GITHUB_REPO}/releases/tag/${VERSION}"
  fi
fi

ok "全部完成"
