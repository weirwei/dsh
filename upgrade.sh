#!/usr/bin/env bash
# 升级远程栈里的 dsh（dsh + dsh-init 两个服务），并按新版本刷新已装插件。
# 对应 README「升级」一节的手工步骤。
#
# 用法（在服务器上、本仓库目录里执行）：
#   ./upgrade.sh 0.1.6                              # 只写 tag，默认仓库 smanx/deepseek-harness
#   ./upgrade.sh smanx/deepseek-harness:0.1.6       # 或写完整镜像名
#   ./upgrade.sh                                    # 升到 Docker Hub 上的最新版本
#   ./upgrade.sh <当前版本>                          # 不换版本，只刷新插件
#   ./upgrade.sh -y 0.1.6                           # 跳过确认
#
# 流程，以及为什么是这个顺序：
#   1. 先 pull 新镜像，失败就什么都没改，直接退出。
#   2. 读出 profile 里实际装了的插件（含 Web UI 市场里装的），而不是只看
#      DSH_PLUGINS —— init-plugins.sh 只按包名判重，不会自己升级版本。
#   3. 停 dsh，用新镜像重装插件。停掉是为了不让旧进程和 pnpm 同时动 profile。
#      失败则用旧镜像把 dsh 拉回来，.env.prod 不改。
#   4. 成功后才把 DSH_IMAGE 写进 .env.prod，再 up。这样插件装好之前 dsh
#      不会以「新宿主 + 旧插件」的组合启动。
set -euo pipefail

cd "$(dirname "$0")"

REPO="smanx/deepseek-harness"
PROFILE="${DSH_PROFILE:-web}"
ENV_FILE=".env.prod"
ASSUME_YES=0

if [ "${1:-}" = "-y" ]; then ASSUME_YES=1; shift; fi
ARG="${1:-}"

die() { echo "upgrade: $*" >&2; exit 1; }
log() { echo "==> $*"; }

[ -f "$ENV_FILE" ] || die "找不到 $ENV_FILE，请在仓库目录里执行"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2"

# 方案 B 的机器上 caddy-prod 在跑，带上 caddy 文件，免得 compose 报孤儿容器
FILES=(-f docker-compose.prod.yml)
if docker inspect caddy-prod >/dev/null 2>&1; then
	FILES+=(-f docker-compose.caddy.yml)
fi
compose() { docker compose "${FILES[@]}" --env-file "$ENV_FILE" "$@"; }

# ---------- 确定新旧镜像 ----------
OLD_IMAGE=$(docker inspect -f '{{.Config.Image}}' dsh-prod 2>/dev/null || true)

# 不带参数：查最新版本。只认纯版本号 tag（0.2.0、0.2.0-rc.2），排除 latest
# 和 devtools-/admin-/test- 这些变体。
#
# 三个来源依次试：hub.docker.com 的 Web API；镜像仓库本身的 registry API
# （auth.docker.io + registry-1.docker.io）；docker daemon 配的 registry-mirrors
# （/etc/docker/daemon.json，如 mirror.ccs.tencentyun.com）。国内机器上前两个
# 常常都连不上，而 docker pull 走的是加速地址，所以最后问它，它的 tag 列表
# 可能比 Docker Hub 晚一点。curl 认 https_proxy 环境变量，都不通时可以挂代理再跑。
#
# registry API 返回的 tag 无序，按版本号自己排：正式版排在同号 rc 之后。
# 不用 sort -V，它会把 0.2.0 排在 0.2.0-rc.2 前面。
CURL=(curl -fsS --connect-timeout 5 --max-time 20)
VER_RE='[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?'

newest_version() {
	grep -oE "\"$VER_RE\"" | tr -d '"' |
		awk -F'[.-]' '{ rc = ($4 == "") ? 999999 : $5; print $1, $2, $3, rc, $0 }' |
		sort -k1,1n -k2,2n -k3,3n -k4,4n | tail -n1 | awk '{ print $5 }'
}

latest_from_hub() {
	"${CURL[@]}" "https://hub.docker.com/v2/repositories/$REPO/tags?page_size=100" |
		grep -oE "\"name\": *\"$VER_RE\"" | sed -E 's/^"name": *//' | newest_version
}

latest_from_registry() {
	local tok
	tok=$("${CURL[@]}" "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$REPO:pull" |
		grep -oE '"token": *"[^"]+"' | head -n1 | sed -E 's/.*"([^"]+)"$/\1/')
	[ -n "$tok" ] || return 1
	"${CURL[@]}" -H "Authorization: Bearer $tok" \
		"https://registry-1.docker.io/v2/$REPO/tags/list?n=1000" | newest_version
}

latest_from_mirror() {
	local m t
	for m in $(docker info --format '{{range .RegistryConfig.Mirrors}}{{.}} {{end}}' 2>/dev/null); do
		t=$("${CURL[@]}" "${m%/}/v2/$REPO/tags/list?n=1000" | newest_version) || continue
		[ -n "$t" ] && { echo "$t"; return 0; }
	done
	return 1
}

latest_tag() {
	local t
	t=$(latest_from_hub 2>/dev/null || true)
	[ -n "$t" ] || { echo "upgrade: hub.docker.com 查询失败，改走 registry-1.docker.io" >&2
		t=$(latest_from_registry 2>/dev/null || true); }
	[ -n "$t" ] || { echo "upgrade: registry-1.docker.io 查询失败，改问 docker 的 registry-mirrors" >&2
		t=$(latest_from_mirror 2>/dev/null || true); }
	[ -n "$t" ] && echo "$t"
}

