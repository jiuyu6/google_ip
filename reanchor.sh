#!/bin/bash
# ============================================================
#  ip-reanchor 一体化运维脚本  (for jiuyu6/google_ip)
#
#  作者署名 / 分工
#    原项目引擎（google_ip / ip-reanchor / reanchor.py）：
#        alexliyu7352（原作者）及其贡献者
#        —— 本脚本不修改、不改写、不替代其中任何逻辑，一律原样调用
#    本文件（reanchor.sh：面板与部署封装）：
#        jiuyu6
#        —— 只负责"把已有能力汇总成面板显示"，以及部署、区域比对、日志、
#           卸载这几项外围操作；探针、判定、矫正全部沿用原项目
#    许可：与原项目保持一致（以原仓库 LICENSE 为准）
# ============================================================
#  基于原作者项目的运维面板：reanchor.py 等核心逻辑原样调用，本脚本只加
#  部署 / 巡检 / 校验 / 卸载这一层，不修改、不替代原项目。
# ------------------------------------------------------------
#  一个脚本管完：部署 / 巡检面板 / 区域校验 / 日志 / 手动跑一轮 /
#  清空统计 / 原库命令直通 / 卸载。仓库自带的 reanchor.py 逻辑不改，
#  所有探测与矫正都走仓库官方命令。
#
#  用法：
#    bash reanchor.sh            交互菜单（数字 1-8）
#    bash reanchor.sh setup      重新走配置向导（会逐项提问）
#    bash reanchor.sh fix        只重建 m / c / l 三个命令（不提问、不联网）
#    bash reanchor.sh about      关于：脚本作用 / 面板作者 / 引擎作者 / 版本
#    bash reanchor.sh check      巡检面板（只读，归属过期会自动刷一次）
#    bash reanchor.sh deploy     部署 / 更新
#    bash reanchor.sh verify     区域校验（按出口 IP 比对 region）
#    bash reanchor.sh log        查看日志
#    bash reanchor.sh run        手动跑一轮（带并发保护）
#    bash reanchor.sh clear      清空判定统计
#    bash reanchor.sh cmd "regions"   直接执行原库命令
#    bash reanchor.sh uninstall  卸载
#
#  首次安装会做三件事（都可自动，不用手填）：
#    1) 协议族质检：统计公网地址（内网 / docker 桥已排除）+ 出口连通性
#    2) 送中检测：curl 直接问 Google，看这一路出口在 Google 眼里算不算中国
#    3) 按检测结果自动选定 --ip-version（哪一路送中就养哪一路），
#       区域代码按出口城市自动匹配官方 regions.json（不在名单的地区会明确拦停）
#
#  部署后可直接使用的 shell 命令：
#    m  主菜单    c  巡检面板    l  运行日志
#    （由本脚本生成在 /usr/local/bin，卸载时自动清除）
#
#  依赖：bash 4+ / git / crontab / curl / python3；仓库侧用 uv 管理依赖。
#
#  安全与边界：
#    - 巡检面板只读本地文件，仅在归属缓存过期时联网查一次 IP 归属；
#    - 区域校验会联网查询出口 IP 归属（ip-api.com，免费版有限频）；
#    - 不修改仓库任何逻辑，不写入官方状态目录以外的内容。
#
#  免责声明：仅用于自有服务器出口 IP 的区域画像观察与自查，
#            请遵守目标站点的服务条款与当地法律法规。
# ============================================================

set -u

# ---------------- 版本 ----------------
VERSION="v1.8"                      # 面板 / 脚本版本号，显示在横幅与巡检页标题

# ---------------- 可修改配置 ----------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
CONF="$SCRIPT_DIR/reanchor.conf"      # 首次安装时生成，之后一直复用

# 默认值（配置文件或环境变量会覆盖它们）
REPO_DIR="/root/google_ip"          # 安装目录：git clone 出来的那个文件夹（下面会自动识别）
DATA_DIR="$HOME/.ip-reanchor"       # 数据目录（与官方一致）
REGION="US-San_Jose"                # 目标区域（格式：国家码-城市，空格用下划线）
CRON_STEP="20"                      # 每 N 分钟一轮
IP_VERSION=""                       # 双栈机器填 4 或 6（对应官方 --ip-version），单栈留空
BIND_IP=""                          # 多 IP 机器锁出网口（对应官方 --bind），单 IP 留空
REPO_URL="https://github.com/jiuyu6/google_ip"   # 拉取源（改这里即可换仓库）
UV_BIN="${UV_BIN:-}"                 # uv 路径；留空＝自动探测（PATH 与常见安装位置），都没有才退 python3
UV_INDEX="${UV_INDEX:-}"           # uv 装包用的索引；留空＝官方 PyPI，同步成功后会写回这里锁定
ASSUME_YES="${ASSUME_YES:-0}"         # 1=不再逐项确认（auto -y 时置 1）
NET_STAT="${NET_STAT:-1}"             # 1=匿名上报计数（只发/只取数字，不含任何主机信息）；0=完全关闭
NET_NS="jiuyu6-reanchor"              # 全网计数器命名空间
WRAPPER_BIN="/usr/local/bin/ipr"    # 系统快捷入口（任意目录敲 ipr 进菜单）
GEO_API="http://ip-api.com/json/?fields=status,countryCode,city,timezone,query,lat,lon"

# 菜单快捷键默认值（数字 0-8 是固定选项，快捷键不要和数字冲突）
# 实际生效值以 $CONF（/root/reanchor.conf）为准——安装向导会问一遍并写进去，
# 想改：bash reanchor.sh setup，或直接编辑那个 conf 文件；这里只作为没有配置时的兜底
HOTKEY_PANEL="m"                    # 直接看面板（shell 里的 c 命令也是面板）
HOTKEY_LOG="l"                      # 看日志
HOTKEY_VERIFY="v"                   # 区域校验
HOTKEY_QUIT="q"                     # 退出

# 读取上次安装写下的配置；环境变量优先级最高
[ -f "$CONF" ] && . "$CONF"
[ -n "${REANCHOR_REPO:-}" ] && REPO_DIR="$REANCHOR_REPO"
[ -n "${REANCHOR_HOME:-}" ] && DATA_DIR="$REANCHOR_HOME"
# 老配置里菜单面板键是 c，与 shell 命令 c 重复；自动改成 m
if [ "${HOTKEY_PANEL:-}" = "c" ]; then
  HOTKEY_PANEL="m"
  if [ -f "$CONF" ]; then
    sed -i 's|^HOTKEY_PANEL=.*|HOTKEY_PANEL="m"|' "$CONF" 2>/dev/null
  fi
fi
# -------------------------------------------

# uv 自动探测：配置/环境变量写死的 → PATH → 常见安装位置。
# 只决定“用哪个 uv”，命令写法仍严格照官方：uv sync / uv run python reanchor.py …
detect_uv() {
  local c
  UV_RESOLVED=""
  if [ -n "${UV_BIN:-}" ] && [ -x "$UV_BIN" ]; then UV_RESOLVED="$UV_BIN"; return 0; fi
  c="$(command -v uv 2>/dev/null)" || c=""
  if [ -n "$c" ] && [ -x "$c" ]; then UV_RESOLVED="$c"; return 0; fi
  for c in "$HOME/.local/bin/uv" /root/.local/bin/uv /usr/local/bin/uv \
           /usr/bin/uv /root/.cargo/bin/uv /snap/bin/uv; do
    if [ -x "$c" ]; then UV_RESOLVED="$c"; return 0; fi
  done
  return 1
}
UV_RESOLVED=""
detect_uv || true

# 索引：锁定的值优先；空着就用官方 PyPI。写进环境变量，uv 子命令（含 cron 里的 uv run）都吃这个
if [ -n "${UV_INDEX:-}" ]; then
  export UV_DEFAULT_INDEX="$UV_INDEX"
  export UV_INDEX_URL="$UV_INDEX"
fi

# 按顺序试索引，第一个成功的锁进配置（官方 → 清华 → 阿里云）
UV_INDEX_CANDIDATES="https://pypi.org/simple https://pypi.tuna.tsinghua.edu.cn/simple https://mirrors.aliyun.com/pypi/simple"
uv_sync() {
  [ -n "${UV_RESOLVED:-}" ] && [ -x "$UV_RESOLVED" ] || return 1
  [ -d "$REPO_DIR" ] || return 1
  mkdir -p "$DATA_DIR" 2>/dev/null
  local log idx rc tried=""
  log="$DATA_DIR/uv-sync.log"
  for idx in ${UV_INDEX:-} $UV_INDEX_CANDIDATES; do
    case " $tried " in *" $idx "*) continue ;; esac
    tried="$tried $idx"
    ( cd "$REPO_DIR" && UV_DEFAULT_INDEX="$idx" UV_INDEX_URL="$idx" \
        UV_HTTP_TIMEOUT=30 "$UV_RESOLVED" sync ) >"$log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
      UV_INDEX="$idx"
      export UV_DEFAULT_INDEX="$idx" UV_INDEX_URL="$idx"
      ok "uv sync 完成（索引 ${idx}，已锁定）"
      write_conf >/dev/null 2>&1 || true
      return 0
    fi
    [ "$idx" != "$(printf '%s' "${UV_INDEX_CANDIDATES}" | awk '{print $1}')" ] && \
      warn "索引 ${idx} 失败（退出码 ${rc}），换下一个"
  done
  warn "所有索引都没成功，最后一次输出（完整日志：$log）："
  tail -n 8 "$log" 2>/dev/null | sed 's/^/     /'
  return 1
}

SCRIPT_NAME="$(basename "$0")"
LOG="$DATA_DIR/reanchor.log"          # 官方脚本自己写的运行日志
LEGACY_LOG="$DATA_DIR/cron.log"       # 旧版重定向产生的日志（兼容读取）
HIST="$DATA_DIR/probe_history.jsonl"
GEOF="$DATA_DIR/geo_check.txt"

# 快捷键统一转小写后比较，大小写都能用
lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
HOTKEY_PANEL="c"; HOTKEY_LOG="l"; HOTKEY_VERIFY="v"; HOTKEY_QUIT="q"

# ---------------- 配色 ----------------
if [ -t 1 ]; then
  P=$'\033[38;5;141m'      # 亮紫
  B=$'\033[1;38;5;39m'     # 亮蓝
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'
  DIM=$'\033[2m'; BD=$'\033[1m'; N=$'\033[0m'
  HL=$'\033[1;30;43m'     # 黄底黑字：关键值高亮
  HL2=$'\033[1;30;46m'    # 青底黑字：次要高亮
else
  P=; B=; R=; G=; Y=; C=; DIM=; BD=; N=; HL=; HL2=
fi

SEP="${DIM}────────────────────────────────────────────────────${N}"

# ---------------- 通用输出 ----------------
hr()    { printf '  %s\n' "$SEP"; }
title() { printf '\n  %s%s%s\n' "$B" "$1" "$N"; }
ok()    { printf '  %s[OK]%s   %s\n' "$G" "$N" "$1"; }
warn()  { printf '  %s[警告]%s %s\n' "$Y" "$N" "$1"; }
err()   { printf '  %s[失败]%s %s\n' "$R" "$N" "$1"; }
note()  { printf '  %s%s%s\n' "$DIM" "$1" "$N"; }

pause() {
  local a="" rrc=0
  printf '\n'
  printf '  %s按任意键返回主菜单，0 / q 退出%s ' "$DIM" "$N"
  read -rn1 a 2>/dev/null || rrc=$?
  [ "$rrc" -gt 128 ] && { printf '\n\n  已退出（配置不受影响）\n\n'; exit 0; }
  case "$a" in
    0|q|Q) printf '\n  已退出\n\n'; exit 0 ;;
  esac
  printf '\n'
}

# 交互确认，默认否；非交互环境自动取默认值，不会挂住
confirm() {
  local prompt="$1" def="${2:-n}" ans hint
  if [ ! -t 0 ]; then
    [ "$def" = "y" ] && return 0 || return 1
  fi
  case "$def" in
    y|Y) hint="直接回车 = 是，输入 n = 否" ;;
    *)   hint="直接回车 = 否，输入 y = 是" ;;
  esac
  # 单独成行打印，避免和上一段输出挤在一起看起来像卡住
  printf '\n  %s%s%s\n' "$Y" "$prompt" "$N"
  printf '  %s（%s）%s [%s]: ' "$DIM" "$hint" "$N" "$def"
  # 单键响应，不用敲回车；回车 = 默认值
  ans=""
  IFS= read -r ans 2>/dev/null || ans=""
  ans="$(printf '%s' "$ans" | tr -d ' \t\r\n')"
  ans="${ans:0:1}"
  [ -z "$ans" ] && ans="$def"
  printf '\n'
  case "$ans" in y|Y|yes|YES) printf '  %s→ 是%s\n' "$DIM" "$N"; return 0 ;;
                 *)           printf '  %s→ 否%s\n' "$DIM" "$N"; return 1 ;; esac
}

# 交互确认的薄封装：-y / ASSUME_YES=1 时一律放行
ask_ok() { [ "${ASSUME_YES:-0}" = "1" ] && return 0; confirm "$1" y; }

# ---------------- 首次配置（安装时一次问完，写进 reanchor.conf） ----------------
ask_var() {
  local __var="$1" __label="$2" __cur __ans
  __cur="${!__var}"
  printf '  %s [%s]: ' "$__label" "${__cur:-空}" >&2
  read -r __ans 2>/dev/null || __ans=""
  [ -n "$__ans" ] && printf -v "$__var" '%s' "$__ans"
  return 0
}

write_conf() {
  mkdir -p "$SCRIPT_DIR" 2>/dev/null
  {
    printf '# reanchor.sh 配置文件（首次安装生成，直接改这里也可以）\n'
    printf '# 生成时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'REPO_DIR="%s"\n'      "$REPO_DIR"
    printf 'DATA_DIR="%s"\n'      "$DATA_DIR"
    printf 'REGION="%s"\n'        "$REGION"
    printf 'CRON_STEP="%s"\n'     "$CRON_STEP"
    printf 'IP_VERSION="%s"\n'    "$IP_VERSION"
    printf 'BIND_IP="%s"\n'       "$BIND_IP"
    printf 'UV_INDEX="%s"\n'        "$UV_INDEX"
    printf 'NET_STAT="%s"\n'       "$NET_STAT"
    printf 'HOTKEY_PANEL="%s"\n'  "$HOTKEY_PANEL"
    printf 'HOTKEY_LOG="%s"\n'    "$HOTKEY_LOG"
    printf 'HOTKEY_VERIFY="%s"\n' "$HOTKEY_VERIFY"
    printf 'HOTKEY_QUIT="%s"\n'   "$HOTKEY_QUIT"
  } > "$CONF" 2>/dev/null
  [ -f "$CONF" ]
}

