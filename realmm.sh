#!/usr/bin/env bash
# Realmm 2.0 - Realm 配置管理 / AI 配置 / 旧版迁移
# 配置唯一数据源：/etc/realm/config.toml
# 不再通过 rules.list 重建配置，避免覆盖 AI 写入的自定义 TOML 参数。

VERSION="2.4.3"
umask 077

RULE_DIR="/etc/realm"
CONF="$RULE_DIR/config.toml"
BACKUP_DIR="$RULE_DIR/backups"
BIN="/usr/local/bin/realm"
MANAGER="/usr/local/bin/realmm"
LEGACY_DIR="/opt/realm"
LEGACY_CONF="$LEGACY_DIR/config.toml"
LEGACY_RULES="$LEGACY_DIR/endpoints.dat"
LEGACY_BIN="$LEGACY_DIR/realm"
SCRIPT_URL="${REALMM_SCRIPT_URL:-https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh}"
REALMM_GH_PROXY="${REALMM_GH_PROXY:-}"
REALMM_NO_EXT_IP="${REALMM_NO_EXT_IP:-0}"
AUTO_UPDATE_TIME="04:30"
AUTO_UPDATE_ENV="$RULE_DIR/auto-update.env"
AUTO_UPDATE_LOG="/var/log/realmm-update.log"
AUTO_UPDATE_SERVICE="/etc/systemd/system/realmm-update.service"
AUTO_UPDATE_TIMER="/etc/systemd/system/realmm-update.timer"
AUTO_UPDATE_CRON_TAG="# realmm-auto-update"

INIT=""
V4=""
V6=""
IPS_DONE=""
IPS_FALLBACK=0
FW_WARNED=""
FW_MGR_CONFIRMED=""
CFG_NO_TCP="false"
CFG_USE_UDP="false"
CFG_IPV6_ONLY="unset"
CFG_LOG_LEVEL=""
CFG_LOG_OUTPUT=""

# Endpoint fields are loaded from config.toml; no separate rules.list is authoritative.
declare -a EP_NAMES=() EP_LISTENS=() EP_REMOTES=() EP_TYPES=() EP_FIELDS=() PAUSED_NAMES=() PAUSED_LISTENS=() PAUSED_REMOTES=() PAUSED_TYPES=() PAUSED_FIELDS=()

