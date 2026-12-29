# web.sh

![version](https://img.shields.io/badge/version-V0.12-2563eb)
![platform](https://img.shields.io/badge/platform-Linux-16a34a)
![shell](https://img.shields.io/badge/shell-bash-0891b2)

在 LXC / VPS 上一键搭静态网站和反向代理的 nginx 管理脚本。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Eoyz369/WebinLXC/main/web.sh)
```

首次运行会自动装好 `web` 命令，以后直接输入 `web` 打开菜单。

## 快速开始

1. 选 **8** → **1** 安装 nginx
2. 选 **2** 新建静态网站，填名称、域名、端口（输入 r 用随机端口）、目录
3. 浏览器打开你的域名

## 菜单

| 编号 | 功能 | 说明 |
| :---: | --- | --- |
| `1` | 网站管理 | 看网站列表，选中后编辑、改端口、改名、删除 |
| `2` | 新建静态网站 | 放 HTML 网页、前端打包文件 |
| `3` | 新建反向代理 | 把域名转发到自己的后端程序 |
| `4` | 远程部署 | 填压缩包链接，自动下载解压到网站目录 |
| `5` | nginx 服务 | 启动 / 停止 / 重启 nginx，检查配置 |
| `6` | 端口管理 | 改网站端口、看端口被谁占用 |
| `7` | 状态和日志 | 看运行状态、出错日志、访问日志 |
| `8` | 安装 / 卸载 | 安装或卸载 nginx |
| `9` | 检测更新 | 检查并更新脚本 |
| `0` | 退出 | |

**网站管理**里选中网站后：

| 编号 | 功能 | 说明 |
| :---: | --- | --- |
| `1` | 编辑网站 | 改域名、目录、端口 |
| `2` | 启用 / 停用 | 停用后配置保留，随时可重新启用 |
| `3` | 改端口 | 自动查端口冲突并重载 |
| `4` | 查看配置 | 看生成的 nginx 配置文件 |
| `5` | 重命名 | 给网站换个名字 |
| `6` | 删除网站 | |

## 网站名称

新建网站时自己起名，支持中文、字母、数字和 `.` `_` `-`，不能有空格，最长 40 字。

## 远程部署

选 **4** → 选网站 → 粘贴压缩包链接（zip / tar.gz / tar.xz / tar.bz2 / tar），自动下载、解压、部署到网站目录。

## 命令行

```bash
web status | list | start | stop | restart | reload | test
```

## 更新

菜单选 **9**，或执行 `web check-update`。发现新版本输入 `y` 自动更新（旧版备份为 `web.sh.bak`），更新后直接进入新版，不用退出重跑。

## 说明

- 每个网站可单独设端口，默认 80；支持 SPA 回退与 WebSocket。
- 支持 Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine / Arch / openSUSE。
- LXC 容器没有 systemd 也能用。
- 只写 `web-<网站名>.conf`，不动其它配置。
- 删除网站：**1** → 网站编号 → **6**，会再问一次是否同时删除网站目录。
- 卸载 nginx：**8** → **2** 删除 nginx 和全部网站配置（之后可选是否一并删除网站目录）；**8** → **3** 删除 nginx 和全部网站配置，仅保留网站文件。