# 首次安装时的项目说明
# ---------------- 关于 ----------------
# 说明本脚本做什么、面板谁做的、引擎谁写的（菜单里按 a，或 bash reanchor.sh about）
do_about() {
  printf '\n'
  printf '  %s╔══════════════════════════════════════════════╗%s\n' "$P" "$N"
  printf '  %s║      关于  reanchor.sh  版本 %s%s            %s║%s\n' "$P" "$VERSION" "$N" "$P" "$N"
  printf '  %s╚══════════════════════════════════════════════╝%s\n' "$P" "$N"
  printf '\n'

  printf '  %s它是干什么的%s\n' "$BD$C" "$N"
  printf '    出口 IP 被 Google 判成中国大陆（俗称"送中"）之后，官方项目\n'
  printf '    google_ip / ip-reanchor 会用目标城市的语言、坐标、热搜词持续\n'
  printf '    喂回去，把判定一点点拉回目标地区。它平时只是一个 cron 任务，\n'
  printf '    所以这个脚本把"看不见的那层"补上：部署向导、只读巡检面板、\n'
  printf '    区域校验、日志、手动跑一轮、卸载——一条命令看完全部状态。\n'
  printf '\n'

  printf '  %s谁写的%s\n' "$BD$C" "$N"
  printf '    %s引擎（探针 / 判定 / 矫正）%s\n' "$DIM" "$N"
  printf '        alexliyu7352    google_ip / ip-reanchor 原作者\n'
  printf '        %s本脚本不修改、不改写、不替代其中任何逻辑，一律原样调用%s\n' "$DIM" "$N"
  printf '    %s面板与部署封装（本文件）%s\n' "$DIM" "$N"
  printf '        %sjiuyu6%s          只负责把已有能力汇总成面板显示，\n' "$BD" "$N"
  printf '                        外加部署 / 区域比对 / 日志 / 卸载\n'
  printf '\n'

  printf '  %s版本与来源%s\n' "$BD$C" "$N"
  printf '    版本号      %s%s%s%s（仅作版本标识，不是功能名）%s\n' "$C$BD" "$VERSION" "$N" "$DIM" "$N"
  printf '    引擎仓库    %s%s%s\n' "$C" "${REPO_URL:-https://github.com/jiuyu6/google_ip}" "$N"
  printf '    安装目录    %s%s%s\n' "$C" "${REPO_DIR:-/root/google_ip}" "$N"
  printf '    配置        %s%s%s\n' "$C" "$CONF" "$N"
  printf '    数据        %s%s%s（reanchor.log / probe_history.jsonl）\n' "$C" "${DATA_DIR:-$HOME/.ip-reanchor}" "$N"
  printf '    许可        与原项目一致，以原仓库 LICENSE 为准\n'
  printf '\n'

  printf '  %s使用统计%s\n' "$BD$C" "$N"
  printf '    %sbash %s stats%s          本机次数（精确）+ 全网部署/运行次数（匿名计数）\n' "$C" "$SCRIPT_NAME" "$N"
  printf '    %s本机明细写在 %s，只是本地文件；全网只发一个 HTTP GET，不带主机信息%s\n' "$DIM" "$USAGE_LOG" "$N"
  printf '    %s不想参与：编辑 %s 把 NET_STAT 改成 0%s\n' "$DIM" "$CONF" "$N"
  printf '\n'

  printf '  %s卸载与重装%s\n' "$BD$C" "$N"
  printf '    %sbash %s uninstall%s  一次确认后全清：cron、进程、m/c/l、别名、配置、数据、引擎\n' "$C" "$SCRIPT_NAME" "$N"
  printf '    %s脚本本体保留不删%s，重装直接再跑一遍：%sbash %s%s\n' "$DIM" "$N" "$C" "$SCRIPT_NAME" "$N"
  printf '    要换最新版：%scurl -fL# -o %s "%s/raw/main/reanchor.sh" && chmod +x %s && %s%s\n' \
    "$C" "$SCRIPT_NAME" "${REPO_URL:-https://github.com/jiuyu6/google_ip}" "$SCRIPT_NAME" "$SCRIPT_NAME" "$N"
  printf '\n'

  printf '  %s常用命令%s\n' "$BD$C" "$N"
  printf '    %sm%s 主菜单   %sc%s 巡检面板   %sl%s 日志\n' \
    "$G$BD" "$N" "$G$BD" "$N" "$G$BD" "$N"
  printf '    本页随时可看：%sbash %s about%s\n' "$C" "$SCRIPT_NAME" "$N"
  printf '\n'
  printf '  %s仅用于自有服务器出口 IP 自查，请遵守目标站点条款。%s\n' "$DIM" "$N"
  printf '\n'
}

show_intro() {
  printf '\n'
  printf '  %s══════════════════════════════════════════════%s\n' "$P" "$N"
  printf '  %s ip-reanchor · Google「送中」拉回工具%s\n' "$BD$P" "$N"
  printf '  %s══════════════════════════════════════════════%s\n' "$P" "$N"
  printf '\n'

  printf '  %s这个工具在做什么%s\n' "$BD$C" "$N"
  printf '    VPS 的出口 IP 被 Google 判成中国大陆（俗称送中）之后，\n'
  printf '    用目标城市的语言、坐标、当天热搜词长期喂回去，\n'
  printf '    把 Google 的行为判定一点点拉回目标地区。\n'
  printf '\n'

  printf '  %s它怎么跑%s\n' "$BD$C" "$N"
  printf '    每 20 分钟唤醒一轮，每轮 5–8 个动作（搜索 / 新闻 / 地图…）\n'
  printf '    动作间隔 45–75 秒，Cookie 跨轮复用，维持同一个「本地住户」\n'
  printf '    每轮结束自动跑三路探针，结果追加进 probe_history.jsonl\n'
  printf '\n'

  printf '  %s这个脚本负责什么%s\n' "$BD$C" "$N"
  printf '    部署（拉取 / 依赖 / 定时任务）、状态面板、区域校验、卸载\n'
  printf '    面板是纯只读的，不碰 reanchor.py 的任何运行逻辑\n'
  printf '\n'

  printf '  %s部署前必读%s\n' "$BD$R" "$N"
  printf '    1. 别把这个 IP 给手机当 VPN / 代理出口，手机的真实定位会把信号冲掉\n'
  printf '    2. 先提交 Google IP 更正表单保底，再挂 cron，两条线并行\n'
  printf '       support.google.com/websearch/workflow/9308722\n'
  printf '    3. 整个网段都被送中的，拉不回来，直接换 IP 或换机房\n'
  printf '    4. 效果以周为单位观察，别看单日数据\n'
  printf '\n'
  printf '  %s作者署名%s\n' "$BD$C" "$N"
  printf '    原引擎（google_ip / ip-reanchor）  %salexliyu7352%s  %s原作者，逻辑原样调用、未修改%s\n' \
    "$C$BD" "$N" "$DIM" "$N"
  printf '    本面板与部署封装（reanchor.sh）    %sjiuyu6%s  %s版本 %s%s\n' \
    "$C$BD" "$N" "$DIM" "$VERSION" "$N"
  printf '\n'

  printf '  %s────────────────────────────────────────────────────%s\n' "$DIM" "$N"
  printf '  %s按任意键开始配置，Ctrl+C 退出%s\n' "$DIM" "$N"
  printf '\n'
  if [ -t 0 ]; then read -rn1 _ 2>/dev/null || true; printf '\n'; fi
}

# 探测本机出口协议族可用性：输出 "v4状态|v6状态"（yes/no）
# 本机分配的地址数（不代表能出网）
# 列出本机公网地址（按协议族；已排除内网/回环/链路本地/docker 桥）
public_ips() {
  local fam="$1" list a
  if command -v ip >/dev/null 2>&1; then
    list="$(ip -o -"$fam" addr show scope global 2>/dev/null | \
            awk '{ for (i=1;i<=NF;i++) if ($i=="inet"||$i=="inet6") { print $(i+1); break } }' | \
            cut -d/ -f1)"
  elif command -v ifconfig >/dev/null 2>&1; then
    if [ "$fam" = 4 ]; then
      list="$(ifconfig 2>/dev/null | awk '/inet /{print $2}' | sed 's/addr://')"
    else
      list="$(ifconfig 2>/dev/null | awk '/inet6 /{print $2}' | sed 's/addr://' | cut -d/ -f1)"
    fi
  fi
  for a in $list; do
    [ -n "$a" ] && is_public_ip "$a" && printf '%s\n' "$a"
  done
}

addr_count() {
  public_ips "$1" | wc -l | tr -d ' '
}

# 判断一个地址是不是公网地址（排除私网/回环/链路本地/保留段）
is_public_ip() {
  local a="$1"
  case "$a" in
    *:*)
      # IPv6
      case "$a" in
        ::1|::|"")                      return 1 ;;
        [fF][cCdD][0-9a-fA-F]*:*)       return 1 ;;   # ULA fc00::/7
        [fF][eE][89abAB][0-9a-fA-F]*:*) return 1 ;;   # fe80::/10 链路本地
        [fF][fF][0-9a-fA-F]*:*)         return 1 ;;   # 组播
        ::[fF][fF][fF][fF]:*|::[fF][fF][fF][fF]:*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
    *)
      # IPv4
      case "$a" in
        0.*|127.*|169.254.*|192.168.*|10.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[0-2][0-9].*) return 1 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1 ;;
        192.0.2.*|198.18.*|198.19.*|198.51.100.*|203.0.113.*|22[4-9].*|2[3-5][0-9].*) return 1 ;;
        *.*.*.*) return 0 ;;
        *) return 1 ;;
      esac
      ;;
  esac
}

# 校验探测点回来的到底是不是一个 IP（防止拿到错误页/代理报错也当成功）
looks_like_ip() {
  local x
  x="$(printf '%s' "$1" | tr -d ' \r\n\t')"
  [ -z "$x" ] && return 1
  case "$x" in
    *:*)
      case "$x" in *[!0-9a-fA-F:]*) return 1 ;; esac
      printf '%s' "$x"; return 0
      ;;
  esac
  case "$x" in
    [0-9]*.[0-9]*.[0-9]*.[0-9]*)
      case "$x" in *[!0-9.]*) return 1 ;; esac
      printf '%s' "$x"; return 0
      ;;
  esac
  return 1
}

# 出口探测：真的能不能从这一族出去（逐个探测点报进度，单点 4 秒超时）
egress_ok() {
  local fam="$1" u host ip
  command -v curl >/dev/null 2>&1 || { printf '    没有 curl，跳过出口测试\n' >&2; return 1; }
  if [ "$fam" = 4 ]; then
    for u in https://api.ipify.org https://ipv4.icanhazip.com; do
      host="${u#https://}"
      printf '      · 试 %s ... ' "$host" >&2
      ip="$(looks_like_ip "$(curl -4 -s --max-time 4 "$u" 2>/dev/null)")" || ip=""
      if [ -n "$ip" ]; then printf '通（%s）\n' "$ip" >&2; return 0; fi
      printf '不通（超时或无有效回应）\n' >&2
    done
  else
    for u in https://api64.ipify.org https://ipv6.icanhazip.com; do
      host="${u#https://}"
      printf '      · 试 %s ... ' "$host" >&2
      ip="$(looks_like_ip "$(curl -6 -s --max-time 4 "$u" 2>/dev/null)")" || ip=""
      if [ -n "$ip" ]; then printf '通（%s）\n' "$ip" >&2; return 0; fi
      printf '不通（超时或无有效回应）\n' >&2
    done
  fi
  return 1
}

# 输出：本机v4数|本机v6数|v4出网 yes/no|v6出网 yes/no
# 每一步都往 stderr 报进度，stdio 只给调用方拿结果
ipver_probe() {
  local a4 a6 e4 e6
  printf '      · 统计公网 IPv4 地址（内网/docker 已排除）... ' >&2
  a4="$(addr_count 4)"; printf '%s 个\n' "$a4" >&2

  printf '      · 统计公网 IPv6 地址（内网/docker 已排除）... ' >&2
  a6="$(addr_count 6)"; printf '%s 个\n' "$a6" >&2

  e4="no"; e6="no"
  printf '      · IPv4 出口测试：\n' >&2
  if [ "$a4" -gt 0 ]; then egress_ok 4 && e4="yes"; else printf '      · 没有 v4 地址，跳过\n' >&2; fi

  printf '      · IPv6 出口测试：\n' >&2
  if [ "$a6" -gt 0 ]; then egress_ok 6 && e6="yes"; else printf '      · 没有 v6 地址，跳过\n' >&2; fi

  printf '%s|%s|%s|%s' "$a4" "$a6" "$e4" "$e6"
}

# 安装向导里锁定出口协议族（对应官方 --ip-version 4|6）
# 查一个 IP 的归属国家/城市：输出 国家码|城市（查不到输出 |）
geo_of_ip() {
  local ip="$1" out cc city
  # 1) ipwho.is（含城市，够用）
  out="$(curl -s --max-time 6 "https://ipwho.is/${ip}" 2>/dev/null)"
  cc="$(printf '%s' "$out" | sed -n 's/.*"country_code":"\([A-Za-z]*\)".*/\1/p')"
  city="$(printf '%s' "$out" | sed -n 's/.*"city":"\([^"]*\)".*/\1/p')"
  [ -n "$cc" ] && { printf '%s|%s' "$cc" "$city"; return 0; }

  # 2) api.country.is（只有国家，最轻）
  out="$(curl -s --max-time 6 "https://api.country.is/${ip}" 2>/dev/null)"
  cc="$(printf '%s' "$out" | sed -n 's/.*"country":"\([A-Za-z]*\)".*/\1/p')"
  [ -n "$cc" ] && { printf '%s|' "$cc"; return 0; }

  # 3) ipinfo.io 兜底
  out="$(curl -s --max-time 6 "https://ipinfo.io/${ip}/json" 2>/dev/null)"
  cc="$(printf '%s' "$out" | sed -n 's/.*"country":"\([A-Za-z]*\)".*/\1/p')"
  city="$(printf '%s' "$out" | sed -n 's/.*"city":"\([^"]*\)".*/\1/p')"
  [ -n "$cc" ] && { printf '%s|%s' "$cc" "$city"; return 0; }

  printf '|'
}

# 轻量判定：这一族能不能出网 + 出口 IP 归属哪个国家（几秒钟，不跑官方 probe）
# 输出：状态|IP|国家码|城市
#   状态：UNREACH=出不去  CN=已送中  OK=正常  UNKNOWN=查不到归属
# 判定这一族有没有被 Google 判成中国（轻量：curl 一次 Google，几秒出结果）
# 输出：状态|IP|国家码|来源
#   状态：CN=已送中  OK=正常  BLOCKED=Google 连不上  UNREACH=这一族出不去  UNKNOWN=判不出
#   来源：GOOGLE=Google 自己的判定（跳 hk / GL 字段）  GEO=出口归属兜底
check_family() {
  local fam="$1" ip ua body code gl cc out
  ua='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36'

  if [ "$fam" = 4 ]; then
    ip="$(looks_like_ip "$(curl -4 -s --max-time 5 https://ipv4.icanhazip.com 2>/dev/null)")" || ip=""
  else
    ip="$(looks_like_ip "$(curl -6 -s --max-time 5 https://ipv6.icanhazip.com 2>/dev/null)")" || ip=""
  fi
  [ -z "$ip" ] && { printf 'UNREACH|-|-|-'; return 0; }

  body="/tmp/.reanchor_gl_$$"
  : > "$body" 2>/dev/null

  # 信号 1：直接 curl google.com，大陆 IP 会被带到 google.com.hk
  code="$(curl -"$fam" -sL -o "$body" -w '%{http_code}' --max-time 10 -A "$ua" https://www.google.com/ 2>/dev/null)"
  if grep -qi 'google\.com\.hk\|google\.cn' "$body" 2>/dev/null; then
    rm -f "$body"; printf 'CN|%s|CN|GOOGLE' "$ip"; return 0
  fi

  # 信号 2：YouTube 首页里的 GL 字段就是 Google 认定的地区
  : > "$body" 2>/dev/null
  curl -"$fam" -s -o "$body" --max-time 10 -A "$ua" https://www.youtube.com/ >/dev/null 2>&1
  gl="$(grep -o '"GL":"[A-Z][A-Z]"' "$body" 2>/dev/null | head -1 | sed 's/.*"\([A-Z][A-Z]\)"/\1/')"
  rm -f "$body" 2>/dev/null
  if [ -n "$gl" ]; then
    case "$gl" in
      CN) printf 'CN|%s|CN|GOOGLE' "$ip" ;;
      *)  printf 'OK|%s|%s|GOOGLE' "$ip" "$gl" ;;
    esac
    return 0
  fi

  # 信号 3：Google 没给地区，按出口归属兜底
  out="$(curl -s --max-time 5 "https://api.country.is/${ip}" 2>/dev/null)"
  cc="$(printf '%s' "$out" | sed -n 's/.*"country"[ ]*:[ ]*"\([A-Za-z]*\)".*/\1/p')"
  case "$cc" in
    CN) printf 'CN|%s|CN|GEO' "$ip" ;;
    "") case "$code" in 000|503) printf 'BLOCKED|%s|-|GOOGLE' "$ip" ;; *) printf 'UNKNOWN|%s|-|GEO' "$ip" ;; esac ;;
    *)  printf 'OK|%s|%s|GEO' "$ip" "$cc" ;;
  esac
}

# 给状态配个中文说明
sendzhong_label() {
  case "$1" in
    CN)      printf '送中（Google 判定为中国，要养这一路）' ;;
    OK)      printf '未送中（Google 判定不在中国）' ;;
    BLOCKED) printf '判不出（Google 连不上）' ;;
    UNREACH) printf '出不去（这一族不可达）' ;;
    *)       printf '未测出（拿不到判定）' ;;
  esac
}

