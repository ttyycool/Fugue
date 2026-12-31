# Fugue Web Terminal Relay

零依赖、单端口的 HTTP + WebSocket 反向转发服务，用于在直连局域网失败时（如手机使用蜂窝网络、跨网段、防火墙拦截等），通过一台双方都可达的服务器转发飞书网页终端流量。

## 工作原理

- Mac 上的 **Fugue 桌面端** 主动向转发服务器建立一条出站 WebSocket 隧道连接（`/_fugue/tunnel`），无需在 Mac 上开放入站端口。
- 手机 / 浏览器打开飞书中的网页终端链接 `http(s)://<服务器地址>:<端口>/t/<tunnelId>/s/<paneId>?ticket=...` 后，转发服务器将 HTTP 与 WebSocket 流量通过隧道实时转发到 Mac 本地的 `fugue-server`。
- 一次性门票、会话 Cookie、只读/可写权限和撤销的**校验**都由 Mac 本地的 Fugue 完成，转发服务器不参与判断。但转发服务器**能看到并能改动它转发的全部内容**，见下面的「传输安全」。

## 传输安全

- **默认是明文。** 服务器地址不带 `https://` 时，Fugue 与转发服务器之间用 `ws://`，浏览器与转发服务器之间用 `http://`。此时网络路径上的任何人（同一 Wi-Fi、运营商、中间路由）都能读到并篡改：一次性门票链接、会话 Cookie 和会话令牌、只读链接里的 `viewToken`、永久 Web Shell 令牌、终端的全部输出和你敲下的每一个键。Fugue 设置里会对明文地址显示警告。
- **要加密就启用 TLS**：让转发服务自己提供 HTTPS（见下方「启用 TLS」），或在前面放一个 HTTPS 反向代理，然后在 Fugue 里把服务器地址写成 `https://...`。
- **无论是否启用 TLS，转发服务器的运营者都能读取和注入全部流量。** TLS 在转发服务器（或它前面的反向代理）上终止，隧道里没有端到端加密。只使用你自己控制、或你愿意把终端交给它的服务器。

## 快速部署

只需要目标服务器上安装 **Python 3.7+**（无需安装任何第三方依赖）。仓库自带一键部署脚本 `relay/deploy.sh`，自动处理下载/更新、停旧启新、后台常驻（root 下有 systemd 时自动注册为系统服务）、端口健康检查。

### 访问令牌（必需）

能在转发服务器上注册隧道的人，就能在这台服务器的地址下向浏览器提供任意内容，所以转发服务**必须配置访问令牌**，没有令牌时 `fugue_relay.py` 拒绝启动。

- `deploy.sh` 在没有传入令牌时会自动生成一个随机令牌，保存在安装目录的 `relay.token`（权限 `0600`），之后的重新部署会沿用它。部署结束时脚本会输出这一行：

  ```
  Auth token (newly generated): <令牌>
  ```

  把令牌粘贴到 Fugue **设置 → 远程主机 → 转发服务器** 里的 **转发访问令牌**（Relay access token），再点击 **应用**。
- 想自己指定令牌时，用环境变量 `FUGUE_RELAY_AUTH_TOKEN` 或 `--auth-token-file <文件>` 传入。`--auth-token <令牌>` 也可用，但命令行参数会出现在本机进程列表里，不推荐。使用 `--remote` 时令牌随文件流经 SSH 标准输入传到服务器，不会出现在任何一端的命令行里。
- 令牌错误或缺失时，Fugue 设置 → 远程主机里的转发状态会提示转发服务器拒绝了访问令牌。
- 令牌同时划定了信任范围：拿到令牌的人与你共用同一个浏览器源，见下面的「一台转发服务器就是一个信任域」。
- 从没有令牌的旧版本升级：重新部署后转发服务会开始要求令牌，Fugue 在填入令牌之前无法连接。
- `--allow-unauthenticated` 可以关闭令牌校验，**任何能访问该端口的人都能注册隧道**，只应在完全受信任的隔离网络里临时使用。

### 方式一：服务器上直接拉取脚本一键部署（推荐）

```bash
export FUGUE_RELAY_RAW_BASE=https://raw.githubusercontent.com/ttyycool/Fugue
curl -fsSL "$FUGUE_RELAY_RAW_BASE/main/relay/deploy.sh" | bash -s -- --port 8765
```

`FUGUE_RELAY_RAW_BASE` 告诉脚本从哪里下载 `fugue_relay.py`，用自己的 fork 时改成对应的地址。服务器访问不了 GitHub 时用方式二。