R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'; W=$'\033[1m'; N=$'\033[0m'

ok()   { printf '%s✔ %s%s\n' "$G" "$*" "$N"; }
err()  { printf '%s✘ %s%s\n' "$R" "$*" "$N"; }
warn() { printf '%s! %s%s\n' "$Y" "$*" "$N"; }
pause() { echo; read -r -p "按回车返回菜单..." _ || exit 0; }

gh_url() {
  local url="$1"
  if [[ -n "$REALMM_GH_PROXY" ]] && [[ "$url" == https://github.com/* || "$url" == https://raw.githubusercontent.com/* ]]; then
    printf '%s/%s' "${REALMM_GH_PROXY%/}" "$url"
  else
    printf '%s' "$url"
  fi
}

show_usage() {
  cat <<USAGE
Realmm $VERSION - Realm 配置管理与诊断工具

用法：realmm [子命令]
  (无参数)      打开交互式管理菜单
  list          非交互查看转发规则与入口地址
  status        查看服务状态、端口监听与最近日志
  test          运行综合连通性测试（监听 / TCP / Ping / UDP）
  apply         校验 /etc/realm/config.toml 并应用到服务与防火墙
  fw-sync       同步防火墙放行端口并清理已移除的旧端口
  diag          生成适合复制给 AI 的排障诊断摘要（默认自动脱敏，加 --raw 输出原文）
  auto-update   管理每日 04:30 自动更新（默认关闭；on / off / status）
  --update      检查并更新 realmm 脚本本身
  --update-auto 非交互自动更新（供定时任务每日 04:30 调用）
  --self-test   运行内置自检（无需 root）
  --version     显示脚本版本
  --help        显示此帮助

环境变量：
  REALMM_GH_PROXY=https://gh-proxy.com   可选 GitHub 下载加速前缀
  REALMM_NO_EXT_IP=1                     仅从本机网卡读取地址，不向外部接口查询公网 IP
USAGE
}

case "${1:-}" in
  --help|-h|help|--version|-v|--self-test)
    INIT="systemd"
    ;;
  *)
    if [[ "$(id -u)" != "0" ]]; then
      echo "请使用 root 用户运行：sudo bash realmm.sh"
      exit 1
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
      INIT="openrc"
    else
      echo "未识别服务管理器：目前支持 systemd 和 OpenRC。"
      exit 1
    fi
    mkdir -p "$RULE_DIR" "$BACKUP_DIR"
    chmod 700 "$RULE_DIR" "$BACKUP_DIR" 2>/dev/null || true
    ;;
esac

# ---------- Manager self-install / update ----------
download_file() {
  local url="$1" output="$2" no_cache="${3:-0}"
  if command -v curl >/dev/null 2>&1; then
    if (( no_cache )); then
      curl -fLsS --retry 2 --connect-timeout 10 --max-time 180 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      curl -fLsS --retry 2 --connect-timeout 10 --max-time 180 -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  if command -v wget >/dev/null 2>&1; then
    if (( no_cache )); then
      wget -q --no-cache --tries=2 --timeout=20 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      wget -q --tries=2 --timeout=20 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  return 1
}

download_file_quick() {
  local url="$1" output="$2" no_cache="${3:-0}"
  if [[ "$url" == file://* ]]; then
    cp "${url#file://}" "$output" 2>/dev/null && [[ -s "$output" ]] && return 0
    return 1
  fi
  if command -v curl >/dev/null 2>&1; then
    if (( no_cache )); then
      curl -fLsS --retry 1 --connect-timeout 5 --max-time 12 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      curl -fLsS --retry 1 --connect-timeout 5 --max-time 12 -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  if command -v wget >/dev/null 2>&1; then
    if (( no_cache )); then
      wget -q --no-cache --tries=1 --timeout=8 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      wget -q --tries=1 --timeout=8 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  return 1
}

cache_bust_url() {
  local u="$1" ts="$2"
  if [[ "$u" == http*://* ]]; then
    if [[ "$u" == *\?* ]]; then printf '%s&cb=%s' "$u" "$ts"; else printf '%s?cb=%s' "$u" "$ts"; fi
  else
    printf '%s' "$u"
  fi
}

file_sha256() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" 2>/dev/null | awk '{print tolower($1); exit}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" 2>/dev/null | awk '{print tolower($1); exit}'
  else
    python3 - "$target" <<'PY' 2>/dev/null
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest().lower())
PY
  fi
}

# 返回码：0=校验通过，1=校验失败，2=自动更新模式下因使用第三方代理且无法直连官方校验源而安全跳过
verify_script_sha256() {
  local file_path="$1" auto_mode="${2:-0}" sha_url="${3:-${SCRIPT_URL}.sha256}" no_cache="${4:-0}" quiet_err="${5:-0}"
  local sha_tmp expected actual via_proxy=0
  sha_tmp="$(mktemp /tmp/realmm-sha256.XXXXXX 2>/dev/null)" || return 1
  if ! download_file_quick "$sha_url" "$sha_tmp" "$no_cache"; then
    if [[ -n "$REALMM_GH_PROXY" ]]; then
      if (( auto_mode )); then
        rm -f "$sha_tmp"
        return 2
      fi
      if download_file_quick "$(gh_url "$sha_url")" "$sha_tmp" "$no_cache"; then
        via_proxy=1
      else
        (( ! quiet_err )) && err "无法获取脚本 .sha256 校验文件（$sha_url）"
        rm -f "$sha_tmp"
        return 1
      fi
    else
      if (( ! quiet_err )); then
        (( auto_mode )) && log_auto_update "失败：无法获取官方 .sha256 校验文件（$sha_url）" || err "无法获取官方 .sha256 校验文件（$sha_url）"
      fi
      rm -f "$sha_tmp"
      return 1
    fi
  fi
  expected="$(awk '{print tolower($1); exit}' "$sha_tmp" | tr -d '\r')"
  rm -f "$sha_tmp"
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    if (( ! quiet_err )); then
      (( auto_mode )) && log_auto_update "失败：.sha256 校验文件格式无效" || err ".sha256 校验文件格式无效"
    fi
    return 1
  fi
  actual="$(file_sha256 "$file_path")"
  if [[ "$actual" != "$expected" ]]; then
    if (( ! quiet_err )); then
      (( auto_mode )) && log_auto_update "失败：脚本 SHA256 校验不匹配（期望 ${expected:0:12}... 实际 ${actual:0:12}...）" || err "脚本 SHA256 校验不匹配（期望 ${expected:0:12}... 实际 ${actual:0:12}...），已拒绝替换"
    fi
    return 1
  fi
  if (( ! auto_mode && via_proxy )); then
    warn "注意：脚本与 .sha256 均通过第三方代理（REALMM_GH_PROXY）获取，请确认代理可信。"
  fi
  return 0
}

install_manager() {
  local src resolved tmp
  src="${BASH_SOURCE[0]:-$0}"

  # Process substitution paths (/dev/fd/N) are streams, not persistent source files.
  if [[ -f "$src" && "$src" != /dev/fd/* && "$src" != /proc/* && "$src" != /dev/stdin ]]; then
    resolved="$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")"
    if [[ "$resolved" != "$MANAGER" ]]; then
      if install -m 755 "$resolved" "$MANAGER" 2>/dev/null; then
        ok "管理命令已同步：以后输入 realmm 即可启动"
      else
        warn "无法写入 $MANAGER；不影响本次运行"
      fi
    fi
    return 0
  fi

  tmp="$(mktemp 2>/dev/null)" || return 1
  local fetch_url
  fetch_url="$(gh_url "$SCRIPT_URL")"
  if download_file "$fetch_url" "$tmp" && verify_script_sha256 "$tmp" 0 && bash -n "$tmp" >/dev/null 2>&1; then
    if install -m 755 "$tmp" "$MANAGER" 2>/dev/null; then
      ok "已从 GitHub 同步 realmm 快捷命令（SHA256 校验通过）"
    else
      warn "无法写入 $MANAGER；不影响本次运行"
    fi
  else
    warn "无法从 GitHub 同步或校验快捷命令；不影响本次运行"
  fi
  rm -f "$tmp"
}

# ---------- Script self-update & daily auto-update ----------
log_auto_update() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  if [[ ! -f "$AUTO_UPDATE_LOG" ]]; then
    : > "$AUTO_UPDATE_LOG" 2>/dev/null || return 0
    chmod 600 "$AUTO_UPDATE_LOG" 2>/dev/null || true
  fi
  printf '%s\n' "$line" >> "$AUTO_UPDATE_LOG" 2>/dev/null || return 0
  local sz
  sz="$(wc -c < "$AUTO_UPDATE_LOG" 2>/dev/null || echo 0)"
  if (( sz > 204800 )); then
    local tmp
    tmp="$(mktemp /var/log/.realmm-autolog.XXXXXX 2>/dev/null)" || return 0
    chmod 600 "$tmp" 2>/dev/null || true
    tail -n 500 "$AUTO_UPDATE_LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$AUTO_UPDATE_LOG" 2>/dev/null || rm -f "$tmp"
  fi
}

load_auto_update_env() {
  [[ -r "$AUTO_UPDATE_ENV" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      REALMM_GH_PROXY) [[ -z "${REALMM_GH_PROXY:-}" ]] && REALMM_GH_PROXY="$val" ;;
      REALMM_SCRIPT_URL)
        if [[ "$SCRIPT_URL" == "https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh" && -n "$val" ]]; then
          SCRIPT_URL="$val"
        fi
        ;;
    esac
  done < "$AUTO_UPDATE_ENV"
}

save_auto_update_env() {
  local tmp
  tmp="$(mktemp "$RULE_DIR/auto-update.XXXXXX")" || return 1
  {
    printf '# Realmm 自动更新环境变量（由 realmm 管理）\n'
    [[ -n "${REALMM_GH_PROXY:-}" ]] && printf 'REALMM_GH_PROXY=%s\n' "$REALMM_GH_PROXY"
    if [[ "$SCRIPT_URL" != "https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh" ]]; then
      printf 'REALMM_SCRIPT_URL=%s\n' "$SCRIPT_URL"
    fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$AUTO_UPDATE_ENV"
}

auto_update_enabled() {
  if [[ "$INIT" == "systemd" ]]; then
    [[ -f "$AUTO_UPDATE_TIMER" ]] && systemctl is-enabled --quiet realmm-update.timer 2>/dev/null
  else
    [[ -f /etc/cron.d/realmm-update ]] || { command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$AUTO_UPDATE_CRON_TAG"; }
  fi
}

enable_auto_update() {
  local quiet="${1:-0}"
  [[ -x "$MANAGER" ]] || install_manager >/dev/null 2>&1 || true
  save_auto_update_env || { (( ! quiet )) && err "写入自动更新环境配置失败"; return 1; }
  if [[ "$INIT" == "systemd" ]]; then
    local tmp_svc tmp_tmr
    tmp_svc="$(mktemp /etc/systemd/system/realmm-update.service.XXXXXX)" || return 1
    cat > "$tmp_svc" <<SERVICE
[Unit]
Description=Realmm Auto Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
UMask=0077
TimeoutStartSec=180
EnvironmentFile=-$AUTO_UPDATE_ENV
ExecStart=$MANAGER --update-auto
SERVICE
    chmod 644 "$tmp_svc"
    mv -f "$tmp_svc" "$AUTO_UPDATE_SERVICE" || { rm -f "$tmp_svc"; return 1; }

    tmp_tmr="$(mktemp /etc/systemd/system/realmm-update.timer.XXXXXX)" || return 1
    cat > "$tmp_tmr" <<TIMER
[Unit]
Description=Daily Auto Update for Realmm ($AUTO_UPDATE_TIME)

[Timer]
OnCalendar=*-*-* ${AUTO_UPDATE_TIME}:00
AccuracySec=1min
Persistent=true

[Install]
WantedBy=timers.target
TIMER
    chmod 644 "$tmp_tmr"
    mv -f "$tmp_tmr" "$AUTO_UPDATE_TIMER" || { rm -f "$tmp_tmr"; return 1; }

    systemctl daemon-reload
    systemctl enable --now realmm-update.timer >/dev/null 2>&1 || true
  else
    local cron_cmd="$MANAGER --update-auto >/dev/null 2>&1"
    if [[ -d /etc/cron.d ]]; then
      local tmp_cron
      tmp_cron="$(mktemp /etc/cron.d/realmm-update.XXXXXX)" || return 1
      printf 'SHELL=/bin/sh\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n30 4 * * * root %s %s\n' "$cron_cmd" "$AUTO_UPDATE_CRON_TAG" > "$tmp_cron"
      chmod 644 "$tmp_cron"
      mv -f "$tmp_cron" /etc/cron.d/realmm-update || { rm -f "$tmp_cron"; return 1; }
    elif command -v crontab >/dev/null 2>&1; then
      local cur
      cur="$(crontab -l 2>/dev/null | grep -Fv "$AUTO_UPDATE_CRON_TAG" || true)"
      {
        [[ -n "$cur" ]] && printf '%s\n' "$cur"
        printf '30 4 * * * %s %s\n' "$cron_cmd" "$AUTO_UPDATE_CRON_TAG"
      } | crontab -
    else
      (( ! quiet )) && err "未找到 cron 工具，无法配置每日自动更新"
      return 1
    fi
    if [[ -f /etc/init.d/crond ]]; then
      rc-update add crond default >/dev/null 2>&1 || true
      rc-service crond start >/dev/null 2>&1 || true
    fi
  fi
  if auto_update_enabled; then
    (( ! quiet )) && ok "已开启每日 $AUTO_UPDATE_TIME 自动更新 realmm"
    return 0
  fi
  (( ! quiet )) && err "开启每日自动更新失败，请检查定时器或 cron 服务"
  return 1
}

disable_auto_update() {
  if [[ "$INIT" == "systemd" ]]; then
    systemctl disable --now realmm-update.timer >/dev/null 2>&1 || true
    rm -f "$AUTO_UPDATE_TIMER" "$AUTO_UPDATE_SERVICE"
    systemctl daemon-reload
  fi
  rm -f /etc/cron.d/realmm-update
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$AUTO_UPDATE_CRON_TAG"; then
    local cur
    cur="$(crontab -l 2>/dev/null | grep -Fv "$AUTO_UPDATE_CRON_TAG" || true)"
    if [[ -n "$cur" ]]; then
      printf '%s\n' "$cur" | crontab -
    else
      crontab -r >/dev/null 2>&1 || true
    fi
  fi
  ok "已关闭每日自动更新 realmm"
}

show_auto_update_status() {
  echo "自动更新计划：每日 $AUTO_UPDATE_TIME（默认关闭，按需开启）"
  if auto_update_enabled; then
    ok "状态：已开启"
  else
    warn "状态：未开启"
  fi
  if [[ "$INIT" == "systemd" ]]; then
    echo "调度方式：systemd timer（$AUTO_UPDATE_TIMER）"
    systemctl list-timers --all --no-pager realmm-update.timer 2>/dev/null | sed -n '1,5p' || true
  else
    echo "调度方式：cron"
    [[ -f /etc/cron.d/realmm-update ]] && cat /etc/cron.d/realmm-update
  fi
  if [[ -f "$AUTO_UPDATE_LOG" ]]; then
    echo
    echo "--- 最近自动更新日志（$AUTO_UPDATE_LOG）---"
    tail -n 10 "$AUTO_UPDATE_LOG"
  fi
}

update_script() {
  local auto_mode=0
  [[ "${1:-}" == "--auto" ]] && auto_mode=1
  (( auto_mode )) && load_auto_update_env

  local tmp remote_ver stamp backup="" ans fetch_url
  fetch_url="$(gh_url "$SCRIPT_URL")"
  if (( ! auto_mode )); then
    echo "当前脚本版本：$VERSION"
    echo "更新源：$fetch_url"
  fi
  tmp="$(mktemp /tmp/realmm-update.XXXXXX)" || {
    (( auto_mode )) && log_auto_update "失败：无法创建临时文件" || err "无法创建临时文件"
    return 1
  }
  (( ! auto_mode )) && echo "正在检查更新..."
  if ! download_file "$fetch_url" "$tmp"; then
    (( auto_mode )) && log_auto_update "失败：下载失败（$fetch_url）" || err "下载失败：请检查网络能否访问 GitHub（或设置 REALMM_GH_PROXY）；当前脚本未修改"
    rm -f "$tmp"; return 1
  fi
  if ! head -n 1 "$tmp" | grep -q '^#!.*bash' || ! grep -q '^VERSION="' "$tmp"; then
    (( auto_mode )) && log_auto_update "失败：下载内容不是有效的 realmm 脚本" || err "下载内容不像 realmm 脚本（可能是错误页面或链接失效）；当前脚本未修改"
    rm -f "$tmp"; return 1
  fi
  if ! bash -n "$tmp" >/dev/null 2>&1; then
    (( auto_mode )) && log_auto_update "失败：新脚本 bash -n 语法检查未通过" || err "新脚本语法检查未通过，已放弃更新；当前脚本未修改"
    rm -f "$tmp"; return 1
  fi
  local vrc=0 cb_ts
  verify_script_sha256 "$tmp" "$auto_mode" "${SCRIPT_URL}.sha256" 0 1 || vrc=$?
  if (( vrc == 1 )); then
    # 规避 raw.githubusercontent.com 刚发布时的 5 分钟 CDN 边缘缓存不同步窗口，绕过缓存重试一次
    cb_ts="$(date +%s)"
    if download_file "$(cache_bust_url "$fetch_url" "$cb_ts")" "$tmp" 1 \
      && head -n 1 "$tmp" | grep -q '^#!.*bash' \
      && grep -q '^VERSION="' "$tmp" \
      && bash -n "$tmp" >/dev/null 2>&1; then
      vrc=0
      verify_script_sha256 "$tmp" "$auto_mode" "$(cache_bust_url "${SCRIPT_URL}.sha256" "$cb_ts")" 1 0 || vrc=$?
    else
      vrc=0
      verify_script_sha256 "$tmp" "$auto_mode" "${SCRIPT_URL}.sha256" 1 0 || vrc=$?
    fi
  fi
  if (( vrc == 2 )); then
    log_auto_update "安全跳过：已配置 REALMM_GH_PROXY 且无法直连 GitHub 官方源核验 .sha256，不执行后台静默覆盖（可手动运行 realmm --update）"
    rm -f "$tmp"; return 0
  elif (( vrc != 0 )); then
    rm -f "$tmp"; return 1
  fi
  remote_ver="$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$tmp" | head -n 1)"
  (( ! auto_mode )) && echo "最新版本：${remote_ver:-未知}"
  if [[ -f "$MANAGER" ]] && cmp -s "$tmp" "$MANAGER"; then
    if (( auto_mode )); then
      log_auto_update "检查完成：已是最新版本（$VERSION），无需更新"
    else
      ok "已是最新版本，无需更新"
    fi
    rm -f "$tmp"; return 0
  fi
  if (( ! auto_mode )); then
    [[ "$remote_ver" == "$VERSION" ]] && warn "版本号相同，但文件内容有差异（可能是小修订）"
    read -r -p "更新到 ${remote_ver:-最新版}？[Y/n] " ans
    case "$ans" in n|N) echo "已取消"; rm -f "$tmp"; return 0 ;; esac
  fi

  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -f "$MANAGER" ]]; then
    backup="$BACKUP_DIR/realmm-script-$stamp"
    cp -p "$MANAGER" "$backup" || {
      (( auto_mode )) && log_auto_update "失败：备份当前脚本失败" || err "备份当前脚本失败，已放弃更新"
      rm -f "$tmp"; return 1
    }
    rotate_backups "realmm-script-*" 10
  fi
  if ! install -m 755 "$tmp" "$MANAGER.new" || ! mv -f "$MANAGER.new" "$MANAGER"; then
    (( auto_mode )) && log_auto_update "失败：写入 $MANAGER 失败" || err "写入 $MANAGER 失败；当前脚本未修改"
    rm -f "$tmp" "$MANAGER.new"; return 1
  fi
  rm -f "$tmp"
  if (( auto_mode )); then
    log_auto_update "自动更新成功：$VERSION -> ${remote_ver:-最新版}（备份：${backup:-无}）"
    return 0
  fi
  ok "脚本已更新为 ${remote_ver:-最新版}"
  [[ -n "$backup" ]] && echo "旧版本备份：$backup（如有问题：cp -p $backup $MANAGER）"
  echo "提示：Realm 服务与转发配置不受影响。"
  read -r -p "立即用新版重新启动？[Y/n] " ans
  case "$ans" in n|N) echo "下次输入 realmm 即为新版"; return 0 ;; esac
  exec "$MANAGER"
}

manage_script_update() {
  local choice state
  if auto_update_enabled; then state="${G}已开启（每日 $AUTO_UPDATE_TIME）${N}"; else state="${Y}已关闭${N}"; fi
  echo "当前版本：$VERSION"
  echo -e "每日自动更新：$state"
  echo
  echo "1) 立即检查并更新 realmm 脚本"
  echo "2) 开启 / 重置每日 $AUTO_UPDATE_TIME 自动更新"
  echo "3) 关闭每日自动更新"
  echo "4) 查看自动更新状态与日志"
  echo "0) 返回"
  read -r -p '请选择 [0-4]：' choice
  case "$choice" in
    1) update_script ;;
    2) enable_auto_update ;;
    3) disable_auto_update ;;
    4) show_auto_update_status ;;
    0) return ;;
    *) err "无效选项" ;;
  esac
}

# ---------- Dependencies / TOML parser ----------
toml_module_available() {
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - <<'PY' >/dev/null 2>&1
try:
    import tomllib
except ImportError:
    import tomli
PY
}

ensure_toml_parser() {
  if toml_module_available; then return 0; fi
  warn "需要 Python 3.11+ 的 tomllib，或安装 tomli，才能安全解析 TOML。"
  read -r -p "是否尝试安装 Python TOML 解析依赖？[Y/n] " ans
  case "$ans" in n|N) return 1 ;; esac
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq python3 python3-tomli >/dev/null 2>&1 || apt-get install -y -qq python3 >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache python3 py3-tomli >/dev/null 2>&1 || apk add --no-cache python3 >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q python3 python3-tomli >/dev/null 2>&1 || dnf install -y -q python3 >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q python3 python3-tomli >/dev/null 2>&1 || yum install -y -q python3 >/dev/null 2>&1 || true
  fi
  if ! toml_module_available && command -v python3 >/dev/null 2>&1 && python3 -m pip --version >/dev/null 2>&1; then
    local req_tmp
    req_tmp="$(mktemp 2>/dev/null)" || req_tmp=""
    if [[ -n "$req_tmp" ]]; then
      cat > "$req_tmp" <<'REQ'
tomli==2.0.2 --hash=sha256:2ebe24485c53d303f690b0ec092806a085f07af5a5aa1464f3931eec36caaa38 --hash=sha256:d46d457a85337051c36524bc5349dd91b1877838e2979ac5ced3e710ed8a60ed
REQ
      python3 -m pip install --quiet --require-hashes --only-binary :all: -r "$req_tmp" >/dev/null 2>&1 \
        || python3 -m pip install --quiet --break-system-packages --require-hashes --only-binary :all: -r "$req_tmp" >/dev/null 2>&1 || true
      rm -f "$req_tmp"
    fi
  fi
  if toml_module_available; then ok "TOML 解析依赖已就绪"; return 0; fi
  err "仍未找到 tomllib/tomli。请安装 Python 3.11+，或执行 pip3 install tomli 后重试。"
  return 1
}

ensure_tools() {
  local missing=()
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  command -v ss >/dev/null 2>&1 || missing+=(iproute2/ss)
  command -v timeout >/dev/null 2>&1 || missing+=(timeout)
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then missing+=(curl/wget); fi
  if ((${#missing[@]})); then
    warn "缺少依赖：${missing[*]}"
    read -r -p "是否尝试安装？[Y/n] " ans
    case "$ans" in n|N) return 1 ;; esac
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq && apt-get install -y python3 tar iproute2 coreutils ca-certificates curl wget
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache python3 tar iproute2 coreutils ca-certificates curl wget
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y python3 tar iproute coreutils ca-certificates curl wget
    elif command -v yum >/dev/null 2>&1; then
      yum install -y python3 tar iproute coreutils ca-certificates curl wget
    else
      err "无法识别包管理器，请手动安装缺少的依赖"
      return 1
    fi || return 1
  fi
  ensure_toml_parser
}

# ---------- TOML helper ----------
# All config operations preserve unrelated TOML sections and endpoint-specific options.
toml_tool() {
  python3 - "$@" <<'PY'
import base64
import ipaddress
import json
import os
import re
import sys
import tempfile

try:
    import tomllib
except ImportError:
    try:
        import tomli as tomllib
    except ImportError:
        print("缺少 tomllib/tomli", file=sys.stderr)
        sys.exit(20)

op = sys.argv[1]
path = sys.argv[2]

BLOCKED_META_IPS = {
    ipaddress.ip_address("169.254.169.254"),
    ipaddress.ip_address("169.254.170.2"),
    ipaddress.ip_address("100.100.100.200"),
    ipaddress.ip_address("fd00:ec2::254"),
}
BLOCKED_META_HOSTS = {"metadata.google.internal", "metadata.azure.com", "instance-data"}


def extract_host(addr):
    s = str(addr).strip()
    if s.startswith("["):
        m = re.match(r"^\[([^\]]+)\]:\d+$", s)
        return m.group(1) if m else ""
    if ":" in s:
        return s.rsplit(":", 1)[0]
    return s


def check_remote_target_safe(n, remote_val):
    host = extract_host(remote_val)
    if not host:
        return
    try:
        ip_obj = ipaddress.ip_address(host)
        if ip_obj in BLOCKED_META_IPS:
            raise ValueError(f"第 {n} 条 endpoint 目标地址禁止指向云平台实例元数据服务（{host}）")
    except ValueError as exc:
        if "元数据服务" in str(exc):
            raise
        if host.lower().rstrip(".") in BLOCKED_META_HOSTS:
            raise ValueError(f"第 {n} 条 endpoint 目标域名禁止指向云平台实例元数据服务（{host}）")


def read_config(p):
    with open(p, "rb") as f:
        data = tomllib.load(f)
    if not isinstance(data, dict):
        raise ValueError("TOML 根节点必须是表")
    eps = data.get("endpoints", [])
    if eps is None:
        eps = []
    if not isinstance(eps, list):
        raise ValueError("endpoints 必须是数组表 [[endpoints]]")
    for n, ep in enumerate(eps, 1):
        if not isinstance(ep, dict):
            raise ValueError(f"第 {n} 条 endpoint 不是有效表")
        if "listen" not in ep or "remote" not in ep:
            raise ValueError(f"第 {n} 条 endpoint 缺少 listen 或 remote")
        check_remote_target_safe(n, ep["remote"])
    return data, eps


def read_lines(p):
    with open(p, "r", encoding="utf-8", newline="") as f:
        return f.read().splitlines(keepends=True)


def write_lines(p, lines):
    directory = os.path.dirname(os.path.abspath(p)) or "."
    fd, tmp = tempfile.mkstemp(prefix=".realmm-", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.writelines(lines)
        os.chmod(tmp, 0o600)
        os.replace(tmp, p)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def strip_toml_comment(line):
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if in_double:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
        elif in_single:
            if ch == "'":
                in_single = False
        else:
            if ch == '"':
                in_double = True
            elif ch == "'":
                in_single = True
            elif ch == "#":
                return line[:idx]
    return line


def endpoint_headers(lines):
    return [i for i, line in enumerate(lines) if re.match(r"^\s*\[\[endpoints\]\]\s*$", strip_toml_comment(line))]


def is_root_header(line):
    s = strip_toml_comment(line).strip()
    if not (s.startswith("[") and s.endswith("]")):
        return False
    if re.match(r"^\[\[endpoints\]\]$", s):
        return True
    if re.match(r"^\[+endpoints\.[^]]+\]+$", s):
        return False
    inner = s.strip("[]").strip()
    if "." in inner:
        return False
    return bool(inner)


def is_section_stop(line):
    token = line.strip()
    if token in ("# realmm-disabled-begin", "# realmm-disabled-end"):
        return True
    if re.match(r"^\s*#\s*realmm-name-b64:", line):
        return True
    s = strip_toml_comment(line).strip()
    if re.match(r"^\[\[endpoints\]\]$", s) or is_root_header(line):
        return True
    return False


def endpoint_block(lines, index):
    starts = endpoint_headers(lines)
    if index < 1 or index > len(starts):
        raise ValueError("规则编号无效")
    start = starts[index - 1]
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if is_section_stop(lines[j]):
            end = j
            break
    return start, end


def find_marker_line(lines, start):
    j = start - 1
    found = None
    while j >= 0:
        raw = lines[j]
        token = raw.strip()
        if token in ("# realmm-disabled-begin", "# realmm-disabled-end"):
            break
        if re.match(r"^\s*#\s*realmm-name-b64:", raw):
            found = j
            break
        if not token or token.startswith("#"):
            j -= 1
            continue
        break
    return found


def marker_name_map(lines):
    result = {}
    pending = None
    number = 0
    in_disabled = False
    for line in lines:
        token = line.strip()
        if token == "# realmm-disabled-begin":
            in_disabled = True
            pending = None
            continue
        if token == "# realmm-disabled-end":
            in_disabled = False
            pending = None
            continue
        if in_disabled:
            continue
        m = re.match(r"^\s*#\s*realmm-name-b64:\s*([A-Za-z0-9_+/=-]+)\s*$", line.rstrip("\r\n"))
        if m:
            pending = m.group(1)
            continue
        stripped = strip_toml_comment(line).strip()
        if stripped == "[[endpoints]]":
            number += 1
            if pending is not None:
                try:
                    result[number] = base64.b64decode(pending).decode("utf-8")
                except Exception:
                    pass
            pending = None
        elif is_root_header(line) and stripped != "[[endpoints]]":
            pending = None
    return result


def disabled_ranges(lines):
    ranges = []
    start = None
    for i, line in enumerate(lines):
        token = line.strip()
        if token == "# realmm-disabled-begin":
            if start is not None:
                raise ValueError("发现嵌套的暂停规则标记")
            start = i
        elif token == "# realmm-disabled-end":
            if start is None:
                raise ValueError("发现没有开始标记的暂停规则")
            ranges.append((start, i + 1))
            start = None
    if start is not None:
        raise ValueError("暂停规则缺少结束标记")
    return ranges


def uncomment_disabled(lines):
    result = []
    for line in lines:
        if line.startswith("# "):
            result.append(line[2:])
        elif line.startswith("#"):
            result.append(line[1:])
        else:
            result.append(line)
    text = "".join(result)
    data = tomllib.loads(text)
    eps = data.get("endpoints", [])
    if not isinstance(eps, list) or len(eps) != 1:
        raise ValueError("暂停规则块必须且只能包含一条 [[endpoints]]")
    ep = eps[0]
    if "listen" not in ep or "remote" not in ep:
        raise ValueError("暂停规则缺少 listen 或 remote")
    return ep


def disabled_entries(lines):
    entries = []
    for start, end in disabled_ranges(lines):
        block = lines[start + 1:end - 1]
        ep = uncomment_disabled(block)
        name = None
        for line in block:
            m = re.match(r"^\s*#\s*#?\s*realmm-name-b64:\s*([A-Za-z0-9_+/=-]+)\s*$", line.rstrip("\r\n"))
            if m:
                try:
                    name = base64.b64decode(m.group(1)).decode("utf-8")
                    break
                except Exception:
                    pass
        if not name:
            name = ep.get("name") or f"暂停规则{len(entries)+1}"
        entries.append((start, end, name, ep))
    return entries


def encode_name(name):
    return base64.b64encode(name.encode("utf-8")).decode("ascii")


def toml_string(value):
    return json.dumps(str(value), ensure_ascii=False)


def set_endpoint_field(lines, index, key, value):
    start, end = endpoint_block(lines, index)
    field_end = end
    for j in range(start + 1, end):
        if re.match(r"^\s*\[+endpoints\.[^]]+\]+", lines[j].strip()):
            field_end = j
            break
    pattern = re.compile(r"^(\s*)" + re.escape(key) + r"\s*=")
    found = False
    for j in range(start + 1, field_end):
        m = pattern.match(lines[j])
        if m:
            newline = "\r\n" if lines[j].endswith("\r\n") else "\n"
            lines[j] = f"{m.group(1)}{key} = {toml_string(value)}{newline}"
            found = True
            break
    if not found:
        lines.insert(start + 1, f"{key} = {toml_string(value)}\n")
    return lines


def validate_lines_in_memory(lines):
    text = "".join(lines)
    fd, tmp = tempfile.mkstemp(prefix=".realmm-chk-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        read_config(tmp)
        disabled_entries(lines)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


if op == "validate":
    try:
        data, eps = read_config(path)
        paused = disabled_entries(read_lines(path))
    except tomllib.TOMLDecodeError as e:
        print(f"TOML 语法错误：{e}", file=sys.stderr)
        sys.exit(1)
    except (ValueError, OSError) as e:
        print(f"配置不符合要求：{e}", file=sys.stderr)
        sys.exit(1)
    extra = f"（另有 {len(paused)} 条已暂停规则）" if paused else ""
    print(f"TOML 语法正常；检测到 {len(eps)} 条有效 endpoint{extra}")
elif op == "count":
    _, eps = read_config(path)
    print(len(eps))
elif op == "list":
    data, eps = read_config(path)
    lines = read_lines(path)
    names = marker_name_map(lines)
    out = sys.stdout.buffer
    for i, ep in enumerate(eps, 1):
        name = names.get(i) or ep.get("name") or f"规则{i}"
        fields = [str(name), str(ep.get("listen", "")), str(ep.get("remote", "")), str(ep.get("type", ""))]
        for field in fields:
            out.write(field.encode("utf-8", "replace") + b"\0")
elif op == "paused-list":
    lines = read_lines(path)
    out = sys.stdout.buffer
    for _, _, name, ep in disabled_entries(lines):
        fields = [str(name), str(ep.get("listen", "")), str(ep.get("remote", "")), str(ep.get("type", ""))]
        for field in fields:
            out.write(field.encode("utf-8", "replace") + b"\0")
elif op == "paused-count":
    print(len(disabled_entries(read_lines(path))))
elif op == "pause":
    _, eps = read_config(path)
    index = int(sys.argv[3])
    lines = read_lines(path)
    start, end = endpoint_block(lines, index)
    m_idx = find_marker_line(lines, start)
    block_start = m_idx if m_idx is not None else start
    block = lines[block_start:end]
    wrapped = ["# realmm-disabled-begin\n"] + ["# " + line if line.strip() else "#\n" for line in block] + ["# realmm-disabled-end\n"]
    lines[block_start:end] = wrapped
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "resume":
    lines = read_lines(path)
    entries = disabled_entries(lines)
    index = int(sys.argv[3])
    if index < 1 or index > len(entries):
        raise ValueError("暂停规则编号无效")
    start, end, _, _ = entries[index - 1]
    block = lines[start + 1:end - 1]
    active = []
    for line in block:
        if line.startswith("# "):
            active.append(line[2:])
        elif line.startswith("#"):
            active.append(line[1:])
        else:
            active.append(line)
    lines[start:end] = active
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "add":
    _, eps = read_config(path)
    name, listen, remote = sys.argv[3:6]
    lines = read_lines(path)
    if lines and not lines[-1].endswith(("\n", "\r")):
        lines[-1] += "\n"
    if lines and lines[-1].strip():
        lines.append("\n")
    lines.extend([
        f"# realmm-name-b64: {encode_name(name)}\n",
        "[[endpoints]]\n",
        f"listen = {toml_string(listen)}\n",
        f"remote = {toml_string(remote)}\n",
        "\n",
    ])
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "set":
    _, eps = read_config(path)
    index, key, value = int(sys.argv[3]), sys.argv[4], sys.argv[5]
    if key not in ("listen", "remote"):
        raise ValueError("仅允许修改 listen 或 remote")
    lines = read_lines(path)
    lines = set_endpoint_field(lines, index, key, value)
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "rename":
    _, eps = read_config(path)
    index, name = int(sys.argv[3]), sys.argv[4]
    lines = read_lines(path)
    start, _ = endpoint_block(lines, index)
    marker = f"# realmm-name-b64: {encode_name(name)}\n"
    m_idx = find_marker_line(lines, start)
    if m_idx is not None:
        lines[m_idx] = marker
    else:
        lines.insert(start, marker)
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "delete":
    _, eps = read_config(path)
    index = int(sys.argv[3])
    lines = read_lines(path)
    start, end = endpoint_block(lines, index)
    m_idx = find_marker_line(lines, start)
    block_start = m_idx if m_idx is not None else start
    del lines[block_start:end]
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "udp":
    _, eps = read_config(path)
    value = "true" if sys.argv[3].lower() in ("1", "true", "yes", "on") else "false"
    lines = read_lines(path)
    network_start = None
    network_end = len(lines)
    for i, line in enumerate(lines):
        s = strip_toml_comment(line).strip()
        if s == "[network]":
            network_start = i
            for j in range(i + 1, len(lines)):
                if is_section_stop(lines[j]):
                    network_end = j
                    break
            break
    if network_start is None:
        if lines and lines[-1].strip():
            lines.append("\n")
        lines.extend(["[network]\n", f"use_udp = {value}\n"])
    else:
        found = False
        for j in range(network_start + 1, network_end):
            m = re.match(r"^(\s*)use_udp\s*=", lines[j])
            if m:
                newline = "\r\n" if lines[j].endswith("\r\n") else "\n"
                lines[j] = f"{m.group(1)}use_udp = {value}{newline}"
                found = True
                break
        if not found:
            lines.insert(network_start + 1, f"use_udp = {value}\n")
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "meta":
    data, _ = read_config(path)
    net = data.get("network") if isinstance(data.get("network"), dict) else {}
    log = data.get("log") if isinstance(data.get("log"), dict) else {}
    no_tcp = "true" if net.get("no_tcp") is True else "false"
    use_udp = "true" if net.get("use_udp") is True else "false"
    if "ipv6_only" in net:
        ipv6_only = "true" if bool(net.get("ipv6_only")) else "false"
    else:
        ipv6_only = "unset"
    log_level = str(log.get("level", "") or "")
    log_output = str(log.get("output", "") or "")
    for val in (no_tcp, use_udp, ipv6_only, log_level, log_output):
        print(val)
elif op == "log-level":
    _, _ = read_config(path)
    level = sys.argv[3].strip().lower()
    if level not in ("off", "error", "warn", "info", "debug"):
        raise ValueError("日志级别仅支持 off / error / warn / info / debug")
    lines = read_lines(path)
    log_start = None
    log_end = len(lines)
    for i, line in enumerate(lines):
        s = strip_toml_comment(line).strip()
        if s == "[log]":
            log_start = i
            for j in range(i + 1, len(lines)):
                if is_section_stop(lines[j]):
                    log_end = j
                    break
            break
    if log_start is None:
        if lines and not lines[-1].endswith(("\n", "\r")):
            lines[-1] += "\n"
        if lines and lines[-1].strip():
            lines.append("\n")
        lines.extend(["[log]\n", f"level = {toml_string(level)}\n"])
    else:
        found = False
        for j in range(log_start + 1, log_end):
            m = re.match(r"^(\s*)level\s*=", lines[j])
            if m:
                newline = "\r\n" if lines[j].endswith("\r\n") else "\n"
                lines[j] = f"{m.group(1)}level = {toml_string(level)}{newline}"
                found = True
                break
        if not found:
            lines.insert(log_start + 1, f"level = {toml_string(level)}\n")
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "append-legacy":
    _, eps = read_config(path)
    legacy_path = sys.argv[3]
    if eps:
        raise ValueError("当前配置已有 endpoint，不会从 endpoints.dat 重复导入")
    lines = read_lines(path)
    added = 0
    with open(legacy_path, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            raw = raw.strip()
            if not raw or "|" not in raw:
                continue
            listen, remote = raw.split("|", 1)
            listen, remote = listen.strip(), remote.strip()
            if not listen or not remote:
                continue
            if lines and not lines[-1].endswith(("\n", "\r")):
                lines[-1] += "\n"
            if lines and lines[-1].strip():
                lines.append("\n")
            name = f"规则{added + 1}"
            lines.extend([
                f"# realmm-name-b64: {encode_name(name)}\n",
                "[[endpoints]]\n",
                f"listen = {toml_string(listen)}\n",
                f"remote = {toml_string(remote)}\n",
                "\n",
            ])
            added += 1
    if added == 0:
        raise ValueError("endpoints.dat 中没有可识别的 listen|remote 记录")
    validate_lines_in_memory(lines)
    write_lines(path, lines)
    print(added)
else:
    raise ValueError(f"未知 TOML 操作：{op}")
PY
}

toml_validate() { toml_tool validate "$1"; }
toml_count() { toml_tool count "$1"; }

load_config_meta() {
  CFG_NO_TCP="false"
  CFG_USE_UDP="false"
  CFG_IPV6_ONLY="unset"
  CFG_LOG_LEVEL=""
  CFG_LOG_OUTPUT=""
  [[ -s "$CONF" ]] || return 0
  local -a meta=()
  mapfile -t meta < <(toml_tool meta "$CONF" 2>/dev/null)
  if ((${#meta[@]} >= 5)); then
    CFG_NO_TCP="${meta[0]}"
    CFG_USE_UDP="${meta[1]}"
    CFG_IPV6_ONLY="${meta[2]}"
    CFG_LOG_LEVEL="${meta[3]}"
    CFG_LOG_OUTPUT="${meta[4]}"
  fi
}

rotate_backups() {
  local pattern="$1" keep="$2"
  [[ -d "$BACKUP_DIR" ]] || return 0
  python3 - "$BACKUP_DIR" "$pattern" "$keep" <<'PY' >/dev/null 2>&1 || true
import glob, os, sys
bdir, pattern, keep = sys.argv[1], sys.argv[2], int(sys.argv[3])
files = sorted(glob.glob(os.path.join(bdir, pattern)), key=os.path.getmtime, reverse=True)
for old in files[keep:]:
    try:
        os.unlink(old)
    except OSError:
        pass
PY
}

load_endpoints() {
  EP_NAMES=(); EP_LISTENS=(); EP_REMOTES=(); EP_TYPES=(); EP_FIELDS=()
  [[ -s "$CONF" ]] || return 0
  mapfile -d '' -t EP_FIELDS < <(toml_tool list "$CONF" 2>/dev/null)
  local i=0
  while (( i + 3 < ${#EP_FIELDS[@]} )); do
    EP_NAMES+=("${EP_FIELDS[i]}")
    EP_LISTENS+=("${EP_FIELDS[i+1]}")
    EP_REMOTES+=("${EP_FIELDS[i+2]}")
    EP_TYPES+=("${EP_FIELDS[i+3]}")
    i=$((i+4))
  done
}

load_paused_endpoints() {
  PAUSED_NAMES=(); PAUSED_LISTENS=(); PAUSED_REMOTES=(); PAUSED_TYPES=(); PAUSED_FIELDS=()
  [[ -s "$CONF" ]] || return 0
  mapfile -d '' -t PAUSED_FIELDS < <(toml_tool paused-list "$CONF" 2>/dev/null)
  local i=0
  while (( i + 3 < ${#PAUSED_FIELDS[@]} )); do
    PAUSED_NAMES+=("${PAUSED_FIELDS[i]}")
    PAUSED_LISTENS+=("${PAUSED_FIELDS[i+1]}")
    PAUSED_REMOTES+=("${PAUSED_FIELDS[i+2]}")
    PAUSED_TYPES+=("${PAUSED_FIELDS[i+3]}")
    i=$((i+4))
  done
}

backup_config() {
  local ts dest
  [[ -s "$CONF" ]] || return 0
  mkdir -p "$BACKUP_DIR"
  ts="$(date +%Y%m%d-%H%M%S)"
  dest="$BACKUP_DIR/config-$ts.toml"
  [[ -e "$dest" ]] && dest="$BACKUP_DIR/config-$ts-$$.toml"
  cp -p "$CONF" "$dest" || return 1
  chmod 600 "$dest" 2>/dev/null || true
  # 仅保留最近 30 份配置备份，避免备份目录无限增长
  rotate_backups "config-*.toml" 30
  printf '%s' "$dest"
}

restore_config_file() {
  local source="$1"
  [[ -s "$source" ]] || return 1
  cp -p "$source" "$CONF"
  chmod 600 "$CONF" 2>/dev/null || true
}

ensure_config_file() {
  if [[ ! -s "$CONF" ]]; then
    cat > "$CONF" <<'TOML'
[network]
no_tcp = false
use_udp = false

TOML
    chmod 600 "$CONF"
  fi
}

# ---------- Service detection ----------
service_execstart() {
  if [[ "$INIT" == "systemd" ]]; then
    systemctl show realm -p ExecStart --value 2>/dev/null
  elif [[ -f /etc/init.d/realm ]]; then
    grep -E '^(command|command_args)=' /etc/init.d/realm 2>/dev/null || true
  fi
}

service_exists() {
  if [[ "$INIT" == "systemd" ]]; then
    [[ -f /etc/systemd/system/realm.service ]] || [[ "$(systemctl show realm -p LoadState --value 2>/dev/null)" == "loaded" ]]
  else
    [[ -f /etc/init.d/realm ]]
  fi
}

service_active() {
  if [[ "$INIT" == "systemd" ]]; then
    systemctl is-active --quiet realm 2>/dev/null
  else
    rc-service realm status >/dev/null 2>&1
  fi
}

is_legacy_service() {
  local exec
  [[ "$INIT" == "systemd" ]] || return 1
  exec="$(service_execstart)"
  [[ -n "$exec" && "$exec" != *"$BIN"* ]]
}

legacy_detected() {
  [[ -x "$LEGACY_BIN" && -s "$LEGACY_CONF" ]]
}

refuse_if_legacy() {
  if is_legacy_service; then
    err "检测到旧版 Realm 服务：$(service_execstart)"
    warn "请先执行菜单 [23] 旧版迁移；迁移前不会修改或重启旧服务。"
    return 0
  fi
  return 1
}

svc() {
  local action="$1"
  if [[ "$INIT" == "systemd" ]]; then
    case "$action" in
      enable) systemctl enable realm >/dev/null 2>&1 ;;
      disable) systemctl disable realm >/dev/null 2>&1 ;;
      *) systemctl "$action" realm ;;
    esac
  else
    case "$action" in
      enable) rc-update add realm default >/dev/null 2>&1 ;;
      disable) rc-update del realm default >/dev/null 2>&1 ;;
      *) rc-service realm "$action" ;;
    esac
  fi
}

write_service() {
  if [[ "$INIT" == "systemd" ]]; then
    local tmp
    tmp="$(mktemp /etc/systemd/system/realm.service.XXXXXX)" || return 1
    cat > "$tmp" <<SERVICE
[Unit]
Description=Realm TCP/UDP Relay (managed by Realmm)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
UMask=0077
WorkingDirectory=$RULE_DIR
ExecStart=$BIN -c $CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SERVICE
    chmod 644 "$tmp"
    mv -f "$tmp" /etc/systemd/system/realm.service || return 1
    systemctl daemon-reload
  else
    cat > /etc/init.d/realm <<SERVICE
#!/sbin/openrc-run
name="realm"
description="Realm TCP/UDP Relay (managed by Realmm)"
command="$BIN"
command_args="-c $CONF"
command_user="root:root"
supervisor="supervise-daemon"
respawn_delay=3
respawn_max=0
rc_ulimit="-n 65535"
output_log="/var/log/realm.log"
error_log="/var/log/realm.log"

depend() {
  need net
}
SERVICE
    chmod 755 /etc/init.d/realm
  fi
}

# ---------- Network / firewall helpers ----------
valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  local p=$((10#$1))
  (( p >= 1 && p <= 65535 ))
}

valid_hostport() {
  python3 - "$1" <<'PY' >/dev/null 2>&1
import ipaddress, re, sys
s=sys.argv[1]
if s.startswith('['):
    m=re.fullmatch(r'\[([0-9A-Fa-f:.]+)\]:(\d{1,5})', s)
    if not m: raise SystemExit(1)
    ipaddress.IPv6Address(m.group(1)); port=int(m.group(2))
else:
    if s.count(':') != 1: raise SystemExit(1)
    host, p=s.rsplit(':',1)
    if not host or not p.isdigit(): raise SystemExit(1)
    port=int(p)
    try: ipaddress.ip_address(host)
    except ValueError:
        if len(host)>253 or not re.fullmatch(r'[A-Za-z0-9.-]+', host): raise SystemExit(1)
        if host.startswith('.') or host.endswith('.') or '..' in host: raise SystemExit(1)
if not 1 <= port <= 65535: raise SystemExit(1)
PY
}

endpoint_port() { printf '%s' "${1##*:}"; }

ipv6_kernel_available() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]]; then
    return 1
  fi
  return 0
}

default_listen_prefix() {
  if ipv6_kernel_available; then printf '[::]'; else printf '0.0.0.0'; fi
}

sanitize_name() {
  printf '%s' "$1" | tr -d '\000-\037\177'
}

normalize_listen_input() {
  local raw="$1"
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    valid_port "$raw" || return 1
    printf '%s:%s' "$(default_listen_prefix)" "$((10#$raw))"
    return 0
  fi
  printf '%s' "$raw"
}

effective_ipv6_only() {
  local cfg_val="${1:-$CFG_IPV6_ONLY}"
  case "$cfg_val" in
    true) return 0 ;;
    false) return 1 ;;
    *)
      [[ -r /proc/sys/net/ipv6/bindv6only ]] && [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)" == "1" ]]
      ;;
  esac
}

port_in_config() {
  local wanted="$1" ignore="${2:-0}" i p
  load_endpoints
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    (( i + 1 == ignore )) && continue
    p="$(endpoint_port "${EP_LISTENS[i]}")"
    [[ "$p" == "$wanted" ]] && return 0
  done
  return 1
}

port_conflict_in_config() {
  local wanted_listen="$1" ignore="${2:-0}" ipv6_only_flag="${3:-}"
  local wanted_port wanted_host i p h
  wanted_port="$(endpoint_port "$wanted_listen")"
  wanted_host="$(listen_host "$wanted_listen")"
  if [[ -z "$ipv6_only_flag" ]]; then
    load_config_meta
    if effective_ipv6_only; then ipv6_only_flag="true"; else ipv6_only_flag="false"; fi
  fi
  load_endpoints
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    (( i + 1 == ignore )) && continue
    p="$(endpoint_port "${EP_LISTENS[i]}")"
    [[ "$p" == "$wanted_port" ]] || continue
    if [[ "$ipv6_only_flag" != "true" ]]; then
      return 0
    fi
    h="$(listen_host "${EP_LISTENS[i]}")"
    if [[ "$h" == "$wanted_host" ]]; then return 0; fi
    local h_v6=0 w_v6=0
    [[ "$h" == *:* || -z "$h" ]] && h_v6=1
    [[ "$wanted_host" == *:* || -z "$wanted_host" ]] && w_v6=1
    if (( h_v6 == w_v6 )); then
      if (( h_v6 == 1 )) && [[ "$h" == "::" || "$wanted_host" == "::" || -z "$h" || -z "$wanted_host" ]]; then
        return 0
      fi
      if (( h_v6 == 0 )) && [[ "$h" == "0.0.0.0" || "$wanted_host" == "0.0.0.0" ]]; then
        return 0
      fi
    fi
  done
  return 1
}

port_in_system() {
  local port="$1"
  command -v ss >/dev/null 2>&1 || return 1
  ss -H -lntu 2>/dev/null | awk -v p="$port" '{a=$5; sub(/^.*:/,"",a); if(a==p) found=1} END{exit !found}'
}

check_listen_port() {
  local port="$1" no_tcp="${2:-false}" use_udp="${3:-false}"
  command -v ss >/dev/null 2>&1 || return 1
  python3 - "$port" "$no_tcp" "$use_udp" <<'PY'
import re, subprocess, sys

port, no_tcp, use_udp = sys.argv[1], sys.argv[2] == "true", sys.argv[3] == "true"
need_tcp = not no_tcp
need_udp = use_udp
if not need_tcp and not need_udp:
    raise SystemExit(1)

res = subprocess.run(["ss", "-H", "-lntup"], capture_output=True, text=True)
if res.returncode != 0:
    res = subprocess.run(["ss", "-H", "-lntu"], capture_output=True, text=True)

tcp_realm = tcp_other = tcp_unk = False
udp_realm = udp_other = udp_unk = False

for line in res.stdout.splitlines():
    parts = line.split()
    if len(parts) < 5:
        continue
    proto = parts[0].lower()
    local = parts[4]
    m = re.search(r":(\d+)$", local)
    if not m or m.group(1) != port:
        continue
    if "users:(" in line:
        target = "realm" if ('"realm"' in line or "realm," in line) else "other"
    else:
        target = "unk"
    if proto.startswith("tcp"):
        if target == "realm": tcp_realm = True
        elif target == "other": tcp_other = True
        else: tcp_unk = True
    elif proto.startswith("udp"):
        if target == "realm": udp_realm = True
        elif target == "other": udp_other = True
        else: udp_unk = True

if (need_tcp and tcp_other and not tcp_realm) or (need_udp and udp_other and not udp_realm):
    raise SystemExit(2)
tcp_ok = (not need_tcp) or tcp_realm or tcp_unk
udp_ok = (not need_udp) or udp_realm or udp_unk
if tcp_ok and udp_ok:
    raise SystemExit(0)
raise SystemExit(1)
PY
}

random_port() {
  local p n=0
  while (( n < 500 )); do
    p=$((20000 + RANDOM % 40000))
    if ! port_in_config "$p" && ! port_in_system "$p"; then printf '%s' "$p"; return 0; fi
    n=$((n+1))
  done
  return 1
}

network_udp_enabled() {
  [[ -s "$CONF" ]] || return 1
  python3 - "$CONF" <<'PY' >/dev/null 2>&1
try:
 import tomllib
except ImportError:
 import tomli as tomllib
import sys
with open(sys.argv[1], 'rb') as f: d=tomllib.load(f)
sys.exit(0 if d.get('network', {}).get('use_udp', False) else 1)
PY
}

fw_add_one() {
  local ipt="$1" proto="$2" port="$3" tag="realmm:$3"
  "$ipt" -C INPUT -p "$proto" --dport "$port" -m comment --comment "$tag" -j ACCEPT 2>/dev/null ||
    "$ipt" -I INPUT 1 -p "$proto" --dport "$port" -m comment --comment "$tag" -j ACCEPT 2>/dev/null
}

fw_del_one() {
  local ipt="$1" proto="$2" port="$3" tag="realmm:$3"
  while "$ipt" -D INPUT -p "$proto" --dport "$port" -m comment --comment "$tag" -j ACCEPT 2>/dev/null; do :; done
}

fw_list_managed_ports() {
  local ipt
  {
    for ipt in iptables ip6tables; do
      command -v "$ipt" >/dev/null 2>&1 || continue
      "$ipt" -S INPUT 2>/dev/null || true
    done
  } | grep -Eo 'realmm:[0-9]+' | cut -d: -f2 | sort -nu
}

fw_port_hits() {
  local port="$1"
  python3 - "$port" <<'PY'
import re, shutil, subprocess, sys

port = sys.argv[1]
tag = f"realmm:{port}"
summary = []
for family, bin_name in (("v4", "iptables"), ("v6", "ip6tables")):
    if not shutil.which(bin_name):
        continue
    res = subprocess.run([bin_name, "-vnL", "INPUT"], capture_output=True, text=True)
    if res.returncode != 0:
        continue
    tcp_pkts = udp_pkts = None
    for line in res.stdout.splitlines():
        if tag not in line:
            continue
        parts = line.split()
        if len(parts) < 4:
            continue
        pkts = parts[0]
        proto = parts[3].lower()
        if proto in ("6", "tcp"):
            tcp_pkts = pkts
        elif proto in ("17", "udp"):
            udp_pkts = pkts
    items = []
    if tcp_pkts is not None:
        items.append(f"TCP:{tcp_pkts}包")
    if udp_pkts is not None:
        items.append(f"UDP:{udp_pkts}包")
    if items:
        summary.append(f"{family}({' '.join(items)})")
if summary:
    print("  ".join(summary))
PY
}

fw_persist() {
  local s
  if command -v netfilter-persistent >/dev/null 2>&1; then netfilter-persistent save >/dev/null 2>&1 || true; fi
  if [[ "$INIT" == openrc ]]; then
    for s in iptables ip6tables; do
      if [[ -f "/etc/init.d/$s" ]]; then
        rc-service "$s" save >/dev/null 2>&1 || true
        rc-update add "$s" default >/dev/null 2>&1 || true
      fi
    done
  fi
}

fw_confirm_external() {
  local mgr="$1" ans
  if [[ -n "$FW_MGR_CONFIRMED" ]]; then
    [[ "$FW_MGR_CONFIRMED" == "yes" ]]
    return
  fi
  if [[ -t 0 ]]; then
    read -r -p "检测到 $mgr 已启用，是否由脚本自动同步放行/清理对应端口？[y/N] " ans
    if [[ "$ans" == y || "$ans" == Y ]]; then
      FW_MGR_CONFIRMED="yes"
      return 0
    fi
  fi
  FW_MGR_CONFIRMED="no"
  return 1
}

fw_open_port() {
  local port="$1" mode="${2:-}" ipt
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    if fw_confirm_external "UFW"; then
      ufw allow "$port/tcp" >/dev/null 2>&1 || warn "UFW 放行 TCP $port 失败"
      if network_udp_enabled; then
        ufw allow "$port/udp" >/dev/null 2>&1 || warn "UFW 放行 UDP $port 失败"
      fi
    else
      warn "检测到 UFW 已启用，请手动放行 TCP $port；UDP 是否放行取决于配置。"
    fi
    return 0
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if fw_confirm_external "firewalld"; then
      firewall-cmd --permanent --add-port="$port/tcp" >/dev/null 2>&1 || warn "firewalld 放行 TCP $port 失败"
      if network_udp_enabled; then
        firewall-cmd --permanent --add-port="$port/udp" >/dev/null 2>&1 || warn "firewalld 放行 UDP $port 失败"
      fi
      [[ "$mode" != "--no-persist" ]] && firewall-cmd --reload >/dev/null 2>&1 || true
    else
      warn "检测到 firewalld 已启用，请在 firewalld 中手动放行端口 $port。"
    fi
    return 0
  fi
  local has_ipt=0
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    has_ipt=1
    fw_add_one "$ipt" tcp "$port" || warn "$ipt 添加 TCP $port 规则失败"
    if network_udp_enabled; then
      fw_add_one "$ipt" udp "$port" || warn "$ipt 添加 UDP $port 规则失败"
    else
      fw_del_one "$ipt" udp "$port"
    fi
  done
  if (( ! has_ipt )) && [[ -z "$FW_WARNED" ]]; then
    warn "未检测到 iptables/ufw/firewalld，若启用了 nftables 请手动放行监听端口"
    FW_WARNED=1
  fi
  [[ "$mode" == "--no-persist" ]] || fw_persist
}

fw_close_port() {
  local port="$1" mode="${2:-}" ipt proto
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    if [[ "$FW_MGR_CONFIRMED" == "yes" ]]; then
      ufw delete allow "$port/tcp" >/dev/null 2>&1 || true
      ufw delete allow "$port/udp" >/dev/null 2>&1 || true
    fi
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if [[ "$FW_MGR_CONFIRMED" == "yes" ]]; then
      firewall-cmd --permanent --remove-port="$port/tcp" >/dev/null 2>&1 || true
      firewall-cmd --permanent --remove-port="$port/udp" >/dev/null 2>&1 || true
      [[ "$mode" != "--no-persist" ]] && firewall-cmd --reload >/dev/null 2>&1 || true
    fi
  fi
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    for proto in tcp udp; do fw_del_one "$ipt" "$proto" "$port"; done
  done
  [[ "$mode" == "--no-persist" ]] || fw_persist
}

fw_sync_config() {
  local i port mp keep
  local -a active_ports=() managed_ports=()
  load_endpoints
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    port="$(endpoint_port "${EP_LISTENS[i]}")"
    if [[ "$port" =~ ^[0-9]+$ ]]; then
      active_ports+=("$port")
      fw_open_port "$port" --no-persist
    fi
  done
  mapfile -t managed_ports < <(fw_list_managed_ports)
  for mp in "${managed_ports[@]}"; do
    [[ -n "$mp" ]] || continue
    keep=0
    for port in "${active_ports[@]}"; do
      if [[ "$mp" == "$port" ]]; then keep=1; break; fi
    done
    if (( ! keep )); then
      fw_close_port "$mp" --no-persist
    fi
  done
  if [[ "$FW_MGR_CONFIRMED" == "yes" ]] && command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  fw_persist
}

show_recent_logs() {
  local n="${1:-25}" has_output=0 sz mb
  load_config_meta
  if [[ "$INIT" == systemd ]]; then
    echo "--- systemd 日志（最近 $n 行）---"
    journalctl -u realm -n "$n" --no-pager 2>/dev/null || true
    has_output=1
  fi
  if [[ -n "$CFG_LOG_OUTPUT" && "$CFG_LOG_OUTPUT" != "stdout" && "$CFG_LOG_OUTPUT" != "stderr" ]]; then
    if [[ -f "$CFG_LOG_OUTPUT" ]]; then
      sz="$(wc -c < "$CFG_LOG_OUTPUT" 2>/dev/null || echo 0)"
      echo "--- 文件日志：$CFG_LOG_OUTPUT（最近 $n 行，当前 $((sz / 1024)) KB）---"
      tail -n "$n" "$CFG_LOG_OUTPUT"
      if (( sz > 52428800 )); then
        mb=$((sz / 1048576))
        warn "日志文件已达 ${mb} MB，建议进入菜单 [11] 清理或调低日志级别"
      fi
      has_output=1
    else
      echo "--- 文件日志：$CFG_LOG_OUTPUT（尚未生成文件）---"
    fi
  elif [[ "$INIT" != systemd && -f /var/log/realm.log ]]; then
    echo "--- 文件日志：/var/log/realm.log（最近 $n 行）---"
    tail -n "$n" /var/log/realm.log
    has_output=1
  fi
  if [[ -f "$LEGACY_DIR/realm.log" ]]; then
    echo "--- 旧版日志末尾 ---"
    tail -n 10 "$LEGACY_DIR/realm.log"
  fi
  (( has_output )) || echo "暂无日志输出"
}

check_ipv6_health() {
  local bindv6 iface accept_ra has_v6_ep=0 i
  load_config_meta
  load_endpoints
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    if [[ "${EP_LISTENS[i]}" == \[*\]* ]]; then has_v6_ep=1; break; fi
  done
  if (( has_v6_ep )) && [[ -r /proc/sys/net/ipv6/bindv6only ]]; then
    bindv6="$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
    if [[ "$bindv6" == "1" && "$CFG_IPV6_ONLY" != "false" ]]; then
      warn "检测到系统 net.ipv6.bindv6only=1 且未在 [network] 设置 ipv6_only = false，[::] 监听不会接收 IPv4 流量"
    fi
  fi
  if command -v ip >/dev/null 2>&1; then
    iface="$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    if [[ -n "$iface" && -r "/proc/sys/net/ipv6/conf/$iface/accept_ra" ]]; then
      accept_ra="$(cat "/proc/sys/net/ipv6/conf/$iface/accept_ra" 2>/dev/null || echo 1)"
      if [[ "$accept_ra" == "1" ]] && { command -v docker >/dev/null 2>&1 || ip link show docker0 >/dev/null 2>&1; }; then
        warn "检测到 Docker 与网卡 $iface 的 accept_ra=1 并存，若开启 IPv6 转发可能导致 SLAAC 默认路由过期丢失（建议设为 accept_ra=2）"
      fi
    fi
  fi
}

# ---------- Config application / rollback ----------
apply_config() {
  local backup="${1:-}" was_active=0
  [[ -s "$CONF" ]] || { err "配置文件不存在：$CONF"; return 1; }
  if ! toml_validate "$CONF"; then
    err "TOML 校验失败"
    if [[ -n "$backup" && -s "$backup" ]]; then
      restore_config_file "$backup"
      warn "已恢复修改前配置：$backup"
    fi
    return 1
  fi

  if is_legacy_service; then
    err "当前仍由旧版服务运行，拒绝直接应用新版配置。请先执行 [23] 迁移。"
    return 1
  fi

  if [[ ! -x "$BIN" ]]; then
    ok "配置已保存；Realm 尚未安装，暂未应用到服务"
    return 0
  fi

  if [[ "$(toml_count "$CONF")" == "0" ]]; then
    if service_exists; then
      svc stop >/dev/null 2>&1 || true
      svc disable >/dev/null 2>&1 || true
    fi
    fw_sync_config
    warn "配置中没有启用的 [[endpoints]]；配置已保存，Realm 服务已停止并取消开机启动"
    return 0
  fi

  service_exists || write_service || return 1
  svc enable >/dev/null 2>&1 || true
  service_active && was_active=1
  if [[ "$INIT" == "systemd" ]]; then systemctl daemon-reload; fi

  if (( was_active )); then
    svc restart >/dev/null 2>&1
  else
    svc start >/dev/null 2>&1
  fi
  sleep 2
  if service_active; then
    load_config_meta
    if [[ -n "$CFG_LOG_OUTPUT" && "$CFG_LOG_OUTPUT" != "stdout" && "$CFG_LOG_OUTPUT" != "stderr" && -f "$CFG_LOG_OUTPUT" ]]; then
      chmod 600 "$CFG_LOG_OUTPUT" 2>/dev/null || true
    fi
    ok "配置已应用，Realm 服务运行正常"
    fw_sync_config
    return 0
  fi

  err "Realm 应用配置后未能正常启动"
  show_recent_logs 10
  if [[ -n "$backup" && -s "$backup" ]]; then
    cp -p "$backup" "$CONF"
    chmod 600 "$CONF" 2>/dev/null || true
    warn "已回滚到修改前配置，正在尝试恢复服务"
    if (( was_active )); then svc restart >/dev/null 2>&1 || true; else svc start >/dev/null 2>&1 || true; fi
    sleep 1
    service_active && ok "旧配置已恢复，服务重新运行" || err "旧配置已恢复，但服务仍未运行，请检查日志"
  else
    warn "没有可用的修改前备份，请手动检查配置和日志"
  fi
  return 1
}

# ---------- Endpoint display / management ----------
show_rules() {
  local i
  load_endpoints
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[endpoints]] 转发规则"
    return 1
  fi
  echo
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    printf '  [%d] %s\n' "$((i+1))" "${EP_NAMES[i]}"
    printf '      监听：%s\n' "${EP_LISTENS[i]}"
    printf '      目标：%s\n' "${EP_REMOTES[i]}"
    if [[ -n "${EP_TYPES[i]}" ]]; then
      printf '      type：%s（配置中已有字段，保持原样）\n' "${EP_TYPES[i]}"
    fi
  done
  return 0
}

# ---------- Rule list with local IPv4 / IPv6 entry addresses ----------
fetch_public_ip() {
  local family="$1" url out
  for url in https://ip.sb https://api64.ipify.org https://ifconfig.me https://icanhazip.com; do
    out=""
    if command -v curl >/dev/null 2>&1; then
      out="$(curl -"$family" -fsS --max-time 5 "$url" 2>/dev/null || true)"
    elif command -v wget >/dev/null 2>&1; then
      out="$(wget -"$family" -qO- -T 5 "$url" 2>/dev/null || true)"
    fi
    out="$(printf '%s' "$out" | tr -d '[:space:]')"
    if [[ "$family" == 4 && "$out" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then printf '%s' "$out"; return 0; fi
    if [[ "$family" == 6 && "$out" == *:* && "$out" =~ ^[0-9A-Fa-f:]+$ ]]; then printf '%s' "$out"; return 0; fi
  done
  return 1
}

local_public_ip() {
  command -v ip >/dev/null 2>&1 || return 1
  python3 - "$1" <<'PY' 2>/dev/null
import ipaddress, re, subprocess, sys
fam = sys.argv[1]
probe = "1.1.1.1" if fam == "4" else "2001:4860:4860::8888"
cands = []
r1 = subprocess.run(["ip", f"-{fam}", "-o", "route", "get", probe], capture_output=True, text=True)
m = re.search(r"\bsrc\s+([0-9A-Fa-f:.]+)", r1.stdout)
if m:
    cands.append(m.group(1))
r2 = subprocess.run(["ip", f"-{fam}", "-o", "addr", "show", "scope", "global"], capture_output=True, text=True)
for tok in re.findall(r"\binet6?\s+([0-9A-Fa-f:.]+)/\d+", r2.stdout):
    cands.append(tok)
for c in cands:
    try:
        if ipaddress.ip_address(c).is_global:
            print(c)
            raise SystemExit(0)
    except ValueError:
        pass
raise SystemExit(1)
PY
}

local_global_ip() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -"$1" -o addr show scope global 2>/dev/null | awk '{print $4}' | head -n 1 | cut -d/ -f1
}

detect_local_ips() {
  [[ -n "$IPS_DONE" ]] && return 0
  echo "正在检测本机 IPv4 / IPv6 ..."
  IPS_FALLBACK=0
  V4="$(local_public_ip 4 || true)"
  V6="$(local_public_ip 6 || true)"
  if [[ -z "$V4" && "$REALMM_NO_EXT_IP" != "1" ]]; then
    V4="$(fetch_public_ip 4 || true)"
  fi
  if [[ -z "$V6" && "$REALMM_NO_EXT_IP" != "1" ]] && ipv6_kernel_available && ip -6 route show default 2>/dev/null | grep -q .; then
    V6="$(fetch_public_ip 6 || true)"
  fi
  if [[ -z "$V4" ]]; then V4="$(local_global_ip 4 || true)"; [[ -n "$V4" ]] && IPS_FALLBACK=1; fi
  if [[ -z "$V6" ]]; then V6="$(local_global_ip 6 || true)"; [[ -n "$V6" ]] && IPS_FALLBACK=1; fi
  IPS_DONE=1
  return 0
}

listen_host() {
  local s="$1"
  if [[ "$s" == \[*\]:* ]]; then
    s="${s#\[}"
    printf '%s' "${s%%\]*}"
  else
    printf '%s' "${s%:*}"
  fi
}

print_entries() {
  local host="$1" port="$2"
  case "$host" in
    ""|"::")
      if [[ -n "$V6" ]]; then printf '      v6 入口：[%s]:%s\n' "$V6" "$port"; fi
      if effective_ipv6_only; then
        printf '      v4 入口：已禁用（当前配置或系统 bindv6only 仅监听 IPv6）\n'
      elif [[ -n "$V4" ]]; then
        printf '      v4 入口：%s:%s\n' "$V4" "$port"
      fi
      if [[ -z "$V6" && -z "$V4" ]]; then printf '      未能检测到本机地址，请手动使用「服务器IP:%s」\n' "$port"; fi
      ;;
    0.0.0.0)
      if [[ -n "$V4" ]]; then printf '      v4 入口：%s:%s\n' "$V4" "$port"
      else printf '      未能检测到本机 IPv4，请手动使用「服务器IP:%s」\n' "$port"; fi
      ;;
    127.0.0.1|::1|localhost)
      printf '      仅本机回环可访问：%s:%s\n' "$host" "$port"
      ;;
    *:*) printf '      v6 入口：[%s]:%s\n' "$host" "$port" ;;
    *)   printf '      v4 入口：%s:%s\n' "$host" "$port" ;;
  esac
  return 0
}

list_rules() {
  local i port status rc=0
  load_config_meta
  load_endpoints
  load_paused_endpoints
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[endpoints]] 转发规则"
  else
    detect_local_ips
    echo
    echo "本机地址：IPv4 ${V4:-无}    IPv6 ${V6:-无}"
    if [[ "$IPS_FALLBACK" == 1 ]]; then warn "公网地址检测失败，已改用网卡地址；NAT 机器请以云厂商面板的公网 IP 为准"; fi
    check_ipv6_health
    echo
    for ((i=0; i<${#EP_NAMES[@]}; i++)); do
      port="$(endpoint_port "${EP_LISTENS[i]}")"
      rc=0
      check_listen_port "$port" "$CFG_NO_TCP" "$CFG_USE_UDP" || rc=$?
      case "$rc" in
        0) status="${G}监听中${N}" ;;
        2) status="${Y}被其他进程占用${N}" ;;
        *) status="${R}未监听${N}" ;;
      esac
      printf '  [%d] %s   :%s -> %s   (%s)\n' "$((i+1))" "${EP_NAMES[i]}" "$port" "${EP_REMOTES[i]}" "$status"
      print_entries "$(listen_host "${EP_LISTENS[i]}")" "$port"
    done
    echo
    echo "提示：客户端填写上面的入口地址；云厂商安全组需放行对应端口。"
  fi
  if ((${#PAUSED_NAMES[@]} > 0)); then
    echo
    echo "已暂停的规则（菜单 5 可恢复）："
    for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
      printf '  [%d] %s   %s -> %s\n' "$((i+1))" "${PAUSED_NAMES[i]}" "${PAUSED_LISTENS[i]}" "${PAUSED_REMOTES[i]}"
    done
  fi
  return 0
}

pick_endpoint() {
  local prompt="$1" total
  load_endpoints
  total="${#EP_NAMES[@]}"
  (( total > 0 )) || { warn "没有可管理的转发规则"; return 1; }
  show_rules
  echo
  read -r -p "$prompt（回车取消）：" IDX
  [[ "$IDX" =~ ^[0-9]+$ ]] || return 1
  (( IDX >= 1 && IDX <= total )) || { err "编号无效"; return 1; }
}

name_used() {
  local wanted="$1" ignore_active="${2:-0}" i
  load_endpoints
  load_paused_endpoints
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    (( i + 1 == ignore_active )) && continue
    [[ "${EP_NAMES[i]}" == "$wanted" ]] && return 0
  done
  for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
    [[ "${PAUSED_NAMES[i]}" == "$wanted" ]] && return 0
  done
  return 1
}

next_rule_name() {
  local n i found
  load_endpoints
  load_paused_endpoints
  n=$((${#EP_NAMES[@]} + ${#PAUSED_NAMES[@]} + 1))
  while :; do
    found=0
    for ((i=0; i<${#EP_NAMES[@]}; i++)); do
      [[ "${EP_NAMES[i]}" == "规则$n" ]] && found=1
    done
    for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
      [[ "${PAUSED_NAMES[i]}" == "规则$n" ]] && found=1
    done
    (( found == 0 )) && { printf '规则%s' "$n"; return; }
    n=$((n+1))
  done
}

add_rule() {
  local name default listen remote port
  refuse_if_legacy && return
  ensure_toml_parser || return
  ensure_config_file
  toml_validate "$CONF" || return

  default="$(next_rule_name)"
  while :; do
    read -r -p "规则名称（回车=$default）：" name
    name="${name:-$default}"
    name="$(sanitize_name "$name")"
    [[ -n "$name" && ${#name} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; continue; }
    name_used "$name" && { err "名称已存在，请换一个"; continue; }
    break
  done

  read -r -p '监听地址或端口（回车=随机端口；例如 10081、0.0.0.0:10081、[::]:10081）：' listen
  if [[ -z "$listen" ]]; then
    port="$(random_port)" || { err "无法分配随机端口，请手动输入"; return; }
    listen="$(default_listen_prefix):$port"
    echo "已分配随机端口：$port（监听 $listen）"
  else
    listen="$(normalize_listen_input "$listen")" || { err "端口范围应为 1-65535"; return; }
  fi
  valid_hostport "$listen" || { err "监听地址格式不正确"; return; }
  port="$(endpoint_port "$listen")"
  if port_conflict_in_config "$listen" || port_in_system "$port"; then
    err "端口 $port 已被现有规则或系统进程占用"
    return
  fi

  read -r -p '目标地址（例如 203.0.113.10:10081 或 [2001:db8::1]:443）：' remote
  valid_hostport "$remote" || { err "目标地址格式不正确"; return; }

  local backup
  backup="$(backup_config)" || { err "配置备份失败，已取消添加"; return; }
  toml_tool add "$CONF" "$name" "$listen" "$remote" || {
    err "添加规则失败"
    [[ -n "$backup" ]] && restore_config_file "$backup"
    return
  }
  if apply_config "$backup"; then
    ok "已添加规则：$name"
    echo "提醒：还需在云厂商安全组/NAT 端口映射中放行监听端口 $port。"
  fi
}

edit_rule() {
  local field value old_port new_port backup
  refuse_if_legacy && return
  pick_endpoint "要修改的规则编号" || return
  local idx="$IDX"
  local old_listen="${EP_LISTENS[idx-1]}"
  echo
  echo "1) 修改规则名称"
  echo "2) 修改监听地址"
  echo "3) 修改目标地址"
  echo "0) 返回"
  read -r -p '请选择 [0-3]：' field
  case "$field" in
    1)
      read -r -p '新名称：' value
      value="$(sanitize_name "$value")"
      [[ -n "$value" && ${#value} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; return; }
      [[ "$value" == "${EP_NAMES[idx-1]}" ]] && { echo "名称未变化"; return; }
      name_used "$value" "$idx" && { err "名称已存在"; return; }
      backup="$(backup_config)" || return
      toml_tool rename "$CONF" "$idx" "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "改名失败"; return; }
      ok "已改名（仅修改名称注释，未重启服务）"
      return
      ;;
    2)
      read -r -p '新的监听地址或端口（例如 10081、0.0.0.0:10081、[::]:10081）：' value
      value="$(normalize_listen_input "$value")" || { err "端口范围应为 1-65535"; return; }
      valid_hostport "$value" || { err "监听地址格式不正确"; return; }
      new_port="$(endpoint_port "$value")"
      old_port="$(endpoint_port "$old_listen")"
      if port_conflict_in_config "$value" "$idx" || { [[ "$new_port" != "$old_port" ]] && port_in_system "$new_port"; }; then
        err "新端口 $new_port 已被占用"
        return
      fi
      backup="$(backup_config)" || return
      toml_tool set "$CONF" "$idx" listen "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改监听地址失败"; return; }
      ;;
    3)
      read -r -p '新的目标地址：' value
      valid_hostport "$value" || { err "目标地址格式不正确"; return; }
      backup="$(backup_config)" || return
      toml_tool set "$CONF" "$idx" remote "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改目标地址失败"; return; }
      ;;
    0) return ;;
    *) err "无效选项"; return ;;
  esac
  if apply_config "$backup"; then
    if [[ "$field" == "2" && "$new_port" != "$old_port" ]] && ! port_in_config "$old_port"; then
      fw_close_port "$old_port"
    fi
    ok "规则修改完成"
  fi
}

rename_rule() {
  refuse_if_legacy && return
  pick_endpoint "要改名的规则编号" || return
  local idx="$IDX" name backup
  read -r -p '新名称：' name
  name="$(sanitize_name "$name")"
  [[ -n "$name" && ${#name} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; return; }
  [[ "$name" == "${EP_NAMES[idx-1]}" ]] && { echo "名称未变化"; return; }
  name_used "$name" "$idx" && { err "名称已存在"; return; }
  backup="$(backup_config)" || return
  toml_tool rename "$CONF" "$idx" "$name" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "改名失败"; return; }
  ok "已改名。规则名称保存在 TOML 注释中，不会写入 Realm 未定义的配置字段。"
}

delete_rule() {
  refuse_if_legacy && return
  pick_endpoint "要删除的规则编号" || return
  local idx="$IDX" old_listen old_port backup answer
  old_listen="${EP_LISTENS[idx-1]}"
  old_port="$(endpoint_port "$old_listen")"
  read -r -p "确认删除「${EP_NAMES[idx-1]}」？[y/N] " answer
  [[ "$answer" == y || "$answer" == Y ]] || { echo "已取消"; return; }
  backup="$(backup_config)" || return
  toml_tool delete "$CONF" "$idx" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "删除失败"; return; }
  if apply_config "$backup"; then
    if ! port_in_config "$old_port"; then fw_close_port "$old_port"; fi
    ok "规则已删除"
  fi
}

show_paused_rules() {
  local i
  load_paused_endpoints
  if ((${#PAUSED_NAMES[@]} == 0)); then warn "没有已暂停的规则"; return 1; fi
  echo
  echo "已暂停规则："
  for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
    printf '  [%d] %s\n' "$((i+1))" "${PAUSED_NAMES[i]}"
    printf '      监听：%s\n' "${PAUSED_LISTENS[i]}"
    printf '      目标：%s\n' "${PAUSED_REMOTES[i]}"
  done
}

pause_rule() {
  refuse_if_legacy && return
  pick_endpoint "要暂停的规则编号" || return
  local idx="$IDX" rule_name="${EP_NAMES[IDX-1]}" old_port backup
  old_port="$(endpoint_port "${EP_LISTENS[IDX-1]}")"
  backup="$(backup_config)" || { err "配置备份失败"; return; }
  if toml_tool pause "$CONF" "$idx"; then
    if apply_config "$backup"; then
      if ! port_in_config "$old_port"; then fw_close_port "$old_port"; fi
      ok "规则已暂停：$rule_name"
    fi
  else
    restore_config_file "$backup"
    err "暂停规则失败，已恢复原配置"
  fi
}

resume_rule() {
  refuse_if_legacy && return
  show_paused_rules || return
  local idx rule_name paused_listen paused_port backup
  read -r -p '要恢复的规则编号（回车取消）：' idx
  [[ "$idx" =~ ^[0-9]+$ ]] || return
  (( idx >= 1 && idx <= ${#PAUSED_NAMES[@]} )) || { err "编号无效"; return; }
  rule_name="${PAUSED_NAMES[idx-1]}"
  paused_listen="${PAUSED_LISTENS[idx-1]}"
  paused_port="$(endpoint_port "$paused_listen")"
  if port_conflict_in_config "$paused_listen" || port_in_system "$paused_port"; then
    err "无法恢复：端口 $paused_port 已被当前规则或系统其他进程占用"
    return
  fi
  backup="$(backup_config)" || { err "配置备份失败"; return; }
  if toml_tool resume "$CONF" "$idx"; then
    if apply_config "$backup"; then ok "规则已恢复：$rule_name"; fi
  else
    restore_config_file "$backup"
    err "恢复规则失败，已恢复原配置"
  fi
}

manage_rule_state() {
  echo "1) 暂停一条正在使用的规则"
  echo "2) 恢复一条已暂停的规则"
  echo "3) 查看已暂停规则"
  echo "0) 返回"
  read -r -p '请选择 [0-3]：' state_choice
  case "$state_choice" in
    1) pause_rule ;;
    2) resume_rule ;;
    3) show_paused_rules ;;
    0) return ;;
    *) err "无效选项" ;;
  esac
}

# ---------- Full AI config management ----------
view_config() {
  local file="$CONF"
  if [[ ! -s "$file" && -s "$LEGACY_CONF" ]]; then file="$LEGACY_CONF"; fi
  if [[ -s "$file" ]]; then
    echo "配置文件：$file"
    echo "------------------------------------------------"
    cat "$file"
  else
    warn "尚无 config.toml。"
  fi
}

edit_config() {
  refuse_if_legacy && return
  ensure_toml_parser || return
  ensure_config_file
  local backup
  backup="$(backup_config)" || { err "无法备份当前配置"; return; }
  if command -v nano >/dev/null 2>&1; then
    nano "$CONF"
  elif command -v vi >/dev/null 2>&1; then
    vi "$CONF"
  else
    err "未安装 nano 或 vi；请先安装编辑器"
    return
  fi
  if [[ -n "$backup" ]] && cmp -s "$backup" "$CONF"; then
    echo "配置未改动，无需重启服务"
    return
  fi
  apply_config "$backup"
}

import_config() {
  refuse_if_legacy && return
  ensure_toml_parser || return
  local source tmp backup
  read -r -p '请输入 AI 生成的 TOML 文件路径：' source
  [[ -s "$source" ]] || { err "文件不存在或为空"; return; }
  tmp="$(mktemp "$RULE_DIR/import.XXXXXX")" || return
  cp "$source" "$tmp" || { rm -f "$tmp"; return; }
  if ! toml_validate "$tmp"; then
    err "导入文件 TOML 校验失败，原配置未改动"
    rm -f "$tmp"
    return
  fi
  echo "导入会替换当前 config.toml，但不会删除备份目录。"
  read -r -p '确认导入？[y/N] ' answer
  [[ "$answer" == y || "$answer" == Y ]] || { rm -f "$tmp"; echo "已取消"; return; }
  backup="$(backup_config)" || { rm -f "$tmp"; err "当前配置备份失败"; return; }
  chmod 600 "$tmp"
  mv -f "$tmp" "$CONF"
  apply_config "$backup"
}

export_config() {
  [[ -s "$CONF" ]] || { err "当前配置不存在"; return; }
  local out
  read -r -p "导出路径（回车默认 /root/realm-config-$(date +%Y%m%d-%H%M%S).toml）：" out
  out="${out:-/root/realm-config-$(date +%Y%m%d-%H%M%S).toml}"
  if cp -p "$CONF" "$out" && chmod 600 "$out"; then
    ok "配置已导出：$out"
  else
    err "导出失败：请检查路径是否存在且可写"
  fi
}

restore_config() {
  local -a files=()
  local i source backup
  mapfile -t files < <(python3 - "$BACKUP_DIR" <<'PY'
import glob, os, sys
for path in sorted(glob.glob(os.path.join(sys.argv[1], "config-*.toml")), key=os.path.getmtime, reverse=True):
    print(path)
PY
)
  ((${#files[@]})) || { warn "没有找到配置备份"; return; }
  echo "可恢复的配置备份："
  for ((i=0; i<${#files[@]}; i++)); do printf '  [%d] %s\n' "$((i+1))" "${files[i]}"; done
  read -r -p '选择编号（回车取消）：' idx
  [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx <= ${#files[@]} )) || return
  source="${files[idx-1]}"
  toml_validate "$source" || { err "备份文件校验失败"; return; }
  backup="$(backup_config)" || { err "当前配置备份失败"; return; }
  cp -p "$source" "$CONF"
  apply_config "$backup"
}

validate_apply_menu() {
  [[ -s "$CONF" ]] || { err "配置文件不存在"; return; }
  toml_validate "$CONF" || return
  read -r -p '是否应用配置并重启 Realm？[y/N] ' answer
  [[ "$answer" == y || "$answer" == Y ]] || { echo "仅完成语法检查，未重启服务"; return; }
  local backup
  backup="$(backup_config)" || { err "备份失败"; return; }
  apply_config "$backup"
}

# ---------- Realm installation / service ----------
fetch_realm_release_digests() {
  local version="$1" out_file="$2" api_url api_tmp
  if [[ "$version" == "latest" ]]; then
    api_url="https://api.github.com/repos/zhboner/realm/releases/latest"
  else
    api_url="https://api.github.com/repos/zhboner/realm/releases/tags/v${version#v}"
  fi
  api_tmp="$(mktemp /tmp/realmm-rel.XXXXXX 2>/dev/null)" || return 1
  if ! download_file_quick "$api_url" "$api_tmp"; then
    rm -f "$api_tmp"
    return 1
  fi
  python3 - "$api_tmp" "$out_file" <<'PY' 2>/dev/null
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
assets = data.get("assets") or []
lines = []
for a in assets:
    name = str(a.get("name") or "")
    digest = str(a.get("digest") or "")
    if name and digest.lower().startswith("sha256:"):
        lines.append(f"{name}\t{digest.split(':', 1)[1].lower()}\n")
if not lines:
    raise SystemExit(1)
with open(sys.argv[2], "w", encoding="utf-8") as out:
    out.writelines(lines)
PY
  local rc=$?
  rm -f "$api_tmp"
  return "$rc"
}

install_realm() {
  local version arch url work candidate old_backup old_unit_backup service_file old_active=0 had_unit=0 old_enabled=0 stamp
  refuse_if_legacy && return
  ensure_toml_parser || return

  read -r -p 'Realm 版本（回车=latest，例如 v2.9.6）：' version
  version="${version:-latest}"
  local libc variants variant asset candidate_ok=0 has_digests=0 expected_sha actual_sha ans
  case "$(uname -m)" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    armv7l|armv6l) arch=armv7 ;;
    *) err "暂不支持架构 $(uname -m)，当前支持 x86_64/aarch64/armv7"; return ;;
  esac
  if ldd --version 2>&1 | grep -qi musl; then libc=musl; else libc=gnu; fi
  # glibc 系统先试 gnu 版；若系统 glibc 过旧导致无法运行，自动改用静态 musl 版
  if [[ "$libc" == gnu ]]; then variants="gnu musl"; else variants="musl"; fi
  if [[ "$version" != latest ]]; then
    [[ "$version" =~ ^v?[0-9A-Za-z._-]+$ ]] || { err "版本号格式不正确"; return; }
  fi

  work="$(mktemp -d /tmp/realmm-install.XXXXXX)" || return
  if fetch_realm_release_digests "$version" "$work/digests.tsv"; then
    has_digests=1
  else
    if [[ -n "$REALMM_GH_PROXY" ]]; then
      warn "无法直连 GitHub 官方 API 获取 Realm 发布包 SHA256 摘要，当前启用了第三方代理下载。"
    else
      warn "未能从 GitHub API 获取官方 SHA256 摘要（可能触发接口限流或网络受限）。"
    fi
    read -r -p "在缺少官方 SHA256 校验的情况下仍继续安装？[y/N] " ans
    [[ "$ans" == y || "$ans" == Y ]] || { echo "已取消安装"; rm -rf "$work"; return; }
  fi

  candidate=""
  for variant in $variants; do
    case "$arch:$variant" in
      x86_64:*) asset="realm-x86_64-unknown-linux-${variant}.tar.gz" ;;
      aarch64:*) asset="realm-aarch64-unknown-linux-${variant}.tar.gz" ;;
      armv7:musl) asset="realm-armv7-unknown-linux-musleabihf.tar.gz" ;;
      armv7:gnu) asset="realm-armv7-unknown-linux-gnueabihf.tar.gz" ;;
    esac
    if [[ "$version" == latest ]]; then
      url="$(gh_url "https://github.com/zhboner/realm/releases/latest/download/${asset}")"
    else
      url="$(gh_url "https://github.com/zhboner/realm/releases/download/v${version#v}/${asset}")"
    fi
    rm -rf "$work/pkg" "$work/realm.tar.gz"; mkdir -p "$work/pkg"
    echo "下载：$url"
    if ! download_file "$url" "$work/realm.tar.gz"; then
      warn "$variant 版下载失败"
      continue
    fi
    if (( has_digests )); then
      expected_sha="$(awk -F'\t' -v k="$asset" '$1==k{print $2; exit}' "$work/digests.tsv")"
      if [[ -n "$expected_sha" ]]; then
        actual_sha="$(file_sha256 "$work/realm.tar.gz")"
        if [[ "$actual_sha" != "$expected_sha" ]]; then
          err "$variant 版 SHA256 校验失败（期望 ${expected_sha:0:12}... 实际 ${actual_sha:0:12}...），已拒绝解压！"
          continue
        fi
        ok "$variant 版官方 SHA256 校验通过（${expected_sha:0:16}...）"
      else
        warn "官方 Release 接口未提供 $asset 的 SHA256 摘要（可能为早期历史版本）。"
        read -r -p "仍继续解压并使用该归档包？[y/N] " ans
        [[ "$ans" == y || "$ans" == Y ]] || continue
      fi
    fi
    if ! tar -tzf "$work/realm.tar.gz" >/dev/null 2>&1; then
      warn "$variant 版压缩包损坏"
      continue
    fi
    tar -xzf "$work/realm.tar.gz" -C "$work/pkg" || { warn "$variant 版解压失败"; continue; }
    candidate="$(find "$work/pkg" -type f -name realm -print -quit 2>/dev/null)"
    [[ -n "$candidate" ]] || { warn "压缩包中没有 realm 二进制"; continue; }
    chmod 755 "$candidate"
    if "$candidate" --version >/dev/null 2>&1; then candidate_ok=1; break; fi
    if [[ "$variant" == gnu ]]; then
      warn "gnu 版二进制无法在本机运行（常见原因：系统 glibc 过旧）"
      echo "改用静态 musl 版重试..."
    else
      warn "$variant 版二进制无法在本机运行"
    fi
  done
  if (( ! candidate_ok )); then
    err "所有版本均无法使用；现有 Realm 未修改"
    rm -rf "$work"
    return
  fi
  ok "已选用 ${variant} 版：$("$candidate" --version 2>&1 | head -n 1)"

  stamp="$(date +%Y%m%d-%H%M%S)"
  old_backup=""
  service_file="/etc/systemd/system/realm.service"
  [[ "$INIT" == "openrc" ]] && service_file="/etc/init.d/realm"
  old_unit_backup=""
  if [[ -x "$BIN" ]]; then
    old_backup="$BACKUP_DIR/realm-bin-$stamp"
    cp -p "$BIN" "$old_backup" || { err "备份现有 Realm 失败"; rm -rf "$work"; return; }
    rotate_backups "realm-bin-*" 5
  fi
  if [[ -f "$service_file" ]]; then
    old_unit_backup="$BACKUP_DIR/realm-service-$stamp"
    cp -p "$service_file" "$old_unit_backup" || { err "备份现有服务文件失败"; rm -rf "$work"; return; }
    rotate_backups "realm-service-*" 5
    had_unit=1
  fi
  service_active && old_active=1
  if [[ "$INIT" == "systemd" ]] && systemctl is-enabled --quiet realm 2>/dev/null; then old_enabled=1; fi
  if [[ "$INIT" == "openrc" ]] && rc-update show default 2>/dev/null | grep -Eq '(^|[[:space:]])realm([[:space:]]|$)'; then old_enabled=1; fi

  install -m 755 "$candidate" "$BIN.new" || { err "写入新二进制失败"; rm -rf "$work"; return; }
  mv -f "$BIN.new" "$BIN" || { err "替换二进制失败"; rm -f "$BIN.new"; rm -rf "$work"; return; }
  rm -rf "$work"

  ensure_config_file
  if ! toml_validate "$CONF"; then
    err "当前配置无效，Realm 已安装但不会启动；请修复配置"
    if [[ -n "$old_backup" ]]; then cp -p "$old_backup" "$BIN"; else rm -f "$BIN"; fi
    return
  fi
  if ! write_service; then
    err "写入服务文件失败，正在恢复原文件"
    if [[ -n "$old_backup" ]]; then cp -p "$old_backup" "$BIN"; else rm -f "$BIN"; fi
    if (( had_unit )); then cp -p "$old_unit_backup" "$service_file"; else rm -f "$service_file"; fi
    [[ "$INIT" == "systemd" ]] && systemctl daemon-reload
    return
  fi
  ok "Realm 安装完成：$("$BIN" --version 2>&1 | head -n 1)"
  [[ -n "$old_backup" ]] && echo "原二进制备份：$old_backup"
  if [[ "$(toml_count "$CONF")" -gt 0 ]]; then
    svc enable >/dev/null 2>&1 || true
    if (( old_active )); then svc restart >/dev/null 2>&1 || true; else svc start >/dev/null 2>&1 || true; fi
    sleep 2
    if service_active; then
      ok "Realm 服务已启动"
    else
      err "新版本启动失败，正在尝试恢复更新前版本"
      if [[ -n "$old_backup" ]]; then cp -p "$old_backup" "$BIN"; else rm -f "$BIN"; fi
      if (( had_unit )); then cp -p "$old_unit_backup" "$service_file"; else rm -f "$service_file"; fi
      if [[ "$INIT" == "systemd" ]]; then systemctl daemon-reload; fi
      if (( old_enabled )); then svc enable >/dev/null 2>&1 || true; else svc disable >/dev/null 2>&1 || true; fi
      if (( old_active )); then svc restart >/dev/null 2>&1 || true; else svc stop >/dev/null 2>&1 || true; fi
      sleep 1
      service_active && ok "已恢复更新前程序和服务" || warn "程序/服务文件已回滚；服务原本未运行或仍未能启动，请检查日志"
      return 1
    fi
  else
    svc stop >/dev/null 2>&1 || true
    svc disable >/dev/null 2>&1 || true
    warn "配置中尚无启用的 [[endpoints]]；服务保持停止且不会开机自启，请导入 AI 配置或添加规则"
  fi
}

start_realm() {
  refuse_if_legacy && return
  [[ -x "$BIN" ]] || { err "Realm 尚未安装"; return; }
  [[ -s "$CONF" ]] || { err "配置文件不存在"; return; }
  toml_validate "$CONF" || return
  [[ "$(toml_count "$CONF")" -gt 0 ]] || { err "配置中没有 [[endpoints]]"; return; }
  service_exists || write_service || return
  svc enable || true
  svc start >/dev/null 2>&1
  sleep 2
  service_active && ok "Realm 已启动" || err "启动失败，请查看日志"
}

stop_realm() {
  refuse_if_legacy && return
  if ! service_exists; then warn "Realm 服务尚未安装"; return; fi
  svc stop >/dev/null 2>&1
  sleep 1
  service_active && err "停止失败" || ok "Realm 服务已停止"
}

restart_realm() {
  refuse_if_legacy && return
  [[ -x "$BIN" ]] || { err "Realm 尚未安装"; return; }
  [[ -s "$CONF" ]] || { err "配置文件不存在"; return; }
  toml_validate "$CONF" || return
  [[ "$(toml_count "$CONF")" -gt 0 ]] || { err "配置中没有 [[endpoints]]，请先添加规则"; return; }
  service_exists || write_service || return
  svc restart >/dev/null 2>&1
  sleep 2
  service_active && ok "Realm 已重启" || err "重启失败，请查看日志"
}

show_status() {
  local exec pid
  echo "版本：$VERSION"
  echo "服务管理器：$INIT"
  if auto_update_enabled; then
    echo "自动更新：已开启（每日 $AUTO_UPDATE_TIME）"
  else
    echo "自动更新：未开启"
  fi
  echo "配置文件：$CONF"
  if [[ -x "$BIN" ]]; then echo "新路径二进制：$("$BIN" --version 2>&1 | head -n 1)"; else echo "新路径二进制：未安装"; fi
  if [[ -x "$LEGACY_BIN" ]]; then echo "旧路径二进制：$LEGACY_BIN"; fi
  if service_exists; then
    if service_active; then ok "Realm 服务运行中"; else warn "Realm 服务未运行"; fi
    exec="$(service_execstart)"
    echo "ExecStart：$exec"
    if is_legacy_service; then warn "检测到旧版/非标准路径服务，尚未迁移"; fi
    if [[ "$INIT" == systemd ]]; then
      pid="$(systemctl show realm -p MainPID --value 2>/dev/null)"
      echo "MainPID：${pid:-未知}"
    fi
  else
    warn "Realm 服务单元不存在"
  fi
  echo
  echo "--- TOML 配置检查 ---"
  if [[ -s "$CONF" ]]; then
    toml_validate "$CONF" || true
    check_ipv6_health
  else
    echo "新版配置文件尚不存在"
  fi
  echo
  echo "--- 监听端口 ---"
  command -v ss >/dev/null 2>&1 && ss -lntup 2>/dev/null | grep -E 'realm|State|Netid' || true
  echo
  show_recent_logs 25
}

# ---------- Network tests ----------
tcp_probe() {
  python3 - "$1" <<'PY'
import errno, re, socket, sys, time

s = sys.argv[1]
if s.startswith('['):
    m = re.fullmatch(r'\[([^]]+)\]:(\d+)', s)
    if not m:
        print("ERR bad_address")
        raise SystemExit(2)
    host, port = m.group(1), int(m.group(2))
else:
    if s.count(':') != 1:
        print("ERR bad_address")
        raise SystemExit(2)
    host, p = s.rsplit(':', 1)
    if not p.isdigit():
        print("ERR bad_port")
        raise SystemExit(2)
    port = int(p)

t0 = time.monotonic()
try:
    with socket.create_connection((host, port), timeout=4):
        ms = (time.monotonic() - t0) * 1000.0
        print(f"OK {ms:.1f}")
except socket.gaierror as e:
    print(f"DNS_FAIL {e}")
    raise SystemExit(1)
except TimeoutError:
    print("TIMEOUT")
    raise SystemExit(1)
except ConnectionRefusedError:
    print("REFUSED")
    raise SystemExit(1)
except OSError as e:
    if e.errno == errno.ETIMEDOUT:
        print("TIMEOUT")
    elif e.errno == errno.ECONNREFUSED:
        print("REFUSED")
    else:
        print(f"ERR {e}")
    raise SystemExit(1)
PY
}

# 从 Realm 的 host:port / [IPv6]:port 格式中提取目标主机，供 ICMP Ping 使用。
endpoint_host() {
  python3 - "$1" <<'PY'
import re, sys
s = sys.argv[1]
if s.startswith('['):
    m = re.fullmatch(r'\[([^]]+)\]:\d+', s)
    if not m:
        raise SystemExit(2)
    print(m.group(1))
else:
    if s.count(':') != 1:
        raise SystemExit(2)
    host, port = s.rsplit(':', 1)
    if not host or not port.isdigit():
        raise SystemExit(2)
    print(host)
PY
}

ping_probe() {
  local host="$1" output rc=0 loss recv stats mn av mx _rest
  local -a cmd=(ping -n -c 4 -W 2)
  if ! command -v ping >/dev/null 2>&1; then
    warn "系统未安装 ping，跳过 ICMP 检测（可安装 iputils-ping 或 iputils）"
    return 2
  fi
  [[ "$host" == *:* ]] && cmd+=(-6)

  output="$(LC_ALL=C "${cmd[@]}" -- "$host" 2>&1)" || rc=$?
  loss="$(printf '%s\n' "$output" | grep -Eo '[0-9]+([.][0-9]+)?% packet loss' | head -n 1 | grep -Eo '^[0-9]+([.][0-9]+)?')"
  recv="$(printf '%s\n' "$output" | sed -n 's/.*[ ,]\([0-9][0-9]*\) \(packets \)\{0,1\}received.*/\1/p' | head -n 1)"
  stats="$(printf '%s\n' "$output" | grep -E 'min/avg/max' | head -n 1 | sed 's/.*= *//; s/ *ms.*//')"
  IFS=/ read -r mn av mx _rest <<< "$stats"

  if { [[ -n "$recv" ]] && (( recv > 0 )); } || { [[ -z "$recv" ]] && (( rc == 0 )); }; then
    ok "目标 IP 可达"
    if [[ -n "$mn" && -n "$av" && -n "$mx" ]]; then
      printf '  最低延迟：%s ms\n' "$(awk -v v="$mn" 'BEGIN{printf "%.1f", v}')"
      printf '  平均延迟：%s ms\n' "$(awk -v v="$av" 'BEGIN{printf "%.1f", v}')"
      printf '  最高延迟：%s ms\n' "$(awk -v v="$mx" 'BEGIN{printf "%.1f", v}')"
    fi
    printf '  丢包率：%s%%\n' "${loss:-0}"
    if awk -v l="${loss:-0}" 'BEGIN{exit !(l+0 > 0)}'; then
      warn "存在丢包；目标或链路可能限速"
    fi
  else
    warn "目标 IP 未响应 ICMP（可能禁止 Ping，这不代表 TCP 转发不可用）"
    printf '  丢包率：%s%%\n' "${loss:-100}"
  fi
  return 0
}

test_rules() {
  local i port host rc probe_out status detail hits
  load_config_meta
  load_endpoints
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[endpoints]] 转发规则"
    return
  fi
  echo "========== 连通性测试 =========="
  check_ipv6_health
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    echo
    echo "[${EP_NAMES[i]}]"
    echo "监听：${EP_LISTENS[i]}"
    echo "目标：${EP_REMOTES[i]}"
    port="$(endpoint_port "${EP_LISTENS[i]}")"

    echo
    echo "[1] 本机监听检测"
    rc=0
    check_listen_port "$port" "$CFG_NO_TCP" "$CFG_USE_UDP" || rc=$?
    case "$rc" in
      0) ok "端口 $port 正在由 Realm 监听（no_tcp=$CFG_NO_TCP, use_udp=$CFG_USE_UDP）" ;;
      2) err "端口 $port 正在被其他进程占用，Realm 无法独占监听" ;;
      *) err "端口 $port 未监听（服务未运行，或配置尚未应用）" ;;
    esac
    hits="$(fw_port_hits "$port" 2>/dev/null || true)"
    if [[ -n "$hits" ]]; then
      echo "    防火墙入站命中：$hits"
    fi

    echo
    echo "[2] TCP 目标检测"
    probe_out="$(tcp_probe "${EP_REMOTES[i]}" 2>/dev/null || true)"
    read -r status detail <<< "$probe_out"
    case "$status" in
      OK)
        ok "目标 TCP 端口连接成功（握手耗时 ${detail} ms）"
        ;;
      REFUSED)
        err "目标 TCP 端口连接被拒绝（Connection refused：目标端口未开放、已变更或拦截了本机 IP）"
        ;;
      TIMEOUT)
        err "目标 TCP 端口连接超时（timed out：目标防火墙丢包、安全组未放行或路由不通）"
        ;;
      DNS_FAIL)
        err "目标域名解析失败：$detail"
        ;;
      *)
        err "目标 TCP 端口连接失败：${detail:-未知错误}"
        ;;
    esac

    echo
    echo "[3] ICMP Ping 检测"
    if host="$(endpoint_host "${EP_REMOTES[i]}" 2>/dev/null)" && [[ -n "$host" ]]; then
      ping_probe "$host" || true
    else
      warn "无法从目标地址解析主机，已跳过 Ping"
    fi

    echo
    echo "[4] UDP 状态"
    if [[ "$CFG_USE_UDP" == "true" ]]; then
      if check_listen_port "$port" true true >/dev/null 2>&1; then
        ok "UDP 已开启且端口 $port UDP 监听正常（UDP 业务是否可用仍需对应客户端验证）"
      else
        warn "UDP 已在配置中开启，但未检测到端口 $port 的 UDP 监听（请检查配置是否已应用）"
      fi
    else
      warn "UDP 当前关闭"
    fi
  done
}

