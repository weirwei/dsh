#!/usr/bin/env bash
# 远程栈日常运维入口，省得每次敲 docker compose -f ... --env-file ...
# 在服务器上、本仓库目录里执行。./dsh.sh help 看用法。
set -euo pipefail

cd "$(dirname "$0")"

ENV_FILE=".env.prod"
die() { echo "dsh.sh: $*" >&2; exit 1; }

[ -f "$ENV_FILE" ] || die "找不到 $ENV_FILE，请在仓库目录里执行"

# 方案 B（Caddy）判定：.env.prod 里 DSH_DOMAIN 生效，或者 caddy-prod 已存在。
# 方案 A 下 DSH_DOMAIN 保持注释，不会误带上 Caddy 去抢 Nginx 的 80/443。
FILES=(-f docker-compose.prod.yml)
if grep -qE '^DSH_DOMAIN=.+' "$ENV_FILE" || docker inspect caddy-prod >/dev/null 2>&1; then
	FILES+=(-f docker-compose.caddy.yml)
fi
compose() { docker compose "${FILES[@]}" --env-file "$ENV_FILE" "$@"; }

usage() {
	cat <<'EOF'
用法: ./dsh.sh <命令> [服务...]

  start   [服务...]   启动（不写服务 = 全部），等同 up -d
  stop    [服务...]   停止，容器保留
  restart [服务...]   重启；装完插件提示「重启后生效」用 ./dsh.sh restart dsh
  down                停止并删除容器（数据在 DATA_DIR，不受影响）
  status              容器状态
  logs    [服务] [-n N]  跟踪日志，默认 dsh、最近 200 行
  plugins             按 DSH_PLUGINS 补装插件后重启 dsh
  shell   [服务]      进容器 shell，默认 dsh
  backup  [目录]      停 hindsight → 打包 DATA_DIR → 启 hindsight，默认放当前目录
  upgrade [版本]      转交 ./upgrade.sh

服务名: dsh  dsh-init  hindsight  caddy（仅方案 B）
EOF
}

cmd="${1:-help}"
[ $# -gt 0 ] && shift

case "$cmd" in
start | up)
	compose up -d "$@"
	compose ps
	;;
stop)
	compose stop "$@"
	;;
restart)
	compose restart "$@"
	compose ps
	;;
down)
	read -r -p "删除所有容器（数据保留）？[y/N] " ans
	[[ "$ans" =~ ^[yY]$ ]] || die "已取消"
	compose down
	;;
status | ps)
	compose ps -a
	;;
logs)
	svc=dsh
	n=200
	while [ $# -gt 0 ]; do
		case "$1" in
		-n) n="${2:?-n 后面要跟行数}"; shift 2 ;;
		*) svc="$1"; shift ;;
		esac
	done
	compose logs -f --tail "$n" "$svc"
	;;
plugins)
	compose up -d dsh-init
	# 等一次性容器跑完再重启，否则 dsh 会在插件装到一半时启动
	compose wait dsh-init >/dev/null 2>&1 || true
	compose logs --no-log-prefix dsh-init | tail -n 20
	compose restart dsh
	;;
shell | sh)
	svc="${1:-dsh}"
	compose exec "$svc" sh -c 'command -v bash >/dev/null && exec bash || exec sh'
	;;
backup)
	out="${1:-.}"
	data_dir=$(grep -E '^DATA_DIR=' "$ENV_FILE" | tail -n1 | cut -d= -f2- | tr -d '"'"'")
	[ -n "$data_dir" ] && [ -d "$data_dir" ] || die "DATA_DIR 未设置或不存在：${data_dir:-（空）}"
	file="$out/dsh-backup-$(date +%F-%H%M%S).tar.gz"
	SUDO=""
	[ "$(id -u)" -eq 0 ] || SUDO=sudo
	# pg0 热备份可能拿到不一致的库，先停；无论打包成功与否都把 hindsight 拉回来
	compose stop hindsight
	trap 'compose start hindsight' EXIT
	$SUDO tar czf "$file" -C "$data_dir" .
	echo "已备份到 $file（含 ACME 私钥和凭据，别放到公开位置）"
	;;
upgrade)
	exec ./upgrade.sh "$@"
	;;
help | -h | --help)
	usage
	;;
*)
	usage >&2
	exit 1
	;;
esac