### 方式二：从本机 Mac 一条命令部署到远程服务器（服务器无需配置 git / curl）

```bash
bash relay/deploy.sh --remote user@your-server --port 8765
```

常用运维命令（在服务器上或加 `--remote user@your-server` 执行）：

```bash
bash relay/deploy.sh status      # 查看运行状态与当前连接隧道数
bash relay/deploy.sh logs        # 查看日志
bash relay/deploy.sh stop        # 停止服务
bash relay/deploy.sh uninstall   # 卸载并清理安装目录
```

装在非默认目录的实例（例如同一台服务器上的第二个转发服务），部署和上面的运维命令都要带同一个 `--dir`，例如 `--dir '~/.fugue-relay-tls'`。配合 `--remote` 时它和 `--tls-cert`、`--tls-key` 一样是服务器上的路径，`~` 指服务器用户的主目录；没加引号被本机 shell 展开成本机主目录的路径，也会换回服务器的 `~`。

> 想用其他分支或标签的版本时，加上 `--ref <分支或标签>`。

### 方式三：手动运行或 Docker 部署

直接运行单个脚本（先生成令牌文件，再让服务读取它）：

```bash
(umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > relay.token)
nohup python3 -u fugue_relay.py --port 8765 --auth-token-file relay.token --state-file relay-state.json > fugue-relay.log 2>&1 &
cat relay.token   # 粘贴到 Fugue 的「转发访问令牌」
```

验证服务是否就绪：

```bash
curl http://<你的服务器地址>:8765/healthz
# 返回: {"ok": true, "version": 1, "tunnels": 0}
```

Docker 部署：

```bash
docker build -t fugue-relay ./relay
docker run -d --name fugue-relay --restart unless-stopped -p 8765:8765 \
  -v fugue-relay-state:/data \
  -e FUGUE_RELAY_AUTH_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')" fugue-relay
docker exec fugue-relay printenv FUGUE_RELAY_AUTH_TOKEN   # 粘贴到 Fugue 的「转发访问令牌」
```

修改端口时传入 `FUGUE_RELAY_PORT` 或 `--port`：

```bash
docker run -d --name fugue-relay --restart unless-stopped -p 9000:9000 \
  -v fugue-relay-state:/data \
  -e FUGUE_RELAY_AUTH_TOKEN=<令牌> fugue-relay --port 9000
```

### 方式四：systemd 常驻服务（Linux）

使用 root 运行 `deploy.sh` 会自动注册 systemd 服务（`sudo bash relay/deploy.sh --port 8765`）；也可以手动创建：

```bash
sudo install -m 755 relay/fugue_relay.py /usr/local/bin/fugue_relay.py
sudo sh -c "umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/fugue-relay.token"
sudo install -d -m 700 /var/lib/fugue-relay
sudo tee /etc/systemd/system/fugue-relay.service >/dev/null <<'EOF'
[Unit]
Description=Fugue Web Terminal Relay
After=network.target

[Service]
ExecStart=/usr/bin/python3 -u /usr/local/bin/fugue_relay.py --host 0.0.0.0 --port 8765 --auth-token-file /etc/fugue-relay.token --state-file /var/lib/fugue-relay/tunnels.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now fugue-relay
sudo cat /etc/fugue-relay.token   # 粘贴到 Fugue 的「转发访问令牌」
```

### 启用 TLS（推荐）

**方式 A：转发服务自己提供 HTTPS。** 准备一份手机浏览器和 Mac 都信任的证书（例如 Let's Encrypt 签发的域名证书；未被系统信任的自签名证书会被 Fugue 和浏览器拒绝），把证书链和私钥的路径传给转发服务：

```bash
bash relay/deploy.sh --port 8765 --tls-cert /etc/letsencrypt/live/relay.example.com/fullchain.pem \
  --tls-key /etc/letsencrypt/live/relay.example.com/privkey.pem
# 或手动运行：
python3 -u fugue_relay.py --port 8765 --auth-token-file relay.token --state-file relay-state.json \
  --tls-cert fullchain.pem --tls-key privkey.pem
```

两个文件必须能被运行转发服务的用户读取（systemd 模式下是 `fugue-relay` 用户）。然后在 Fugue 的「服务器地址」填写 `https://relay.example.com`、端口填 `8765`。证书续期后需要重启转发服务。启用后转发服务会在转给 Fugue 的请求里标明 `X-Forwarded-Proto: https`，会话 Cookie 因此带上 `Secure` 属性。