# ---------- UDP toggle ----------
toggle_udp() {
  refuse_if_legacy && return
  ensure_config_file
  local new backup
  if network_udp_enabled; then new=false; else new=true; fi
  echo "准备将 [network].use_udp 设置为 $new"
  backup="$(backup_config)" || { err "备份失败"; return; }
  toml_tool udp "$CONF" "$new" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改 UDP 配置失败"; return; }
  apply_config "$backup"
}

# ---------- Legacy migration ----------
migrate_legacy() {
  local stamp backup_root unit_path stage_conf chosen old_conf_exists=0 old_bin_exists=0
  local old_service_active=0 old_unit_saved=0 candidate endpoints_before

  if [[ "$INIT" != systemd ]]; then
    err "目前自动迁移仅支持 systemd 旧版服务；OpenRC 请先提供旧服务文件结构。"
    return
  fi
  if ! legacy_detected; then
    err "未发现完整的旧版安装（需要 $LEGACY_BIN 和 $LEGACY_CONF）"
    return
  fi
  if ! is_legacy_service; then
    if service_exists; then
      warn "当前 realm.service 看起来已不是 /opt/realm 旧服务，避免重复迁移。"
      return
    fi
  fi
  ensure_toml_parser || return

  echo "========== 旧版迁移预览 =========="
  echo "旧程序：$LEGACY_BIN"
  echo "旧配置：$LEGACY_CONF"
  echo "旧规则记录：$LEGACY_RULES"
  echo "旧服务：$(service_execstart)"
  echo "旧版本：$("$LEGACY_BIN" --version 2>&1 | head -n 1)"
  if toml_validate "$LEGACY_CONF"; then
    endpoints_before="$(toml_count "$LEGACY_CONF")"
    echo "旧配置中的 endpoint 数量：$endpoints_before"
  else
    err "旧版 config.toml TOML 语法错误，取消迁移"
    return
  fi
  if [[ -f "$LEGACY_RULES" ]]; then
    echo "旧 endpoints.dat 内容："
    sed -n '1,20p' "$LEGACY_RULES"
  fi

  if [[ -s "$CONF" ]]; then
    echo
    warn "检测到新版路径已有 config.toml。请选择迁移时使用哪份配置："
    echo "1) 使用旧版 /opt/realm/config.toml（推荐，保留当前正在运行的规则）"
    echo "2) 保留新版 /etc/realm/config.toml（不会导入旧版配置）"
    echo "0) 取消迁移"
    read -r -p '请选择 [0-2]：' chosen
    case "$chosen" in
      1) stage_conf="$LEGACY_CONF" ;;
      2) stage_conf="$CONF" ;;
      *) echo "已取消迁移"; return ;;
    esac
  else
    stage_conf="$LEGACY_CONF"
  fi

  stamp="$(date +%Y%m%d-%H%M%S)"
  backup_root="/root/realmm-migration-$stamp"
  mkdir -p "$backup_root"
  chmod 700 "$backup_root"
  echo
  echo "正在备份旧版目录和现有服务文件..."
  if [[ -d "$LEGACY_DIR" ]]; then tar -czf "$backup_root/opt-realm.tar.gz" -C /opt realm || { err "备份 /opt/realm 失败，取消迁移"; return; }; fi
  if [[ -d "$RULE_DIR" ]]; then tar -czf "$backup_root/etc-realm.tar.gz" -C /etc realm || { err "备份 /etc/realm 失败，取消迁移"; return; }; fi
  unit_path="$(systemctl show realm -p FragmentPath --value 2>/dev/null)"
  if [[ -n "$unit_path" && -f "$unit_path" ]]; then
    cp -p "$unit_path" "$backup_root/realm.service.original" || { err "备份旧 systemd 服务失败"; return; }
    old_unit_saved=1
  fi
  if [[ -x "$BIN" ]]; then
    cp -p "$BIN" "$backup_root/realm.binary.original" || { err "备份新版路径二进制失败"; return; }
    old_bin_exists=1
  fi
  if [[ -s "$CONF" ]]; then
    cp -p "$CONF" "$backup_root/config.toml.original" || { err "备份新版配置失败"; return; }
    old_conf_exists=1
  fi

  cp -p "$stage_conf" "$backup_root/config.toml.staged" || { err "准备迁移配置失败"; return; }
  if [[ "$(toml_count "$backup_root/config.toml.staged")" == "0" && -s "$LEGACY_RULES" ]]; then
    warn "旧配置没有 endpoint，尝试从 endpoints.dat 恢复规则记录"
    if ! toml_tool append-legacy "$backup_root/config.toml.staged" "$LEGACY_RULES"; then
      err "endpoints.dat 导入失败，取消迁移"
      return
    fi
  fi
  toml_validate "$backup_root/config.toml.staged" || { err "迁移配置校验失败，取消迁移"; return; }
  echo "迁移配置 endpoint 数量：$(toml_count "$backup_root/config.toml.staged")"
  echo
  warn "迁移需要停止旧 Realm 并切换 systemd 服务，会造成短暂连接中断。"
  warn "迁移不会删除 /opt/realm，也不会删除旧版 realm.sh、日志或 endpoints.dat。"
  read -r -p '确认开始迁移？请输入 yes：' answer
  [[ "$answer" == yes ]] || { echo "已取消迁移；备份保留在 $backup_root"; return; }

  if service_active; then
    old_service_active=1
    if ! systemctl stop realm; then
      err "停止旧服务失败，未进行切换"
      return
    fi
  fi

  candidate="$backup_root/realm.migrating"
  if ! cp -p "$LEGACY_BIN" "$candidate" || ! chmod 755 "$candidate" || ! "$candidate" --version >/dev/null 2>&1; then
    err "旧版 Realm 二进制无法复制/运行，正在恢复旧服务"
    (( old_service_active )) && systemctl start realm >/dev/null 2>&1 || true
    return
  fi

  if ! install -m 755 "$candidate" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    err "复制 Realm 到新版路径失败"
    (( old_service_active )) && systemctl start realm >/dev/null 2>&1 || true
    return
  fi

  cp -p "$backup_root/config.toml.staged" "$CONF" || {
    err "写入新版配置失败"
    if (( old_bin_exists )); then cp -p "$backup_root/realm.binary.original" "$BIN"; else rm -f "$BIN"; fi
    (( old_service_active )) && systemctl start realm >/dev/null 2>&1 || true
    return
  }
  chmod 600 "$CONF"

  if ! write_service; then
    err "写入新版 systemd 服务失败，开始回滚"
    if (( old_unit_saved )); then cp -p "$backup_root/realm.service.original" "$unit_path"; fi
    if (( old_conf_exists )); then cp -p "$backup_root/config.toml.original" "$CONF"; else rm -f "$CONF"; fi
    if (( old_bin_exists )); then cp -p "$backup_root/realm.binary.original" "$BIN"; else rm -f "$BIN"; fi
    systemctl daemon-reload
    (( old_service_active )) && systemctl start realm >/dev/null 2>&1 || true
    return
  fi

  systemctl enable realm >/dev/null 2>&1 || true
  systemctl start realm >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet realm && [[ "$(service_execstart)" == *"$BIN"* ]]; then
    fw_sync_config
    ok "旧版迁移成功！"
    echo "新版程序：$BIN"
    echo "新版配置：$CONF"
    echo "备份目录：$backup_root"
    echo "旧版目录 $LEGACY_DIR 完整保留，没有删除。"
    return 0
  fi

  err "新版服务启动失败，正在自动回滚..."
  systemctl stop realm >/dev/null 2>&1 || true
  if (( old_unit_saved )); then
    if [[ -n "$unit_path" ]]; then cp -p "$backup_root/realm.service.original" "$unit_path"; fi
  else
    rm -f /etc/systemd/system/realm.service
  fi
  if (( old_conf_exists )); then cp -p "$backup_root/config.toml.original" "$CONF"; else rm -f "$CONF"; fi
  if (( old_bin_exists )); then cp -p "$backup_root/realm.binary.original" "$BIN"; else rm -f "$BIN"; fi
  systemctl daemon-reload
  if (( old_service_active )); then systemctl start realm >/dev/null 2>&1 || true; fi
  sleep 1
  if systemctl is-active --quiet realm; then
    ok "已恢复旧版服务；旧转发继续运行"
  else
    err "自动回滚后旧服务未能启动，请检查 $backup_root 和 systemctl status realm"
  fi
  echo "迁移备份保留在：$backup_root"
  return 1
}

