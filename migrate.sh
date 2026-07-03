#!/usr/bin/env bash
set -Eeuo pipefail

readonly LOCAL_CLIENT_ENV="/etc/s3server/client.env"
readonly LOCAL_MINIO_ENV="/etc/s3server/minio.env"
readonly MIGRATION_LOCK="/run/lock/s3-migrate.lock"

MC_CONFIG_DIR=""

log() { printf '\033[1;32m[s3-migrate]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }
usage() {
  cat <<'EOF'
用法：
  sudo s3-migrate import   # 任意 S3 → 本机
  sudo s3-migrate export   # 本机 → 任意 S3

也可用环境变量实现完全无人值守：
  REMOTE_ENDPOINT, REMOTE_REGION, REMOTE_BUCKET, REMOTE_PREFIX,
  REMOTE_ACCESS_KEY, REMOTE_SECRET_KEY, REMOTE_INSECURE=true|false

迁移会覆盖同名对象，但不会删除目标端多余对象；中断后直接重跑即可续传。
EOF
}
prompt() {
  local name=$1 label=$2 default=${3:-} value has_default=false
  (($# >= 3)) && has_default=true
  [[ -n "${!name+x}" ]] && return
  if [[ ! -t 0 ]]; then
    [[ "$has_default" == true ]] && printf -v "$name" '%s' "$default" && return
    die "非交互迁移缺少变量：${name}"
  fi
  read -r -p "${label}${default:+ [${default}]}: " value
  printf -v "$name" '%s' "${value:-$default}"
}
prompt_secret() {
  local name=$1 label=$2 value
  [[ -n "${!name:-}" ]] && return
  [[ -t 0 ]] || die "非交互迁移缺少变量：${name}"
  read -r -s -p "${label}: " value; printf '\n'
  printf -v "$name" '%s' "$value"
}
load_env() {
  [[ ${EUID} -eq 0 ]] || die "请用 sudo 运行，以读取本机凭据"
  [[ -r "$LOCAL_CLIENT_ENV" && -r "$LOCAL_MINIO_ENV" ]] || die "未找到本机配置，请先运行 install.sh"
  # 文件由安装器生成并且仅 root 可写。
  set -a
  # shellcheck disable=SC1090
  source "$LOCAL_CLIENT_ENV"
  # shellcheck disable=SC1090
  source <(grep -v '^MINIO_OPTS=' "$LOCAL_MINIO_ENV")
  set +a
  command -v mc >/dev/null || die "找不到 mc 客户端"
}
path_of() {
  local alias=$1 bucket=$2 prefix=${3#/}
  prefix=${prefix%/}
  printf '%s/%s%s' "$alias" "$bucket" "${prefix:+/${prefix}}"
}
main() {
  local mode=${1:-}
  [[ "$mode" == import || "$mode" == export ]] || { usage; exit 2; }
  load_env
  install -d -m 0755 /run/lock
  mkdir -m 0700 "$MIGRATION_LOCK" 2>/dev/null || die "已有迁移任务运行中"
  trap 'rm -rf "${MC_CONFIG_DIR:-}"; rmdir "$MIGRATION_LOCK" 2>/dev/null || true' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  prompt REMOTE_ENDPOINT "远端 S3 端点（含 https://）"
  prompt REMOTE_REGION "远端区域" "us-east-1"
  prompt REMOTE_BUCKET "远端存储桶"
  prompt REMOTE_PREFIX "远端 Key 前缀（可留空）" ""
  prompt REMOTE_ACCESS_KEY "远端 Access Key ID"
  prompt_secret REMOTE_SECRET_KEY "远端 Secret Access Key"
  REMOTE_INSECURE=${REMOTE_INSECURE:-false}
  ALLOW_INSECURE_HTTP=${ALLOW_INSECURE_HTTP:-false}
  REMOTE_PATH_STYLE=${REMOTE_PATH_STYLE:-auto}
  MIGRATION_WORKERS=${MIGRATION_WORKERS:-16}
  MIGRATION_ATTEMPTS=${MIGRATION_ATTEMPTS:-5}
  MIGRATION_MD5=${MIGRATION_MD5:-true}
  MIGRATION_VERIFY=${MIGRATION_VERIFY:-true}
  REMOTE_ENDPOINT=${REMOTE_ENDPOINT%/}
  [[ "$REMOTE_INSECURE" == true || "$REMOTE_INSECURE" == false ]] || die "REMOTE_INSECURE 只能是 true 或 false"
  [[ "$ALLOW_INSECURE_HTTP" == true || "$ALLOW_INSECURE_HTTP" == false ]] || die "ALLOW_INSECURE_HTTP 只能是 true 或 false"
  [[ "$REMOTE_PATH_STYLE" == auto || "$REMOTE_PATH_STYLE" == on || "$REMOTE_PATH_STYLE" == off ]] || die "REMOTE_PATH_STYLE 格式无效"
  [[ "$MIGRATION_WORKERS" =~ ^[0-9]+$ ]] && ((MIGRATION_WORKERS >= 1 && MIGRATION_WORKERS <= 256)) || die "MIGRATION_WORKERS 必须为 1-256"
  [[ "$MIGRATION_ATTEMPTS" =~ ^[0-9]+$ ]] && ((MIGRATION_ATTEMPTS >= 1 && MIGRATION_ATTEMPTS <= 20)) || die "MIGRATION_ATTEMPTS 必须为 1-20"
  [[ "$MIGRATION_MD5" == true || "$MIGRATION_MD5" == false ]] || die "MIGRATION_MD5 只能是 true 或 false"
  [[ "$MIGRATION_VERIFY" == true || "$MIGRATION_VERIFY" == false ]] || die "MIGRATION_VERIFY 只能是 true 或 false"
  [[ "$REMOTE_ENDPOINT" == http://* || "$REMOTE_ENDPOINT" == https://* ]] || die "远端端点必须以 http:// 或 https:// 开头"
  [[ "$REMOTE_ENDPOINT" != http://* || "$ALLOW_INSECURE_HTTP" == true ]] || die "HTTP 会明文传输凭据；确需使用时设置 ALLOW_INSECURE_HTTP=true"

  export MC_CONFIG_DIR
  MC_CONFIG_DIR=$(mktemp -d)
  trap 'rm -rf "$MC_CONFIG_DIR"; rmdir "$MIGRATION_LOCK" 2>/dev/null || true' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mc alias set local http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" --api S3v4 --path on >/dev/null
  local insecure=()
  [[ "$REMOTE_INSECURE" == true ]] && insecure=(--insecure)
  mc alias set remote "$REMOTE_ENDPOINT" "$REMOTE_ACCESS_KEY" "$REMOTE_SECRET_KEY" --api S3v4 --path "$REMOTE_PATH_STYLE" "${insecure[@]}" >/dev/null
  unset REMOTE_SECRET_KEY MINIO_ROOT_PASSWORD AWS_SECRET_ACCESS_KEY

  local local_path remote_path source target
  local_path=$(path_of local "$S3_BUCKET" "$S3_PREFIX")
  remote_path=$(path_of remote "$REMOTE_BUCKET" "$REMOTE_PREFIX")
  if [[ "$mode" == import ]]; then
    source=$remote_path; target=$local_path
  else
    source=$local_path; target=$remote_path
    mc mb --ignore-existing --region "$REMOTE_REGION" "remote/${REMOTE_BUCKET}" "${insecure[@]}" >/dev/null
  fi

  log "开始迁移：${source} → ${target}"
  local -a mirror_args=(--overwrite --retry --summary)
  mc mirror --help 2>&1 | grep -q -- '--max-workers' && mirror_args+=(--max-workers "$MIGRATION_WORKERS")
  [[ "$MIGRATION_MD5" == true ]] && mirror_args+=(--md5)
  local attempt delay
  for ((attempt=1; attempt<=MIGRATION_ATTEMPTS; attempt++)); do
    log "传输尝试 ${attempt}/${MIGRATION_ATTEMPTS}（并发上限 ${MIGRATION_WORKERS}）"
    if mc mirror "${mirror_args[@]}" "${insecure[@]}" "$source" "$target"; then break; fi
    ((attempt < MIGRATION_ATTEMPTS)) || die "迁移重试后仍失败"
    delay=$((1 << (attempt - 1))); ((delay > 30)) && delay=30
    warn "${delay} 秒后继续重试"
    sleep "$delay"
  done
  if [[ "$MIGRATION_VERIFY" == true ]]; then
    local diff_output
    diff_output=$(mktemp)
    mc diff "${insecure[@]}" "$source" "$target" >"$diff_output" || die "迁移后核对失败"
    if [[ -s "$diff_output" ]]; then
      sed -n '1,50p' "$diff_output" >&2
      rm -f "$diff_output"
      die "迁移后仍存在对象名、大小或时间差异"
    fi
    rm -f "$diff_output"
  fi
  log "迁移完成并通过核对。目标端额外对象未被删除。"
}

main "$@"