# 把 check_family 的结果整理成一行可读输出
summarize_family() {
  local st ip cc src tag
  IFS='|' read -r st ip cc src <<< "$1"
  case "$src" in
    GOOGLE) tag="Google 判定" ;;
    GEO)    tag="出口归属（备用）" ;;
    *)      tag="来源未知" ;;
  esac
  case "$st" in
    CN)      printf '%s出口 %s · %s %s → 判定为中国 → 已送中%s' "$R" "$ip" "$tag" "$cc" "$N" ;;
    OK)      printf '%s出口 %s · %s %s → 不在中国 → 未送中%s' "$G" "$ip" "$tag" "$cc" "$N" ;;
    BLOCKED) printf '%s出口 %s · %s 访问不了，判不出地区%s' "$Y" "$ip" "$tag" "$N" ;;
    UNREACH) printf '%s不可达（这一族发不出去）%s' "$Y" "$N" ;;
    *)       printf '%s出口 %s · %s 查不到地区%s' "$DIM" "$ip" "$tag" "$N" ;;
  esac
}

ask_ipver() {
  local p a4 a6 v4 v6 cur defsel ans OK4 OK6 n4 n6

  # ---------- 第一步：系统质检 ----------
  title "协议族质检"
  note "先查本机分配了什么地址，再试能不能真的出网（不改任何配置）"
  printf '    检测中...\n'
  p="$(ipver_probe)"
  IFS='|' read -r a4 a6 v4 v6 <<< "$p"
  [ "${a4:-0}" -gt 0 ] 2>/dev/null || a4=0
  [ "${a6:-0}" -gt 0 ] 2>/dev/null || a6=0

  n4='不通'; n6='不通'
  [ "$v4" = "yes" ] && n4='通'
  [ "$v6" = "yes" ] && n6='通'

  OK4=0; OK6=0
  [ "$a4" -gt 0 ] && [ "$v4" = "yes" ] && OK4=1
  [ "$a6" -gt 0 ] && [ "$v6" = "yes" ] && OK6=1

  printf '\n'
  printf '    %sIPv4%s  地址 %s 个 · 出口 %s  %s\n' "$BD" "$N" "$a4" "$n4" \
    "$( [ "$OK4" -eq 1 ] && printf '%s→ 质检通过%s' "$G" "$N" || printf '%s→ 质检未通过%s' "$R" "$N" )"
  printf '    %sIPv6%s  地址 %s 个 · 出口 %s  %s\n' "$BD" "$N" "$a6" "$n6" \
    "$( [ "$OK6" -eq 1 ] && printf '%s→ 质检通过%s' "$G" "$N" || printf '%s→ 质检未通过%s' "$R" "$N" )"
  printf '\n'

  if [ "$a6" -eq 0 ]; then
    note "IPv6 未通过原因：本机没有全局 v6 地址（机房没下发），选它跑不起来"
  elif [ "$v6" != "yes" ]; then
    note "IPv6 未通过原因：有地址但出不了网（路由/防火墙/上游未放通 v6）"
  fi
  if [ "$a4" -eq 0 ]; then
    note "IPv4 未通过原因：本机没有全局 v4 地址"
  elif [ "$v4" != "yes" ]; then
    note "IPv4 未通过原因：有地址但出不了网（被墙或 DNS 问题）"
  fi
  [ "$OK4" -eq 1 ] || [ "$OK6" -eq 1 ] || warn "两族质检都没通过，脚本仍可按 v4 强跑，但大概率不成功"

  # ---------- 单栈机器：自动跳过，不用选 ----------
  if [ "$OK4" -eq 1 ] && [ "$OK6" -ne 1 ]; then
    IP_VERSION="4"
    printf '\n'
    ok "本机是单栈 IPv4：已自动首选 IPv4（--ip-version 4），跳过选择"
    [ "$a6" -gt 0 ] && note "v6 有地址但出不了网，暂不作为养护对象"
    note "改完跑一次菜单 1「部署 / 更新」，定时任务会按首选值重写"
    return 0
  fi
  if [ "$OK6" -eq 1 ] && [ "$OK4" -ne 1 ]; then
    IP_VERSION="6"
    printf '\n'
    ok "本机是单栈 IPv6：已自动首选 IPv6（--ip-version 6），跳过选择"
    [ "$a4" -gt 0 ] && note "v4 有地址但出不了网，暂不作为养护对象"
    note "改完跑一次菜单 1「部署 / 更新」，定时任务会按首选值重写"
    return 0
  fi

  # ---------- 双栈机器：直接测送中（不询问）----------
  local s4="UNKNOWN" s6="UNKNOWN" r4 r6
  printf '\n'
  note "用 curl 直接问 Google：这一路的出口在 Google 眼里算不算中国（几秒钟，不写记录）"
  if [ "$OK4" -eq 1 ]; then
    printf '    IPv4 检测 ... '
    r4="$(check_family 4)"; s4="${r4%%|*}"
    printf '%s\n' "$(summarize_family "$r4")"
  else
    printf '    IPv4 无法出网，跳过\n'
  fi
  if [ "$OK6" -eq 1 ]; then
    printf '    IPv6 检测 ... '
    r6="$(check_family 6)"; s6="${r6%%|*}"
    printf '%s\n' "$(summarize_family "$r6")"
  else
    printf '    IPv6 无法出网，跳过\n'
  fi
  printf '\n'
  printf '    判定结果：%sIPv4%s %s    %sIPv6%s %s\n' \
    "$BD" "$N" "$(sendzhong_label "$s4")" "$BD" "$N" "$(sendzhong_label "$s6")"
  case "$s4:$s6" in
    CN:OK) note "结论：v4 送中、v6 正常 → 选 1（首选 IPv4）" ;;
    OK:CN) note "结论：v6 送中、v4 正常 → 选 2（首选 IPv6）" ;;
    CN:CN) note "结论：两边都送中 → 优先修你常用的那一路，一般选 1" ;;
    OK:OK) note "结论：两边都正常，暂不需要养；先提交 Google 更正表单即可" ;;
    *)     note "结论：数据不足，按你实际在用的那一路选" ;;
  esac
  printf '\n'

  # ---------- 第三步：自动选定"哪一路送中养哪一路" ----------
  note "首选协议族（官方 --ip-version）：按上面的送中结果自动选定，不用手选"
  local pick="" reason=""
  case "$s4:$s6" in
    CN:OK) pick="4"; reason="v4 送中、v6 未送中" ;;
    OK:CN) pick="6"; reason="v6 送中、v4 未送中" ;;
    CN:CN) if [ "${IP_VERSION:-}" = "6" ] && [ "$OK6" -eq 1 ]; then
             pick="6"; reason="两边都送中，沿用上次养的 v6"
           else
             pick="4"; reason="两边都送中，默认先养 v4"
           fi ;;
    OK:OK) pick="";  reason="两边都没送中，不需要养" ;;
    *)     pick="";  reason="检测数据不足，先不指定" ;;
  esac
  # 选中的那一路必须质检通过，否则退到另一边
  case "$pick" in
    4) [ "$OK4" -ne 1 ] && { if [ "$OK6" -eq 1 ]; then pick="6"; reason="$reason；但 v4 出不去，改养 v6"; else pick=""; reason="$reason；但两路都出不去"; fi } ;;
    6) [ "$OK6" -ne 1 ] && { if [ "$OK4" -eq 1 ]; then pick="4"; reason="$reason；但 v6 出不去，改养 v4"; else pick=""; reason="$reason；但两路都出不去"; fi } ;;
  esac

  IP_VERSION="$pick"
  if [ -n "$pick" ]; then
    ok "已自动选定：IPv${pick}（--ip-version ${pick}） · ${reason}"
    printf '    这一路的养护对象：%s\n' "$(sendzhong_label "$([ "$pick" = 4 ] && printf %s "$s4" || printf %s "$s6")")"
  else
    note "不指定协议族（不给 --ip-version，跟随系统默认路由） · ${reason}"
  fi
  note "想强制改：编辑 ${CONF} 里 IP_VERSION=\\"4\\" 或 \\"6\\"，再跑菜单 1「部署 / 更新」"
  return 0
}

# 判断一个地址是 v4 还是 v6：输出 4 / 6 / 空
ip_family() {
  local a="$1"
  case "$a" in
    ""|*[!0-9a-fA-F:.]*) printf '' ; return 0 ;;
  esac
  case "$a" in
    *:*) printf '6' ;;
    *.*.*.*) printf '4' ;;
    *) printf '' ;;
  esac
}

# 多 IP 机器锁出网口（官方 --bind）：只有同族地址多于 1 个才问，单一出口自动跳过
ask_bind() {
  local ans fam n4 n6 multi=0
  n4="$(addr_count 4)"; n6="$(addr_count 6)"
  if [ -n "${IP_VERSION:-}" ]; then
    [ "$IP_VERSION" = "4" ] && n6=0 || n4=0
  fi
  [ "${n4:-0}" -gt 1 ] && multi=1
  [ "${n6:-0}" -gt 1 ] && multi=1
  if [ "$multi" -eq 0 ]; then
    # 单一出口：不问，直接跳过
    if [ -n "${BIND_IP:-}" ]; then
      BIND_IP=""
      note "本机出口只有一个，已自动取消 --bind（不用锁网口）"
    fi
    return 0
  fi
  printf '\n'
  note "检测到多个公网出口（IPv4 ${n4} 个 / IPv6 ${n6} 个），需要锁定走哪一个（官方 --bind）"
  # 列出候选（只列公网，内网 / docker 桥不列）
  local pickn="" i=0 cand
  if [ "${IP_VERSION:-}" = "6" ]; then
    for cand in $(public_ips 6); do i=$((i+1)); printf '      %s%d)%s %s\n' "$BD" "$i" "$N" "$cand"; done
  elif [ "${IP_VERSION:-}" = "4" ]; then
    for cand in $(public_ips 4); do i=$((i+1)); printf '      %s%d)%s %s\n' "$BD" "$i" "$N" "$cand"; done
  else
    for cand in $(public_ips 4) $(public_ips 6); do i=$((i+1)); printf '      %s%d)%s %s\n' "$BD" "$i" "$N" "$cand"; done
  fi
  printf '    当前值：%s\n' "${BIND_IP:-（不绑定）}"
  while :; do
    printf '    出口 IP [%s]（填序号 1/2/3… 或直接粘 IP）: ' "${BIND_IP:-跳过}"
    ans=""
    read -r ans 2>/dev/null || ans=""
    [ -z "$ans" ] && break
    case "$ans" in
      -|skip|跳过) BIND_IP=""; break ;;
    esac
    # 允许直接输序号（1、2、3…对应上面列表）
    case "$ans" in
      [0-9]|[0-9][0-9])
        local candlist=""
        case "${IP_VERSION:-}" in
          6) candlist="$(public_ips 6)" ;;
          4) candlist="$(public_ips 4)" ;;
          *) candlist="$(public_ips 4; public_ips 6)" ;;
        esac
        pickn="$(printf '%s\n' "$candlist" | sed -n "${ans}p")"
        if [ -n "$pickn" ]; then
          ans="$pickn"
        else
          warn "没有第 $ans 个候选（上面一共 $(printf '%s\n' "$candlist" | grep -c . ) 个）"
          continue
        fi
        ;;
    esac
    fam="$(ip_family "$ans")"
    if [ -z "$fam" ]; then
      warn "看着不像一个 IP，重填（或输入 - 跳过）"
      continue
    fi
    if [ -n "${IP_VERSION:-}" ] && [ "$fam" != "$IP_VERSION" ]; then
      warn "这个地址是 IPv${fam}，但上面锁的是 IPv${IP_VERSION}，官方会警告两者不一致"
      continue
    fi
    BIND_IP="$ans"
    break
  done
  if [ -n "${BIND_IP:-}" ]; then
    ok "已绑定出口 IP：$BIND_IP（IPv$(ip_family "$BIND_IP")）"
  else
    note "不绑定出口 IP，交给系统默认路由"
  fi
  return 0
}

# 首次安装：按本机出口 IP 自动判断目标区域代码（不手填）
# 查到的出口信息会存成归属缓存，面板/菜单头部之后直接读，不用重复联网
AR_IP=""; AR_CC=""; AR_CITY=""; AR_TZ=""; CC_UNSUPPORTED=0

write_geo_cache() {
  [ -n "${AR_IP:-}" ] && [ -n "${AR_CC:-}" ] || return 1
  mkdir -p "$DATA_DIR" 2>/dev/null
  printf '%s|%s|%s|%s|%s|%s|%s\n' \
    "$(date +%s)" "$AR_IP" "$AR_CC" "${AR_CITY:-?}" "${AR_TZ:-?}" "${REGION:-}" "INSTALL" > "$GEOF" 2>/dev/null
}

auto_region() {
  AR_IP=""; AR_CC=""; AR_CITY=""; AR_TZ=""
  auto_region_detect
  : # 缓存等选完协议族后再写，保证记的是要养护的那一路
  return 0
}

auto_region_detect() {
  local g cc city tz ip lat lon cand out code dist
  note "目标区域：按本机出口 IP 自动判断（官方 regions.json 里的代码，不用手填）"
  printf '    查询出口归属 ... '
  g="$(geo_lookup 2>/dev/null || true)"
  if [ -z "$g" ]; then
    printf '查不到\n'
    warn "出口归属查不到（网络或接口不可达）"
    note "先保留 ${REGION:-US-San_Jose}，部署 / 校验时会再自动核对一次"
    return 0
  fi
  IFS='|' read -r cc city tz ip lat lon <<< "$g"
  printf '%s  %s/%s\n' "${ip:-?}" "${cc:-?}" "${city:-?}"
  AR_IP="${ip:-}"; AR_CC="${cc:-}"; AR_CITY="${city:-}"; AR_TZ="${tz:-}"
  if [ -z "${cc:-}" ]; then
    warn "接口没返回国家码，保留 ${REGION:-US-San_Jose}"
    return 0
  fi

  # 出口所在国家不在官方养护名单里（例如 CN）：只记标记，不在这里退出
  # 送中检测照常跑，跑完在首次安装末尾统一说明
  if ! country_in_list "$cc"; then
    CC_UNSUPPORTED=1
    warn "出口地区不在官方养护名单：${cc} / ${city:-未知}（官方 67 城里没有 ${cc} 的条目）"
    note "先保留 ${REGION:-US-San_Jose}，送中检测照常做，看它实际怎么判"
    return 0
  fi

  # 官方表还没拉下来（新机器第一次装）：先不瞎猜代码，部署完由校验自动修正
  region_exists "US-San_Jose" >/dev/null 2>&1
  if [ $? -eq 2 ]; then
    note "仓库还没拉取，暂时无法核对官方城市表"
    ok "先用 ${REGION:-US-San_Jose}；部署（菜单 1）拉完仓库后会自动校验，对不上会直接改成 ${cc} 的最近城市"
    return 0
  fi

  # 官方表能读到：城市在表里就直接用
  if [ -n "${city:-}" ]; then
    cand="$cc-$(printf '%s' "$city" | tr ' ' '_')"
    if region_exists "$cand"; then
      REGION="$cand"
      ok "目标区域：$REGION（官方表里有 ${city}，直接用）"
      return 0
    fi
  fi

  # 表里没有这个城市 → 取同国最近的官方锚点
  out="$(nearest_region "$cc" "$lat" "$lon" 2>/dev/null || true)"
  if [ -n "$out" ]; then
    code="${out%%|*}"; dist="${out##*|}"
    case "$code" in
      "$cc"-*)
        REGION="$code"
        ok "目标区域：$REGION（官方表没有 ${city:-该城市}，取同国最近锚点，约 ${dist} km）"
        return 0
        ;;
    esac
  fi

  warn "官方 67 个城市里没有 ${cc} 的条目（也没有 ${cc}-${city:-该城市}）"
  note "所以无法按出口位置自动匹配区域代码，保留当前 ${REGION:-US-San_Jose}"
  note "要按实际坐标走：菜单 7 原库命令可用 --lat <纬度> --lon <经度> 模式（官方支持，不要求城市在表内）"
  note "要按城市走：得选官方表里真实存在的代码，比如 US-San_Jose / JP-Tokyo / HK-HongKong"
  return 0
}