# ---------- Uninstall ----------
uninstall_realm() {
  local answer
  if is_legacy_service; then
    err "当前是 /opt/realm 旧版服务。为避免误删旧配置，新版管理器不直接卸载旧版。"
    warn "请先迁移成功，再从新版菜单卸载；旧版目录会继续保留作为备份。"
    return
  fi
  read -r -p '确认卸载新版 Realm 服务和二进制？输入 yes：' answer
  [[ "$answer" == yes ]] || { echo "已取消"; return; }
  local i uport mp
  local -a managed_ports=()
  load_endpoints
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    uport="$(endpoint_port "${EP_LISTENS[i]}")"
    [[ "$uport" =~ ^[0-9]+$ ]] && fw_close_port "$uport" --no-persist
  done
  mapfile -t managed_ports < <(fw_list_managed_ports)
  for mp in "${managed_ports[@]}"; do
    [[ -n "$mp" ]] && fw_close_port "$mp" --no-persist
  done
  fw_persist
  svc stop >/dev/null 2>&1 || true
  svc disable >/dev/null 2>&1 || true
  if [[ "$INIT" == systemd ]]; then
    rm -f /etc/systemd/system/realm.service
    systemctl daemon-reload
  else
    rm -f /etc/init.d/realm
  fi
  rm -f "$BIN" "$BIN.new"
  read -r -p '同时删除 /etc/realm/config.toml？备份目录仍保留。[y/N] ' answer
  case "$answer" in y|Y) rm -f "$CONF" ;; esac
  ok "新版 Realm 已卸载；realmm 管理器和备份仍保留"
}

