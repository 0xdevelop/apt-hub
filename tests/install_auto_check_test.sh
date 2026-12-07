#!/usr/bin/env bash
# 验证 install_auto_check.sh 的渲染、安装路径、卸载、root 拒绝与幂等；不改动本机 systemd。
set -euo pipefail
export LC_ALL=C
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="$(mktemp -d "${ROOT}/tmp/install-auto-check-test.XXXXXX")"
PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$*"; }

git_identity() { git -c user.name='fixture' -c user.email='fixture@invalid' "$@"; }

# 在隔离目录放入脚本、模板、假命令和本地 git 身份。
setup_tree() {
  local dest="$1"
  rm -rf -- "${dest}"
  mkdir -p "${dest}/scripts" "${dest}/templates/systemd" "${dest}/tmp" "${dest}/bin" \
    "${dest}/home" "${dest}/runtime" "${dest}/fake-root/etc/systemd/system"
  cp -- "${ROOT}/scripts/install_auto_check.sh" "${dest}/scripts/"
  cp -- "${ROOT}/templates/systemd/apt-hub-auto-check.service" \
    "${ROOT}/templates/systemd/apt-hub-auto-check.user.service" \
    "${ROOT}/templates/systemd/apt-hub-auto-check.timer" \
    "${dest}/templates/systemd/"
  git init -q -b main "${dest}"
  git -C "${dest}" config user.name fixture
  git -C "${dest}" config user.email fixture@invalid
  git -C "${dest}" add -- scripts templates
  git_identity -C "${dest}" commit -qm init
  git init -q --bare "${dest}.git"
  git -C "${dest}" remote add origin "${dest}.git"
  install_fakes "${dest}"
}

install_fakes() {
  local dest="$1"
  cat >"${dest}/bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
log="${FAKE_LOG:-/dev/null}"
printf 'systemctl %s\n' "$*" >>"${log}"
if [[ "${1:-}" == --user ]]; then
  shift
  printf 'systemctl --user %s\n' "$*" >>"${log}"
fi
case "${1:-}" in
  --version)
    printf 'systemd %s (fake)\n' "${FAKE_SYSTEMD_VERSION:-255}"
    exit 0
    ;;
esac
exit 0
SH
  cat >"${dest}/bin/loginctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'loginctl %s\n' "$*" >>"${FAKE_LOG:-/dev/null}"
if [[ "${FAKE_LOGINCTL_FAIL:-0}" -eq 1 ]]; then
  exit 1
fi
exit 0
SH
  cat >"${dest}/bin/sudo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'sudo %s\n' "$*" >>"${FAKE_LOG:-/dev/null}"