first_setup() {
  IN_SETUP=1
  show_intro
  title "首次配置"
  note "直接回车 = 保留方括号里的默认值"
  note "配置会写进：$CONF"
  printf '\n'

  # 安装目录：自动识别，正常情况不提问
  detect_repo || true
  if [ -f "$REPO_DIR/reanchor.py" ]; then
    ok "安装目录：$REPO_DIR  （自动识别，不用填）"
  else
    warn "没找到 reanchor.py 所在目录，请填一下"
    ask_var REPO_DIR "安装目录"
  fi
  auto_region
  ask_var CRON_STEP    "cron 周期（分钟）"
  ask_ipver
  ask_bind
  # 首次安装 + 出口地区不在官方名单 → 送中检测跑完后在这里说明并退出
  if [ "${IN_SETUP:-0}" = "1" ] && [ "${CC_UNSUPPORTED:-0}" = "1" ]; then
    printf '\n'
    err "本机出口地区（${AR_CC:-?} / ${AR_CITY:-未知}）不在官方养护名单内（67 城），本项目不支持该地区"
    note "上面那轮送中检测的结果仅供参考，不写配置、不装定时任务"
    note "换一条海外出口（美/日/港等）再跑本脚本；或用菜单 7 的 --lat/--lon 自行尝试"
    printf '\n'
    exit 3
  fi
  printf '\n'
  if refresh_geo_cache; then
    ok "出口归属已记录：$(cache_brief)（之后面板直接读，不用再查）"
  else
    warn "出口归属暂时查不到，面板会显示未知；之后跑菜单 3 或 5 会自动补上"
  fi
  printf '\n'
  note "shell 命令固定这几个，不用再设："
  printf '      %sm%s 主菜单   %sc%s 巡检面板   %sl%s 日志\n' \
    "$G$BD" "$N" "$G$BD" "$N" "$G$BD" "$N"
  printf '\n'

  if write_conf; then
    ok "已写入 $CONF"
    note "以后想改，直接编辑这个文件，或跑：bash $SCRIPT_NAME setup"
    printf '\n'
    install_wrapper >/dev/null 2>&1 && ok "已装好 shell 命令：m 主菜单 / c 巡检面板 / l 日志"
  else
    warn "写入失败（目录不可写？），本次仍按当前值运行"
  fi
  return 0
}

# 需要时确保有配置：没有就引导一次（非交互环境自动跳过）
ensure_conf() {
  if [ ! -f "$CONF" ]; then
    note "未找到配置文件：这是首次运行，先走一遍安装向导"
    if [ -t 0 ]; then
      first_setup
    else
      note "当前不是交互终端，本次使用默认值（后续可跑 bash $SCRIPT_NAME setup）"
    fi
    return 0
  fi

  # 配置还在，但里面的安装目录已经不在了（比如卸载时删了目录）→ 重新引导
  if [ -n "${REPO_DIR:-}" ] && [ ! -d "$REPO_DIR" ]; then
    warn "配置里的安装目录不存在：$REPO_DIR"
    if [ -t 0 ] && confirm "重新走一遍首次安装向导？" y; then
      first_setup
    fi
  fi
  return 0
}

# ---------------- 运行器 / 区域工具 ----------------
runner() {
  if [ -n "${UV_RESOLVED:-}" ] && [ -x "$UV_RESOLVED" ]; then
    printf '%s run python' "$UV_RESOLVED"
  elif command -v python3 >/dev/null 2>&1; then
    printf 'python3'
  else
    printf 'python'
  fi
}

slug() { printf '%s' "$1" | tr -s ' ' '_' | sed 's/_*$//'; }

# 系统快捷入口：/usr/local/bin/ipr -> bash <脚本绝对路径>
install_wrapper() {
  local target bindir name action desc made=""
  target="$SCRIPT_DIR/$SCRIPT_NAME"
  [ -f "$target" ] || { warn "找不到自身路径，跳过快捷命令创建"; return 1; }
  bindir="${REANCHOR_BIN_DIR:-/usr/local/bin}"
  mkdir -p "$bindir" 2>/dev/null

  # 在 shell 里也能直接用的命令：c（面板）+ 菜单里的快捷键（m/l/v）+ ipr（菜单）
  _put() {   # _put 名字 动作 说明
    local n="$1" a="$2" d="$3" f="$bindir/$1"
    case "$n" in ""|*[!a-zA-Z0-9_]*) return 0 ;; esac
    # 已存在且不是本脚本生成的 → 不覆盖
    if [ -f "$f" ] && ! grep -q "reanchor.sh 快捷" "$f" 2>/dev/null; then
      warn "跳过 $f：已被其它程序占用"
      return 0
    fi
    if cat > "$f" 2>/dev/null <<EOF
#!/bin/sh
# reanchor.sh 快捷命令（$d），由 reanchor.sh 生成；卸载时会自动删除
exec /bin/bash "$target" $a "\$@"
EOF
    then
      chmod 755 "$f" 2>/dev/null
      made="$made $n"
    else
      warn "写入 $f 失败"
    fi
  }

  # 只保留三个：m 主菜单 / c 巡检面板 / l 日志
  _put "m"   ""       "主菜单"
  _put "c"   "c"      "巡检面板"
  _put "l"   "log"    "运行日志"
  # 清掉旧版本留下的 v / ipr 等命令
  local old
  for old in v ipr; do
    if [ -f "$bindir/$old" ] && grep -q "reanchor.sh 快捷" "$bindir/$old" 2>/dev/null; then
      rm -f "$bindir/$old"
    fi
  done

  if [ -n "$made" ]; then
    ok "已安装命令：${made# }  （都在 $bindir，任意目录直接敲即可）"
  else
    warn "命令没写进去，请检查 $bindir 权限"
  fi

  # .bashrc 兜底别名（PATH 里没有 /usr/local/bin 时也能用）
  local rcfile="${HOME:-/root}/.bashrc"
  touch "$rcfile" 2>/dev/null
  sed -i "\|# reanchor.sh：|d" "$rcfile" 2>/dev/null
  {
    printf '%s\n' "alias m='bash \"$target\"'   # reanchor.sh：主菜单"
    printf '%s\n' "alias c='bash \"$target\" c'   # reanchor.sh：巡检面板"
  } >> "$rcfile" 2>/dev/null

  hash -r 2>/dev/null
  if [ -x "$bindir/m" ] && [ -x "$bindir/c" ]; then
    ok "校验通过：$bindir/m 主菜单、$bindir/c 巡检面板（新开终端或 hash -r 后可用）"
  elif [ -x "$bindir/c" ]; then
    ok "校验通过：$bindir/c（新开终端或 hash -r 后即可直接敲 c）"
  else
    note "若提示 command not found：确认 /usr/local/bin 在 PATH 里，或新开一个终端"
  fi
  return 0
}