# ---------- AI Diagnostics & Log management ----------
redact_diag_text() {
  python3 - 3<&0 <<'PY'
import ipaddress, os, re, sys

with os.fdopen(3, "r", encoding="utf-8", errors="replace") as fh:
    text = fh.read()


def mask_v4(m):
    s = m.group(0)
    try:
        ip = ipaddress.IPv4Address(s)
        if ip.is_unspecified or ip.is_loopback:
            return s
        parts = s.split(".")
        return f"{parts[0]}.{parts[1]}.x.x"
    except ValueError:
        return s


def mask_v6(m):
    s = m.group(0)
    try:
        ip = ipaddress.IPv6Address(s)
        if ip.is_unspecified or ip.is_loopback or ip.is_link_local:
            return s
        h = ip.exploded.split(":")
        return f"{h[0]}:{h[1]}:x:x::xxxx"
    except ValueError:
        return s


def mask_dom(m):
    s = m.group(0)
    low = s.lower()
    if low.startswith(("net.ipv4.", "net.ipv6.")) or low.endswith((".service", ".target", ".timer", ".toml", ".conf", ".log", ".env", ".state", ".json", ".sh", ".dat")):
        return s
    return f"***.{m.group(1)}"


text = re.sub(
    r'(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pwd|token|secret|key|auth|credential|psk)[A-Za-z0-9_.-]*)\s*([=:])\s*("[^"]*"|\'[^\']*\'|(?:Bearer\s+|Basic\s+)?[^\s,;#\r\n]+)',
    r'\1\2"***"',
    text,
)
text = re.sub(r'\b(?:[A-Za-z0-9-]+\.)+([A-Za-z]{2,})(?=:\d+\b|["\';\s]|$)', mask_dom, text, flags=re.M)
text = re.sub(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', mask_v4, text)
text = re.sub(r'(?<![0-9A-Fa-f:])[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:[0-9A-Fa-f:]*(?![0-9A-Fa-f:])', mask_v6, text)
sys.stdout.write(text)
PY
}

collect_ai_diagnostics_raw() {
  echo "Realmm: $VERSION | Init: $INIT"
  if [[ -x "$BIN" ]]; then echo "Realm: $("$BIN" --version 2>&1 | head -n 1)"; else echo "Realm: not-installed"; fi
  if service_active; then echo "Service: active"; else echo "Service: inactive"; fi
  detect_local_ips >/dev/null 2>&1 || true
  echo "IPv4: ${V4:-none} | IPv6: ${V6:-none} (fallback=$IPS_FALLBACK)"
  if [[ -r /proc/sys/net/ipv6/bindv6only ]]; then
    echo "sysctl net.ipv6.bindv6only = $(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)"
  fi
  check_ipv6_health
  echo
  echo "--- /etc/realm/config.toml ---"
  if [[ -s "$CONF" ]]; then cat "$CONF"; else echo "(missing)"; fi
  echo
  echo "--- ss (realm) ---"
  command -v ss >/dev/null 2>&1 && ss -lntup 2>/dev/null | grep -E 'realm|Netid' || echo "(no listeners)"
  echo
  echo "--- iptables / ip6tables (realmm) ---"
  command -v iptables >/dev/null 2>&1 && iptables -vnL INPUT 2>/dev/null | grep -E 'Chain|pkts|realmm:' || true
  command -v ip6tables >/dev/null 2>&1 && ip6tables -vnL INPUT 2>/dev/null | grep -E 'Chain|pkts|realmm:' || true
  echo
  show_recent_logs 20
}

show_ai_diagnostics() {
  local mode="${1:-prompt}" do_redact=1 ans
  if [[ "$mode" == "--raw" ]]; then
    do_redact=0
  elif [[ "$mode" == "--redact" ]]; then
    do_redact=1
  elif [[ -t 0 ]]; then
    read -r -p '是否对输出中的公网 IP、域名与密钥自动脱敏？[Y/n] ' ans
    case "$ans" in n|N) do_redact=0 ;; esac
  fi
  echo "========== Realmm 排障诊断摘要（可直接复制给 AI）=========="
  echo '```text'
  if (( do_redact )); then
    collect_ai_diagnostics_raw | redact_diag_text
  else
    collect_ai_diagnostics_raw
  fi
  echo '```'
}