if [[ "${1:-}" == -u ]]; then
  shift 2
  if [[ "${1:-}" == env ]]; then
    shift
    while [[ $# -gt 0 && "$1" == *=* ]]; do
      shift
    done
  fi
  exec "$@"
fi
if [[ "${1:-}" == tee ]]; then
  target="$2"
  case "${target}" in
    /etc/systemd/system/*)
      mkdir -p -- "${FAKE_ROOT}${target%/*}"
      exec tee "${FAKE_ROOT}${target}" >/dev/null
      ;;
  esac
fi
if [[ "${1:-}" == mkdir || "${1:-}" == rm || "${1:-}" == systemctl || "${1:-}" == loginctl ]]; then
  if [[ "${1:-}" == mkdir ]]; then
    args=()
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        /etc/*) args+=("${FAKE_ROOT}$1") ;;
        *) args+=("$1") ;;
      esac
      shift
    done
    exec mkdir "${args[@]}"
  fi
  if [[ "${1:-}" == rm ]]; then
    args=()
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        /etc/*) args+=("${FAKE_ROOT}$1") ;;
        *) args+=("$1") ;;
      esac
      shift
    done
    exec rm "${args[@]}"
  fi
  exec "$@"
fi
exec "$@"
SH
  cat >"${dest}/bin/id" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
real_id="$(command -v -p id 2>/dev/null || true)"
# 优先走系统 id；仅在测试要求伪装 root 时改写。
if [[ "${FAKE_ROOT_USER:-0}" -eq 1 ]]; then
  case "$*" in
    -u) printf '0\n'; exit 0 ;;
    -un) printf 'root\n'; exit 0 ;;
    -u\ --\ *|'-u -- '*) printf '0\n'; exit 0 ;;
  esac
fi
if [[ -n "${real_id}" ]]; then
  exec "${real_id}" "$@"
fi
# command -v -p 不可用时回退常见路径
for p in /usr/bin/id /bin/id; do
  if [[ -x "$p" ]]; then
    exec "$p" "$@"
  fi
done
exit 1
SH
  chmod 755 "${dest}/bin/systemctl" "${dest}/bin/loginctl" "${dest}/bin/sudo" "${dest}/bin/id"
}

run_install() {
  local dest="$1"
  shift
  local log="${dest}/cmd.log"
  : >"${log}"
  env \
    HOME="${dest}/home" \
    XDG_CONFIG_HOME="${dest}/home/.config" \
    XDG_RUNTIME_DIR="${dest}/runtime" \
    PATH="${dest}/bin:${PATH}" \
    FAKE_LOG="${log}" \
    FAKE_ROOT="${dest}/fake-root" \
    FAKE_SYSTEMD_VERSION="${FAKE_SYSTEMD_VERSION:-255}" \
    FAKE_LOGINCTL_FAIL="${FAKE_LOGINCTL_FAIL:-0}" \
    FAKE_ROOT_USER="${FAKE_ROOT_USER:-0}" \
    SUDO_USER="${SUDO_USER:-}" \
    bash "${dest}/scripts/install_auto_check.sh" "$@"
}

# --dry-run 渲染用户级单元，替换占位且不写入。
setup_tree "${BASE}/print-user"
out="${BASE}/print-user/run.out"
rc=0
run_install "${BASE}/print-user" --dry-run >"${out}" 2>"${BASE}/print-user/run.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && grep -q "repo=${BASE}/print-user" "${out}" \
  && grep -q "dest=${BASE}/print-user/home/.config/systemd/user" "${out}" \
  && grep -q "mode=user" "${out}" \
  && grep -q "WorkingDirectory=${BASE}/print-user" "${out}" \
  && grep -q "ExecStart=${BASE}/print-user/scripts/auto_check.sh" "${out}" \
  && grep -Fq "OnCalendar=*-*-* 12:17:00" "${out}" \
  && ! grep -q '@REPO@' "${out}" \
  && ! grep -qE '^User=' "${out}" \
  && [[ ! -e "${BASE}/print-user/home/.config/systemd/user/apt-hub-auto-check.timer" ]] \
  && ! grep -q 'enable --now' "${BASE}/print-user/cmd.log"
then
  pass '用户级 --dry-run 渲染正确且不写入'
else
  fail "用户级 --dry-run 失败 rc=${rc} out=$(cat "${out}") err=$(cat "${BASE}/print-user/run.err") log=$(cat "${BASE}/print-user/cmd.log")"
fi

# --print 与 --dry-run 等价，系统级带 User=/Group=。
setup_tree "${BASE}/print-system"
out="${BASE}/print-system/run.out"
rc=0
run_install "${BASE}/print-system" --system --print >"${out}" 2>"${BASE}/print-system/run.err" || rc=$?
me="$(id -un)"
if [[ "${rc}" -eq 0 ]] \
  && grep -q 'mode=system' "${out}" \
  && grep -q "dest=/etc/systemd/system" "${out}" \
  && grep -q "User=${me}" "${out}" \
  && grep -q "Group=${me}" "${out}" \
  && grep -q "WorkingDirectory=${BASE}/print-system" "${out}" \
  && ! grep -q '@USER@' "${out}" \
  && [[ ! -e "${BASE}/print-system/fake-root/etc/systemd/system/apt-hub-auto-check.service" ]]
then
  pass '系统级 --print 渲染 User/Group 与目标路径'
else
  fail "系统级 --print 失败 rc=${rc} out=$(cat "${out}") err=$(cat "${BASE}/print-system/run.err")"
fi

# 用户级安装写入隔离 HOME，并 enable timer、尝试 linger。
setup_tree "${BASE}/user-install"
rc=0
run_install "${BASE}/user-install" >"${BASE}/user-install/run.out" 2>"${BASE}/user-install/run.err" || rc=$?
user_service="${BASE}/user-install/home/.config/systemd/user/apt-hub-auto-check.service"
user_timer="${BASE}/user-install/home/.config/systemd/user/apt-hub-auto-check.timer"
if [[ "${rc}" -eq 0 ]] \
  && [[ -f "${user_service}" && -f "${user_timer}" ]] \
  && grep -q "WorkingDirectory=${BASE}/user-install" "${user_service}" \
  && ! grep -q '^User=' "${user_service}" \
  && grep -q 'OnCalendar=\*-\*-\* 12:17:00' "${user_timer}" \
  && grep -q 'systemctl --user daemon-reload' "${BASE}/user-install/cmd.log" \
  && grep -q 'systemctl --user enable --now apt-hub-auto-check.timer' "${BASE}/user-install/cmd.log" \
  && grep -q 'loginctl enable-linger' "${BASE}/user-install/cmd.log"
then
  pass '用户级安装写入隔离目录并启用 timer'
else
  fail "用户级安装失败 rc=${rc} out=$(cat "${BASE}/user-install/run.out") err=$(cat "${BASE}/user-install/run.err") log=$(cat "${BASE}/user-install/cmd.log")"
fi

# 重复安装覆盖并再次 reload/enable。
: >"${BASE}/user-install/cmd.log"
printf 'old\n' >"${user_service}"
rc=0
run_install "${BASE}/user-install" >"${BASE}/user-install/re.out" 2>"${BASE}/user-install/re.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && grep -q "WorkingDirectory=${BASE}/user-install" "${user_service}" \
  && ! grep -qx 'old' "${user_service}" \
  && grep -q 'systemctl --user daemon-reload' "${BASE}/user-install/cmd.log" \
  && grep -q 'systemctl --user enable --now apt-hub-auto-check.timer' "${BASE}/user-install/cmd.log"
then
  pass '用户级重复安装覆盖并重载'
else
  fail "用户级幂等失败 rc=${rc} out=$(cat "${BASE}/user-install/re.out") err=$(cat "${BASE}/user-install/re.err") log=$(cat "${BASE}/user-install/cmd.log")"
fi

# 用户级卸载删除隔离单元，且不调用 linger 关闭。
rc=0
run_install "${BASE}/user-install" --uninstall >"${BASE}/user-install/un.out" 2>"${BASE}/user-install/un.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && [[ ! -e "${user_service}" && ! -e "${user_timer}" ]] \
  && grep -q 'disable --now apt-hub-auto-check.timer' "${BASE}/user-install/cmd.log" \
  && ! grep -q 'disable-linger\|linger no' "${BASE}/user-install/cmd.log" \
  && ! grep -q 'disable-linger' "${BASE}/user-install/un.out" \
  && ! grep -q 'disable-linger' "${BASE}/user-install/un.err"
then
  pass '用户级卸载删除单元且不关 linger'
else
  fail "用户级卸载失败 rc=${rc} out=$(cat "${BASE}/user-install/un.out") err=$(cat "${BASE}/user-install/un.err") log=$(cat "${BASE}/user-install/cmd.log")"
fi

# 系统级安装经假 sudo 写入隔离 /etc，不写真实系统目录。
setup_tree "${BASE}/sys-install"
rc=0
run_install "${BASE}/sys-install" --system >"${BASE}/sys-install/run.out" 2>"${BASE}/sys-install/run.err" || rc=$?
sys_service="${BASE}/sys-install/fake-root/etc/systemd/system/apt-hub-auto-check.service"
sys_timer="${BASE}/sys-install/fake-root/etc/systemd/system/apt-hub-auto-check.timer"
if [[ "${rc}" -eq 0 ]] \
  && [[ -f "${sys_service}" && -f "${sys_timer}" ]] \
  && grep -q "User=$(id -un)" "${sys_service}" \
  && grep -q "Group=$(id -un)" "${sys_service}" \
  && grep -q "WorkingDirectory=${BASE}/sys-install" "${sys_service}" \
  && grep -q 'sudo systemctl daemon-reload' "${BASE}/sys-install/cmd.log" \
  && grep -q 'sudo systemctl enable --now apt-hub-auto-check.timer' "${BASE}/sys-install/cmd.log" \
  && [[ ! -e /etc/systemd/system/apt-hub-auto-check.service ]]
then
  pass '系统级安装写入隔离 /etc 并调用 sudo systemctl'
else
  fail "系统级安装失败 rc=${rc} out=$(cat "${BASE}/sys-install/run.out") err=$(cat "${BASE}/sys-install/run.err") log=$(cat "${BASE}/sys-install/cmd.log")"
fi

# 系统级重复安装覆盖。
: >"${BASE}/sys-install/cmd.log"
printf 'old\n' >"${sys_service}"
rc=0
run_install "${BASE}/sys-install" --system >"${BASE}/sys-install/re.out" 2>"${BASE}/sys-install/re.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && grep -q "User=$(id -un)" "${sys_service}" \
  && ! grep -qx 'old' "${sys_service}" \
  && grep -q 'sudo systemctl daemon-reload' "${BASE}/sys-install/cmd.log"
then
  pass '系统级重复安装覆盖并重载'
else
  fail "系统级幂等失败 rc=${rc} out=$(cat "${BASE}/sys-install/re.out") err=$(cat "${BASE}/sys-install/re.err")"
fi

# 系统级卸载删除隔离单元。
rc=0
run_install "${BASE}/sys-install" --system --uninstall >"${BASE}/sys-install/un.out" 2>"${BASE}/sys-install/un.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && [[ ! -e "${sys_service}" && ! -e "${sys_timer}" ]] \
  && grep -q 'sudo rm ' "${BASE}/sys-install/cmd.log"
then
  pass '系统级卸载删除隔离单元'
else
  fail "系统级卸载失败 rc=${rc} out=$(cat "${BASE}/sys-install/un.out") err=$(cat "${BASE}/sys-install/un.err") log=$(cat "${BASE}/sys-install/cmd.log")"
fi

# 伪装 root 且无 SUDO_USER 时拒绝安装。
setup_tree "${BASE}/root-deny"
rc=0
FAKE_ROOT_USER=1 run_install "${BASE}/root-deny" >"${BASE}/root-deny/run.out" 2>"${BASE}/root-deny/run.err" || rc=$?
if [[ "${rc}" -ne 0 ]] \
  && grep -q '拒绝直接以 root 作为维护用户' "${BASE}/root-deny/run.err" \
  && [[ ! -e "${BASE}/root-deny/home/.config/systemd/user/apt-hub-auto-check.timer" ]]
then
  pass '拒绝直接以 root 作为维护用户'
else
  fail "root 拒绝失败 rc=${rc} out=$(cat "${BASE}/root-deny/run.out") err=$(cat "${BASE}/root-deny/run.err")"
fi

# 缺少 git 身份时拒绝安装，但 --dry-run 同样走该前置检查。
setup_tree "${BASE}/no-git"
git -C "${BASE}/no-git" config --unset user.name
git -C "${BASE}/no-git" config --unset user.email
# 不改真实全局配置；运行时用 GIT_CONFIG_GLOBAL=/dev/null 隔离。
rc=0
env \
  HOME="${BASE}/no-git/home" \
  XDG_CONFIG_HOME="${BASE}/no-git/home/.config" \
  XDG_RUNTIME_DIR="${BASE}/no-git/runtime" \
  PATH="${BASE}/no-git/bin:${PATH}" \
  FAKE_LOG="${BASE}/no-git/cmd.log" \
  FAKE_ROOT="${BASE}/no-git/fake-root" \
  GIT_CONFIG_GLOBAL=/dev/null \
  GIT_CONFIG_SYSTEM=/dev/null \
  bash "${BASE}/no-git/scripts/install_auto_check.sh" --dry-run \
  >"${BASE}/no-git/run.out" 2>"${BASE}/no-git/run.err" || rc=$?
if [[ "${rc}" -ne 0 ]] && grep -q '未配置 git user.name / user.email' "${BASE}/no-git/run.err"; then
  pass '未配置 git 身份时拒绝'
else
  fail "缺 git 身份未拦截 rc=${rc} out=$(cat "${BASE}/no-git/run.out") err=$(cat "${BASE}/no-git/run.err")"
fi

# 缺少 origin 时拒绝。
setup_tree "${BASE}/no-origin"
git -C "${BASE}/no-origin" remote remove origin
rc=0
run_install "${BASE}/no-origin" --dry-run >"${BASE}/no-origin/run.out" 2>"${BASE}/no-origin/run.err" || rc=$?
if [[ "${rc}" -ne 0 ]] && grep -q '没有可解析的 origin 远程' "${BASE}/no-origin/run.err"; then
  pass '缺少 origin 时拒绝'
else
  fail "缺 origin 未拦截 rc=${rc} out=$(cat "${BASE}/no-origin/run.out") err=$(cat "${BASE}/no-origin/run.err")"
fi

# systemd 过低时拒绝。
setup_tree "${BASE}/old-systemd"
rc=0
FAKE_SYSTEMD_VERSION=239 run_install "${BASE}/old-systemd" --dry-run \
  >"${BASE}/old-systemd/run.out" 2>"${BASE}/old-systemd/run.err" || rc=$?
if [[ "${rc}" -ne 0 ]] && grep -q 'systemd 版本过低: 239' "${BASE}/old-systemd/run.err"; then
  pass 'systemd 低于 240 时拒绝'
else
  fail "旧 systemd 未拦截 rc=${rc} out=$(cat "${BASE}/old-systemd/run.out") err=$(cat "${BASE}/old-systemd/run.err")"
fi

# 卸载 --dry-run 只打印路径，不删除已有文件。
setup_tree "${BASE}/un-print"
mkdir -p "${BASE}/un-print/home/.config/systemd/user"
printf 'keep\n' >"${BASE}/un-print/home/.config/systemd/user/apt-hub-auto-check.timer"
rc=0
run_install "${BASE}/un-print" --uninstall --dry-run >"${BASE}/un-print/run.out" 2>"${BASE}/un-print/run.err" || rc=$?
if [[ "${rc}" -eq 0 ]] \
  && grep -q "${BASE}/un-print/home/.config/systemd/user/apt-hub-auto-check.timer" "${BASE}/un-print/run.out" \
  && [[ -f "${BASE}/un-print/home/.config/systemd/user/apt-hub-auto-check.timer" ]] \
  && grep -qx 'keep' "${BASE}/un-print/home/.config/systemd/user/apt-hub-auto-check.timer"
then
  pass '卸载 --dry-run 只打印路径不删文件'
else
  fail "卸载 dry-run 失败 rc=${rc} out=$(cat "${BASE}/un-print/run.out") err=$(cat "${BASE}/un-print/run.err")"
fi

# 确认测试未向系统级目录写入真实单元。
if [[ ! -e /etc/systemd/system/apt-hub-auto-check.service ]] \
  && [[ ! -e /etc/systemd/system/apt-hub-auto-check.timer ]]; then
  pass '未向系统级目录写入真实单元'
else
  fail '测试写入了真实 /etc/systemd/system 单元'
fi

printf 'RESULT pass=%s fail=%s evidence=%s\n' "${PASS}" "${FAIL}" "${BASE}"
[[ "${FAIL}" -eq 0 ]]