remove_wrapper() {
  local rcfile bindir f done_any=0 target d n
  target="$SCRIPT_DIR/$SCRIPT_NAME"
  rcfile="${HOME:-/root}/.bashrc"
  if [ -f "$rcfile" ] && grep -q "# reanchor.sh：" "$rcfile" 2>/dev/null; then
    sed -i "\|# reanchor.sh：|d" "$rcfile" 2>/dev/null
    ok "已移除 shell 别名（$rcfile）"; done_any=1
  fi
  # 兜底：早期版本写的 alias 没有注释标记，按「alias m/c/l/v/ipr=…reanchor」整行删
  if [ -f "$rcfile" ] && grep -qE "alias[[:space:]]+(m|c|l|v|ipr)=.*reanchor\.(sh|py)" "$rcfile" 2>/dev/null; then
    sed -i -E "/alias[[:space:]]+(m|c|l|v|ipr)=.*reanchor\.(sh|py)/d" "$rcfile" 2>/dev/null
    ok "已移除早期版本留下的别名（$rcfile）"; done_any=1
  fi
  bindir="${REANCHOR_BIN_DIR:-/usr/local/bin}"

  # 判两个条件之一即认定是本脚本的命令：
  #   1) 文件里有新标记「reanchor.sh 快捷」
  #   2) 文件内容里出现本脚本的绝对路径（早期安装把整份面板灌进 c，没有标记）
  _is_ours() {
    grep -q "reanchor.sh 快捷" "$1" 2>/dev/null && return 0
    grep -qF "$target" "$1" 2>/dev/null && return 0
    return 1
  }

  # 先扫 /usr/local/bin 下所有文件（旧版可能叫 v / ipr / 别的名字）
  for f in "$bindir"/*; do
    [ -f "$f" ] || continue
    if _is_ours "$f"; then
      rm -f "$f" 2>/dev/null && { ok "已删除命令 $f"; done_any=1; }
    fi
  done

  # 再兜底扫 PATH 里其它目录下的 m / c / l / v / ipr（只认指向本脚本的）
  for d in $(printf '%s' "${PATH:-}" | tr ':' ' '); do
    [ -d "$d" ] || continue
    [ "$d" = "$bindir" ] && continue
    for n in m c l v ipr; do
      f="$d/$n"
      [ -f "$f" ] || continue
      if _is_ours "$f"; then
        rm -f "$f" 2>/dev/null && { ok "已删除命令 $f"; done_any=1; }
      fi
    done
  done

  hash -r 2>/dev/null
  [ "$done_any" -eq 0 ] && note "没有需要删除的快捷命令"
  return 0
}

# 面板展示用的协议族标签
ipver_label() {
  case "${IP_VERSION:-}" in
    4) printf 'IPv4（养护这一路 · --ip-version 4）' ;;
    6) printf 'IPv6（养护这一路 · --ip-version 6）' ;;
    *) printf '未锁定（系统自选）' ;;
  esac
  [ -n "${BIND_IP:-}" ] && printf ' · 绑定 %s' "$BIND_IP"
}

# 官方 run 命令参数：run --region X [--ip-version N]
run_args() {
  local a="run --region $REGION"
  [ -n "${IP_VERSION:-}" ] && a="$a --ip-version $IP_VERSION"
  [ -n "${BIND_IP:-}" ]    && a="$a --bind $BIND_IP"
  printf '%s' "$a"
}

# 取实际可读的日志文件（官方 reanchor.log 优先，兼容旧 cron.log）
log_path() {
  if [ -s "$LOG" ] && [ -s "$LEGACY_LOG" ]; then
    if [ "$LOG" -nt "$LEGACY_LOG" ]; then printf '%s' "$LOG"; else printf '%s' "$LEGACY_LOG"; fi
  elif [ -s "$LOG" ]; then
    printf '%s' "$LOG"
  elif [ -s "$LEGACY_LOG" ]; then
    printf '%s' "$LEGACY_LOG"
  else
    printf '%s' "$LOG"
  fi
}

# 配置目录里没有 reanchor.py 时，自动在常见位置找一个并可切换
detect_repo() {
  [ -f "$REPO_DIR/reanchor.py" ] && return 0
  local hits p best=""
  hits="$(find /root /opt /home /srv -maxdepth 5 -name reanchor.py \
          -not -path '*/.git/*' -not -path '*/site-packages/*' 2>/dev/null)"
  [ -z "$hits" ] && return 1
  # 优先选带 .git 的安装目录（git clone 出来的那个）
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    if [ -d "$(dirname "$p")/.git" ]; then
      best="$(dirname "$p")"
      break
    fi
    [ -z "$best" ] && best="$(dirname "$p")"
  done <<EOF
$hits
EOF
  [ -z "$best" ] && return 1
  REPO_DIR="$best"
  return 0
}

repo_state() {
  if [ -f "$REPO_DIR/reanchor.py" ]; then
    printf '%s' "$REPO_DIR"
  elif [ -d "$REPO_DIR/.git" ]; then
    printf '%s（缺 reanchor.py）' "$REPO_DIR"
  else
    printf '%s（不存在）' "$REPO_DIR"
  fi
}

region_from_cron() {
  crontab -l 2>/dev/null | grep 'reanchor.py run' | grep -v '^[[:space:]]*#' | head -n1 \
    | grep -o -- '--region [A-Za-z0-9_-]*' | awk '{print $2}'
}

set_cron_region() {
  local newreg="$1" cur
  cur="$(crontab -l 2>/dev/null)"
  if ! printf '%s\n' "$cur" | grep -q 'reanchor.py run'; then
    return 1
  fi
  printf '%s\n' "$cur" \
    | sed "s|\(reanchor\.py run.*--region\) [A-Za-z0-9_-]*|\1 $newreg|" \
    | cron_write
  [ "$(region_from_cron)" = "$newreg" ]
}

# 先读入内存再写回，避免 crontab -l | ... | crontab - 的边读边写竞态
cron_write() {
  local content
  content="$(cat)"
  if [ -n "$content" ]; then
    printf '%s\n' "$content" | crontab -
  else
    crontab -r 2>/dev/null || true
  fi
}

cron_drop_reanchor() {
  local cur
  cur="$(crontab -l 2>/dev/null)"
  printf '%s\n' "$cur" | grep -v "reanchor" | cron_write
}

# ---------------- IP 归属查询 ----------------
# 输出格式：国家码|城市|时区|IP|纬度|经度
geo_parse_raw() {
  awk -v s="$1" 'BEGIN{
    cc="";city="";tz="";ip="";la="";lo="";
    if (match(s, /"countryCode":"[^"]*"/)) { cc=substr(s,RSTART+15,RLENGTH-16) }
    if (match(s, /"city":"[^"]*"/))        { city=substr(s,RSTART+8,RLENGTH-9) }
    if (match(s, /"timezone":"[^"]*"/))    { tz=substr(s,RSTART+12,RLENGTH-13) }
    if (match(s, /"query":"[^"]*"/))       { ip=substr(s,RSTART+9,RLENGTH-10) }
    if (match(s, /"lat":[-0-9.]+/))        { la=substr(s,RSTART+6,RLENGTH-6) }
    if (match(s, /"lon":[-0-9.]+/))        { lo=substr(s,RSTART+6,RLENGTH-6) }
    if (cc!="") printf "%s|%s|%s|%s|%s|%s", cc, city, tz, ip, la, lo
  }'
}

geo_lookup() {
  local out="" cflag=""

  # 锁定了协议族就按锁定的查，保证校验用的出口与 reanchor 跑的是同一个
  case "${IP_VERSION:-}" in
    4) cflag="-4" ;;
    6) cflag="-6" ;;
  esac
  if [ -n "$cflag" ] && command -v curl >/dev/null 2>&1; then
    local raw
    raw="$(curl $cflag -s --max-time 8 "$GEO_API" 2>/dev/null)"
    [ -n "$raw" ] && out="$(geo_parse_raw "$raw")"
    if [ -z "$out" ] && [ "$cflag" = "-6" ]; then
      warn "IPv6 出口查不到归属（v6 可能未连通），改查默认出口" >&2
    fi
  fi

  if [ -z "$out" ] && command -v python3 >/dev/null 2>&1; then
    out="$(python3 - "$GEO_API" <<'PY' 2>/dev/null
import json, sys, urllib.request
url = sys.argv[1]
try:
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8.4"})
    with urllib.request.urlopen(req, timeout=8) as r:
        d = json.load(r)
    print("%s|%s|%s|%s|%s|%s" % (d.get("countryCode", ""), d.get("city", ""),
                                  d.get("timezone", ""), d.get("query", ""),
                                  d.get("lat", ""), d.get("lon", "")))
except Exception:
    pass
PY
)"
  fi
  if [ -z "$out" ] && command -v curl >/dev/null 2>&1; then
    local raw
    raw="$(curl -s --max-time 8 "$GEO_API" 2>/dev/null)"
    [ -n "$raw" ] && out="$(geo_parse_raw "$raw")"
  fi
  [ -z "$out" ] && return 1
  printf '%s' "$out"
}

# ---------------- 官方区域表（$REPO_DIR/regions.json） ----------------
# 判断某个 code 是否真实存在于官方表；0=存在 1=不存在 2=表不可用
# 该国是否在官方名单里；表不存在时返回 0（当作“无法判断”，不拦）
country_in_list() {
  local cc="$1" f="$REPO_DIR/regions.json"
  [ -f "$f" ] || return 0
  grep -q "\"country\"[[:space:]]*:[[:space:]]*\"$cc\"" "$f"
}

region_exists() {
  local code="$1" f="$REPO_DIR/regions.json"
  [ -f "$f" ] || return 2
  grep -q "\"code\"[[:space:]]*:[[:space:]]*\"$code\"" "$f"
}

# 同国家内、坐标最近的内置锚点：输出 code|距离km
nearest_region() {
  local cc="$1" lat="$2" lon="$3" f="$REPO_DIR/regions.json"
  [ -f "$f" ] || return 1
  case "${lat:-}" in ""|*[!0-9.-]*) return 1 ;; esac
  case "${lon:-}" in ""|*[!0-9.-]*) return 1 ;; esac
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$f" "$cc" "$lat" "$lon" <<'PY' 2>/dev/null
import json, sys, math
f, cc, lat, lon = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
regs = json.load(open(f, encoding="utf-8"))["regions"]
pool = [r for r in regs if r.get("country") == cc] or regs
def dist(r):
    dx = (r["lon"] - lon) * math.cos(math.radians(lat)) * 111.32
    dy = (r["lat"] - lat) * 110.57
    return math.hypot(dx, dy)
best = min(pool, key=dist)
print("%s|%.0f" % (best["code"], dist(best)))
PY
}

# ---------------- 区域校验 ----------------
do_verify() {
  local auto_fix="${1:-ask}"     # ask / yes / no
  local effective cc city tz ip glat glon want_cc want_city result target km

  effective="$(region_from_cron)"
  [ -z "$effective" ] && effective="$REGION"

  title "区域校验"
  note "当前 --region：$effective"

  local geo
  if ! geo="$(geo_lookup)"; then
    warn "查询不到出口 IP 归属（网络或接口不可达），本次跳过"
    return 1
  fi
  IFS='|' read -r cc city tz ip glat glon <<< "$geo"
  printf '  出口 IP        %s\n' "$ip"
  printf '  实际归属       %s / %s   %s\n' "${cc:-未知}" "${city:-未知}" "${DIM}${tz}${N}"

  if [ -z "$cc" ]; then
    warn "接口未返回国家码，无法判定"
    return 1
  fi

  want_cc="${effective%%-*}"
  local exact near exact_ok=0 nearest_code="" nearest_km=""

  exact="${cc}-$(slug "$city")"
  if region_exists "$exact"; then exact_ok=1; fi
  if near="$(nearest_region "$cc" "$glat" "$glon")"; then
    nearest_code="${near%%|*}"
    nearest_km="${near##*|}"
  fi

  # 判定原则：官方 regions.json 里有这个城市 -> 才谈修改；没有 -> 一律保持原配置
  if [ -z "$nearest_code" ] && [ "$exact_ok" -eq 0 ]; then
    result="UNVERIFIED"
  elif [ "$cc" != "$want_cc" ]; then
    if [ "$exact_ok" -eq 1 ]; then result="COUNTRY_MISMATCH"; target="$exact"; else result="NO_ENTRY"; fi
  elif [ "$exact_ok" -eq 1 ]; then
    if [ "$exact" = "$effective" ]; then result="MATCH"; else result="CITY_MISMATCH"; target="$exact"; fi
  else
    # 城市不在官方表内（如 Santa_Clara）：只看当前配置是否已是最近锚点，不改动任何东西
    if [ "$nearest_code" = "$effective" ]; then result="MATCH_NEAREST"; else result="NO_ENTRY"; fi
  fi

  # ---- 写缓存，供面板展示 ----
  mkdir -p "$DATA_DIR" 2>/dev/null
  printf '%s|%s|%s|%s|%s|%s|%s\n' \
    "$(date +%s)" "$ip" "$cc" "$city" "$tz" "$effective" "$result" > "$GEOF" 2>/dev/null

  case "$result" in
    MATCH)
      ok "区域一致（官方表内有 ${city}）"
      return 0
      ;;
    MATCH_NEAREST)
      ok "区域一致：官方表内没有 ${city}，最近的内置锚点就是当前配置 ${effective}（约 ${nearest_km} km）"
      note "官方表没有这个城市，按规则不改动，保持 ${effective}"
      return 0
      ;;
    UNVERIFIED)
      warn "官方区域表不可用（$REPO_DIR/regions.json 缺失或无坐标），无法比对，保持原配置"
      return 1
      ;;
    NO_ENTRY)
      printf '\n'
      warn "官方区域表里没有 ${city}（$exact 不存在），因此不提议修改"
      [ -n "$nearest_code" ] && note "参考：同国家最近的内置锚点是 ${nearest_code}（约 ${nearest_km} km），当前配置 ${effective}"
      note "保持原配置不变；确需更换请自行用菜单 7 跑原库命令，或在 regions.json 支持后再改"
      return 0
      ;;
  esac

  # ---- 走到这里只可能是 CITY_MISMATCH / COUNTRY_MISMATCH，且目标代码一定在官方表内 ----
  printf '\n'
  if [ "$result" = "COUNTRY_MISMATCH" ]; then
    err "国家码不一致：配置 ${want_cc}，实际 ${cc}"
  fi
  note "官方区域表内有 $target，与实际位置一致"
  note "建议改为：--region $target"
  note "说明：region 要与 IP 实际位置匹配，否则模拟的行为地点与 Google 判定地点错位，效果会打折"

  local do_it=0
  case "$auto_fix" in
    yes) do_it=1 ;;
    no)  do_it=0 ;;
    *)   if confirm "确认改为 $target ？" n; then do_it=1; fi ;;
  esac

  if [ "$do_it" -eq 1 ]; then
    if ! region_exists "$target"; then
      err "内部校验失败：$target 不在官方表内，已放弃修改"
      return 0
    fi
    REGION="$target"
    if set_cron_region "$target"; then
      ok "定时任务已切换为 $target"
    else
      warn "定时任务改写失败（可能尚未部署），下次部署会使用 $target"
    fi
    write_conf >/dev/null 2>&1 && note "已同步到配置文件：$CONF"
    printf '%s|%s|%s|%s|%s|%s|%s\n' \
      "$(date +%s)" "$ip" "$cc" "$city" "$tz" "$target" "FIXED" > "$GEOF" 2>/dev/null
  else
    note "保持原配置不变"
  fi
  return 0
}

# ---------------- 巡检面板（纯只读、不联网） ----------------
row() { printf '  %s%s%s  %s\n' "$C" "$1" "$N" "$2"; }

# 终端宽度：优先 $COLUMNS，其次 tput，最后按 80 算
term_cols() {
  local c="${COLUMNS:-}"
  [ -z "$c" ] && c="$(tput cols 2>/dev/null || true)"
  case "$c" in ''|*[!0-9]*) c=80 ;; esac
  [ "$c" -lt 40 ] && c=40
  printf '%s' "$c"
}

# 纯 ASCII 进度条：█ / ░ 属于 East Asian Ambiguous 宽度，中日文终端会渲染成
# 双宽，条子一长就会顶到右边的数字上（看起来像"重叠"）。这里只用 # 和 -。
bar() {
  local c=$1 t=$2 w="${3:-16}" n=0 i s=""
  [ "$w" -lt 6 ] && w=6
  if [ "$t" -gt 0 ]; then n=$(( c * w / t )); fi
  [ "$c" -gt 0 ] && [ "$n" -eq 0 ] && n=1
  for ((i=0; i<n; i++)); do s="${s}#"; done
  for ((i=n; i<w; i++)); do s="${s}-"; done
  printf '%s' "$s"
}

do_panel() {
  # 出口归属缓存缺失或过期 → 自动刷一次（一次短查询，失败不影响面板）
  local _c _age
  _c="$(geo_cache_line 2>/dev/null || true)"
  _age="$(printf '%s' "$_c" | cut -d'|' -f4)"
  if [ -z "$_c" ] || { [ -n "${_age:-}" ] && [ "${_age:-0}" -gt 30 ] 2>/dev/null; }; then
    printf '  %s自动刷新出口归属 ...%s ' "$DIM" "$N"
    if refresh_geo_cache >/dev/null 2>&1; then printf '%s完成%s\n' "$G" "$N"; else printf '%s跳过（查不到，用旧缓存）%s\n' "$Y" "$N"; fi
  fi
  printf '\n'
  printf '%s  ip-reanchor 巡检 %s%s   %s%s UTC%s\n' "$BD$P" "$VERSION" "$N" "$DIM" "$(date -u '+%m-%d %H:%M')" "$N"
  printf '  %s\n' "$SEP"

  local cronline
  cronline="$(crontab -l 2>/dev/null | grep 'reanchor.py run' | grep -v '^[[:space:]]*#' | head -n1)"

  local region ip
  region="$(printf '%s' "$cronline" | grep -o -- '--region [A-Za-z0-9_-]*' | awk '{print $2}' | head -n1)"
  [ -z "$region" ] && region="${REGION:-}"   # 没装 crontab 时用配置里的区域
  ip="$( { cat "$LOG" 2>/dev/null; cat "$LEGACY_LOG" 2>/dev/null; } | \
        grep -o '出口 IP: [0-9a-fA-F.:]*' | tail -n1 | awk '{print $3}')"
  [ -z "$region" ] && region="未设置"
  # 归属：始终读区域校验缓存（不联网），日志里的出口 IP 只用于显示"当前出口"
  local gline gip gcc gcity gage agedesc="" cf=""
  gline="$(geo_cache_line 2>/dev/null || true)"
  if [ -n "$gline" ]; then
    IFS='|' read -r gip gcc gcity gage <<< "$gline"
  fi
  if [ -z "$ip" ]; then
    if [ -n "${gip:-}" ]; then ip="$gip"; else ip="未检测到"; fi
  fi
  if [ -n "${gage:-}" ]; then
    if [ "${gage:-0}" -gt 360 ]; then
      agedesc="缓存 ${gage} 分钟前（自动刷新失败）"
    else
      agedesc="缓存 ${gage} 分钟前"
    fi
  fi
  row "目标区域" "$region"
  row "出口 IP" "$ip"
  if [ -n "${gcc:-}" ]; then
    [ -n "${gip:-}" ] && [ "$gip" != "$ip" ] && cf=" · 缓存对应 ${gip}"
    row "出口归属" "${gcc} / ${gcity}  ${DIM}· ${agedesc}${cf}${N}"
    local cfam=""
    [ -n "${gip:-}" ] && cfam="$(ip_family "$gip")"
    if [ -n "${IP_VERSION:-}" ] && [ -n "$cfam" ] && [ "$cfam" != "$IP_VERSION" ]; then
      row "归属异常" "${Y}● 缓存是 IPv${cfam}，与养护的 IPv${IP_VERSION} 不一致 · 跑菜单 3 刷新${N}"
    fi
  elif [ "$ip" = "未检测到" ]; then
    row "出口归属" "${DIM}未知 · 等首轮 run 或跑一次菜单 3${N}"
  else
    row "出口归属" "${DIM}未知 · 跑菜单 3 区域校验获取${N}"
  fi
  # 配置里锁定的协议族（静态，不会自己变）
  local afam=""
  [ "$ip" != "未检测到" ] && afam="$(ip_family "$ip")"
  if [ -n "${IP_VERSION:-}" ]; then
    row "出口协议" "${G}● IPv${IP_VERSION}${N}  ${DIM}养护这一路 · --ip-version ${IP_VERSION}${N}"
    if [ -n "$afam" ] && [ "$afam" != "$IP_VERSION" ]; then
      row "实际出口" "${Y}● IPv${afam}${N}  ${DIM}与配置不一致，官方会按配置走${N}"
    fi
  else
    if [ -n "$afam" ]; then
      row "出口协议" "${DIM}○ 未锁定 · 系统自选（实际 IPv${afam}）${N}"
    else
      row "出口协议" "${DIM}○ 未锁定 · 系统自选${N}"
    fi
  fi
  if [ -n "${BIND_IP:-}" ]; then
    row "出口网口" "${G}● ${BIND_IP}${N}  ${DIM}--bind${N}"
  fi
  printf '  %s\n' "$SEP"

  if systemctl is-active crond >/dev/null 2>&1 || systemctl is-active cron >/dev/null 2>&1; then
    row "守护进程" "${G}●${N} active"
  else
    row "守护进程" "${R}●${N} 未运行   ${DIM}yum install -y cronie${N}"
  fi

  if [ -n "$cronline" ]; then
    local minf step m h nxt t th tm
    minf="$(printf '%s' "$cronline" | awk '{print $1}')"
    step="$(printf '%s' "$minf" | sed -n 's|^\*/\([0-9][0-9]*\)$|\1|p')"
    if [ -n "$step" ] && [ "$step" -gt 0 ] 2>/dev/null; then
      m=$(( 10#$(date -u +%M) )); h=$(( 10#$(date -u +%H) ))
      nxt=$(( (step - m % step) % step )); [ "$nxt" -eq 0 ] && nxt=$step
      t=$(( m + nxt )); th=$(( (h + t / 60) % 24 )); tm=$(( t % 60 ))
      row "定时任务" "$(printf "${G}●${N} 每 %d 分钟   下次 %02d:%02d UTC  ${DIM}%d 分钟后${N}" "$step" "$th" "$tm" "$nxt")"
    else
      row "定时任务" "$(printf "${G}●${N} 已部署  ${DIM}分钟字段: ${N}%s" "$minf")"
    fi
  else
    row "定时任务" "${R}●${N} 未找到 reanchor.py run"
  fi

  local proc
  proc="$(pgrep -af 'reanchor\.py run' 2>/dev/null | grep -v 'pgrep' | head -n1)"
  if [ -n "$proc" ]; then
    row "后台进程" "${Y}●${N} 正在跑  ${DIM}${proc:0:44}${N}"
  else
    row "后台进程" "${DIM}○ 空闲（等下一轮）${N}"
  fi

  local lf
  lf="$(log_path)"
  if [ -f "$lf" ]; then
    local age
    age=$(( ( $(date +%s) - $(stat -c %Y "$lf") ) / 60 ))
    row "运行日志" "$(printf "${G}●${N} %s   最后写入 %d 分钟前  ${DIM}%s${N}" "$(date -u -r "$lf" '+%m-%d %H:%M')" "$age" "$(basename "$lf")")"
  else
    row "运行日志" "${Y}○${N} reanchor.log 尚未生成  ${DIM}首轮 run 后出现${N}"
  fi

  if [ -s "$HIST" ]; then
    local lastline lv lvc hage
    lastline="$(tail -n1 "$HIST" 2>/dev/null)"
    lv="$(printf '%s' "$lastline" | grep -oE 'CN_LOCKED|PROBE_FAIL|DRIFT|OK' | head -n1)"
    case "$lv" in
      OK)        lvc="${G}${lv}${N}" ;;
      DRIFT)     lvc="${Y}${lv}${N}" ;;
      "")        lv="未解析"; lvc="${DIM}${lv}${N}" ;;
      *)         lvc="${R}${lv}${N}" ;;
    esac
    hage=$(( ( $(date +%s) - $(stat -c %Y "$HIST") ) / 60 ))
    row "最近一轮" "$lvc${DIM}  ·  记录更新于 ${hage} 分钟前${N}"
  else
    row "最近一轮" "${DIM}○ 还没有历史记录${N}"
  fi

  # ---- 区域校验（读缓存，不联网）----
  if [ -f "$GEOF" ]; then
    local gts gip gcc gcity gtz gexp gres gage
    IFS='|' read -r gts gip gcc gcity gtz gexp gres < "$GEOF"
    gage=$(( ( $(date +%s) - ${gts:-0} ) / 60 ))
    case "$gres" in
      MATCH)            row "区域校验" "$(printf "${G}● 一致${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      MATCH_NEAREST)    row "区域校验" "$(printf "${G}● 一致（最近锚点）${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      NO_ENTRY)         row "区域校验" "$(printf "${DIM}● 官方表无此城市·保持原配置${N}  %s / %s  ${DIM}· %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      UNVERIFIED)       row "区域校验" "$(printf "${Y}○ 无法比对${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      FIXED)            row "区域校验" "$(printf "${Y}● 已自动改正${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      CITY_MISMATCH)    row "区域校验" "$(printf "${Y}● 城市不一致${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      COUNTRY_MISMATCH) row "区域校验" "$(printf "${R}● 国家不一致${N}  %s / %s  ${DIM}·  %d 分钟前${N}" "$gcc" "$gcity" "$gage")" ;;
      *)                row "区域校验" "${DIM}○ ${gres:-未校验}${N}" ;;
    esac
    [ "$gage" -gt 1440 ] && row "" "${DIM}（结果已超过 24 小时，建议跑一次 verify）${N}"
  else
    row "区域校验" "${DIM}○ 未校验   bash $SCRIPT_NAME verify${N}"
  fi

  printf '  %s\n' "$SEP"

  local c_OK=0 c_DRIFT=0 c_CN_LOCKED=0 c_PROBE_FAIL=0 total
  if [ -s "$HIST" ]; then
    local k v
    while read -r k v; do
      case "$k" in
        OK)         c_OK=$v ;;
        DRIFT)      c_DRIFT=$v ;;
        CN_LOCKED)  c_CN_LOCKED=$v ;;
        PROBE_FAIL) c_PROBE_FAIL=$v ;;
      esac
    done < <(grep -oE 'CN_LOCKED|PROBE_FAIL|DRIFT|OK' "$HIST" | sort | uniq -c | awk '{print $2, $1}')
  fi
  total=$(( c_OK + c_DRIFT + c_CN_LOCKED + c_PROBE_FAIL ))

  row "判定统计" "共 ${BD}${total}${N} 条"
  # 条子在左、文字在右：条子宽度固定可控，右侧标签列对齐更整齐
  local _bw
  _bw=$(( $(term_cols) - 40 ))
  [ "$_bw" -gt 22 ] && _bw=22
  [ "$_bw" -lt 8 ] && _bw=8
  printf '   %s%s%s  %s%-11s%s %s%3d%s  %s%3d%%%s\n' "$G" "$(bar "$c_OK" "$total" "$_bw")" "$N" "$BD" "OK" "$N" "$G" "$c_OK" "$N" "$DIM" "$(( total>0 ? c_OK*100/total : 0 ))" "$N"
  printf '   %s%s%s  %s%-11s%s %s%3d%s  %s%3d%%%s\n' "$Y" "$(bar "$c_DRIFT" "$total" "$_bw")" "$N" "$BD" "DRIFT" "$N" "$Y" "$c_DRIFT" "$N" "$DIM" "$(( total>0 ? c_DRIFT*100/total : 0 ))" "$N"
  printf '   %s%s%s  %s%-11s%s %s%3d%s  %s%3d%%%s\n' "$R" "$(bar "$c_CN_LOCKED" "$total" "$_bw")" "$N" "$BD" "CN_LOCKED" "$N" "$R" "$c_CN_LOCKED" "$N" "$DIM" "$(( total>0 ? c_CN_LOCKED*100/total : 0 ))" "$N"
  if [ "$c_PROBE_FAIL" -gt 0 ]; then
    printf '   %s%s%s  %s%-11s%s %s%3d%s  %s%3d%%%s\n' "$DIM" "$(bar "$c_PROBE_FAIL" "$total" "$_bw")" "$N" "$BD" "PROBE_FAIL" "$N" "$DIM" "$c_PROBE_FAIL" "$N" "$DIM" "$(( total>0 ? c_PROBE_FAIL*100/total : 0 ))" "$N"
  fi

  printf '  %s\n' "$SEP"

  if [ "$total" -eq 0 ]; then
    row "当前结论" "${DIM}暂无判定记录，等第一轮 run 跑完${N}"
  elif [ "$c_OK" -eq 0 ]; then
    row "当前结论" "${Y}仍在观察期${N}   ${DIM}尚无 OK，连喂 7 天仍为 0 才考虑换 IP${N}"
  else
    row "当前结论" "${G}信号在改善${N}   ${DIM}已有 $c_OK 次 OK，别停 cron${N}"
  fi

  # ---- 使用统计（本机读文件、全网只读缓存，不联网）----
  row "使用统计" "$(usage_brief)"
  printf '\n'
}