manage_logs() {
  refuse_if_legacy && return
  ensure_toml_parser || return
  ensure_config_file
  load_config_meta
  local log_file="${CFG_LOG_OUTPUT:-/var/log/realm.log}" sz=0 choice new_level backup
  if [[ "$log_file" != "stdout" && "$log_file" != "stderr" && -f "$log_file" ]]; then
    sz="$(wc -c < "$log_file" 2>/dev/null || echo 0)"
  fi
  echo "当前日志级别：${CFG_LOG_LEVEL:-未设置（Realm 默认 info）}"
  echo "当前日志输出：${CFG_LOG_OUTPUT:-未设置（stdout）}"
  if [[ "$log_file" != "stdout" && "$log_file" != "stderr" && -f "$log_file" ]]; then
    echo "文件当前大小：$((sz / 1024)) KB（$log_file）"
  fi
  echo
  echo "1) 设为 warn（推荐：仅记录警告/错误，省磁盘）"
  echo "2) 设为 info（排障模式：记录每条连接转发明细）"
  echo "3) 设为 off（关闭日志）"
  echo "4) 清空日志文件（不重启服务）"
  echo "0) 返回"
  read -r -p '请选择 [0-4]：' choice
  case "$choice" in
    1) new_level="warn" ;;
    2) new_level="info" ;;
    3) new_level="off" ;;
    4)
      if [[ "$log_file" == "stdout" || "$log_file" == "stderr" || ! -f "$log_file" ]]; then
        warn "当前未配置独立日志文件或文件尚不存在"
      else
        : > "$log_file" && ok "已清空日志文件：$log_file"
      fi
      return
      ;;
    0) return ;;
    *) err "无效选项"; return ;;
  esac
  backup="$(backup_config)" || { err "备份失败"; return; }
  toml_tool log-level "$CONF" "$new_level" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改日志级别失败"; return; }
  apply_config "$backup"
}

