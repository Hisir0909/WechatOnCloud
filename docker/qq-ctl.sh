#!/bin/bash
# QQ 下载/解压控制脚本（原型）。由面板经 docker exec 触发：
#   install / update   下载 QQ Linux deb、dpkg-deb -x 解压到 /config/qq、原子替换、pkill 让 autostart 用新版重启
#   status             输出当前状态 JSON（面板轮询用）
#
# QQ 官方 Linux 包下载地址偶有调整，本脚本优先使用环境变量：
#   QQ_DEB_URL_AMD64 / QQ_DEB_URL_ARM64   直接指定完整 deb URL（推荐）
# 若未指定，则尝试使用 QQ_CDN + QQ_DEB_AMD64 / QQ_DEB_ARM64 拼接。
# 当前官方 latest 配置可参考：
#   https://cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/linuxConfig.js
set -u

STATE_DIR="${WOC_STATE_DIR:-/config/.woc-state}"
STATUS_FILE="$STATE_DIR/status.json"

INSTALL_DIR="/config/qq"
WORK_DIR="/config/.woc-qq-dl"
VERSION_FILE="$INSTALL_DIR/.woc-version"
UA="Mozilla/5.0"

# 可通过环境变量覆盖。默认值仅作原型占位，官方当前直链通常包含版本与 release hash；推荐显式传 QQ_DEB_URL_*。
QQ_CDN="${QQ_CDN:-https://dldir1.qq.com/qqfile/qq/QQNT/Linux}"
QQ_DEB_AMD64="${QQ_DEB_AMD64:-}"
QQ_DEB_ARM64="${QQ_DEB_ARM64:-}"

qq_bin() {
  for p in \
    "$INSTALL_DIR/opt/QQ/qq" \
    "$INSTALL_DIR/opt/qq/qq" \
    "$INSTALL_DIR/usr/bin/qq"; do
    [ -x "$p" ] && echo "$p" && return 0
  done
  echo "$INSTALL_DIR/opt/QQ/qq"
}
is_installed() { [ -x "$(qq_bin)" ]; }
cur_version() { [ -f "$VERSION_FILE" ] && cat "$VERSION_FILE" || echo ""; }

arch_name() {
  case "$(dpkg --print-architecture 2>/dev/null)" in
    amd64) echo "amd64" ;;
    arm64) echo "arm64" ;;
    *) echo "" ;;
  esac
}

deb_url() {
  case "$(arch_name)" in
    amd64)
      if [ -n "${QQ_DEB_URL_AMD64:-}" ]; then echo "$QQ_DEB_URL_AMD64"; return 0; fi
      [ -n "$QQ_DEB_AMD64" ] && echo "$QQ_CDN/$QQ_DEB_AMD64" && return 0
      ;;
    arm64)
      if [ -n "${QQ_DEB_URL_ARM64:-}" ]; then echo "$QQ_DEB_URL_ARM64"; return 0; fi
      [ -n "$QQ_DEB_ARM64" ] && echo "$QQ_CDN/$QQ_DEB_ARM64" && return 0
      ;;
  esac
  echo ""
}

write_status() {
  local phase="$1" percent="$2" message="$3"
  local installed=false version
  is_installed && installed=true
  version="$(cur_version)"
  mkdir -p "$STATE_DIR"
  cat > "$STATUS_FILE.tmp" <<EOF
{"phase":"$phase","percent":$percent,"installed":$installed,"version":"$version","message":"$message","updatedAt":$(date +%s)}
EOF
  mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
}

print_status() {
  if [ -f "$STATUS_FILE" ]; then
    cat "$STATUS_FILE"
  elif is_installed; then
    echo "{\"phase\":\"done\",\"percent\":100,\"installed\":true,\"version\":\"$(cur_version)\",\"message\":\"已安装\",\"updatedAt\":$(date +%s)}"
  else
    echo "{\"phase\":\"idle\",\"percent\":0,\"installed\":false,\"version\":\"\",\"message\":\"未安装\",\"updatedAt\":$(date +%s)}"
  fi
}

do_install() {
  local url tmp pid total cur pct rc=1
  if [ -z "$(arch_name)" ]; then
    write_status error 0 "不支持的架构：QQ Linux 通常仅提供 amd64 / arm64"
    return
  fi
  url="$(deb_url)"
  if [ -z "$url" ]; then
    write_status error 0 "未配置 QQ 安装包地址：请设置 QQ_DEB_URL_AMD64 / QQ_DEB_URL_ARM64（或 QQ_CDN + QQ_DEB_*）"
    return
  fi

  rm -rf "$WORK_DIR"
  mkdir -p "$WORK_DIR"
  tmp="$WORK_DIR/qq.deb"

  total="$(curl -fsSLI -A "$UA" "$url" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="content-length:"{v=$2} END{print v}')"
  : "${total:=0}"

  write_status downloading 0 "正在下载 QQ 安装包"
  curl -fSL --retry 3 -A "$UA" -o "$tmp" "$url" & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "${total:-0}" -gt 0 ] 2>/dev/null; then
      cur="$(stat -c%s "$tmp" 2>/dev/null || echo 0)"
      pct=$(( cur * 90 / total ))
      [ "$pct" -gt 90 ] && pct=90
      write_status downloading "$pct" "正在下载 QQ 安装包"
    else
      write_status downloading -1 "正在下载 QQ 安装包"
    fi
    sleep 1
  done
  wait "$pid"; rc=$?
  if [ "$rc" -ne 0 ]; then
    write_status error 0 "下载失败，请检查 QQ 安装包地址或网络后重试"
    rm -rf "$WORK_DIR"; return
  fi

  write_status extracting 92 "正在解压安装"
  local newroot="$WORK_DIR/new"
  rm -rf "$newroot"; mkdir -p "$newroot"
  if ! dpkg-deb -x "$tmp" "$newroot" 2>/dev/null; then
    write_status error 0 "解压失败，安装包可能损坏"
    rm -rf "$WORK_DIR"; return
  fi
  local ver; ver="$(dpkg-deb -f "$tmp" Version 2>/dev/null || echo "")"

  if [ ! -x "$newroot/opt/QQ/qq" ] && [ ! -x "$newroot/opt/qq/qq" ] && [ ! -x "$newroot/usr/bin/qq" ]; then
    write_status error 0 "解压后未找到 QQ 可执行文件"
    rm -rf "$WORK_DIR"; return
  fi

  write_status installing 96 "正在安装"
  rm -rf "$INSTALL_DIR.old"
  [ -e "$INSTALL_DIR" ] && mv "$INSTALL_DIR" "$INSTALL_DIR.old"
  mv "$newroot" "$INSTALL_DIR"
  echo "$ver" > "$VERSION_FILE"
  rm -rf "$INSTALL_DIR.old" "$WORK_DIR"

  write_status done 100 "安装完成"
  pkill -f "$INSTALL_DIR/.*/qq" 2>/dev/null || true
  pkill -f "/opt/QQ/qq" 2>/dev/null || true
}

case "${1:-status}" in
  status)
    print_status
    ;;
  install|update)
    do_install
    ;;
  *)
    echo "用法: $0 {install|update|status}" >&2; exit 1 ;;
esac