# ---------------- 部署 ----------------
do_deploy() {
  ensure_conf
  title "[1/6] 检查安装目录"
  mkdir -p "$DATA_DIR" 2>/dev/null
  detect_repo || true
  note "安装目录：$(repo_state)"

  if [ -d "$REPO_DIR/.git" ]; then
    if git -C "$REPO_DIR" pull --ff-only >/dev/null 2>&1; then
      ok "已更新仓库：$REPO_DIR"
    else
      warn "git pull 未成功，继续使用现有代码"
    fi
  elif [ -f "$REPO_DIR/reanchor.py" ]; then
    ok "检测到已有 reanchor.py，跳过拉取"
  else
    if [ -z "$REPO_URL" ]; then
      read -r -p "  请输入仓库地址（git clone 用）: " REPO_URL 2>/dev/null || REPO_URL=""
    fi
    if [ -z "$REPO_URL" ]; then
      err "仓库地址为空，无法部署"
      return 1
    fi
    if git clone "$REPO_URL" "$REPO_DIR" >/dev/null 2>&1; then
      ok "克隆完成：$REPO_DIR"
    else
      err "克隆失败，请检查地址或网络"
      return 1
    fi
  fi

  if [ ! -f "$REPO_DIR/reanchor.py" ]; then
    err "目录里没有 reanchor.py，请确认仓库内容"
    return 1
  fi

  title "[2/6] 依赖检查（官方：uv sync）"
  mkdir -p "$DATA_DIR" 2>/dev/null
  ensure_uv || true
  ensure_python || true
  local r
  r="$(runner)"
  note "运行器：$r"

  if [ -n "${UV_RESOLVED:-}" ] && [ -x "$UV_RESOLVED" ]; then
    note "uv：$UV_RESOLVED"
    note "索引：${UV_INDEX:-自动（官方 → 清华 → 阿里云）}"
    uv_sync || true
  fi

  # 官方自检命令之前先确保真的能 import（uv 刚装上时尤其要验）
  if ( cd "$REPO_DIR" && $r -c "import curl_cffi" >/dev/null 2>&1 ); then
    ok "curl_cffi 可用（指纹伪装与 --ip-version 生效）"
  else
    err "curl_cffi 不可用：会退化成普通 Python 传输，指纹与 UA 对不齐"
    note "先看 uv 同步日志：tail -n 20 $DATA_DIR/uv-sync.log"
    note "手动修（官方写法）：cd $REPO_DIR && ${UV_RESOLVED:-uv} sync"
  fi

  # 官方自检命令：regions 能正常输出 67 个城市即依赖就绪
  if ( cd "$REPO_DIR" && $r reanchor.py regions >/dev/null 2>&1 ); then
    ok "官方自检通过：reanchor.py regions 正常"
    if ( cd "$REPO_DIR" && $r reanchor.py regions 2>/dev/null | grep -q "$REGION" ); then
      ok "目标区域 $REGION 在官方城市表内"
    else
      warn "官方城市表里未找到 $REGION"
      note "可执行 uv run python reanchor.py regions 查看全部区域代码"
    fi
  else
    warn "reanchor.py regions 执行失败，请先确认依赖与 Python 版本（需 3.10+）"
  fi

  title "[3/6] 写入定时任务"
  cron_drop_reanchor
  local curcron
  curcron="$(crontab -l 2>/dev/null)"
  # 官方 cron 写法：cd 仓库 && uv run python reanchor.py run --region X >/dev/null 2>&1
  { [ -n "$curcron" ] && printf '%s\n' "$curcron"; \
    echo "*/$CRON_STEP * * * * cd $REPO_DIR && $r reanchor.py $(run_args) >/dev/null 2>&1"; } | cron_write
  ok "已写入：每 $CRON_STEP 分钟执行一轮 run（官方写法，日志由脚本自己写 reanchor.log）"
  install_wrapper || true
  crontab -l 2>/dev/null | grep "reanchor" | sed 's/^/     /'

  title "[4/6] 区域校验"
  do_verify ask || true

  title "[5/6] 立即启动一轮"
  if pgrep -f "reanchor.py run" >/dev/null 2>&1; then
    warn "已有一轮在跑，跳过（避免并发冲突）"
  else
    ( cd "$REPO_DIR" && nohup $r reanchor.py $(run_args) >> "$DATA_DIR/launch.log" 2>&1 & ) >/dev/null 2>&1
    sleep 1
    ok "已启动：reanchor.py $(run_args)"
    note "启动输出：$DATA_DIR/launch.log    运行日志：$LOG"
  fi

  title "[6/6] 完成"
  if write_conf; then
    ok "配置已保存：$CONF"
    note "快捷键：$(printf '%s' "$HOTKEY_PANEL") 面板 / $(printf '%s' "$HOTKEY_LOG") 日志 / $(printf '%s' "$HOTKEY_VERIFY") 校验 / $(printf '%s' "$HOTKEY_QUIT") 退出"
  else
    warn "配置保存失败，本次运行使用当前值"
  fi
  note "数据目录：$DATA_DIR"
  note "历史记录：$HIST"
  note "查看状态：bash $SCRIPT_NAME check"
  return 0
}

# ---------------- 其它动作 ----------------
do_run() {
  local r
  r="$(runner)"
  if pgrep -f "reanchor.py run" >/dev/null 2>&1; then
    warn "已有一轮在跑，跳过"
    return 0
  fi
  ( cd "$REPO_DIR" && nohup $r reanchor.py $(run_args) >> "$DATA_DIR/launch.log" 2>&1 & ) >/dev/null 2>&1
  sleep 1
  ok "已启动一轮：reanchor.py $(run_args)"
  refresh_geo_cache
}

# 刷新出口归属缓存（只更新面板/头部展示用，不影响官方统计）
# 读缓存拼一句摘要：IP（IPv4/IPv6） 国家/城市 · N 分钟前
cache_brief() {
  local gip gcc gcity gage
  IFS='|' read -r gip gcc gcity gage <<< "$(geo_cache_line 2>/dev/null || true)"
  [ -z "${gip:-}" ] && { printf '未知'; return 0; }
  local fam; fam="$(ip_family "$gip")"
  printf '%s（IPv%s） %s/%s · %s 分钟前' "$gip" "${fam:-?}" "${gcc:-?}" "${gcity:-?}" "${gage:-0}"
}

refresh_geo_cache() {
  local g cc city tz ip lat lon
  g="$(geo_lookup 2>/dev/null || true)"
  [ -z "$g" ] && return 1
  IFS='|' read -r cc city tz ip lat lon <<< "$g"
  [ -z "${ip:-}" ] && return 1
  local eff="${REGION:-}" status="UNVERIFIED"
  # 顺手做一次本地比对（只读 regions.json，不联网），让面板能显示一致/不一致
  if [ -f "$REPO_DIR/regions.json" ] && command -v python3 >/dev/null 2>&1; then
    status="$(python3 - "$REPO_DIR/regions.json" "$eff" "$cc" "${city:-}" "${lat:-}" "${lon:-}" <<'PYCHK' 2>/dev/null
import json, sys, math
f, code, cc, city, lat, lon = sys.argv[1:7]
regs = json.load(open(f, encoding="utf-8"))["regions"]
cur = next((r for r in regs if r["code"] == code), None)
if cur is None:
    print("UNVERIFIED"); raise SystemExit
if cur.get("country") != cc:
    print("COUNTRY_MISMATCH"); raise SystemExit
norm = lambda x: (x or "").replace("_", " ").strip().lower()
if city and norm(city) == norm(cur.get("city")):
    print("MATCH"); raise SystemExit
pool = [r for r in regs if r.get("country") == cc]
if not pool or not lat or not lon:
    print("CITY_MISMATCH"); raise SystemExit
try:
    la, lo = float(lat), float(lon)
except ValueError:
    print("CITY_MISMATCH"); raise SystemExit
def d(r):
    dx = (r["lon"] - lo) * math.cos(math.radians(la)) * 111.32
    dy = (r["lat"] - la) * 110.57
    return math.hypot(dx, dy)
best = min(pool, key=d)
print("MATCH_NEAREST" if best["code"] == code else "CITY_MISMATCH")
PYCHK
)"
  fi
  [ -z "$status" ] && status="UNVERIFIED"
  mkdir -p "$DATA_DIR" 2>/dev/null
  printf '%s|%s|%s|%s|%s|%s|%s\n' \
    "$(date +%s)" "$ip" "${cc:-?}" "${city:-?}" "${tz:-?}" "$eff" "$status" > "$GEOF" 2>/dev/null
  return 0
}

do_log() {
  local lf
  lf="$(log_path)"
  if [ ! -f "$lf" ]; then
    warn "日志不存在：$LOG"
    note "首轮 run 跑完后脚本会自己写入 reanchor.log"
    return 0
  fi
  title "最近 40 行（$(basename "$lf")）"
  tail -n 40 "$lf"
  printf '\n'
  note "实时跟踪 15 秒后自动返回（Ctrl+C 提前结束）"
  # 自己轮询而不是 tail -f：tail 被 timeout 包着时 Ctrl+C 常常只杀掉外层，
  # 里面还在写屏，看着就像"退不出去"。这里 sleep 1 会被信号打断，最迟 1 秒响应。
  local _stop=0 _prev _end _n _m
  _prev="$(trap -p INT)"
  trap '_stop=1' INT
  _end=$(( $(date +%s) + 15 ))
  _n=$(wc -l < "$lf" 2>/dev/null || echo 0)
  while [ "$_stop" -eq 0 ] && [ "$(date +%s)" -lt "$_end" ]; do
    _m=$(wc -l < "$lf" 2>/dev/null || echo "$_n")
    if [ "${_m:-0}" -gt "$_n" ]; then
      sed -n "$((_n+1)),${_m}p" "$lf" 2>/dev/null
      _n=$_m
    fi
    sleep 1
  done
  [ "$_stop" -eq 1 ] && note "已停止跟踪"
  eval "${_prev:-trap - INT}" 2>/dev/null || trap - INT
  printf '\n'
}

# 直通原库命令：regions / probe / fingerprint / run --dry-run 等
do_cmd() {
  local args="${1:-}" r
  r="$(runner)"
  if [ -z "$args" ]; then
    printf '  直接透传官方命令（不用带 reanchor.py）\n'
    note "  例：regions"
    note "  例：probe --region $REGION"
    note "  例：fingerprint"
    note "  例：run --region $REGION --dry-run"
    if [ -n "${IP_VERSION:-}" ]; then
      note "  例：probe --region $REGION --ip-version $IP_VERSION   （按你锁定的协议族跑）"
      note "  对比另一路：probe --region $REGION --ip-version $([ "$IP_VERSION" = 4 ] && echo 6 || echo 4)"
    else
      note "  例：probe --region $REGION --ip-version 4   （想看 v4 是否送中）"
      note "  例：probe --region $REGION --ip-version 6   （想看 v6 是否送中）"
    fi
    printf '  > '
    read -r args 2>/dev/null || args=""
  fi
  if [ -z "$args" ]; then
    warn "未输入命令，已取消"
    return 0
  fi
  title "执行：reanchor.py $args"
  ( cd "$REPO_DIR" && $r reanchor.py $args )
}

do_clear() {
  mkdir -p "$DATA_DIR" 2>/dev/null
  : > "$HIST"
  ok "判定统计已清零，当前 $(wc -l < "$HIST" 2>/dev/null || echo 0) 条"
  note "已在跑的那一轮结束后会写入新的第 1 条"
}