# ---------- Header / self test ----------
header() {
  local status version count=0 paused=0
  printf '\033[H\033[2J'
  echo "${B}================================================${N}"
  echo "${W}                 Realmm $VERSION${N}"
  echo "${B}================================================${N}"
  if [[ -x "$BIN" ]]; then
    version="$("$BIN" --version 2>/dev/null | head -n 1)"
  elif [[ -x "$LEGACY_BIN" ]]; then
    version="旧版二进制存在（$LEGACY_DIR）"
  else
    version="未安装"
  fi
  if service_active; then
    if is_legacy_service; then status="${Y}旧版运行中/待迁移${N}"; else status="${G}运行中${N}"; fi
  else
    status="${R}未运行${N}"
  fi
  if [[ -s "$CONF" ]] && toml_module_available; then
    count="$(toml_count "$CONF" 2>/dev/null || echo '?')"
    paused="$(toml_tool paused-count "$CONF" 2>/dev/null || echo '?')"
  else count="?"; paused="?"; fi
  echo " Realm：$version"
  echo " 服务：$status    管理器：$INIT    启用：$count 条 / 暂停：$paused 条"
  echo " 配置：$CONF"
  echo " 快捷命令：realmm"
  echo "${B}------------------------------------------------${N}"
}

self_test() {
  local tmp="$1" testconf="$1/config.toml"
  mkdir -p "$tmp"
  [[ "$(endpoint_host "198.51.100.20:443")" == "198.51.100.20" ]] || return 1
  [[ "$(endpoint_host "example.com:443")" == "example.com" ]] || return 1
  [[ "$(endpoint_host "[2001:db8::1]:8443")" == "2001:db8::1" ]] || return 1
  [[ "$(listen_host "[::]:10081")" == "::" ]] || return 1
  [[ "$(listen_host "0.0.0.0:20000")" == "0.0.0.0" ]] || return 1
  [[ "$(listen_host "[2001:db8::1]:443")" == "2001:db8::1" ]] || return 1
  [[ "$(listen_host "203.0.113.5:8080")" == "203.0.113.5" ]] || return 1
  [[ "$(sanitize_name $'abc\033[31mdef\r\n')" == "abc[31mdef" ]] || return 1
  REALMM_GH_PROXY=""
  [[ "$(gh_url "https://github.com/a/b")" == "https://github.com/a/b" ]] || return 1
  REALMM_GH_PROXY="https://gh-proxy.com/"
  [[ "$(gh_url "https://github.com/a/b")" == "https://gh-proxy.com/https://github.com/a/b" ]] || return 1
  REALMM_GH_PROXY=""

  cat > "$testconf" <<'TOML'
[log]
level = "warn"
output = "stdout"

[network] # 网络总开关
no_tcp = false
use_udp = false
custom_option = "keep-me"

[[endpoints]] # 第一条
listen = "[::]:10081"
remote = "203.0.113.10:10081"

[[endpoints]]
listen = "0.0.0.0:20000"
remote = "example.com:443"
remote_transport = "tls;sni=example.com"
TOML
  toml_validate "$testconf" || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1
  toml_tool rename "$testconf" 1 "香港线路" || return 1
  toml_tool rename "$testconf" 2 "东京线路" || return 1
  toml_tool set "$testconf" 2 remote "[2001:db8::1]:8443" || return 1
  toml_tool udp "$testconf" true || return 1
  toml_tool log-level "$testconf" info || return 1
  toml_tool add "$testconf" "测试线路" "127.0.0.1:30000" "127.0.0.1:30001" || return 1
  [[ "$(toml_count "$testconf")" == 3 ]] || return 1

  # 验证删除第 1 条规则时不会吞掉第 2 条规则的 b64 名称，且连续暂停相邻规则不会嵌套或误删
  local boundary_conf="$tmp/boundary.toml"
  cp "$testconf" "$boundary_conf"
  toml_tool delete "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 2 ]] || return 1
  CONF="$boundary_conf"
  load_endpoints
  [[ "${EP_NAMES[0]}" == "东京线路" ]] || return 1
  [[ "${EP_NAMES[1]}" == "测试线路" ]] || return 1
  toml_tool pause "$boundary_conf" 2 || return 1
  toml_tool pause "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 0 ]] || return 1
  [[ "$(toml_tool paused-count "$boundary_conf")" == 2 ]] || return 1
  load_paused_endpoints
  [[ "${PAUSED_NAMES[0]}" == "东京线路" ]] || return 1
  [[ "${PAUSED_NAMES[1]}" == "测试线路" ]] || return 1
  toml_tool resume "$boundary_conf" 1 || return 1
  toml_tool delete "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 0 ]] || return 1
  [[ "$(toml_tool paused-count "$boundary_conf")" == 1 ]] || return 1

  # 验证 b64 标记与 [[endpoints]] 之间夹有手写注释时删除不残留污染下一条规则
  local gap_conf="$tmp/gap.toml"
  cat > "$gap_conf" <<'TOML'
# realmm-name-b64: 6KeE5YiBMQ==
# 用户手写备注
[[endpoints]]
listen = "0.0.0.0:10001"
remote = "198.51.100.1:443"

[[endpoints]]
listen = "0.0.0.0:10002"
remote = "198.51.100.2:443"
TOML
  toml_tool delete "$gap_conf" 1 || return 1
  CONF="$gap_conf"
  load_endpoints
  [[ "${EP_NAMES[0]}" == "规则1" ]] || return 1

  toml_tool delete "$testconf" 3 || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1
  grep -q 'custom_option = "keep-me"' "$testconf" || return 1
  grep -q 'remote_transport = "tls;sni=example.com"' "$testconf" || return 1
  grep -q 'use_udp = true' "$testconf" || return 1
  grep -q 'level = "info"' "$testconf" || return 1
  local -a meta_out=()
  mapfile -t meta_out < <(toml_tool meta "$testconf")
  [[ "${meta_out[0]}" == "false" && "${meta_out[1]}" == "true" && "${meta_out[2]}" == "unset" && "${meta_out[3]}" == "info" && "${meta_out[4]}" == "stdout" ]] || return 1

  # 行尾注释顶层表头保护测试（删除紧挨在 [network] # comment 上方的规则时不应破坏后续区块）
  local comment_conf="$tmp/comment.toml"
  cat > "$comment_conf" <<'TOML'
[[endpoints]]
listen = "[::]:10001"
remote = "198.51.100.1:443"

[network] # 网络注释
no_tcp = false
use_udp = true
TOML
  toml_tool delete "$comment_conf" 1 || return 1
  [[ "$(toml_count "$comment_conf")" == 0 ]] || return 1
  grep -q '\[network\] # 网络注释' "$comment_conf" || return 1
  grep -q 'use_udp = true' "$comment_conf" || return 1

  # 双栈与 ipv6_only 端口冲突检测测试
  CONF="$testconf"
  port_conflict_in_config "0.0.0.0:10081" 0 "false" || return 1
  if port_conflict_in_config "0.0.0.0:10081" 0 "true"; then return 1; fi
  port_conflict_in_config "[::]:10081" 0 "true" || return 1

  # tcp_probe 连接成功与 Connection refused 诊断测试
  local srv_port
  srv_port="$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
  local p_out
  p_out="$(tcp_probe "127.0.0.1:$srv_port" || true)"
  [[ "$p_out" == "REFUSED" ]] || return 1
  local srv_ok_port
  srv_ok_port="$(python3 - <<'PY'
import socket, subprocess, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
s.close()
print(port)
PY
)"
  python3 - "$srv_ok_port" <<'PY' >/dev/null 2>&1 &
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(2)
s.settimeout(3)
try:
    conn, _ = s.accept()
    conn.close()
except Exception:
    pass
s.close()
PY
  local bg_pid=$!
  sleep 0.2
  p_out="$(tcp_probe "127.0.0.1:$srv_ok_port" || true)"
  wait "$bg_pid" 2>/dev/null || true
  [[ "$p_out" == OK\ * ]] || return 1

  toml_tool pause "$testconf" 1 || return 1
  [[ "$(toml_count "$testconf")" == 1 ]] || return 1
  [[ "$(toml_tool paused-count "$testconf")" == 1 ]] || return 1
  mapfile -d '' -t paused_test_fields < <(toml_tool paused-list "$testconf")
  [[ "${paused_test_fields[0]}" == "香港线路" ]] || return 1
  toml_tool resume "$testconf" 1 || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1
  [[ "$(toml_tool paused-count "$testconf")" == 0 ]] || return 1
  local legacy_conf="$tmp/legacy.toml" legacy_data="$tmp/endpoints.dat"
  printf '[network]\nuse_udp = false\n' > "$legacy_conf"
  printf '[::]:10081|203.0.113.10:10081\n' > "$legacy_data"
  toml_tool append-legacy "$legacy_conf" "$legacy_data" >/dev/null || return 1
  [[ "$(toml_count "$legacy_conf")" == 1 ]] || return 1
  [[ "$AUTO_UPDATE_TIME" == "04:30" ]] || return 1
  local sha_sample="$tmp/sample.txt" calc_sha
  printf 'realmm-sha-test\n' > "$sha_sample"
  calc_sha="$(file_sha256 "$sha_sample")"
  [[ "$calc_sha" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s  sample.txt\n' "$calc_sha" > "${sha_sample}.sha256"
  verify_script_sha256 "$sha_sample" 1 "file://${sha_sample}.sha256" || return 1
  printf '0000000000000000000000000000000000000000000000000000000000000000  sample.txt\n' > "${sha_sample}.sha256"
  if verify_script_sha256 "$sha_sample" 1 "file://${sha_sample}.sha256" >/dev/null 2>&1; then return 1; fi
  # 云平台实例元数据地址必须被拦截
  local meta_conf="$tmp/meta_ip.toml" meta_host_conf="$tmp/meta_host.toml"
  printf '[[endpoints]]\nlisten = "0.0.0.0:10081"\nremote = "169.254.169.254:80"\n' > "$meta_conf"
  if toml_validate "$meta_conf" >/dev/null 2>&1; then return 1; fi
  printf '[[endpoints]]\nlisten = "0.0.0.0:10081"\nremote = "metadata.google.internal:80"\n' > "$meta_host_conf"
  if toml_validate "$meta_host_conf" >/dev/null 2>&1; then return 1; fi

  local red_out
  red_out="$(printf 'IPv4: 203.0.113.10 | IPv6: 2001:db8::10\nremote = "sub.example.com:443"\npassword=mysecret\napi_key = "ak_123"\naccess_token = "tok_456"\nclient_secret = '\''cs_789'\''\nprivate_key = "pk_abc"\nauthorization: Bearer jwt_xyz\nsysctl net.ipv6.conf.all.forwarding = 1\nlisten = "0.0.0.0:10081"\n' | redact_diag_text)"
  [[ "$red_out" == *"203.0.x.x"* && "$red_out" == *"2001:0db8:x:x::xxxx"* && "$red_out" == *"***.com:443"* && "$red_out" == *'password="***"'* && "$red_out" == *'api_key="***"'* && "$red_out" == *'access_token="***"'* && "$red_out" == *'client_secret="***"'* && "$red_out" == *'private_key="***"'* && "$red_out" == *'authorization:"***"'* && "$red_out" == *"net.ipv6.conf.all.forwarding"* && "$red_out" == *"0.0.0.0:10081"* ]] || return 1
  show_usage | grep -q -- '--update-auto' || return 1
  show_usage | grep -q -- 'auto-update' || return 1
  echo "自检通过：TOML 校验、行尾注释表头保护、meta/log-level、增删改查、暂停/恢复、端口冲突、TCP 诊断、代理前缀、自动更新及旧版导入均正常。"
}

# ---------- Main ----------
case "${1:-}" in
  --help|-h|help)
    show_usage
    exit 0
    ;;
  --version|-v)
    echo "Realmm $VERSION"
    exit 0
    ;;
  --self-test)
    if ! toml_module_available; then echo "自检需要 Python tomllib 或 tomli"; exit 2; fi
    test_dir="$(mktemp -d /tmp/realmm-selftest.XXXXXX)" || exit 1
    self_test "$test_dir"
    rc=$?
    rm -rf "$test_dir"
    exit "$rc"
    ;;
  --update|update)
    update_script
    exit $?
    ;;
  --update-auto)
    update_script --auto
    exit $?
    ;;
  auto-update)
    case "${2:-status}" in
      on|enable)
        enable_auto_update
        exit $?
        ;;
      off|disable)
        disable_auto_update
        exit $?
        ;;
      status)
        show_auto_update_status
        exit 0
        ;;
      *)
        err "未知 auto-update 参数：${2:-}（支持 on / off / status）"
        exit 2
        ;;
    esac
    ;;
  list)
    ensure_toml_parser || exit 1
    list_rules
    exit $?
    ;;
  status)
    show_status
    exit $?
    ;;
  test)
    ensure_toml_parser || exit 1
    test_rules
    exit $?
    ;;
  apply)
    refuse_if_legacy && exit 1
    ensure_toml_parser || exit 1
    [[ -s "$CONF" ]] || { err "配置文件不存在：$CONF"; exit 1; }
    bkp="$(backup_config)" || { err "备份失败"; exit 1; }
    apply_config "$bkp"
    exit $?
    ;;
  fw-sync)
    ensure_toml_parser || exit 1
    fw_sync_config
    ok "防火墙规则已同步"
    exit 0
    ;;
  diag)
    if [[ "${2:-}" == "--raw" ]]; then
      show_ai_diagnostics --raw
    else
      show_ai_diagnostics --redact
    fi
    exit 0
    ;;
  "")
    ;;
  *)
    err "未知子命令：$1"
    show_usage
    exit 2
    ;;
