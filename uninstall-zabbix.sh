#!/usr/bin/env bash
#
# uninstall-zabbix.sh -- install-zabbix.sh が入れたものを削除する
#
#   sudo ./uninstall-zabbix.sh          # 確認プロンプトあり
#   sudo ./uninstall-zabbix.sh --yes    # 無確認
#   sudo ./uninstall-zabbix.sh --keep-db # DB とロールは残す
#
set -Eeuo pipefail

ZBX_DB_NAME="${ZBX_DB_NAME:-zabbix}"
ZBX_DB_USER="${ZBX_DB_USER:-zabbix}"

ASSUME_YES=0
KEEP_DB=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes)  ASSUME_YES=1 ;;
    --keep-db) KEEP_DB=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) printf 'unknown option: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "root で実行してください: sudo $0" >&2; exit 1; }

echo "以下を削除します:"
echo "  - Zabbix パッケージ (server / frontend / agent2 / sql-scripts / nginx-conf)"
echo "  - /etc/zabbix, /var/log/zabbix"
if [[ "$KEEP_DB" == "1" ]]; then
  echo "  - データベースとロールは ${ZBX_DB_NAME} / ${ZBX_DB_USER} ともに残します"
else
  echo "  - PostgreSQL のデータベース '${ZBX_DB_NAME}' とロール '${ZBX_DB_USER}'  ★監視データは全て消えます★"
fi
echo "  (PostgreSQL / nginx 本体のパッケージは残します)"
echo

if [[ "$ASSUME_YES" != "1" ]]; then
  read -r -p "続行しますか? 'yes' と入力してください: " reply
  [[ "$reply" == "yes" ]] || { echo "中止しました。"; exit 0; }
fi

export DEBIAN_FRONTEND=noninteractive

echo "==> サービス停止"
for svc in zabbix-server zabbix-agent2 zabbix-agent; do
  systemctl disable --now "$svc" >/dev/null 2>&1 || true
done

if [[ "$KEEP_DB" != "1" ]]; then
  echo "==> データベースを削除"
  if systemctl is-active --quiet postgresql; then
    printf 'DROP DATABASE IF EXISTS "%s";\n' "$ZBX_DB_NAME" |
      su - postgres -c 'psql -qtAX -f -' >/dev/null || true
    printf 'DROP ROLE IF EXISTS "%s";\n' "$ZBX_DB_USER" |
      su - postgres -c 'psql -qtAX -f -' >/dev/null || true
  else
    echo "    postgresql が起動していないためスキップ"
  fi
fi

echo "==> パッケージを削除"
apt-get purge -y -q \
  zabbix-server-pgsql zabbix-server-mysql zabbix-frontend-php \
  zabbix-nginx-conf zabbix-apache-conf zabbix-sql-scripts \
  zabbix-agent2 zabbix-agent zabbix-release >/dev/null 2>&1 || true
apt-get autoremove -y -q >/dev/null 2>&1 || true

echo "==> 設定・ログを削除"
rm -rf /etc/zabbix /var/log/zabbix
rm -f /etc/nginx/conf.d/zabbix.conf
rm -f /etc/apt/sources.list.d/zabbix*.list /etc/apt/sources.list.d/zabbix*.sources

if [[ -f /etc/nginx/sites-available/default ]] && [[ ! -e /etc/nginx/sites-enabled/default ]]; then
  ln -s /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
  echo "    nginx の既定サイトを復元"
fi

if systemctl is-enabled --quiet nginx 2>/dev/null; then
  nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
fi

echo
echo "完了しました。"