# ---------------- 卸载 ----------------
do_uninstall() {
  local fail=0 self procs p
  self="$SCRIPT_DIR/$SCRIPT_NAME"

  # ---- 一次列清，一次确认；确认后不再逐项问 ----
  title "彻底卸载 · 将清理以下全部内容"
  printf '  %s1)%s crontab 里所有 reanchor 条目\n' "$Y" "$N"
  printf '  %s2)%s 所有 reanchor 进程（reanchor.py run/probe）\n' "$Y" "$N"
  printf '  %s3)%s shell 命令 m / c / l / v / ipr 与 .bashrc 里的别名\n' "$Y" "$N"
  printf '  %s4)%s 配置文件  %s\n' "$Y" "$N" "$CONF"
  printf '  %s5)%s 数据目录  %s（历史记录、日志、校验缓存）\n' "$Y" "$N" "$DATA_DIR"
  printf '  %s6)%s 安装目录  %s（引擎代码）\n' "$Y" "$N" "$REPO_DIR"
  printf '  %s保留)%s 脚本本体  %s（留着，方便以后直接 bash 重装）\n' "$Y" "$N" "$self"
  if ! confirm "以上全部删除，不再单独询问。确认？" n; then
    note "已取消，什么都没删"
    return 0
  fi

  # ---- 1. cron ----
  title "[1/6] 定时任务"
  if crontab -l 2>/dev/null | grep -q "reanchor"; then
    cron_drop_reanchor
    if crontab -l 2>/dev/null | grep -q "reanchor"; then
      err "移除失败，请检查 crontab 权限"; fail=1
    else
      ok "crontab 中的 reanchor 条目已全部删除"
    fi
  else
    ok "crontab 本来就干净"
  fi

  # ---- 2. 进程 ----
  title "[2/6] 进程"
  procs="$(pgrep -af 'reanchor\.py' 2>/dev/null | grep -vE 'pgrep|grep ' | grep -v 'reanchor\.sh')"
  if [ -n "$procs" ]; then
    printf '%s\n' "$procs" | sed 's/^/     /'
    pgrep -f 'reanchor\.py' 2>/dev/null | while read -r p; do kill "$p" 2>/dev/null; done
    sleep 2
    pgrep -f 'reanchor\.py' >/dev/null 2>&1 && pgrep -f 'reanchor\.py' 2>/dev/null | while read -r p; do kill -9 "$p" 2>/dev/null; done
    sleep 1
    if pgrep -f 'reanchor\.py' >/dev/null 2>&1; then
      err "仍有进程存活，请手动：pkill -9 -f reanchor.py"; fail=1
    else
      ok "进程已全部停止"
    fi
  else
    ok "没有在跑的 reanchor 进程"
  fi

  # ---- 3. 命令 + 别名 + 配置 ----
  title "[3/6] 命令 / 别名 / 配置"
  remove_wrapper
  local n
  for n in m c l v ipr; do unalias "$n" 2>/dev/null; done
  hash -r 2>/dev/null
  if [ -f "$CONF" ]; then
    rm -f "$CONF" 2>/dev/null && ok "已删除配置 $CONF" || { warn "删除失败：$CONF"; fail=1; }
  else
    ok "没有配置文件"
  fi

  # ---- 4. 数据目录 ----
  title "[4/6] 数据目录"
  note "$DATA_DIR"
  if [ -d "$DATA_DIR" ]; then
    du -sh "$DATA_DIR" 2>/dev/null | sed 's/^/     /'
    rm -rf "$DATA_DIR" 2>/dev/null && ok "已删除 $DATA_DIR" || { err "删除失败：$DATA_DIR"; fail=1; }
  else
    ok "数据目录不存在"
  fi

  # ---- 5. 安装目录 ----
  title "[5/6] 安装目录"
  note "$REPO_DIR"
  if [ -d "$REPO_DIR" ]; then
    du -sh "$REPO_DIR" 2>/dev/null | sed 's/^/     /'
    rm -rf "$REPO_DIR" 2>/dev/null && ok "已删除 $REPO_DIR" || { err "删除失败：$REPO_DIR"; fail=1; }
  else
    ok "安装目录不存在"
  fi

  # ---- 6. 脚本本体：保留 ----
  title "[6/6] 脚本本体"
  note "$self"
  if [ -f "$self" ]; then
    ok "保留脚本本体（未删除），以后重装直接跑它即可"
  else
    note "脚本本体不在 $self"
  fi

  # ---- 复查：四项必须全空 ----
  title "复查"
  local left=0
  if crontab -l 2>/dev/null | grep -qi reanchor; then warn "crontab 仍有条目"; left=1; else ok "crontab 干净"; fi
  for n in m c l v ipr; do
    if command -v "$n" >/dev/null 2>&1; then
      if type -a "$n" 2>/dev/null | grep -qi reanchor; then warn "命令 $n 仍在：$(type -p "$n")"; left=1; fi
    fi
  done
  [ "$left" -eq 0 ] && ok "m / c / l / v / ipr 均已不存在"
  [ -f "$CONF" ] && { warn "配置文件仍在：$CONF"; left=1; } || ok "配置已清"
  [ -e "$DATA_DIR" ] && { warn "数据目录仍在：$DATA_DIR"; left=1; } || ok "数据已清"
  [ -e "$REPO_DIR" ] && { warn "安装目录仍在：$REPO_DIR"; left=1; } || ok "引擎已清"
  [ -f "$self" ] && ok "脚本本体保留：$self" || note "脚本本体不在此位置"

  title "卸载结果"
  if [ "$fail" -eq 0 ] && [ "$left" -eq 0 ]; then
    ok "全部清干净：cron、进程、命令、别名、配置、数据、引擎"
    note "脚本本体保留未删，重装直接：bash $SCRIPT_NAME"
    note "当前终端已生效；其它开着的窗口重开一次即可"
  else
    warn "有项目未清掉，见上面标注，按提示手动处理"
  fi
  note "要换最新版再重装：重新下载覆盖本文件再跑；只想重装：bash $self"
  note "下载：curl -fL# -o $self '${REPO_URL:-https://github.com/jiuyu6/google_ip}/raw/main/reanchor.sh' && chmod +x $self && $self"
  return 0
}

# ---------------- 菜单 ----------------
# 读区域校验缓存里的出口 IP（不联网）：输出 ip|国家|城市|分钟数
geo_cache_line() {
  [ -f "$GEOF" ] || return 1
  local ts ip cc city tz exp res age
  IFS='|' read -r ts ip cc city tz exp res < "$GEOF"
  [ -z "${ip:-}" ] && return 1
  age=$(( ( $(date +%s) - ${ts:-0} ) / 60 ))
  printf '%s|%s|%s|%s' "$ip" "${cc:-?}" "${city:-?}" "$age"
}

# 统一按行读：输入字符后回车生效（电脑、手机行为一致）；直接回车＝空，交给调用方处理
read_choice() {
  local ch=""
  IFS= read -r ch 2>/dev/null || return 1
  ch="$(printf '%s' "$ch" | tr -d ' \t\r\n')"
  printf '%s' "${ch:0:1}"
  return 0
}

menu() {
  # Ctrl+C 直接退出（不再当刷新用）
  trap 'printf "\n\n  已退出（配置不受影响，随时 bash %s 再进）\n\n" "$SCRIPT_NAME"; exit 0' INT
  ensure_conf
  while :; do
    if [ -t 1 ]; then printf '\033[H\033[2J'; fi
    printf '\n'
    printf '  %s╔══════════════════════════════════════════════╗%s\n' "$P" "$N"
    printf '  %s║      ip-reanchor  一体化运维脚本  版本 %s  %s║%s\n' "$P" "$VERSION" "$P" "$N"
    printf '  %s║      面板作者 %sjiuyu6%s                         %s║%s\n' "$P" "$N" "$BD$N" "$P" "$N"
    printf '  %s╚══════════════════════════════════════════════╝%s\n' "$P" "$N"
    printf '  %s区域%s  %s%s%s        %s周期%s  每 %s%s%s 分钟\n' \
      "$DIM" "$N" "$C$BD" "${REGION:-未设置}" "$N" "$DIM" "$N" "$C$BD" "$CRON_STEP" "$N"
    local gcl
    if gcl="$(geo_cache_line)"; then
      local gip gcc gcity gage
      IFS='|' read -r gip gcc gcity gage <<< "$gcl"
      printf '  %s出口 IP%s  %s %s %s   %s%s/%s · %s 分钟前%s\n' \
        "$DIM" "$N" "$HL" "$gip" "$N" "$DIM" "$gcc" "$gcity" "$gage" "$N"
    else
      printf '  %s出口 IP%s  %s 尚未校验 %s  %s跑菜单 3 或等首轮 run%s\n' \
        "$DIM" "$N" "$HL" "$N" "$DIM" "$N"
    fi
    printf '  %s协议族%s  %s\n' "$DIM" "$N" "$(ipver_label)"
    printf '  %s安装目录%s  %s%s%s\n' "$DIM" "$N" "$C" "$(repo_state)" "$N"
    printf '  %s使用统计%s  %s\n' "$DIM" "$N" "$(usage_brief)"
    printf '  %s\n' "$SEP"
    printf '   %s1%s  部署 / 更新      %s拉仓库、查依赖、写定时、校验区域、跑首轮%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s2%s  巡检面板        %s只看状态与统计；归属过期会自动刷一次%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s3%s  区域校验        %s按出口 IP 比对 region，可一键改正%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s4%s  查看日志        %s最近 40 行 + 跟踪 15 秒%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s5%s  手动跑一轮      %s带并发保护%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s6%s  清空统计        %s历史记录归零%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s7%s  原库命令        %sregions / probe / fingerprint / dry-run%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s8%s  卸载            %s清定时 / 停进程 / 可选删目录%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s9%s  关于            %s脚本作用 / 面板作者 / 引擎作者 / 版本%s\n' "$B$BD" "$N" "$DIM" "$N"
    printf '   %s0%s  退出\n' "$B$BD" "$N"
    printf '  %s\n' "$SEP"
    printf '  %s┌─%s' "$DIM" "$N"
    printf '%s ⚠ 注意事项 %s' "$HL" "$N"
    printf '%s──────────────────────────────%s\n' "$DIM" "$N"
    printf '  %s│%s 只用于%s自有服务器%s出口 IP 自查，遵守目标站点条款，别拿去扫别人\n' "$DIM" "$N" "$Y" "$N"
    printf '  %s│%s 改区域 / 改协议族 / 改周期后，必须重跑 %s1 部署%s，否则 cron 还是旧参数\n' "$DIM" "$N" "$B$BD" "$N"
    printf '  %s│%s 送中判定看 Google 的角度，%s别频繁切 region%s；切换过频会被判定异常\n' "$DIM" "$N" "$Y" "$N"
    printf '  %s└──────────────────────────────────────────────%s\n' "$DIM" "$N"
    printf '\n'
    printf '  %s改配置：bash %s setup   或编辑 %s%s\n' "$DIM" "$SCRIPT_NAME" "$CONF" "$N"
    printf '  %s使用统计：bash %s stats   本机次数 + 全网部署/运行次数%s\n' "$DIM" "$SCRIPT_NAME" "$N"
    printf '  %s操作提示：按数字执行 · 直接回车刷新本页 · 0 退出 · 每个页面按回车即可返回%s\n' "$DIM" "$N"
    printf '  %s退出脚本后：shell 里 %sm%s 主菜单 · %sc%s 巡检面板 · %sl%s 日志%s\n' \
      "$DIM" "$G$BD" "$N" "$G$BD" "$N" "$G$BD" "$N" "$DIM"
    printf '\n'
    printf '  请选择 %s[0-9]%s（输入后回车 · 直接回车刷新 · 0 退出 · Ctrl+C 退出）: ' "$C" "$N"
    ch="$(read_choice)"
    rrc=$?
    if [ "$ch" = "__INT__" ]; then       # Ctrl+C：直接退出
      printf '\n\n  已退出（配置不受影响，随时 bash %s 再进）\n\n' "$SCRIPT_NAME"
      exit 0
    elif [ "$rrc" -ne 0 ]; then          # EOF / 无输入：正常退出
      printf '\n\n  已退出\n\n'; exit 0
    fi
    printf '\n'
    lk="$(printf '%s' "${ch:-}" | tr 'A-Z' 'a-z')"
    case "$lk" in
      1) do_deploy; pause ;;
      2) do_panel; pause ;;
      3) do_verify ask; pause ;;
      4) do_log; pause ;;
      5) do_run; pause ;;
      6) do_clear; pause ;;
      7) do_cmd ""; pause ;;
      8) do_uninstall; pause ;;
      9) do_about; pause ;;
      0) printf '\n  已退出\n\n'; exit 0 ;;
      q|Q) printf '\n  已退出\n\n'; exit 0 ;;
      "") : ;;   # 直接回车 = 刷新菜单
      *) warn "无效选项：${ch}"; sleep 1 ;;
    esac
  done
}

# ---------------- 使用统计（本机精确 + 全网匿名计数） ----------------
USAGE_LOG="$DATA_DIR/usage.log"

# 本机记一笔：只追加一行 epoch<TAB>动作，失败静默，不影响任何流程
usage_log() {
  [ -n "${DATA_DIR:-}" ] || return 0
  local k="${1:-other}"
  case "$k" in                       # 别名归一，避免 c/check 记成两条
    c|check|C)  k="check" ;;
    l|log|L)    k="log" ;;
    v|verify)   k="verify" ;;
    m|menu)     k="menu" ;;
    st|use)     k="stats" ;;
    a|info)     k="about" ;;
    install)    k="auto" ;;
  esac
  mkdir -p "$DATA_DIR" 2>/dev/null || return 0
  printf '%s\t%s\n' "$(date +%s)" "$k" >>"$USAGE_LOG" 2>/dev/null || true
  return 0
}

# 全网计数：打点（fire-and-forget，超时 4 秒，后台，绝不等它）
net_hit() {
  [ "${NET_STAT:-1}" = "0" ] && return 0
  ( curl -fsS -m 4 "https://abacus.jasoncameron.dev/hit/$NET_NS/$1" >/dev/null 2>&1 & ) >/dev/null 2>&1
  return 0
}

# 全网计数：读取（带缓存，默认 30 分钟；取不到就回空）
net_get() {
  local k="$1" ttl="${2:-30}" f now ts val
  f="$DATA_DIR/netcnt_$k"
  now="$(date +%s)"
  if [ -f "$f" ]; then
    IFS='|' read -r ts val < "$f" 2>/dev/null
    if [ -n "${ts:-}" ]; then
      # ttl<0：只读缓存（面板用，绝不联网）
      if [ "$ttl" -lt 0 ]; then printf '%s' "$val"; return 0; fi
      if [ "$ttl" -gt 0 ] && [ $(( (now - ts) / 60 )) -lt "$ttl" ]; then
        printf '%s' "$val"; return 0
      fi
    fi
  fi
  # ttl<0：面板/菜单用。缓存还没有时顺手在后台拉一次，本次先不显示，绝不阻塞
  if [ "$ttl" -lt 0 ]; then
    net_get "$k" 30 >/dev/null 2>&1 &
    return 1
  fi
  [ "${NET_STAT:-1}" = "0" ] && return 1
  val="$(curl -fsS -m 5 "https://abacus.jasoncameron.dev/get/$NET_NS/$k" 2>/dev/null \
        | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
  [ -z "$val" ] && return 1
  mkdir -p "$DATA_DIR" 2>/dev/null
  printf '%s|%s\n' "$now" "$val" > "$f" 2>/dev/null
  printf '%s' "$val"
}

# 面板与菜单共用的一行摘要（只读缓存，不联网）
usage_brief() {
  local n=0 i u
  [ -s "$USAGE_LOG" ] && n="$(wc -l < "$USAGE_LOG" | tr -d ' ')"
  if [ "${NET_STAT:-1}" = "0" ]; then
    printf '本机 %s 次 · 全网上报已关' "$n"; return 0
  fi
  i="$(net_get install -1 2>/dev/null || true)"
  u="$(net_get use -1 2>/dev/null || true)"
  if [ -n "${i}${u}" ]; then
    printf '本机 %s 次 · 全网部署 %s / 运行 %s' "$n" "${i:-?}" "${u:-?}"
  else
    printf '本机 %s 次 · 全网数字待读取（bash %s stats）' "$n" "$SCRIPT_NAME"
  fi
}

usage_label() {
  case "$1" in
    menu|m)            printf '主菜单' ;;
    check|c)           printf '巡检面板' ;;
    deploy)            printf '部署 / 更新' ;;
    auto|install)      printf '一键部署' ;;
    verify|v)          printf '区域校验' ;;
    log|l)             printf '查看日志' ;;
    run)               printf '手动跑一轮' ;;
    clear)             printf '清空统计' ;;
    cmd)               printf '原库命令' ;;
    setup)             printf '配置向导' ;;
    fix|links)         printf '修复快捷命令' ;;
    uninstall)         printf '卸载' ;;
    about)             printf '关于' ;;
    stats)             printf '使用统计' ;;
    *)                 printf '%s' "$1" ;;
  esac
}

