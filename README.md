# Sing-box Panel Installer

面板专用 Sing-box 安装脚本，非交互、可重复执行、适合后台任务日志。

## 使用

```bash
SINGBOX_PROTOCOL=ss \
SINGBOX_PORT=20001 \
SINGBOX_PUBLIC_HOST=example.com \
SINGBOX_NODE_NAME=node-a \
sh install-singbox-panel.sh
```

支持协议：

- `ss`
- `hy2`
- `tuic`
- `vless`
- `anytls`

可选参数：

- `SINGBOX_SS_METHOD=1`：`2022-blake3-aes-128-gcm`
- `SINGBOX_SS_METHOD=2`：`aes-128-gcm`
- `SINGBOX_REALITY_SNI=addons.mozilla.org`

脚本会写入 `/etc/sing-box/config.json`，启动或重启 `sing-box`，最后输出可导入客户端的链接。

## 面板调用

```bash
curl -fsSL https://raw.githubusercontent.com/JetSprow/ffff/main/install-singbox-panel.sh -o /tmp/incusse-singbox-install.sh
SINGBOX_PROTOCOL=ss SINGBOX_PORT=20001 SINGBOX_PUBLIC_HOST=example.com sh /tmp/incusse-singbox-install.sh
```