**方式 B：前置 HTTPS 反向代理（Nginx / Caddy）。** 如果前面挂了 HTTPS（例如 `https://relay.example.com`），确保代理支持 WebSocket Upgrade（`Upgrade` / `Connection` 头），并且**把 `X-Forwarded-Proto` 传给转发服务**（否则 Fugue 不知道外层是 HTTPS，会话 Cookie 不会带 `Secure` 属性）。此时让转发服务只监听本机（`--host 127.0.0.1`），然后在 Fugue 设置的「服务器地址」填写 `https://relay.example.com`、端口留空（或填 `443`）即可：

```nginx
location / {
    proxy_pass http://127.0.0.1:8765;
    proxy_http_version 1.1;
    proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 3600s;
}
```

## 侧栏预览端口（`--preview-port`）

Web Shell 对话模式的侧栏可以预览 Fugue 所在机器上的本地网页（`http://localhost:5173` 这类开发服务器）和本地文件（HTML 连同它所在文件夹里的资源、PDF、SVG、视频、音频）。这些内容不能和 Web Shell 同源：被预览的页面一旦同源，就能调用 Web Shell 的接口、向终端输入。所以 fugue-server 用**另一个端口**单独提供预览（预览源，`fugue-server --preview-port`），经转发服务器访问时，转发服务器也要开一个对应的端口：

```bash
bash relay/deploy.sh --port 8765 --preview-port 8766 [--tls-cert … --tls-key …]
# 或手动运行：
python3 -u fugue_relay.py --port 8765 --preview-port 8766 --auth-token-file relay.token --state-file relay-state.json
```

- 预览端口与主端口共用同一张 TLS 证书，**防火墙 / 安全组也要放行这个端口**。Docker 部署时同时映射它（`-p 8766:8766`，并加上 `--preview-port 8766`）。
- 预览端口上的请求按路径 `/t/<tunnelId>/_fugue_preview/...`（预览入口和文件）或按预览入口设置的 `fugue_pv_tunnel` Cookie（被代理页面自己的路径）转给对应的隧道，流的 `FRAME_OPEN` 带上 `preview` 标记，Fugue 把它接到自己的预览监听上，绝不会接到网页终端。没有路由信息的请求返回 404。
- 只有注册时声明支持预览（`"preview": true`）的隧道才会收到预览流；注册回复里带上预览端口（`"preview": {"port", "scheme"}`）。旧版 Fugue 不受影响；没有开预览端口的转发服务器上，页面会提示"此转发服务器没有预览端口，无法在这里显示运行 Fugue 的电脑上的页面和文件"，HTML 文件退回显示源码。
- 浏览器收得比 Fugue 发得慢时（手机打开带大文件的页面），转发服务器会让 Fugue 暂停这一条响应、收完一些再继续，所以大文件不会被截断。这需要两端都是新版：注册时声明 `"flow": true` 的隧道才会收到暂停和继续；其他隧道的一条响应最多缓存 32 MB，超过就断开。
- 预览端口只是把流量转给 Fugue：门票（一次性、60 秒）换取只限一个本地端口或一个文件夹的 Cookie，这些校验都在 Fugue 本地完成。
- 前置 HTTPS 反向代理（上面的方式 B）时，预览端口也必须能从浏览器直接访问（同一个主机名、这个端口、同样是 HTTPS），否则预览不可用。

**安全提示：浏览器的 Cookie 不按端口隔离。** 预览源与 Web Shell 是同一个主机名，被预览的页面发往 Web Shell 端口的请求会带上 Web Shell 的会话 Cookie，页面脚本也能用 `document.cookie` 给这个主机名写 Cookie。Fugue 为此做了这些防护：

- Web Shell 端口的接口、上传和所有 WebSocket 拒绝浏览器标明来自其他源的请求（`Sec-Fetch-Site: same-site` / `cross-site`）；WebSocket 还要求 `Origin` 与端口一致，接口还要求页面里的令牌头。
- 预览端口转给本地页面的请求里去掉所有 `fugue_*` Cookie，也丢弃本地页面设置的 `fugue_*` Cookie、`Clear-Site-Data` 和 HSTS。
- 预览页面写入的伪造 Cookie 不能顶替真正的会话（服务端会逐个校验同名 Cookie）。剩余风险：恶意页面可以写入大量 Cookie 挤掉或撑大 Cookie，让 Web Shell 需要重新打开链接（拒绝服务，不会泄露会话）。只预览你信任的本地页面。

