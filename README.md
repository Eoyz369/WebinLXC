# web.sh

在 LXC / VPS 上搭建静态网站。一个脚本，搞定 nginx。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Eoyz369/WebinLXC/main/web.sh)
```


## 开始

运行 `bash web.sh`。

1. 选 **1** 安装 nginx
2. 选 **3** 站点管理 → **1** 新建静态站点，填域名、端口、目录
3. 打开浏览器，访问你的域名

静态站点立即生效。改配置自动重载。

## 菜单

```
1  安装 / 卸载    管理 nginx 软件包
2  服务管理       启动 · 停止 · 重启 · 重载
3  站点管理       新建 · 部署 · 管理
4  端口管理       查看 · 修改 · 冲突检查
5  状态与日志
```

站点管理：

```
1  新建静态站点   托管静态文件
2  新建反向代理   转发到后端端口
3  远程部署       下载压缩包并解压到站点
4  管理站点       编辑 · 启停 · 配置 · 删除
```

## 远程部署

**3 站点管理 → 3 远程部署**。

粘贴压缩包链接（zip / tar.gz / tar.xz / tar.bz2 / tar），脚本自动下载、解压、剥离外层目录，部署到站点目录。

## 命令行

```bash
bash web.sh status | list | start | stop | restart | reload | test
```

## 更新

菜单 **6 检测更新**，或执行 `bash web.sh check-update`。

需先把脚本里的 `UPDATE_URL` 改成你的 GitHub raw 地址。有新版本时输入 `y` 自动覆盖，旧版备份为 `web.sh.bak`。

## 说明

- 每个站点可监听不同端口，默认 80。
- 支持 Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine / Arch / openSUSE。
- LXC 容器无 systemd 也能用，自动改用 init 脚本或直接进程方式。
- 只写 `web-<站点名>.conf`，不碰你手写的其它配置。
- 删除站点：**3 → 4 → 选站点 → 4**。卸载 nginx：**1 → 2**。
