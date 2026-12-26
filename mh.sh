#!/usr/bin/env bash
# 运行期全局配置（PROJECT_NAME 及以下变量）由 lib-mihomo/*.sh 各模块消费，
# 跨文件引用 shellcheck 不可见，文件级豁免 SC2034（unused）。
# 从 mihomo-manager（mmb）并入：模块平铺在 lib-mihomo/，加载顺序见 env.sh 的 MMB_MODULES。
# shellcheck disable=SC2034
set -Eeuo pipefail

umask 077

PROJECT_NAME="Mihomo 管理器"
SCRIPT_VERSION="1.13.11"
REPO_OWNER="yifyangvan"
REPO_NAME="Singbox-Manager"

INSTALL_BIN="${INSTALL_BIN:-/usr/local/bin/mmb}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/mihomo-manager}"
BASE_DIR="${BASE_DIR:-/usr/local/etc/mihomo-manager}"

MIHOMO_BIN="${MIHOMO_BIN:-/usr/local/bin/mihomo}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
SERVICE_NAME="${SERVICE_NAME:-mihomo-manager}"
ARGO_SERVICE_NAME="${ARGO_SERVICE_NAME:-mihomo-manager-argo}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_ROOT=""
if [ -f "${SCRIPT_DIR}/lib-mihomo/env.sh" ]; then
  SOURCE_ROOT="${SCRIPT_DIR}"
  # shellcheck source=lib-mihomo/env.sh
  . "${SCRIPT_DIR}/lib-mihomo/env.sh"
elif [ -f "${LIB_DIR}/env.sh" ]; then
  # shellcheck source=/usr/local/lib/mihomo-manager/env.sh
  . "${LIB_DIR}/env.sh"
else
  echo "未找到 env.sh。" >&2
  exit 1
fi

require_bash4

# 职责模块（lib-mihomo/*.sh）：开发态先找 SCRIPT_DIR/lib-mihomo，安装态回退 LIB_DIR（顺序见 MMB_MODULES）
if ! mmb_load_all; then
  exit 1
fi

setup_common_traps

if [ "${MMB_TEST_MODE:-0}" != "1" ]; then
  # 测试钩子：MMB_TEST_MODE=1 时供 tests/mihomo-suite-load.sh source 本文件做函数级验证
  cli_main "$@"
fi