## 一台转发服务器就是一个信任域

**不要和你不会直接交出终端权限的人共用同一台转发服务器。**

- 同一台转发服务器上的所有隧道共用一个浏览器源（origin，即同一个 `协议://地址:端口`），彼此只靠路径 `/t/<tunnelId>/` 区分。每个持有转发访问令牌的人都能注册隧道，并完全控制自己路径下返回给浏览器的内容。
- 浏览器的同源策略不区分路径：访问者只要打开了某条隧道提供的页面，这个页面里的脚本就能以访问者的身份请求同一台转发服务器上**其他隧道**的页面（会话 Cookie 只按 `Path` 隔离，脚本发起的同源请求仍会带上它），并读出页面里的会话令牌，从而读写那条隧道的终端。
- 因此，持有转发访问令牌的所有人必须互相信任，令牌泄露等同于这种互信被打破（此时请更换令牌并重新部署）。需要隔离的团队或个人应各自部署独立的转发服务器（不同的域名或端口就是不同的源）。
- 转发服务器无法替你挡住这种跨隧道访问：发起请求的页面和被访问的页面同源，请求上没有任何攻击者无法伪造的来源信息可供判断。

## 隧道归属

每台 Mac 的隧道 ID（链接里的 `/t/<tunnelId>/`）归第一个用它注册的客户端所有：之后只有出示同一个隧道密钥的客户端才能用这个 ID 注册。

- 转发服务只保存密钥的 SHA-256，并把归属表写进 `--state-file` 指定的文件（`deploy.sh` 默认用安装目录下的 `state/tunnels.json`，权限 `0600`），所以**重启转发服务不会让别人抢走已有的隧道 ID**。没有设置 `--state-file` 时归属只在内存里，重启后谁先注册归谁。
- 归属记录不会因为别人注册新 ID 而被挤掉。归属表最多 1024 条，满了以后新的隧道 ID 会被拒绝（已有 ID 不受影响）；连续 90 天没有连接过的 ID 才会过期并可以被重新注册。
- 状态文件损坏或无法写入时转发服务拒绝启动，而不是清空归属表。确实要清空时，停止服务后删除该文件。
- `deploy.sh uninstall` 会连同状态文件一起删除安装目录。

## Fugue 端配置

每台机器只有 **一条** 到转发服务器的隧道、**一份** 转发配置，由 `fugue-server` 建立和保存（见下文「服务端模式」），并且只注册到一台转发服务器（单跳，不做多级转发）。飞书「网页终端」一次性链接、永久 Web Shell 链接（`/w?token=…`）、手机页 `/mobile` 和远程主机的 `/v1/ws` 都走这一条隧道；Fugue 应用本身不再另开隧道，应用退出后它们照样可用。

1. 打开 Fugue **设置 → 远程主机**（Settings → Remote Hosts），在 **转发服务器** 一节开启 **连接到转发服务器**。
2. 填写转发服务器地址（`host:port`，或 `http(s)://host[:port][/前缀]`）、部署脚本输出的 **转发访问令牌**，以及这台 Mac 在节点列表中显示的名称，点击 **应用**。设置直接写入 fugue-server 的 `server-config.json`。
3. 状态变为 **已连接** 后，**转发服务器上的机器** 一节列出同一转发服务器上的其他 fugue-server。点 **连接…** 打开添加主机对话框，地址已填好，但**令牌永远不会自动填入**：手动输入对方的服务端令牌，或用 **导入二维码…** 读取对方 **连接到这台 Mac** 一节显示的二维码（图片文件、剪贴板图片或拖入对话框的图片）。
4. 没有桌面端的 Linux 服务器上，`fugue pairing`（或 `fugue-server ctl pairing`）打印配对链接和服务端令牌。
5. 飞书网页终端链接同样经由这台转发服务器；飞书设置页只显示转发状态，并提供跳转到远程主机的按钮。
6. **设置 → 集成 → Web Shell** 只读显示这条隧道的状态，复制到的永久链接即为 `http(s)://<转发服务器>/t/<隧道 ID>/w?token=…`；`fugue web status` / `fugue web url` 也会给出同一个链接。Web Shell 的开关和令牌保存在服务端状态目录的 `web-shell.json`（`0600`）里：`fugue web on|off|rotate` 或设置页的「重置链接」会立即生效，重置或关闭后旧链接与已打开的页面都会失效（页面收到 1008 后提示重新打开最新链接）。

