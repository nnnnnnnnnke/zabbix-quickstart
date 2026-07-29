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
# php-fpm が DB コネクションを掴んだままだと DROP DATABASE が
# "is being accessed by other users" で失敗するので先に止める
for svc in zabbix-server zabbix-agent2 zabbix-agent; do
  systemctl disable --now "$svc" >/dev/null 2>&1 || true
done
PHP_FPM_UNITS=$(systemctl list-units --type=service --state=running --no-legend 'php*-fpm.service' 2>/dev/null |
  awk '{print $1}' || true)
for unit in $PHP_FPM_UNITS; do
  systemctl stop "$unit" >/dev/null 2>&1 || true
done

if [[ "$KEEP_DB" != "1" ]]; then
  echo "==> データベースを削除"
  if systemctl is-active --quiet postgresql; then
    # 残った接続を切ってから DROP する
    printf "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '%s' AND pid <> pg_backend_pid();\n" \
      "$ZBX_DB_NAME" | su - postgres -c 'psql -qtAX -f -' >/dev/null 2>&1 || true

    if printf 'DROP DATABASE IF EXISTS "%s";\n' "$ZBX_DB_NAME" |
         su - postgres -c 'psql -v ON_ERROR_STOP=1 -qtAX -f -' >/dev/null; then
      echo "    データベース ${ZBX_DB_NAME} を削除"
    else
      echo "    !! データベース ${ZBX_DB_NAME} の削除に失敗しました (手動で確認してください)" >&2
    fi

    if printf 'DROP ROLE IF EXISTS "%s";\n' "$ZBX_DB_USER" |
         su - postgres -c 'psql -v ON_ERROR_STOP=1 -qtAX -f -' >/dev/null; then
      echo "    ロール ${ZBX_DB_USER} を削除"
    else
      echo "    !! ロール ${ZBX_DB_USER} の削除に失敗しました (他オブジェクトが依存している可能性があります)" >&2
    fi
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
# /etc/zabbix を消す前に、インストーラが残した印を読んでおく
DISABLED_DEFAULT_SITE=0
if [[ -e /var/lib/zabbix-quickstart/nginx-default-site-disabled ]]; then
  DISABLED_DEFAULT_SITE=1
fi

rm -rf /etc/zabbix /var/log/zabbix /var/lib/zabbix-quickstart
rm -f /etc/nginx/conf.d/zabbix.conf
# dpkg が知らない (インストーラが補完した) プール設定はリンク切れとして残るので消す。
# 放置すると次の php-fpm 起動が "Unable to include ..." で失敗する。
rm -f /etc/php/*/fpm/pool.d/zabbix-php-fpm.conf
rm -f /etc/apt/sources.list.d/zabbix*.list /etc/apt/sources.list.d/zabbix*.sources

# 既定サイトは「インストーラが無効化した場合」だけ戻す。
# 無条件に戻すと、利用者が意図的に無効化していたサイトを勝手に復活させてしまう。
if [[ "$DISABLED_DEFAULT_SITE" == "1" ]] &&
   [[ -f /etc/nginx/sites-available/default ]] &&
   [[ ! -e /etc/nginx/sites-enabled/default ]]; then
  ln -s /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
  echo "    nginx の既定サイトを復元"
fi

for unit in $PHP_FPM_UNITS; do
  systemctl start "$unit" >/dev/null 2>&1 || true
done

if systemctl is-enabled --quiet nginx 2>/dev/null; then
  nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
fi

echo
echo "完了しました。"
