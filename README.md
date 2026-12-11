# dsh 自托管栈

把 [DeepSeek Harness](https://github.com/deepseek-ai)（dsh，一个能执行任意命令的
coding agent）跑在自己的服务器上，用域名 + HTTPS 访问。

长期记忆：远程栈 2026-12-10 起不再跑 [Hindsight](https://github.com/vectorize-io/hindsight)，
改用 `dsh-logseq-memory` 插件把记忆存进 Logseq 图谱（源码在
[dsh-dafeiyu](https://github.com/weirwei/dsh-dafeiyu) 的 `plugins/logseq-memory`）。
本地测试栈仍保留 Hindsight。

仓库里是两套独立的编排，互不干扰：

| | 文件 | compose 项目名 | 用途 |
|---|---|---|---|
| 本地 | `docker-compose.yml` + `.env` | `dsh` | 在自己机器上试配置，端口只绑回环 |
| 远程 | `docker-compose.prod.yml` + `.env.prod` | `dsh-prod` | 真正对外提供服务 |

远程那套和本地的差异都是必需的，不是优化：不带 Hindsight、开 dsh 自带的 Basic Auth、
挂载代码目录、多一个一次性服务预装插件、多一个 Caddy 终止 TLS。每一条在
`docker-compose.prod.yml` 顶部都有说明。

## 架构

对外入口有两种选法，取决于宿主的 80/443 是否已经被占用：

```
                 ┌─ A. 宿主已有 Nginx ─> nginx ──┐
公网 ──80/443──> │                                ├─> 127.0.0.1:3080 ─> dsh:3079
                 └─ B. 80/443 空着 ──> caddy ────┘        （容器内回环）
```

A 用 `docker-compose.prod.yml` + `config/nginx-dsh.conf.example`，证书用 certbot 管。
B 额外叠加 `docker-compose.caddy.yml`，证书由 Caddy 自动签发续期。

两种方案下 dsh 都只绑宿主回环（`127.0.0.1:3080`），要直连得走 SSH 隧道。

方案 A 两个容器：`dsh-prod`、`dsh-prod-init`（一次性，跑完退出）。
方案 B 多一个 `caddy-prod`。

---

## 远程部署

### 1. 前置条件

```bash
dig +short <你的域名>          # 结果要等于下一行
curl -s ifconfig.me
systemctl is-active firewalld  # 是 active 就放通 80/443
sudo ss -lntp | grep -E ':(80|443)\b'   # 看这两个端口有没有被占
```

最后一条决定走哪个方案 —— 不加 `sudo` 看不到进程名，容易误判：

- **有输出** → 宿主上已经有 Web 服务（`sudo nginx -T | grep server_name` 看它在
  服务什么）。走方案 A：Nginx 反代，不要启动 Caddy，两者会抢同一个端口。
- **无输出** → 走方案 B：叠加 `docker-compose.caddy.yml`，证书自动管。

还要在云控制台安全组放通 **TCP 80 和 443**。80 不能省，ACME HTTP-01 挑战和
HTTP→HTTPS 跳转都走它。

**国内 region 的机器，域名必须先完成 ICP 备案。** 未备案时运营商会在链路上拦掉
80/443，现象和安全组没开一模一样，很难区分。香港和海外节点不受此限。

### 2. 传文件

服务器上只需要这几个文件：

```
docker-compose.prod.yml
Caddyfile                              ← 方案 B
config/nginx-dsh.conf.example          ← 方案 A
config/nginx-dsh-gate.conf.example     ← 方案 A
config/init-plugins.sh
config/dsh-supervise.sh                ← dsh 进程守护，崩了自动重启容器
upgrade.sh                             ← 升级 dsh 用，见「升级」
dsh.sh                                 ← 启停、日志、备份等常用操作，见「日常运维」
.env.prod            ← 在服务器上从 .env.prod.example 复制后填写，不要从本地传
```

`.env.prod` 含密钥，不入库也不要 scp。

### 3. 准备数据目录

所有持久化数据放在 `DATA_DIR` 下，方便整体备份和换盘：

| 子目录 | 内容 | 重要性 |
|---|---|---|
| `dsh-home/` | 会话历史、已装插件、profile、`.credentials.yaml`，以及记忆图谱（`logseq/`） | 最该备份 |
| `session-workdir/` | 历史会话的工作目录，只为保住工作区分组 | 低 |
| `caddy-data/` | TLS 证书与 ACME 账号私钥 | 中 |
| `caddy-config/` | Caddy 自动保存的运行配置 | 低 |

```bash
export D=/data/dsh     # 换成你的路径，有独立数据盘就指到盘上
sudo mkdir -p $D/{dsh-home,session-workdir,caddy-data,caddy-config}
sudo chown -R 0:0 $D/dsh-home $D/session-workdir $D/caddy-data $D/caddy-config
sudo chmod 700 $D/dsh-home $D/caddy-data
```

dsh 和 caddy 都以 root 运行，所以这几个目录归 root。2026-12-10 之前部署的机器上
还有 `hindsight-data/`、`hindsight-agent/`（Hindsight 旧数据），已不再挂载，
确认不需要后可以删。

SELinux（RHEL 系默认可能是 Enforcing，用 `getenforce` 查）下所有挂载点都已带
`:z` 标签，不需要额外处理。用 `:z` 而非 `:Z` 是因为 `dsh-home` 被 `dsh` 和
`dsh-init` 两个容器共享，`:Z` 的独占标签会让后挂的那个读不到。

### 4. 填 .env.prod

```bash
cp .env.prod.example .env.prod
chmod 600 .env.prod
```

必填四项（方案 B 再加 `DSH_DOMAIN` 和 `ACME_EMAIL`），漏任何一项 compose 会直接
报错拒绝启动，错误信息里带中文提示，不会静默跑起来：

| 变量 | 说明 | 去哪拿 |
|---|---|---|
| `DATA_DIR` | 上一步那个目录的绝对路径 | — |
| `WORKSPACE_DIR` | 要让 dsh 操作的代码目录，宿主绝对路径 | — |
| `PROXY_USERNAME` | dsh 的 Basic Auth 用户名 | `openssl rand -base64 24` |
| `PROXY_PASSWORD` | dsh 的 Basic Auth 口令，和上一项都设才启用，任一缺失代理层完全放行 | 同上 |

`DSH_DOMAIN`（域名，不带 `https://`、路径或端口）和 `ACME_EMAIL`（证书到期通知
邮箱）只有方案 B 需要，方案 A 保持注释状态。

生成随机值：`openssl rand -base64 24`（口令）、`openssl rand -hex 32`（token）。

有一条贯穿整个文件的规则：**不需要的项保持注释状态，不要写成 `KEY=` 留空。**
留空会往容器里注入空字符串，覆盖掉程序自己的默认值。

### 5. 启动

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d
```

启动顺序由 `depends_on` 保证：`dsh-init` 装完插件成功退出后才起 `dsh`。

此时 dsh 只监听 `127.0.0.1:3080`，公网还进不来。接下来按方案二选一。

#### 方案 A：宿主已有 Nginx

```bash
# 门禁密钥（说明见文件顶部）：一个随机 cookie 值 + 发给 dsh 的 Basic 头
sudo cp config/nginx-dsh-gate.conf.example /etc/nginx/dsh-gate.conf
sudo chmod 600 /etc/nginx/dsh-gate.conf
sudo vi /etc/nginx/dsh-gate.conf

sudo cp config/nginx-dsh.conf.example /etc/nginx/conf.d/dsh.conf
sudo vi /etc/nginx/conf.d/dsh.conf        # 换成你的域名
sudo nginx -t && sudo systemctl reload nginx
sudo certbot --nginx -d <你的域名>         # 签证书并自动改写上面那个文件
```

方案 A 的 Nginx 带一层 cookie 门禁：浏览器登录一次拿到 30 天的 `dsh_gate`
cookie，之后由 Nginx 替它向 dsh 容器补 Basic 头。不加这层的话，iOS Safari
每次打开都要重新输口令（而且常常弹两次）—— 它不持久保存 Basic 凭据，地址栏
预载又会并发两个请求，各拿一个 401。门禁 cookie 带 `Secure`，所以 certbot
签完证书之前走 http 会一直跳登录页，这是正常的。`/__dsh_logout` 退出登录；
改 `dsh-gate.conf` 里的随机值能让所有设备立刻失效。

`.env.prod` 的 `PROXY_USERNAME` / `PROXY_PASSWORD` 改了，`dsh-gate.conf` 里的
Basic 头要同步改，否则门禁过了、dsh 那层拒绝，页面表现为一个裸的 401。

**已经在跑旧版配置的机器**（certbot 改写过 `dsh.conf`，里面有 80 和 443 两个
server 块）不要整份覆盖，否则证书配置会丢。按下面改：

1. 生成 `/etc/nginx/dsh-gate.conf`，同上。
2. 把新示例里 `server {` 之前的 `include` 和三个 `map` 复制到 `dsh.conf` 顶部。
3. 在 **443 那个** server 块里（有 `listen 443 ssl` 和 certbot 写的
   `ssl_certificate`，这些保留），用新示例 server 块里 `client_max_body_size`
   起到末尾的全部内容（`absolute_redirect`、两个 `/__dsh_*`、manifest 那个、
   新的 `location /`）替换掉原来的 `location / { ... }`。
   `client_max_body_size` 在旧版里写在 `location /` 内，新版挪到了 server 层，
   漏掉它上传超过 1MB 的附件会 413。80 块是 certbot 写的跳转，不动。
4. `sudo nginx -t && sudo systemctl reload nginx`，手机上重新登录一次。

`nginx -t` 报 `unknown "connection_upgrade" variable` 是正常的第一次失败 ——
WebSocket 需要的那段 `map` 必须放在 `nginx.conf` 的 `http` 块里，不能放在
`server` 块。配置文件顶部注释里有原文，照抄进去（别的站点已经加过就不要重复加，
会报 duplicate）。

#### 方案 B：80/443 空着

```bash
docker compose -f docker-compose.prod.yml -f docker-compose.caddy.yml \
  --env-file .env.prod up -d
```

两个 `-f` 都要传，顺序不能反。这时 `DSH_DOMAIN` 和 `ACME_EMAIL` 变成必填。

### 6. 验证

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod ps
docker logs dsh-prod-init          # 看插件装了没
docker logs -f caddy-prod          # 方案 B：等 certificate obtained successfully
curl -I https://<你的域名>          # 方案 A 期望 302 → /__dsh_login；方案 B 期望 401
```

浏览器打开会弹 Basic Auth 登录框，用 `PROXY_USERNAME` / `PROXY_PASSWORD` 登录。
方案 B 的认证只由 dsh 容器内的代理层做，Caddy 不叠第二层，也没有 cookie 门禁
（iOS 上会遇到上面说的反复登录）。方案 A 的登录框由 Nginx 门禁弹出，校验的是同
一对口令。

---

## 日常运维

常用操作都包在 `dsh.sh` 里，它会自动带上 `-f` / `--env-file`，方案 B 下（`.env.prod`
里 `DSH_DOMAIN` 生效）还会自动叠加 `docker-compose.caddy.yml`：

```bash
./dsh.sh start | stop | restart [服务...]   # 不写服务 = 全部
./dsh.sh status
./dsh.sh logs dsh-init -n 500               # 默认跟踪 dsh 最近 200 行
./dsh.sh plugins                            # 按 DSH_PLUGINS 补装后重启 dsh
./dsh.sh backup /data/backups               # 等同下面「备份」一节
./dsh.sh upgrade                            # 转交 upgrade.sh
```

下面各节给的是它背后的原始命令。

### 装插件

默认只预装 `dshmarket`（插件市场）。装完市场之后，其余插件在 Web UI 的「插件」页
里点一下就行，不用回命令行。`init-plugins.sh` 只补装缺的、不会卸载：从
`DSH_PLUGINS` 删掉某个插件不会让它从 profile 消失，要卸载用
`dsh plugin --profile web remove <包名>`。

要改预装列表就在 `.env.prod` 里设 `DSH_PLUGINS`（空格分隔，pnpm spec 语法），
然后：

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d dsh-init
docker restart dsh-prod
```

已装的会被跳过，不会白等一轮网络请求。安装失败不阻塞 dsh 启动，只是插件没装上。

在 Web UI 的插件市场里装插件时，提示「重启后生效」也一样用 `docker restart dsh-prod`
—— UI 上那个「立即重启」按钮经反代访问会被拒，原因见下面排查一节。

镜像本身不带 pnpm，只带 corepack，`init-plugins.sh` 会在需要时自动
`corepack enable pnpm`。所以不要手工 `docker exec dsh-prod dsh plugin add ...`，
那样会遇到 `pnpm not found on PATH`。

国内机器拉 npm 慢的话，在 `.env.prod` 里解开这两行换镜像源（两个都要设，前者管
corepack 下载 pnpm 二进制，后者管 pnpm 装插件）：

```
COREPACK_NPM_REGISTRY=https://registry.npmmirror.com
npm_config_registry=https://registry.npmmirror.com
```

### SSH 隧道直连 dsh

排查故障出在哪一层（Nginx / Caddy 还是 dsh）时，绕过反代直连：

```bash
ssh -N -L 13080:127.0.0.1:3080 <user>@<服务器IP>
```

然后开 http://127.0.0.1:13080 。日常访问 dsh 走 `https://<域名>` 就行。

### 备份

```bash
export D=/data/dsh     # 你的 DATA_DIR
sudo tar czf dsh-backup-$(date +%F).tar.gz -C $D .
```

备份包含 `caddy-data/` 里的 ACME 账号私钥，别放到公开的地方。

### 升级

镜像版本由 `.env.prod` 里的 `DSH_IMAGE` 控制（不填就用 compose 里钉住的那个），
`dsh` 和 `dsh-init` 共用同一个值。**升级不是 pull 一下就完了** —— 宿主升级后，
profile 里的插件仍钉在第一次安装时解析出的版本上，`init-plugins.sh` 只按包名判重、
不看版本，所以它永远不会自己刷新。

下面的步骤已经写成脚本，一般直接跑它就行（tag 去
https://hub.docker.com/r/smanx/deepseek-harness/tags 挑，建议在 tmux 里跑）：

```bash
./upgrade.sh              # 升到 Docker Hub 上的最新版本（已是最新则直接退出）
./upgrade.sh 0.1.6        # 指定版本，或完整镜像名；传当前版本 = 只刷新插件；-y 跳过确认
```

它会先 pull，再按 profile 里实际已装的插件（含 UI 市场装的）刷到 `@latest`，
成功后才改 `.env.prod` 的 `DSH_IMAGE` 并重启；插件装失败就用旧镜像拉回 dsh、
不改配置。结尾会打印回滚命令。手工步骤如下：

```bash
# 1. 挑版本：https://hub.docker.com/r/smanx/deepseek-harness/tags
vi .env.prod                       # 改 DSH_IMAGE

# 2. 换镜像。只拉 dsh 用的镜像；国内小带宽机器 pull 很慢，建议在 tmux 里跑。
docker compose -f docker-compose.prod.yml --env-file .env.prod pull dsh dsh-init
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d dsh-init dsh

# 3. 按新宿主重装插件（绕开判重，直接重新解析版本）
docker compose -f docker-compose.prod.yml --env-file .env.prod run --rm \
  --entrypoint sh dsh-init -c \
  'corepack enable pnpm && dsh plugin --profile web add dshmarket@latest'   # 换成 profile 里实际装的插件
docker restart dsh-prod

# 4. 确认镜像内那层代理认得新版的 token 认证
docker exec dsh-prod ls /app/proxy | grep upstream-token.js
docker logs dsh-prod | grep upstream-token
```

数据在 `DATA_DIR` 里，容器重建不受影响。

第 4 步在查什么：dsh 0.1.2 起 `dsh web` 加了浏览器会话认证 —— 启动时打印一个
一次性 launch token，浏览器必须先访问 `/?token=...` 换一个签名 cookie（绑定
请求的 Host、HttpOnly、SameSite=Strict、默认 30 天，签名密钥在
`dsh-home/.credentials.yaml` 里，所以 cookie 能跨容器重启存活）。这一步没法关掉。
镜像内的 `/app/proxy/upstream-token.js` 替你做了：根目录 GET 撞上 401 时，它从
`/app/.dsh-web.log` 尾部捞出 token，剥掉浏览器的旧 cookie 带 token 重发一次，
再把上游的 `Set-Cookie` 透传回去。所以正常情况下你什么都不用做。

`ls /app/proxy` 里没有这个文件，说明镜像太旧（该修复 2026-09-19 才发布，而
携带 token 认证的 dsh 0.1.2 在 09-09 就进了 `latest`，中间十天拉到的镜像是
新 dsh + 旧代理的组合），换新版即可。真要手工兜底，代理还留了
`DSH_TOKEN` / `DSH_TOKEN_FILE` 两个环境变量可以直接把 token 喂给它。

---

## 排查

**证书签不下来** — 方案 B 下 Caddy 会反复重试并打日志。按第 1 步逐条查，尤其是
备案和 80 端口。注意 Let's Encrypt 对同一组域名有每周 5 张的重复签发限制，反复
重建撞上了要等一周，所以 `caddy-data/` 千万别删。

**页面能开但对话中途卡住 / 反复重连（方案 A）** — Nginx 把 WebSocket 掐了。
三个原因按可能性排序：`map $http_upgrade $connection_upgrade` 没加到 `http` 块、
`proxy_read_timeout` 还是默认 60s、`proxy_buffering` 没关（流式输出会攒着一次性
吐出来）。三项在 `config/nginx-dsh.conf.example` 里都有。

**Caddy 起不来报 address already in use** — 宿主 80/443 被 Nginx 之类占着。
你要的是方案 A，不要传 `-f docker-compose.caddy.yml`。

**Web UI 里点「立即重启」报 `restart is limited to same-origin loopback requests`**
— 不是故障，是 dshmarket 的安全设计。它的 `lib/restart.js` 里 `trustedRestartRequest`
要求三条同时成立：socket 远端是回环地址、**请求里不带任何转发头**
（`Forwarded` / `X-Forwarded-For` / `X-Real-IP` 出现任一个就拒绝）、`Origin` 与
`Host` 同源。经 Nginx 或 Caddy 访问必然踩中第二条 —— 那几个头是反代该加的，
恰好也是这个接口用来识别「请求经过了代理」的信号。

直接重启容器即可，效果完全等价（插件的「重启」就是重新 spawn dsh 进程，
容器重启时 entrypoint 做的是同一件事）：

```bash
docker restart dsh-prod
```

装插件后提示「重启后生效」时都这么做。**不要为了让那个按钮能用去删 Nginx 里的
`X-Real-IP` / `X-Forwarded-For`** —— 那会让 dsh 拿不到真实客户端 IP，也削弱了这个
接口本来要防的东西（外部请求触发进程重启）。真想在 UI 里点，走 SSH 隧道从
`http://127.0.0.1:3080` 访问，绕开反代就没有转发头了。

**升级后工作区变空、会话全跑到「未分组」** — 会话一条没丢，是分组失效了。
工作区分组不是存死的映射：`dsh-workspace` 在读取时按「会话 cwd 逐字等于工作区
path」重新校验（`get sessionIds()` 里那个 filter），路径对不上就当没归属，前端
把无归属会话统统塞进「未分组」。换镜像必然重建容器，而容器可写层里的目录会一起
消失 —— 工作目录只要不在 `/root/.dsh`、`/workspace` 或单独挂出来的工作区目录下
就会踩到。

```bash
sudo grep -oE '"(path|title)": *"[^"]*"' $D/dsh-home/storages/workspace.json
docker exec dsh-prod sh -c 'ls -ld <上面那个 path>'      # 不存在就是这个原因
```

把 `.env.prod` 里的 `SESSION_WORKDIR` 设成那个 path（逐字一致），重建 dsh 即可；
`sessionIds` 记录没被删，路径一回来分组自动恢复。注意它只恢复分组，不恢复那个
目录里原有的文件。以后在 `/workspace` 下开会话就不会再遇到。

**升级后新建不了会话，控制台报 `agent-preset/invalid: ... never started`** —
profile 的 `cordis.patch.yml` 里有自定义 agent preset（比如用
`character-cards/make-preset.mjs` 生成的人物卡），它把当时 standard preset 的插件
列表整份抄了进去。新版插件改了入口，旧列表就引用了不存在的东西，而这张卡又被设成
了默认（`agent-preset-registry.default`），所以所有新会话都建不出来。0.2.2-rc.5
实际遇到的是 `@deepseek-ai/dsh-tool-subagent-control/list-agents`：这个子入口已并进
主入口，package.json 的 `exports` 里没有它了。报错只在浏览器控制台，dsh 日志里看不到。

```bash
# 备份后删掉 cordis.patch.yml 里那段 preset 的 insert 和 agent-preset-registry 默认项
docker exec dsh-prod sh -c 'cd /root/.dsh/profiles/web && cp -p cordis.patch.yml cordis.patch.yml.bak-$(date +%Y%m%d%H%M%S)'
docker exec -it dsh-prod vi /root/.dsh/profiles/web/cordis.patch.yml
docker restart dsh-prod
```

删掉以后默认回到自带的 standard。还想用人物卡，就在新版上重新跑 `make-preset.mjs`
生成一份，不要沿用旧的那段。

**点「登录」(DeepSeek 账号) 登不上** — 经域名（Nginx / Caddy）访问时必然失败，
不是故障。登录走 OAuth 回调，回调地址就是浏览器当前打开 dsh 的 origin，而
`dsh-deepseek-account` 的 `loginOrigin()`（`src/protocol.ts`）只接受
`http://localhost|127.0.0.1|[::1]:<端口>`，其余一律报 `protocol` 错误；插件 README
的「已知限制」也写明不支持非本机域名的反向代理。走 SSH 隧道登录一次即可：

```bash
ssh -N -L 3080:127.0.0.1:3080 <user>@<服务器>
# 浏览器打开 http://127.0.0.1:3080（Basic Auth 照常输入），再点「登录」
```

账号凭证存在服务器端的凭证存储里，按设计之后从域名访问也是已登录状态（未验证）。

**改了配置没生效** — `dsh` 的端口从公网收回之后，`http://<IP>:3080` 不再可用，
这是有意的（Basic Auth 密码明文过网）。要临时恢复，把 compose 里 dsh 的
`127.0.0.1:3080:3080` 左边的 `127.0.0.1:` 去掉。

---

## 本地测试栈

只用来试配置，不对外服务：

```bash
cp .env.example .env
# 填 HINDSIGHT_API_TOKEN 和 LLM 相关项
docker compose up -d
```

dsh 在 http://127.0.0.1:3080 ，Hindsight 控制台在 http://127.0.0.1:9999 。
两个端口都只绑回环，且默认都没有登录口令，所以同一台机器上的任何进程都能访问 ——
`HINDSIGHT_CP_ACCESS_KEY` 建议还是设一个。

本地这套用完整镜像（自带本地 embedding / reranker 模型，不需要外部 provider），
数据放在 Docker 命名卷里而不是 bind mount。
