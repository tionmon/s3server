# S3 Server 一键部署

在 Linux 上一键部署私有、S3 兼容的 MinIO 存储。MinIO 仅监听回环地址，公网无法通过 `IP:端口` 直连；唯一公网入口是 Caddy 提供的域名 HTTPS。

## 能力

- 自动安装或检测 Caddy，自动申请/续期 TLS 证书
- 自动安装 MinIO Server 和 `mc`
- 创建私有存储桶、Key 前缀及最小权限的独立 S3 用户
- 完整输出：端点、区域、桶、前缀、Access Key ID、Secret Access Key
- 支持任意 S3 兼容存储与本机之间一键迁移，可中断重跑
- 支持 x86_64 和 ARM64；支持 Debian/Ubuntu 与 RHEL/Rocky/Alma/CentOS 系

## 部署前准备

1. 准备一个域名，例如 `s3.example.com`，将其 A/AAAA 记录指向服务器。
2. 放行公网 TCP 端口 `80` 和 `443`。端口 80 仅用于 ACME 验证和跳转 HTTPS。
3. 使用带有 `systemd` 的 Linux，并拥有 root 权限。

## 一键交互部署

```bash
git clone <本仓库地址> s3server
cd s3server
sudo bash install.sh
```

无人值守部署：

```bash
sudo env \
  DOMAIN=s3.example.com \
  REGION=ap-east-1 \
  BUCKET=assets \
  PREFIX=production/uploads \
  ACCESS_KEY=s3app \
  SECRET_KEY='ChangeMe_To_A-Strong.Secret_2026' \
  DATA_DIR=/var/lib/s3server/data \
  bash install.sh
```

若不传 `SECRET_KEY`，交互部署会自动生成。最终客户端配置保存在 `/etc/s3server/client.env`，文件权限为 `600`。再次运行安装脚本可更新程序或修改配置；Caddy 中其他站点不会被覆盖。

### 客户端对应关系

| 客户端字段 | 值 |
|---|---|
| Endpoint / 端点地址 | `https://你的域名` |
| Region / 区域 | 安装时填写的 `REGION` |
| Bucket / 存储桶 | 安装时填写的 `BUCKET` |
| Key Prefix / Key 前缀 | 安装时填写的 `PREFIX`，可为空 |
| Access Key ID | 安装时填写或生成的 `ACCESS_KEY` |
| Secret Access Key | 安装时填写或生成的 `SECRET_KEY` |
| Path-style access | 开启（推荐） |

控制台没有暴露到公网。如需维护，可建立 SSH 隧道后访问 `http://127.0.0.1:9001`：

```bash
ssh -L 9001:127.0.0.1:9001 root@服务器IP
```

## 一键迁移

从其他 AWS S3、MinIO、R2、OSS S3 接口等导入到本机：

```bash
sudo s3-migrate import
```

从本机导出到另一套 S3：

```bash
sudo s3-migrate export
```

脚本会交互询问远端端点、区域、桶、Key 前缀和凭据。迁移覆盖目标端的同名对象，但不会删除目标端额外对象；网络中断后执行相同命令即可继续。迁移对象的当前版本与标签，不迁移历史版本。

无人值守示例：

```bash
sudo env \
  REMOTE_ENDPOINT=https://s3.amazonaws.com \
  REMOTE_REGION=us-east-1 \
  REMOTE_BUCKET=old-assets \
  REMOTE_PREFIX=uploads \
  REMOTE_ACCESS_KEY=AKIA... \
  REMOTE_SECRET_KEY='...' \
  s3-migrate import
```

对自签名证书的远端可额外设置 `REMOTE_INSECURE=true`。默认拒绝会明文发送凭据的 HTTP 端点；仅在可信隔离网络中可显式设置 `ALLOW_INSECURE_HTTP=true`。

迁移默认使用 16 个并发 worker、对象级重试和整任务指数退避重试，并用 Content-MD5 保护上传完整性；完成后会再次核对对象名、大小和时间。可通过 `MIGRATION_WORKERS`（1-256）、`MIGRATION_ATTEMPTS`（1-20）、`MIGRATION_MD5=false`、`MIGRATION_VERIFY=false` 调整。高并发会增加两端 API、网络和磁盘压力，建议从 16 开始实测。

> 可靠性边界：单机单数据目录无法抵御整机或磁盘故障，请配置独立备份或复制。MinIO Community 预编译 Server 当前属于历史发布通道；生产环境应评估受维护发行版或源码构建方案。安装器会校验官方下载文件的 SHA-256，但这不能替代持续安全更新。

## 运维

```bash
systemctl status minio caddy
journalctl -u minio -f
journalctl -u caddy -f
curl https://你的域名/minio/health/ready
```

数据默认在 `/var/lib/s3server/data`。服务自身仅监听 `127.0.0.1:9000`（S3 API）和 `127.0.0.1:9001`（控制台），因此即使防火墙误开放 9000/9001，也不能从公网 IP 访问。
