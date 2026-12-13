# hy2-manager

交互式 Hysteria2 服务端部署与管理工具，支持有/无域名证书、UDP 端口占用自动切换、Nginx 80 端口冲突处理、一键修改密码，并生成带运行状态面板的 `h2` 快捷命令。

## 功能特性

- **有 / 无域名模式**：
  - **有域名**：支持自定义域名与伪装反代地址。
  - **无域名**：自动使用 `openssl` 生成自签证书，并输出带 `insecure=1` 的分享链接。
- **UDP 端口占用自动切换**：检测目标 UDP 端口是否已被占用，若被占用自动分配空闲端口。
- **Nginx 80 端口冲突双方案**：当检测到 Nginx 占用 80 端口且 Hysteria2 监听在非 80/443 端口时，可选：
  - **方案 A**：在 Nginx 中为域名配置 `/.well-known/acme-challenge/` 反代转发。
  - **方案 B**：使用 `acme.sh` + 域名托管商 DNS API 签发证书并自动写入 Hysteria2 `tls`。
- **带宽与内核调优**：支持预设带宽档位、自定义 `mbps`、省略 `bandwidth` 走默认 BBR，以及可选写入 `fq` + `BBR` 和 UDP 缓冲区调优参数。
- **一键修改认证密码**：支持手动输入密码或留空自动生成随机密码，自动备份旧配置并重启服务。
- **`h2` 可视化状态与链接命令**：安装后在终端输入 `h2` 即可查看服务运行状态、PID、内存占用、端口监听、证书到期时间与分享链接。

## 快速开始

```bash
curl -fsSL [https://raw.githubusercontent.com/](https://raw.githubusercontent.com/)<YOUR_USERNAME>/hy2-manager/main/hy2-all-in-one.sh -o hy2-all-in-one.sh
chmod +x hy2-all-in-one.sh
sudo bash hy2-all-in-one.sh