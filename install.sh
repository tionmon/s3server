#!/usr/bin/env bash
set -Eeuo pipefail

readonly APP_NAME="s3server"
readonly CONFIG_DIR="/etc/${APP_NAME}"
readonly DATA_DIR_DEFAULT="/var/lib/${APP_NAME}/data"
readonly MINIO_ENV="${CONFIG_DIR}/minio.env"
readonly CLIENT_ENV="${CONFIG_DIR}/client.env"
readonly CADDYFILE="/etc/caddy/Caddyfile"
readonly CADDY_BEGIN="# BEGIN s3server (managed by install.sh)"
readonly CADDY_END="# END s3server"

log()  { printf '\033[1;32m[s3server]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

need_root() {
  [[ ${EUID} -eq 0 ]] || die "请用 root 运行：sudo bash install.sh"
  [[ "$(uname -s)" == "Linux" ]] || die "此脚本仅支持 Linux"
  command -v systemctl >/dev/null || die "当前系统没有 systemd/systemctl"
}

prompt() {
  local name=$1 label=$2 default=${3:-} value has_default=false
  (($# >= 3)) && has_default=true
  if [[ -n "${!name+x}" ]]; then return; fi
  if [[ ! -t 0 ]]; then
    [[ "$has_default" == true ]] && printf -v "$name" '%s' "$default" && return
    die "非交互安装缺少环境变量：${name}"
  fi
  read -r -p "${label}${default:+ [${default}]}: " value
  printf -v "$name" '%s' "${value:-$default}"
}

prompt_secret() {
  local name=$1 label=$2 value
  [[ -n "${!name:-}" ]] && return
  if [[ ! -t 0 ]]; then die "非交互安装缺少环境变量：${name}"; fi
  read -r -s -p "${label}: " value; printf '\n'
  printf -v "$name" '%s' "$value"
}

random_secret() {
  if command -v openssl >/dev/null; then
    openssl rand -base64 36 | tr -d '\n/+=' | cut -c1-40
  else
    od -An -N24 -tx1 /dev/urandom | tr -d ' 
' | cut -c1-40
  fi
}

load_existing_config() {
  if [[ -r "$CLIENT_ENV" ]]; then
    source "$CLIENT_ENV"
    DOMAIN=${DOMAIN:-${S3_ENDPOINT#https://}}
    REGION=${REGION:-$S3_REGION}
    BUCKET=${BUCKET:-$S3_BUCKET}
    PREFIX=${PREFIX:-$S3_PREFIX}
    ACCESS_KEY=${ACCESS_KEY:-$AWS_ACCESS_KEY_ID}
    SECRET_KEY=${SECRET_KEY:-$AWS_SECRET_ACCESS_KEY}
  fi
  if [[ -r "$MINIO_ENV" ]]; then
    source <(grep -v '^MINIO_OPTS=' "$MINIO_ENV")
    DATA_DIR=${DATA_DIR:-$MINIO_VOLUMES}
    ADMIN_ACCESS_KEY=${ADMIN_ACCESS_KEY:-$MINIO_ROOT_USER}
    ADMIN_SECRET_KEY=${ADMIN_SECRET_KEY:-$MINIO_ROOT_PASSWORD}
  fi
}

validate_inputs() {
  DOMAIN=${DOMAIN#http://}; DOMAIN=${DOMAIN#https://}; DOMAIN=${DOMAIN%%/*}
  PREFIX=${PREFIX#/}; PREFIX=${PREFIX%/}
  [[ "$DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || die "DOMAIN 不是有效域名：${DOMAIN}"
  [[ "$BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "BUCKET 必须为 3-63 位小写字母、数字、点或连字符"
  [[ "$BUCKET" != *..* && ! "$BUCKET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "BUCKET 不能含连续点或使用 IP 地址格式"
  [[ "$PREFIX" =~ ^[A-Za-z0-9._/-]*$ ]] || die "PREFIX 仅可使用字母、数字、点、下划线、斜杠和连字符"
  [[ "$REGION" =~ ^[A-Za-z0-9-]+$ ]] || die "REGION 格式无效"
  [[ "$ACCESS_KEY" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{2,39}$ ]] || die "ACCESS_KEY 需为 3-40 位安全字符"
  ((${#SECRET_KEY} >= 16)) || die "SECRET_KEY 至少需要 16 个字符"
  [[ "$SECRET_KEY" =~ ^[A-Za-z0-9._~!@#%^+=-]+$ ]] || die "SECRET_KEY 仅可包含字母、数字和 ._~!@#%^+=-"
  [[ "$ADMIN_ACCESS_KEY" =~ ^[A-Za-z0-9._-]{3,40}$ ]] || die "ADMIN_ACCESS_KEY 格式无效"
  [[ "$ADMIN_SECRET_KEY" =~ ^[A-Za-z0-9._~!@#%^+=-]{16,}$ ]] || die "ADMIN_SECRET_KEY 格式无效"
  [[ "$ACCESS_KEY" != "$ADMIN_ACCESS_KEY" ]] || die "客户端 ACCESS_KEY 不能与管理员密钥相同"
  [[ "$DATA_DIR" == /* ]] || die "DATA_DIR 必须是绝对路径"
  [[ "$DATA_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "DATA_DIR 仅可使用字母、数字、点、下划线、斜杠和连字符"
  DATA_DIR=$(readlink -m -- "$DATA_DIR")
  case "$DATA_DIR" in /|/etc|/etc/*|/usr|/usr/*|/boot|/boot/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/run|/run/*) die "DATA_DIR 不能指向系统关键目录";; esac
}

install_base_tools() {
  if command -v apt-get >/dev/null; then
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates gnupg debian-keyring debian-archive-keyring apt-transport-https
  elif command -v dnf >/dev/null; then
    dnf install -y curl ca-certificates
  elif command -v yum >/dev/null; then
    yum install -y curl ca-certificates
  else
    die "仅自动支持 Debian/Ubuntu/RHEL/Rocky/Alma/CentOS 系列"
  fi
}

install_caddy() {
  if command -v caddy >/dev/null && systemctl cat caddy >/dev/null 2>&1; then
    log "检测到 Caddy 及其 systemd 服务：$(caddy version 2>/dev/null || true)"
    return
  fi
  command -v caddy >/dev/null && warn "检测到 Caddy 二进制但没有 systemd 服务，将安装发行版软件包"
  log "正在安装 Caddy"
  if command -v apt-get >/dev/null; then
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o /etc/apt/sources.list.d/caddy-stable.list
    chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y caddy
  elif command -v dnf >/dev/null; then
    dnf install -y dnf-plugins-core
    dnf copr enable -y @caddy/caddy
    dnf install -y caddy
  else
    yum install -y yum-plugin-copr
    yum copr enable -y @caddy/caddy
    yum install -y caddy
  fi
}

install_minio() {
  local arch tmp base
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
  tmp=$(mktemp -d)
  trap 'rm -rf -- "${tmp:-}"' EXIT
  log "下载并校验 MinIO Server 与 mc 客户端 (${arch})"
  base="https://dl.min.io/server/minio/release/linux-${arch}"
  curl -fLSs --proto '=https' --tlsv1.2 --retry 5 --retry-connrefused --connect-timeout 15 "${base}/minio" -o "${tmp}/minio"
  curl -fLSs --proto '=https' --tlsv1.2 --retry 5 --retry-connrefused --connect-timeout 15 "${base}/minio.sha256sum" -o "${tmp}/minio.sha256sum"
  base="https://dl.min.io/client/mc/release/linux-${arch}"
  curl -fLSs --proto '=https' --tlsv1.2 --retry 5 --retry-connrefused --connect-timeout 15 "${base}/mc" -o "${tmp}/mc"
  curl -fLSs --proto '=https' --tlsv1.2 --retry 5 --retry-connrefused --connect-timeout 15 "${base}/mc.sha256sum" -o "${tmp}/mc.sha256sum"
  (cd "$tmp" && sha256sum --check --strict minio.sha256sum mc.sha256sum >/dev/null) || die "MinIO 下载文件校验失败"
  chmod 0755 "${tmp}/minio" "${tmp}/mc"
  "${tmp}/minio" --version >/dev/null
  "${tmp}/mc" --version >/dev/null
  install -m 0755 "${tmp}/minio" /usr/local/bin/.minio.new
  install -m 0755 "${tmp}/mc" /usr/local/bin/.mc.new
  mv -f /usr/local/bin/.minio.new /usr/local/bin/minio
  mv -f /usr/local/bin/.mc.new /usr/local/bin/mc
  rm -rf -- "$tmp"
  trap - EXIT
}

write_configs() {
  getent group minio-user >/dev/null || groupadd --system minio-user
  id minio-user >/dev/null 2>&1 || useradd --system --gid minio-user --home-dir "$DATA_DIR" --shell /usr/sbin/nologin minio-user
  install -d -m 0750 -o minio-user -g minio-user "$DATA_DIR"
  install -d -m 0750 "$CONFIG_DIR"

  umask 077
  local escaped_data_dir=${DATA_DIR//\\/\\\\}
  escaped_data_dir=${escaped_data_dir//\"/\\\"}
  cat >"$MINIO_ENV" <<EOF
MINIO_ROOT_USER=${ADMIN_ACCESS_KEY}
MINIO_ROOT_PASSWORD=${ADMIN_SECRET_KEY}
MINIO_VOLUMES="${escaped_data_dir}"
MINIO_OPTS="--address 127.0.0.1:9000 --console-address 127.0.0.1:9001"
MINIO_SERVER_URL=https://${DOMAIN}
MINIO_REGION_NAME=${REGION}
EOF
  printf '%s\n' '# S3 客户端配置；请保持此文件权限为 600' >"$CLIENT_ENV"
  printf 'S3_ENDPOINT=%q\n' "https://${DOMAIN}" >>"$CLIENT_ENV"
  printf 'S3_REGION=%q\n' "$REGION" >>"$CLIENT_ENV"
  printf 'S3_BUCKET=%q\n' "$BUCKET" >>"$CLIENT_ENV"
  printf 'S3_PREFIX=%q\n' "$PREFIX" >>"$CLIENT_ENV"
  printf 'AWS_ACCESS_KEY_ID=%q\n' "$ACCESS_KEY" >>"$CLIENT_ENV"
  printf 'AWS_SECRET_ACCESS_KEY=%q\n' "$SECRET_KEY" >>"$CLIENT_ENV"
  printf 'S3_FORCE_PATH_STYLE=true\n' >>"$CLIENT_ENV"
  chmod 0600 "$MINIO_ENV" "$CLIENT_ENV"

  cat >/etc/systemd/system/minio.service <<'EOF'
[Unit]
Description=MinIO S3 Server
Documentation=https://min.io/docs/minio/linux/index.html
Wants=network-online.target
After=network-online.target

[Service]
User=minio-user
Group=minio-user
EnvironmentFile=/etc/s3server/minio.env
ExecStart=/usr/local/bin/minio server $MINIO_OPTS $MINIO_VOLUMES
Restart=always
RestartSec=5
TimeoutStartSec=90
TimeoutStopSec=300
LimitNOFILE=1048576
LimitNPROC=65535
TasksMax=8192
UMask=0027
NoNewPrivileges=true
PrivateDevices=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
CapabilityBoundingSet=
AmbientCapabilities=
ReadWritePaths=/var/lib/s3server

[Install]
WantedBy=multi-user.target
EOF
  # 自定义数据目录位于 /var/lib 外时，systemd 仍需写权限。
  if [[ "$DATA_DIR" != /var/lib/s3server/* && "$DATA_DIR" != /var/lib/s3server ]]; then
    sed -i "s|^ReadWritePaths=.*|ReadWritePaths=${DATA_DIR}|" /etc/systemd/system/minio.service
  fi
}

configure_caddy() {
  local backup
  install -d -m 0755 "$(dirname "$CADDYFILE")"
  touch "$CADDYFILE"
  backup="${CADDYFILE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$CADDYFILE" "$backup"
  # 删除之前由本项目管理的配置块，不改动用户的其他站点。
  sed -i "/^${CADDY_BEGIN//\//\\\/}$/,/^${CADDY_END//\//\\\/}$/d" "$CADDYFILE"
  cat >>"$CADDYFILE" <<EOF

${CADDY_BEGIN}
${DOMAIN} {
    reverse_proxy 127.0.0.1:9000 {
        transport http {
            keepalive 2m
            keepalive_idle_conns_per_host 256
        }
    }
}
${CADDY_END}
EOF
  if ! caddy fmt --overwrite "$CADDYFILE" || ! caddy validate --config "$CADDYFILE"; then
    cp -a "$backup" "$CADDYFILE"
    die "Caddy 配置校验失败，已自动恢复原配置：$backup"
  fi
}

wait_minio() {
  local i
  for i in {1..60}; do
    curl -fsS --connect-timeout 2 --max-time 3 http://127.0.0.1:9000/minio/health/ready >/dev/null && return
    sleep 1
  done
  journalctl -u minio --no-pager -n 30 >&2 || true
  die "MinIO 启动超时"
}

provision_bucket() {
  local object_resource list_condition policy_file
  export MC_CONFIG_DIR
  MC_CONFIG_DIR=$(mktemp -d)
  policy_file=$(mktemp)
  trap 'rm -rf "${MC_CONFIG_DIR:-}" "${policy_file:-}"' EXIT
  mc alias set local http://127.0.0.1:9000 "$ADMIN_ACCESS_KEY" "$ADMIN_SECRET_KEY" >/dev/null
  mc mb --ignore-existing --region "$REGION" "local/${BUCKET}"
  mc anonymous set none "local/${BUCKET}" >/dev/null

  if [[ -n "$PREFIX" ]]; then
    object_resource="arn:aws:s3:::${BUCKET}/${PREFIX}/*"
    list_condition=',"Condition":{"StringLike":{"s3:prefix":["'"${PREFIX}"'","'"${PREFIX}"'/*"]}}'
    printf '' | mc pipe "local/${BUCKET}/${PREFIX}/.s3server-keep" >/dev/null
  else
    object_resource="arn:aws:s3:::${BUCKET}/*"
    list_condition=''
  fi
  cat >"$policy_file" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket","s3:ListBucketMultipartUploads"],"Resource":["arn:aws:s3:::${BUCKET}"]${list_condition}},
 {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:GetObjectTagging","s3:PutObjectTagging","s3:DeleteObjectTagging","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"],"Resource":["${object_resource}"]}
]}
EOF
  # create 对同名策略执行覆盖，保证重复安装时权限配置同步更新。
  mc admin policy create local s3server-app "$policy_file" >/dev/null
  # 原子更新用户凭据，避免先删除造成认证空窗。
  mc admin user add local "$ACCESS_KEY" "$SECRET_KEY" >/dev/null
  mc admin policy attach local s3server-app --user "$ACCESS_KEY" >/dev/null
  rm -rf "$MC_CONFIG_DIR" "$policy_file"
  trap - EXIT
}

install_migration_tool() {
  local script_dir
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  if [[ -f "${script_dir}/migrate.sh" ]]; then
    install -m 0755 "${script_dir}/migrate.sh" /usr/local/sbin/s3-migrate
  else
    warn "未找到 migrate.sh；请完整克隆仓库后重跑，以安装一键迁移命令"
  fi
}

main() {
  need_root
  load_existing_config
  prompt DOMAIN "S3 API 域名（DNS 需已指向本机）"
  prompt REGION "区域" "us-east-1"
  prompt BUCKET "存储桶名称" "data"
  prompt PREFIX "Key 前缀（可留空）" ""
  prompt DATA_DIR "数据目录" "$DATA_DIR_DEFAULT"
  prompt ACCESS_KEY "客户端 Access Key ID" "s3app"
  if [[ -z "${SECRET_KEY:-}" ]]; then
    SECRET_KEY=$(random_secret)
    log "已自动生成客户端 Secret Access Key"
  fi
  ADMIN_ACCESS_KEY=${ADMIN_ACCESS_KEY:-minioadmin-$(random_secret | cut -c1-10)}
  ADMIN_SECRET_KEY=${ADMIN_SECRET_KEY:-$(random_secret)}
  validate_inputs

  install_base_tools
  install_caddy
  install_minio
  write_configs
  configure_caddy
  systemctl daemon-reload
  systemctl enable minio
  systemctl restart minio
  wait_minio
  provision_bucket
  systemctl enable --now caddy
  systemctl reload caddy
  install_migration_tool

  log "部署完成"
  printf '\n端点地址: https://%s\n区域: %s\n存储桶: %s\nKey 前缀: %s\nAccess Key ID: %s\nSecret Access Key: %s\n\n' \
    "$DOMAIN" "$REGION" "$BUCKET" "${PREFIX:-（空）}" "$ACCESS_KEY" "$SECRET_KEY"
  printf '配置已保存：%s（权限 600）\n迁移命令：sudo s3-migrate import 或 sudo s3-migrate export\n' "$CLIENT_ENV"
  printf '安全说明：MinIO 仅监听 127.0.0.1:9000，公网只能通过域名 HTTPS 访问。\n'
}

main "$@"