if [ -z "$ARG" ]; then
	TAG=$(latest_tag || true)
	[ -n "$TAG" ] || die "查不到最新版本（hub.docker.com、registry-1.docker.io 和 registry-mirrors 都不通）。
  到 https://hub.docker.com/r/$REPO/tags 挑一个版本显式传入：./upgrade.sh <版本>
  或挂代理再跑：https_proxy=http://<代理> ./upgrade.sh"
	NEW_IMAGE="$REPO:$TAG"
	if [ "$NEW_IMAGE" = "$OLD_IMAGE" ]; then
		echo "已是最新：$NEW_IMAGE"
		echo "只想刷新插件就显式传版本：./upgrade.sh $TAG"
		exit 0
	fi
elif [[ "$ARG" == *:* || "$ARG" == */* ]]; then
	NEW_IMAGE="$ARG"
else
	NEW_IMAGE="$REPO:$ARG"
fi

# shell 环境变量优先于 --env-file，所以导出后所有 compose 调用都用新镜像，
# 而 .env.prod 在确认成功之前保持原样
export DSH_IMAGE="$NEW_IMAGE"

echo "当前运行: ${OLD_IMAGE:-（dsh-prod 未运行）}"
echo "升级到:   $NEW_IMAGE"
if [ "$ASSUME_YES" -ne 1 ]; then
	read -r -p "继续？[y/N] " ans
	[[ "$ans" =~ ^[yY]$ ]] || die "已取消"
fi

# ---------- 1. pull ----------
# 只拉 dsh 用的镜像；caddy 等其它服务的镜像不跟着动
log "拉取镜像（慢的话建议在 tmux 里跑）"
compose pull dsh dsh-init

# ---------- 2. 读已装插件 ----------
# 注册表依赖统一刷到 @latest；git/url 依赖原样重装；link/file 依赖跳过
READ_JS='
const fs = require("fs");
const p = "/root/.dsh/profiles/" + process.env.P + "/package.json";
let deps = {};
try { deps = JSON.parse(fs.readFileSync(p, "utf8")).dependencies || {}; } catch (e) {}
for (const [name, ver] of Object.entries(deps)) {
  if (/^(link:|file:|workspace:)/.test(ver)) { console.error("跳过本地依赖 " + name + " (" + ver + ")"); continue; }
  if (/^(git|github:|gitlab:|bitbucket:|https?:)/.test(ver)) { console.log(ver); continue; }
  console.log(name + "@latest");
}'
log "读取 profile $PROFILE 里已装的插件"
# 先落到变量里再拆：直接 mapfile < <(...) 的话读取失败会被吞掉，变成「没有插件」
specs_out=$(compose run --rm -T --no-deps -e P="$PROFILE" \
	--entrypoint node dsh-init -e "$READ_JS") || die "读取已装插件失败"
SPECS=()
[ -n "$specs_out" ] && mapfile -t SPECS <<<"$specs_out"

# ---------- 3. 停 dsh，重装插件 ----------
if [ "${#SPECS[@]}" -gt 0 ]; then
	printf '    %s\n' "${SPECS[@]}"
	log "停止 dsh 并用新镜像重装插件"
	compose stop dsh
	# shellcheck disable=SC2016  # $0/$@ 是给容器里的 sh 展开的，不是这里
	if ! compose run --rm -T --no-deps --entrypoint sh dsh-init -c \
		'corepack enable pnpm && dsh plugin --profile "$0" add "$@"' \
		"$PROFILE" "${SPECS[@]}"; then
		echo "upgrade: 插件安装失败，回到原镜像，$ENV_FILE 未修改" >&2
		unset DSH_IMAGE
		compose up -d --no-deps dsh
		exit 1
	fi
else
	log "profile 里没有插件，交给 dsh-init 按 DSH_PLUGINS 预装"
fi

# ---------- 4. 写 .env.prod 并启动 ----------
# 用 awk + cat 重定向而不是 sed -i / mv：保住文件的 600 权限和属主
tmp=$(mktemp)
awk -v img="$NEW_IMAGE" '
	/^DSH_IMAGE=/ { print "DSH_IMAGE=" img; done = 1; next }
	{ print }
	END { if (!done) print "DSH_IMAGE=" img }
' "$ENV_FILE" >"$tmp"
cat "$tmp" >"$ENV_FILE"
rm -f "$tmp"
log "已写入 $ENV_FILE: DSH_IMAGE=$NEW_IMAGE"

compose up -d dsh-init dsh

# ---------- 5. 验证 ----------
log "等待 dsh 就绪"
code=000
for _ in $(seq 1 30); do
	code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3080/ || true)
	[ "$code" != "000" ] && break
	sleep 2
done
[ "$code" != "000" ] || die "dsh 60s 内没有响应，看 docker logs dsh-prod"
echo "    127.0.0.1:3080 返回 HTTP $code（有 Basic Auth 时 401 是正常的）"

if docker exec dsh-prod ls /app/proxy/upstream-token.js >/dev/null 2>&1; then
	echo "    镜像内代理支持 launch token 认证"
else
	echo "upgrade: 警告：镜像里没有 /app/proxy/upstream-token.js，浏览器可能一直 401，换更新的镜像" >&2
fi

echo
echo "完成：${OLD_IMAGE:-?} -> $NEW_IMAGE"
[ -n "$OLD_IMAGE" ] && echo "回滚：./upgrade.sh $OLD_IMAGE"
exit 0