esac

install_manager
ensure_tools || warn "TOML 解析依赖未就绪；请先安装 Python 3.11+ 或 tomli。"

while true; do
  header
  echo "${B}【规则管理】${N}"
  echo "  1) 查看规则与入口地址       2) 添加转发规则"
  echo "  3) 修改转发规则             4) 规则改名"
  echo "  5) 暂停 / 恢复规则          6) 删除转发规则"
  echo "  7) UDP 转发开关"
  echo "${B}【诊断与日志】${N}"
  echo "  8) 综合连通性测试           9) 服务状态与日志"
  echo " 10) 生成 AI 排障摘要        11) 日志级别与清理"
  echo "${B}【配置与备份】${N}"
  echo " 12) 查看完整 config.toml    13) 编辑完整 config.toml"
  echo " 14) 导入 AI 生成配置        15) 导出当前配置"
  echo " 16) 校验并应用配置          17) 从配置备份恢复"
  echo "${B}【服务与安装】${N}"
  echo " 18) 安装 / 更新 Realm       19) 启动 Realm"
  echo " 20) 停止 Realm              21) 重启 Realm"
  echo " 22) 更新脚本 / 自动更新     23) 迁移旧版 /opt/realm"
  echo " 24) 卸载新版 Realm           0) 退出"
  echo "${B}------------------------------------------------${N}"
  if ! read -r -p '请选择 [0-24]：' choice; then echo; exit 0; fi
  echo
  case "$choice" in
    1) list_rules ;;
    2) add_rule ;;
    3) edit_rule ;;
    4) rename_rule ;;
    5) manage_rule_state ;;
    6) delete_rule ;;
    7) toggle_udp ;;
    8) test_rules ;;
    9) show_status ;;
    10) show_ai_diagnostics ;;
    11) manage_logs ;;
    12) view_config ;;
    13) edit_config ;;
    14) import_config ;;
    15) export_config ;;
    16) validate_apply_menu ;;
    17) restore_config ;;
    18) install_realm ;;
    19) start_realm ;;
    20) stop_realm ;;
    21) restart_realm ;;
    22) manage_script_update ;;
    23) migrate_legacy ;;
    24) uninstall_realm ;;
    0) echo '再见'; exit 0 ;;
    *) warn '无效选项' ;;
  esac
  pause
 done