do_stats() {
  local ns="${1:-}"
  title "使用统计"
  printf '\n'
  printf '  %s本机（精确，写在 %s）%s\n' "$BD" "$USAGE_LOG" "$N"

  if [ ! -s "$USAGE_LOG" ]; then
    note "还没有记录 —— 这个版本之后的每次调用都会记一笔（升级前的不计入）"
  else
    local total days first last
    total="$(wc -l < "$USAGE_LOG" | tr -d ' ')"
    days="$(cut -f1 "$USAGE_LOG" | while read -r _ts; do date -d "@${_ts}" '+%F' 2>/dev/null; done | sort -u | wc -l | tr -d ' ')"
    first="$(head -n1 "$USAGE_LOG" | cut -f1)"
    last="$(tail -n1 "$USAGE_LOG" | cut -f1)"
    printf '  %-14s %s 次\n' "累计调用" "$total"
    printf '  %-14s %s 天\n' "使用天数" "${days:-1}"
    printf '  %-14s %s\n' "首次" "$(date -d "@${first:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    printf '  %-14s %s\n' "最近" "$(date -d "@${last:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    printf '\n  %s各动作次数%s\n' "$BD" "$N"
    local k v lbl bw
    bw=18
    while read -r k v; do
      [ -z "$k" ] && continue
      lbl="$(usage_label "$k")"
      printf '   %s%-12s%s %s%4s%s  %s%s%s\n' "$BD" "$lbl" "$N" "$C" "$v" "$N" \
        "$DIM" "$(bar "$v" "$total" "$bw")" "$N"
    done < <(cut -f2 "$USAGE_LOG" | sort | uniq -c | sort -rn | awk '{print $2, $1}')
  fi

  printf '\n'
  printf '  %s全网（匿名计数，只统计次数）%s\n' "$BD" "$N"
  if [ "${NET_STAT:-1}" = "0" ]; then
    note "已关闭上报（NET_STAT=0）：本机不发送、也不读取全网数字"
    note "想恢复：编辑 ${CONF} 把 NET_STAT 改成 1"
  else
    local ins use ci cu
    ins="$(net_get install 30 || true)"
    use="$(net_get use 30 || true)"
    printf '  %-14s %s\n' "部署次数" "${ins:-取不到（网络或服务不可达）}"
    printf '  %-14s %s\n' "运行次数" "${use:-取不到（网络或服务不可达）}"
    note "口径：部署=每次 auto/部署成功；运行=每次脚本被调用；同一台反复用也会累加"
    note "只发一个 HTTP GET，不带主机名/IP/区域等任何信息；数字每 30 分钟最多读一次"
  fi

  printf '\n'
  printf '  %s说明%s\n' "$BD" "$N"
  printf '   %s· 本机明细是本地文件，想看原始记录：cat %s%s\n' "$DIM" "$USAGE_LOG" "$N"
  printf '   %s· 清掉本机统计：bash %s clear%s\n' "$DIM" "$SCRIPT_NAME" "$N"
  printf '\n'
  [ -n "$ns" ] && return 0
  return 0
}

# ---------------- 一键部署（不提问，按实际环境自愈） ----------------
# 只在缺东西时动手：uv 没有就装、Python <3.10 就用 uv 托管一个、索引不通就换源、
# 目录没有就 clone；命令写法始终是官方的 uv run python reanchor.py …
ensure_uv() {
  detect_uv && { ok "uv 已就绪：$UV_RESOLVED"; return 0; }
  warn "没找到 uv"
  ask_ok "现在自动安装 uv（官方脚本 → pip → 官方二进制）？" || {
    warn "跳过安装：后面只能用系统 python3，curl_cffi 多半装不上"
    return 1
  }

  if command -v curl >/dev/null 2>&1 && \
     curl -LsSf --max-time 90 https://astral.sh/uv/install.sh 2>/dev/null | sh >/dev/null 2>&1; then
    detect_uv || true
  fi
  if [ -z "${UV_RESOLVED:-}" ] && command -v pip3 >/dev/null 2>&1; then
    pip3 install -q --break-system-packages uv >/dev/null 2>&1 || pip3 install -q uv >/dev/null 2>&1 || true
    detect_uv || true
  fi
  if [ -z "${UV_RESOLVED:-}" ] && command -v python3 >/dev/null 2>&1; then
    python3 -m pip install -q --break-system-packages uv >/dev/null 2>&1 || \
      python3 -m pip install -q uv >/dev/null 2>&1 || true
    detect_uv || true
  fi
  if [ -z "${UV_RESOLVED:-}" ]; then
    # 最后兜底：直接下官方静态包解到 /usr/local/bin（带一个 GitHub 代理重试）
    local url tgz arc
    arc="$(uname -m 2>/dev/null)"; [ "$arc" = "aarch64" ] && arc="aarch64" || arc="x86_64"
    tgz="$DATA_DIR/uv.tar.gz"; mkdir -p "$DATA_DIR" 2>/dev/null
    for url in \
      "https://github.com/astral-sh/uv/releases/latest/download/uv-${arc}-unknown-linux-gnu.tar.gz" \
      "https://ghfast.top/https://github.com/astral-sh/uv/releases/latest/download/uv-${arc}-unknown-linux-gnu.tar.gz" ; do
      if curl -fLsS --max-time 120 -o "$tgz" "$url" 2>/dev/null && tar -tzf "$tgz" >/dev/null 2>&1; then
        tar -xzf "$tgz" -C "$DATA_DIR" >/dev/null 2>&1
        if [ -f "$DATA_DIR/uv-${arc}-unknown-linux-gnu/uv" ]; then
          install -m 755 "$DATA_DIR/uv-${arc}-unknown-linux-gnu/uv" /usr/local/bin/uv 2>/dev/null || \
            cp -f "$DATA_DIR/uv-${arc}-unknown-linux-gnu/uv" "$HOME/.local/bin/uv" 2>/dev/null || true
        fi
        detect_uv || true
        [ -n "${UV_RESOLVED:-}" ] && break
      fi
    done
  fi

  if [ -n "${UV_RESOLVED:-}" ]; then
    UV_BIN="$UV_RESOLVED"
    write_conf >/dev/null 2>&1 || true
    ok "uv 安装完成：$UV_RESOLVED（已写入 ${CONF} 的 UV_BIN）"
    return 0
  fi
  err "uv 装不上（网络全被挡？）"
  note "手动装：curl -LsSf https://astral.sh/uv/install.sh | sh"
  note "装完把路径写进 ${CONF}：UV_BIN=\"/实际路径/uv\""
  return 1
}

ensure_python() {
  [ -n "${UV_RESOLVED:-}" ] || return 1
  if "$UV_RESOLVED" python find '>=3.10' >/dev/null 2>&1; then
    ok "Python 满足要求：$("$UV_RESOLVED" python find '>=3.10' 2>/dev/null)"
    return 0
  fi
  warn "本机 Python 低于 3.10"
  ask_ok "用 uv 下载并托管 Python 3.12（约 30–40MB）？" || return 1
  if "$UV_RESOLVED" python install 3.12 >/dev/null 2>&1; then
    ok "已装好 Python 3.12（uv 托管）"
    return 0
  fi
  warn "默认源下载失败，换镜像再试"
  if UV_PYTHON_INSTALL_MIRROR="https://registry.npmmirror.com/-/binary/python-build-standalone/" \
     "$UV_RESOLVED" python install 3.12 >/dev/null 2>&1; then
    ok "已装好 Python 3.12（镜像源）"
    return 0
  fi
  err "Python 3.10+ 不可用，先手动装一个 python3.10 以上再跑"
  return 1
}

do_auto() {
  case "${1:-}" in -y|--yes) ASSUME_YES=1 ;; esac
  title "一键部署（回车静默 / m 手动逐步确认）"
  printf '\n'
  printf '  %s这次会做%s\n' "$BD" "$N"
  printf '   1. 安装目录   %s（没有就 clone，有就 git pull）\n' "$REPO_DIR"
  printf '   2. 依赖       uv（缺了自动装）+ Python 3.10+ + curl_cffi\n'
  printf '   3. 区域       %s（装完按出口 IP 再核对）\n' "${REGION:-US-San_Jose}"
  printf '   4. 定时任务   每 %s 分钟一轮，写进当前 root 的 crontab\n' "${CRON_STEP:-20}"
  printf '   5. 快捷命令   m / c / l 写进 /usr/local/bin\n'
  printf '   6. 首轮       后台跑一轮（约 6–10 分钟）\n'
  printf '  %s数据目录 %s%s\n' "$DIM" "$DATA_DIR" "$N"
  # 全程只问这一次：回车=静默全自动；m=手动，后面每一步都问
  if [ "${ASSUME_YES:-0}" != "1" ]; then
    local mode=""
    printf '  %s开始吗？直接回车 = 静默全自动安装 · 输入 m 再回车 = 手动逐步确认%s\n' "$Y" "$N"
    printf '  请选择 [回车]: '
    mode="$(read_choice)"
    printf '\n'
    case "$mode" in
      m|M) ASSUME_YES=0; printf '  %s→ 手动模式：每一步都会问你%s\n' "$DIM" "$N" ;;
      *)   ASSUME_YES=1; printf '  %s→ 静默全自动：一次跑完，不再打断%s\n' "$DIM" "$N" ;;
    esac
  fi
  printf '\n'

  ensure_uv || return 1
  ensure_python || true

  title "[1/6] 安装目录"
  mkdir -p "$DATA_DIR" 2>/dev/null
  detect_repo || true
  if [ -d "$REPO_DIR/.git" ]; then
    if ask_ok "从这里 git pull 更新代码？$REPO_DIR"; then
      git -C "$REPO_DIR" pull --ff-only >/dev/null 2>&1 && ok "已更新：$REPO_DIR" || warn "git pull 未成功，用现有代码继续"
    else
      note "跳过更新，用现有代码继续"
    fi
  elif [ -f "$REPO_DIR/reanchor.py" ]; then
    ok "已有 reanchor.py：$REPO_DIR"
  else
    command -v git >/dev/null 2>&1 || { err "没装 git：yum install -y git / apt install -y git"; return 1; }
    ask_ok "克隆仓库到 $REPO_DIR？" || { note "已跳过，退出部署"; return 1; }
    if git clone "$REPO_URL" "$REPO_DIR" >/dev/null 2>&1; then
      ok "克隆完成：$REPO_DIR"
    else
      err "克隆失败：$REPO_URL"
      return 1
    fi
  fi
  [ -f "$REPO_DIR/reanchor.py" ] || { err "目录里没有 reanchor.py"; return 1; }

  title "[2/6] 依赖"
  if ask_ok "现在 uv sync 安装依赖（curl_cffi 等）？"; then
    uv_sync || true
  else
    note "跳过安装，直接检查现有依赖"
  fi
  local r; r="$(runner)"
  if ( cd "$REPO_DIR" && $r -c "import curl_cffi" >/dev/null 2>&1 ); then
    ok "curl_cffi 可用（$( cd "$REPO_DIR" && $r -c "import curl_cffi;print(curl_cffi.__version__)" 2>/dev/null )）"
  else
    err "curl_cffi 不可用，动作会降级、--ip-version 不生效"
    note "手动修：cd $REPO_DIR && uv sync"
    return 1
  fi

  title "[3/6] 区域与协议族"
  auto_region
  if [ -z "${AR_CC:-}" ]; then
    warn "出口归属查不到，沿用配置里的 $REGION"
  elif [ "${CC_UNSUPPORTED:-0}" = "1" ]; then
    warn "本机出口 ${AR_CC} / ${AR_CITY} 不在官方 67 城内，沿用 $REGION（拉回效果会打折）"
  else
    note "实际归属 ${AR_CC} / ${AR_CITY}，当前 region：$REGION"
  fi
  ask_ipver
  CRON_STEP="${CRON_STEP:-20}"
  if ask_ok "按以上配置写入 ${CONF}？（region=$REGION，ip-version=${IP_VERSION:-跟随系统}，周期=${CRON_STEP} 分钟）"; then
    write_conf >/dev/null 2>&1 && ok "配置已写入：$CONF"
  else
    note "配置未写入，沿用 ${CONF} 里原有值"
  fi

  title "[4/6] 定时任务"
  local newline oldline
  newline="*/$CRON_STEP * * * * cd $REPO_DIR && $r reanchor.py $(run_args) >/dev/null 2>&1"
  oldline="$(crontab -l 2>/dev/null | grep 'reanchor.py run' | head -n1)"   # 先记下来再删，否则永远问不到
  cron_drop_reanchor
  local cur
  cur="$(crontab -l 2>/dev/null)"
  local do_write=1
  if [ -n "$oldline" ] && [ "$oldline" != "$newline" ]; then
    note "原有：$oldline"
    note "将改：$newline"
    if ! ask_ok "覆盖这条定时任务？"; then do_write=0; fi
  elif [ "${ASSUME_YES:-0}" != "1" ]; then
    note "将写入：$newline"
    if ! ask_ok "写入这条定时任务？"; then do_write=0; fi
  fi
  if [ "$do_write" -eq 1 ]; then
    { [ -n "$cur" ] && printf '%s\n' "$cur"; printf '%s\n' "$newline"; } | cron_write
    ok "定时任务已写入（每 $CRON_STEP 分钟）"
  else
    # 拒绝覆盖：把刚才删掉的原任务原样放回去，不能让它凭空消失
    { [ -n "$cur" ] && printf '%s\n' "$cur"; printf '%s\n' "$oldline"; } | cron_write
    warn "保留原定时任务（未改用新参数）"
  fi
  crontab -l 2>/dev/null | grep "reanchor.py run" | sed 's/^/     /'
  if ask_ok "写入 m / c / l 三个快捷命令到 /usr/local/bin ？"; then
    install_wrapper || true
  else
    note "跳过快捷命令，之后可用 bash $SCRIPT_NAME fix 重建"
  fi

  title "[5/6] 区域校验"
  do_verify no || true

  title "[6/6] 首轮"
  if [ "${REANCHOR_SKIP_RUN:-0}" = "1" ]; then
    note "已跳过首轮（REANCHOR_SKIP_RUN=1）"
  elif pgrep -f "reanchor.py run" >/dev/null 2>&1; then
    warn "已有一轮在跑，跳过"
  elif ! ask_ok "现在后台启动首轮？"; then
    note "已跳过首轮；之后可用菜单 5 或 bash $SCRIPT_NAME run"
  else
    ( cd "$REPO_DIR" && nohup $r reanchor.py $(run_args) >> "$DATA_DIR/launch.log" 2>&1 & ) >/dev/null 2>&1
    sleep 1
    ok "已启动首轮：$(run_args)"
    note "日志：$LOG   启动输出：$DATA_DIR/launch.log"
  fi

  net_hit install
  printf '\n'
  ok "一键部署完成"
  note "看状态：c    主菜单：m    日志：l"
  note "首次判定要等一轮跑完（约 6–10 分钟）才有记录"
  return 0
}

# ---------------- 入口 ----------------
# 每次被调用记一笔：本机精确写入 usage.log，同时给全网计数 +1（后台、4 秒超时、失败无所谓）
if [ "${REANCHOR_NO_STAT:-0}" != "1" ]; then
  usage_log "${1:-menu}"
  case "${1:-}" in stats|st|use) : ;; *) net_hit use ;; esac
fi

case "${1:-}" in
  check|c|C)  do_panel ;;
  deploy)     do_deploy ;;
  auto|install) do_auto "${2:-}" ;;
  verify|v|V) do_verify "${2:-ask}" ;;
  log|l|L)    do_log ;;
  run)        do_run ;;
  clear)      do_clear ;;
  cmd)        do_cmd "${2:-}" ;;
  setup)      first_setup ;;
  fix|links|link)
              title "修复快捷命令"
              note "只重建 m / c / l 三个 shell 命令，不联网、不改配置"
              printf '\n'
              install_wrapper ;;

  intro)      show_intro ;;
  uninstall)  do_uninstall ;;
  stats|st|use) do_stats ;;
  about|info|a) do_about ;;
  ""|-m|menu) menu ;;
  *) printf '用法: bash %s [check|c|deploy|auto|verify|log|run|clear|cmd|setup|fix|stats|about|uninstall]\n' "$SCRIPT_NAME" ;;
esac