> 从旧版本升级：应用首次连上服务端时会把自己原有的 Web Shell 令牌交给服务端，所以旧链接里的 `token=` 仍然有效；但链接里的隧道 ID 换成了服务端自己的（`relay-tunnel.json`），旧的 `/t/<应用的隧道 ID>/…` 地址会失效，请重新复制一次链接（或手机上重新「添加到主屏幕」）。

### 服务端模式（fugue-server）

Fugue 以服务端模式运行时，转发由 `fugue-server` 自己完成，设置只有一份：状态目录下的 `server-config.json`。

| 字段 | 说明 |
| --- | --- |
| `http_port` / `allow_lan` | 服务端 HTTP 端口（远程主机 `/v1/ws`、手机页 `/mobile`、网页终端共用）与是否监听局域网；`0` 表示本机随机端口 |
| `auth_token` | 服务端令牌，始终存在（首次启动自动生成并保存）；经转发或局域网访问 `/v1/*`、`/mobile` 都要带它 |
| `relay_enabled` / `relay_url` | 转发服务器，`host:port` 或 `http(s)://host[:port][/前缀]` |
| `relay_auth_token` | 转发服务器的访问令牌（本服务的 `--auth-token`） |
| `tunnel_id` / `node_name` | 隧道 ID（留空自动生成并保存在 `relay-tunnel.json`）与在节点列表中显示的名称 |

- 预览源（侧栏预览本地网页和文件）是 fugue-server 的第二个监听：`--preview-port <端口|auto|none>`（环境变量 `FUGUE_PREVIEW_PORT`），默认 `auto`：HTTP 端口固定时用 HTTP 端口 + 1（`17777` → `17778`），HTTP 端口随机或 +1 被占用时用随机端口；与 HTTP 监听同一网卡。局域网直连时同样需要放行这个端口。`server.get_config` 的 `preview.listening` 给出实际地址。

- Mac 端的远程主机设置、Windows 托盘界面和 `scripts/install-linux-service.sh` 改的都是这一个文件；运行中经 `server.set_config` 修改立即生效（端口和局域网开关会重新监听）。
- 命令行参数和环境变量（`--relay`、`--relay-auth-token`、`FUGUE_RELAY_AUTH_TOKEN` 等）只对本次运行生效，不写入文件。
- 旧版本把转发地址存在 `feishu-config.json` 里，升级后首次启动会自动移入 `server-config.json`。
- `GET /_fugue/nodes` 列出所有已连接的服务端，需要转发访问令牌（与注册隧道相同的 `Authorization: Bearer` 或 `X-Fugue-Relay-Token`）。

## 环境变量与参数

| 参数 | 环境变量 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `--host` | `FUGUE_RELAY_HOST` | `0.0.0.0` | 监听地址 |
| `--port` | `FUGUE_RELAY_PORT` | `8765` | 监听端口 |
| `--preview-port` | `FUGUE_RELAY_PREVIEW_PORT` | 关闭 | 侧栏预览端口（见「侧栏预览端口」），与主端口共用 TLS 证书，需在防火墙放行 |
| `--max-tunnels` | `FUGUE_RELAY_MAX_TUNNELS` | `32` | 最大并发桌面隧道数 |
| `--max-streams` | `FUGUE_RELAY_MAX_STREAMS` | `32` | 单隧道最大并发浏览器连接数 |
| `--auth-token-file` | `FUGUE_RELAY_AUTH_TOKEN_FILE` | 无 | 从文件读取访问令牌（推荐） |
| `--auth-token` | `FUGUE_RELAY_AUTH_TOKEN` | 无 | 访问令牌；命令行参数会出现在进程列表里，优先用环境变量或文件 |
| `--allow-unauthenticated` | 无 | 关闭 | 危险：不校验令牌，任何人都能注册隧道 |
| `--tls-cert` | `FUGUE_RELAY_TLS_CERT` | 无 | TLS 证书链 PEM 文件，需与 `--tls-key` 同时提供（旧名 `--ssl-cert` 仍可用） |
| `--tls-key` | `FUGUE_RELAY_TLS_KEY` | 无 | TLS 私钥 PEM 文件（旧名 `--ssl-key` 仍可用） |
| `--state-file` | `FUGUE_RELAY_STATE_FILE` | 无 | 隧道归属记录文件（`0600`）；不设置时归属只在内存里，重启后丢失 |
| `--log-level` | `FUGUE_RELAY_LOG_LEVEL` | `info` | 日志级别（debug/info/warning/error） |
