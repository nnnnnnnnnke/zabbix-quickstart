#!/usr/bin/env bash
#
# install-zabbix.sh -- Ubuntu 上に Zabbix Server + Web フロントエンドを一撃で立ち上げる
#
#   Zabbix 7.0 LTS / PostgreSQL / nginx / PHP-FPM / Zabbix Agent 2
#
# 使い方:
#   sudo ./install-zabbix.sh
#
# 設定は環境変数で上書きできる (README.md 参照):
#   sudo ZBX_WEB_PORT=8080 ZBX_DB_PASSWORD='s3cret' ./install-zabbix.sh
#
set -Eeuo pipefail

# ---------------------------------------------------------------- 設定 (env で上書き可)

ZBX_VERSION="${ZBX_VERSION:-7.0}"                 # Zabbix のメジャーバージョン (LTS 推奨)
ZBX_DB_NAME="${ZBX_DB_NAME:-zabbix}"              # DB 名
ZBX_DB_USER="${ZBX_DB_USER:-zabbix}"              # DB ユーザ名
ZBX_DB_PASSWORD="${ZBX_DB_PASSWORD:-zabbix}"      # DB パスワード (本番では必ず変更)
ZBX_DB_HOST="${ZBX_DB_HOST:-127.0.0.1}"
ZBX_DB_PORT="${ZBX_DB_PORT:-5432}"
ZBX_WEB_PORT="${ZBX_WEB_PORT:-80}"                # フロントエンドの待ち受けポート
ZBX_SERVER_NAME="${ZBX_SERVER_NAME:-_}"           # nginx の server_name
ZBX_TIMEZONE="${ZBX_TIMEZONE:-}"                  # 空ならホストのタイムゾーンを流用
# フロントエンドが setlocale() で使う OS ロケール。最小構成の Ubuntu には
# C.UTF-8 しか無く、生成しないと Web UI 上部に
# 「Locale for language "en_US" is not found on the web server」が出続ける
ZBX_LOCALES="${ZBX_LOCALES:-en_US.UTF-8 ja_JP.UTF-8}"
ZBX_INSTALL_AGENT="${ZBX_INSTALL_AGENT:-1}"       # 1 なら同ホストに Agent 2 も入れる
ZBX_SKIP_SETUP_WIZARD="${ZBX_SKIP_SETUP_WIZARD:-1}" # 1 なら zabbix.conf.php を生成しウィザードを省略
ZBX_CONFIGURE_FIREWALL="${ZBX_CONFIGURE_FIREWALL:-1}" # ufw が有効なら必要ポートを開ける

REPO_BASE="https://repo.zabbix.com/zabbix"

# ---------------------------------------------------------------- ログ

if [[ -t 1 ]] && [[ "${NO_COLOR:-}" == "" ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_DIM=''; C_OFF=''
fi

STEP_NO=0
step() { STEP_NO=$((STEP_NO + 1)); printf '\n%s==> [%d] %s%s\n' "$C_BLU" "$STEP_NO" "$*" "$C_OFF"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '    %s!%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '\n%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

on_error() {
  local line=$1
  printf '\n%s========================================%s\n' "$C_RED" "$C_OFF" >&2
  printf '%s インストールに失敗しました (line %s)%s\n' "$C_RED" "$line" "$C_OFF" >&2
  printf '%s========================================%s\n' "$C_RED" "$C_OFF" >&2
  cat >&2 <<'EOS'

調査に使えるコマンド:
  systemctl status zabbix-server nginx postgresql
  journalctl -u zabbix-server -n 50 --no-pager
  tail -n 50 /var/log/zabbix/zabbix_server.log

修正後、このスクリプトはそのまま再実行できます (冪等)。
EOS
}
trap 'on_error $LINENO' ERR

# ---------------------------------------------------------------- ヘルパ

have() { command -v "$1" >/dev/null 2>&1; }

# conf ファイルの `Key=value` を設定する。
#
# zabbix_server.conf には `# DBName=` (コメント) が `DBName=zabbix` (有効行) より
# 前に現れる箇所があるため、「有効行があればそちらを全て書き換える。無ければ
# 最初のコメント行を有効化する。どちらも無ければ末尾に追記」という優先順にする。
# 値は awk に環境変数で渡すので、パスワードに \ & | などが含まれても壊れない。
set_conf() {
  local key=$1 value=$2 file=$3 mode tmp
  if grep -q "^${key}=" "$file"; then mode=active; else mode=commented; fi

  tmp=$(mktemp)
  KEY="$key" VALUE="$value" MODE="$mode" awk '
    BEGIN { key = ENVIRON["KEY"]; value = ENVIRON["VALUE"]; mode = ENVIRON["MODE"]; done = 0 }
    mode == "active" {
      if (index($0, key "=") == 1) { print key "=" value; done = 1; next }
      print; next
    }
    {
      if (!done) {
        t = $0
        sub(/^[ \t]*#[ \t]*/, "", t)
        if (t != $0 && index(t, key "=") == 1) { print key "=" value; done = 1; next }
      }
      print
    }
    END { if (!done) print key "=" value }
  ' "$file" >"$tmp"

  # 所有者・パーミッションを維持するため、mv ではなく中身を上書きする
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

# postgres スーパーユーザとして SQL を実行する。SQL は stdin から渡す
# (シェルの入れ子クォートを避けるため -c は使わない)。
psql_super() { su - postgres -c 'psql -v ON_ERROR_STOP=1 -qtAX -f -'; }

# zabbix ユーザとして TCP 経由で接続する (フロントエンドと同じ経路)。
psql_zabbix() {
  PGPASSWORD="$ZBX_DB_PASSWORD" psql -v ON_ERROR_STOP=1 -qtAX \
    -h "$ZBX_DB_HOST" -p "$ZBX_DB_PORT" -U "$ZBX_DB_USER" -d "$ZBX_DB_NAME" "$@"
}

# SQL 文字列リテラル用のエスケープ ( ' -> '' )
sql_quote() { printf '%s' "$1" | sed "s/'/''/g"; }
# SQL 識別子用のエスケープ ( " -> "" )
sql_ident() { printf '%s' "$1" | sed 's/"/""/g'; }
# PHP のシングルクォート文字列用のエスケープ ( \ -> \\ 、 ' -> \' )
# ※ 順序が重要。先にバックスラッシュを処理する
php_quote() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g"; }

# /etc/locale.gen の該当行を有効化する。
# 既に有効ならそのまま、コメント行があれば外す、無ければ追記。
ensure_locale_entry() {
  local loc=$1 charset entry tmp
  charset="UTF-8"
  case "$loc" in *.*) charset="${loc##*.}" ;; esac
  entry="${loc} ${charset}"

  [[ -f /etc/locale.gen ]] || : >/etc/locale.gen
  grep -qxF "$entry" /etc/locale.gen && return 0

  tmp=$(mktemp)
  ENTRY="$entry" awk '
    BEGIN { e = ENVIRON["ENTRY"]; done = 0 }
    {
      t = $0
      sub(/^[ \t]*#[ \t]*/, "", t)
      if (!done && t == e) { print e; done = 1; next }
      print
    }
    END { if (!done) print e }
  ' /etc/locale.gen >"$tmp"
  cat "$tmp" >/etc/locale.gen
  rm -f "$tmp"
}

# /etc/zabbix/nginx.conf の listen / server_name を設定する。
#
# 出荷時は server ブロック内で
#   #        listen          8080;
#   #        server_name     example.com;
# のようにコメントアウトされている。コメントを外しつつ値を入れる。
#
# 「最初の 1 件だけ」書き換えるのが重要。ファイル全体を対象にすると、
# ユーザが後から HTTPS 用の server ブロックを足した状態で再実行したときに
# そちらの listen 443 ssl まで潰してしまい nginx が起動しなくなる。
set_nginx_directive() {
  local directive=$1 value=$2 file=$3 tmp
  tmp=$(mktemp)
  if ! DIRECTIVE="$directive" VALUE="$value" awk '
    BEGIN { d = ENVIRON["DIRECTIVE"]; v = ENVIRON["VALUE"]; done = 0 }
    !done {
      probe = $0
      sub(/^[ \t]*#?[ \t]*/, "", probe)
      if (probe ~ "^" d "[ \t]") { print "        " d " " v ";"; done = 1; next }
    }
    { print }
    END { if (!done) exit 3 }
  ' "$file" >"$tmp"; then
    rm -f "$tmp"
    die "${file} に ${directive} の行が見つかりません。パッケージが想定と異なります。"
  fi
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

# zabbix-nginx-conf の postinst は /etc/php/<ver>/fpm/pool.d/zabbix-php-fpm.conf を
# 張るので、それが置かれた PHP バージョンの unit を使う。見つからなければ最新版。
php_fpm_service() {
  local pool ver unit
  # 複数バージョンにリンクがある場合は新しい方を採用する。
  # pipefail 下では末尾の `|| true` が無いと、該当なしのときに呼び出し元ごと落ちる。
  pool=$(ls -1d /etc/php/*/fpm/pool.d/zabbix-php-fpm.conf 2>/dev/null | sort -V | tail -1 || true)
  if [[ -n "$pool" ]]; then
    ver=$(printf '%s' "$pool" | awk -F/ '{print $4}')
    printf 'php%s-fpm.service' "$ver"
    return 0
  fi
  unit=$(systemctl list-unit-files --type=service --no-legend 'php*-fpm.service' 2>/dev/null |
    awk '{print $1}' | sort -V | tail -1 || true)
  printf '%s' "${unit:-}"
}

# ---------------------------------------------------------------- 1. 事前チェック

step "事前チェック"

[[ $EUID -eq 0 ]] || die "root で実行してください:  sudo $0"

[[ -r /etc/os-release ]] || die "/etc/os-release が読めません。Ubuntu 以外の環境の可能性があります。"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu 専用のスクリプトです (検出: ${PRETTY_NAME:-unknown})"
UBUNTU_VERSION="${VERSION_ID:?VERSION_ID が取得できません}"
ok "OS: ${PRETTY_NAME}"

ARCH=$(dpkg --print-architecture)
if [[ "$ARCH" != "amd64" ]]; then
  die "Zabbix 公式 Ubuntu リポジトリは amd64 のみ配布しています (検出: ${ARCH})。
     ${ARCH} の場合は docker/compose.yaml のコンテナ版をご利用ください。"
fi
ok "アーキテクチャ: ${ARCH}"

have systemctl || die "systemd が見つかりません。このスクリプトは systemd 前提です。"

export DEBIAN_FRONTEND=noninteractive

# 最小構成の Ubuntu には curl が入っていないことがある
if ! have curl; then
  info "curl が無いのでインストールします"
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates
fi

# DB がこのホスト上かどうか。ローカルなら PostgreSQL の導入と DB 作成まで面倒を見る。
case "$ZBX_DB_HOST" in
  127.0.0.1|localhost|::1|"") DB_IS_LOCAL=1 ;;
  *)                          DB_IS_LOCAL=0 ;;
esac
if [[ "$DB_IS_LOCAL" == "0" ]]; then
  info "外部 DB (${ZBX_DB_HOST}:${ZBX_DB_PORT}) を使用します"
  info "  → データベース '${ZBX_DB_NAME}' とロール '${ZBX_DB_USER}' は作成済みである必要があります"
fi

if [[ -z "$ZBX_TIMEZONE" ]]; then
  ZBX_TIMEZONE=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n "$ZBX_TIMEZONE" ]] || ZBX_TIMEZONE="Asia/Tokyo"
fi
ok "タイムゾーン: ${ZBX_TIMEZONE}"

# ポート衝突チェック (自分の nginx が既に掴んでいる場合は再実行なので許容)
if have ss; then
  listener=$(ss -ltnpH "sport = :${ZBX_WEB_PORT}" 2>/dev/null || true)
  if [[ -n "$listener" ]] && ! grep -q 'nginx' <<<"$listener"; then
    die "ポート ${ZBX_WEB_PORT} は既に他のプロセスが使用中です:
       ${listener}
     別ポートを指定してください:  sudo ZBX_WEB_PORT=8080 $0"
  fi
fi
ok "ポート ${ZBX_WEB_PORT} は利用可能"

RELEASE_DEB_URL="${REPO_BASE}/${ZBX_VERSION}/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+ubuntu${UBUNTU_VERSION}_all.deb"
if ! curl -fsSI --retry 2 --max-time 30 "$RELEASE_DEB_URL" >/dev/null 2>&1; then
  die "Zabbix ${ZBX_VERSION} の Ubuntu ${UBUNTU_VERSION} 向けパッケージが見つかりません。
     URL: ${RELEASE_DEB_URL}
     ネットワークを確認するか、ZBX_VERSION を変えて再実行してください。"
fi
ok "リポジトリ到達確認: Zabbix ${ZBX_VERSION} for Ubuntu ${UBUNTU_VERSION}"

# ---------------------------------------------------------------- 2. リポジトリ登録

step "Zabbix 公式 APT リポジトリを登録"

if [[ "$(dpkg-query -W -f='${Version}' zabbix-release 2>/dev/null || true)" == *"${ZBX_VERSION}"* ]]; then
  ok "zabbix-release は導入済み"
else
  tmp_deb=$(mktemp /tmp/zabbix-release.XXXXXX.deb)
  trap 'rm -f "$tmp_deb"' EXIT
  curl -fsSL --retry 3 --max-time 120 -o "$tmp_deb" "$RELEASE_DEB_URL"
  dpkg -i "$tmp_deb" >/dev/null
  ok "zabbix-release をインストール"
fi

info "apt-get update ..."
apt-get update -qq
ok "パッケージ一覧を更新"

# ---------------------------------------------------------------- 3. パッケージ導入

step "パッケージをインストール (数分かかります)"

PACKAGES=(
  zabbix-server-pgsql   # Zabbix Server (PostgreSQL 版)
  zabbix-frontend-php   # Web フロントエンド
  zabbix-nginx-conf     # nginx + PHP-FPM 用設定
  zabbix-sql-scripts    # 初期スキーマ
  # zabbix-frontend-php の依存は "php-mysql | php-pgsql" で既定だと mysql 側が
  # 選ばれるため、php-pgsql を明示的に指定しておく
  php-pgsql
  postgresql-client     # psql (スキーマ投入と疎通確認に使う)
)
if [[ "$DB_IS_LOCAL" == "1" ]]; then
  PACKAGES+=(postgresql)
fi
if [[ "$ZBX_INSTALL_AGENT" == "1" ]]; then
  PACKAGES+=(zabbix-agent2)
fi

apt-get install -y -q "${PACKAGES[@]}"
ok "インストール完了: ${PACKAGES[*]}"

if [[ "$DB_IS_LOCAL" == "1" ]]; then
  systemctl enable --now postgresql >/dev/null 2>&1 || true
  # postgres が受付を開始するまで待つ
  pg_ready=0
  for _ in $(seq 1 30); do
    if su - postgres -c 'pg_isready -q'; then pg_ready=1; break; fi
    sleep 1
  done
  [[ "$pg_ready" == "1" ]] ||
    die "PostgreSQL が起動しませんでした。systemctl status postgresql を確認してください。"
  ok "PostgreSQL 稼働中"
fi

# ---------------------------------------------------------------- 4. データベース

step "データベースを準備"

L_USER=$(sql_quote "$ZBX_DB_USER")   # 文字列リテラル用
L_PASS=$(sql_quote "$ZBX_DB_PASSWORD")
L_NAME=$(sql_quote "$ZBX_DB_NAME")
I_USER=$(sql_ident "$ZBX_DB_USER")   # 識別子用
I_NAME=$(sql_ident "$ZBX_DB_NAME")

if [[ "$DB_IS_LOCAL" == "1" ]]; then
  if [[ "$(printf "SELECT 1 FROM pg_roles WHERE rolname = '%s';\n" "$L_USER" | psql_super)" == "1" ]]; then
    printf 'ALTER ROLE "%s" WITH LOGIN PASSWORD '"'"'%s'"'"';\n' "$I_USER" "$L_PASS" | psql_super >/dev/null
    ok "ロール ${ZBX_DB_USER} は既存 (パスワードを設定値に同期)"
  else
    printf 'CREATE ROLE "%s" WITH LOGIN PASSWORD '"'"'%s'"'"';\n' "$I_USER" "$L_PASS" | psql_super >/dev/null
    ok "ロール ${ZBX_DB_USER} を作成"
  fi

  if [[ "$(printf "SELECT 1 FROM pg_database WHERE datname = '%s';\n" "$L_NAME" | psql_super)" == "1" ]]; then
    ok "データベース ${ZBX_DB_NAME} は既存"
  else
    # TEMPLATE template0 が無いと、ロケールが C のクラスタで
    # 「new encoding UTF8 is incompatible with the encoding of the template database」で落ちる
    printf 'CREATE DATABASE "%s" OWNER "%s" TEMPLATE template0 ENCODING '"'"'UTF8'"'"';\n' \
      "$I_NAME" "$I_USER" | psql_super >/dev/null
    ok "データベース ${ZBX_DB_NAME} を作成"
  fi
fi

# フロントエンドと同じ経路 (TCP + パスワード認証) で繋がるか確認しておく
if ! psql_zabbix -c 'SELECT 1' >/dev/null 2>&1; then
  die "${ZBX_DB_USER}@${ZBX_DB_HOST}:${ZBX_DB_PORT}/${ZBX_DB_NAME} へ TCP 接続できません。
     /etc/postgresql/*/main/pg_hba.conf に次の行があるか確認してください:
       host    all    all    127.0.0.1/32    scram-sha-256"
fi
ok "DB 接続確認 (${ZBX_DB_USER}@${ZBX_DB_HOST}:${ZBX_DB_PORT}/${ZBX_DB_NAME})"

# 初期スキーマ (users テーブルの有無で判定)
schema_loaded=$(psql_zabbix -c \
  "SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_name='users'" 2>/dev/null || echo 0)

if [[ "$schema_loaded" == "1" ]]; then
  ok "スキーマは投入済み (スキップ)"
else
  SQL_GZ=""
  for candidate in \
    /usr/share/zabbix-sql-scripts/postgresql/server.sql.gz \
    /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz \
    /usr/share/doc/zabbix-sql-scripts/postgresql/server.sql.gz; do
    [[ -f "$candidate" ]] && { SQL_GZ="$candidate"; break; }
  done
  [[ -n "$SQL_GZ" ]] || SQL_GZ=$(find /usr/share -name 'server.sql.gz' -path '*postgresql*' -print -quit 2>/dev/null || true)
  [[ -n "$SQL_GZ" ]] || die "初期スキーマ (server.sql.gz) が見つかりません。zabbix-sql-scripts の導入を確認してください。"

  # --single-transaction が無いと、途中で失敗したときに users テーブルだけ
  # 残って「投入済み」と誤判定され、壊れたまま再実行が通ってしまう
  info "スキーマ投入中: ${SQL_GZ} (1〜2 分)"
  zcat "$SQL_GZ" | psql_zabbix --single-transaction >/dev/null
  ok "初期スキーマを投入"

  # 一括投入直後は統計情報が無く、プランナが極端に悪いプランを選ぶ。
  # 実機では設定キャッシュ再読み込みのトリガ取得に 12 秒かかり
  # zabbix_server.log に slow query が並んだ (ANALYZE 後は 13ms)。
  # autovacuum が拾うまで待たずにここで収集しておく。
  info "統計情報を収集中 (ANALYZE)"
  psql_zabbix -c 'ANALYZE' >/dev/null
  ok "統計情報を収集"
fi

# ---------------------------------------------------------------- 5. Zabbix Server 設定

step "Zabbix Server を設定"

SERVER_CONF=/etc/zabbix/zabbix_server.conf
[[ -f "$SERVER_CONF" ]] || die "${SERVER_CONF} がありません。"
[[ -f "${SERVER_CONF}.orig" ]] || cp -a "$SERVER_CONF" "${SERVER_CONF}.orig"

set_conf DBHost     "$ZBX_DB_HOST"     "$SERVER_CONF"
set_conf DBPort     "$ZBX_DB_PORT"     "$SERVER_CONF"
set_conf DBName     "$ZBX_DB_NAME"     "$SERVER_CONF"
set_conf DBUser     "$ZBX_DB_USER"     "$SERVER_CONF"
set_conf DBPassword "$ZBX_DB_PASSWORD" "$SERVER_CONF"

chown root:zabbix "$SERVER_CONF"
chmod 640 "$SERVER_CONF"
ok "${SERVER_CONF} を更新 (元ファイルは .orig に退避)"

# ---------------------------------------------------------------- 6. nginx / PHP-FPM

step "nginx と PHP-FPM を設定"

NGINX_CONF=/etc/zabbix/nginx.conf
[[ -f "$NGINX_CONF" ]] || die "${NGINX_CONF} がありません (zabbix-nginx-conf の導入を確認)。"
[[ -f "${NGINX_CONF}.orig" ]] || cp -a "$NGINX_CONF" "${NGINX_CONF}.orig"

set_nginx_directive listen      "$ZBX_WEB_PORT"    "$NGINX_CONF"
set_nginx_directive server_name "$ZBX_SERVER_NAME" "$NGINX_CONF"

# 実際に反映されたかを値まで含めて確認する
grep -qE "^[[:space:]]*listen[[:space:]]+${ZBX_WEB_PORT};" "$NGINX_CONF" ||
  die "nginx.conf の listen を ${ZBX_WEB_PORT} に設定できませんでした。"
grep -qE "^[[:space:]]*server_name[[:space:]]" "$NGINX_CONF" ||
  die "nginx.conf の server_name を設定できませんでした。"
ok "nginx: listen ${ZBX_WEB_PORT} / server_name ${ZBX_SERVER_NAME}"

# -e はシンボリックリンクを辿るので、リンク切れが残っていると条件が偽になり
# ln -s が "File exists" で落ちる。-sfn で無条件に張り直す。
ln -sfn "$NGINX_CONF" /etc/nginx/conf.d/zabbix.conf

# ポート 80 を使う場合、Ubuntu 既定サイトと衝突するので無効化。
# アンインストール時に「元々有効だったサイトを勝手に復活させない」ため、
# こちらで消したという印を残しておく。
if [[ "$ZBX_WEB_PORT" == "80" && -e /etc/nginx/sites-enabled/default ]]; then
  rm -f /etc/nginx/sites-enabled/default
  install -d -m 755 /var/lib/zabbix-quickstart
  : >/var/lib/zabbix-quickstart/nginx-default-site-disabled
  ok "nginx の既定サイト (sites-enabled/default) を無効化"
fi

PHP_FPM_CONF=/etc/zabbix/php-fpm.conf
if [[ -f "$PHP_FPM_CONF" ]]; then
  [[ -f "${PHP_FPM_CONF}.orig" ]] || cp -a "$PHP_FPM_CONF" "${PHP_FPM_CONF}.orig"
  if grep -qE '^[[:space:]]*;?[[:space:]]*php_value\[date.timezone\]' "$PHP_FPM_CONF"; then
    sed -i -E "s|^[[:space:]]*;?[[:space:]]*php_value\[date.timezone\].*|php_value[date.timezone] = ${ZBX_TIMEZONE}|" "$PHP_FPM_CONF"
  else
    printf 'php_value[date.timezone] = %s\n' "$ZBX_TIMEZONE" >>"$PHP_FPM_CONF"
  fi
  ok "PHP-FPM: date.timezone = ${ZBX_TIMEZONE}"
fi

# 通常は zabbix-nginx-conf の postinst が張ってくれる。
# どのバージョンにも張られていないときだけ、最新の PHP に対して補完する。
# (全バージョンに張ると同じ /var/run/php/zabbix.sock を複数の php-fpm が
#  取り合って後から起動した方が bind に失敗する)
if ! compgen -G '/etc/php/*/fpm/pool.d/zabbix-php-fpm.conf' >/dev/null; then
  newest_pool=$(printf '%s\n' /etc/php/*/fpm/pool.d | sort -V | tail -1)
  if [[ -d "$newest_pool" ]]; then
    ln -sfn "$PHP_FPM_CONF" "${newest_pool}/zabbix-php-fpm.conf"
    info "PHP-FPM プール設定を補完: ${newest_pool}/zabbix-php-fpm.conf"
  fi
fi

PHP_FPM_UNIT=$(php_fpm_service)
[[ -n "$PHP_FPM_UNIT" ]] || die "php-fpm の systemd ユニットが見つかりません。"
info "PHP-FPM ユニット: ${PHP_FPM_UNIT}"

# ---------------------------------------------------------------- 7. フロントエンド設定 (セットアップウィザード省略)

if [[ "$ZBX_SKIP_SETUP_WIZARD" == "1" ]]; then
  step "フロントエンド設定を生成 (セットアップウィザードを省略)"

  # ディレクトリは zabbix-frontend-php が www-data:root 755 で作るので所有者は触らない
  [[ -d /etc/zabbix/web ]] || install -d -m 755 -o www-data -g root /etc/zabbix/web
  WEB_CONF=/etc/zabbix/web/zabbix.conf.php

  # PHP のシングルクォート文字列に埋めるのでエスケープする
  P_HOST=$(php_quote "$ZBX_DB_HOST")
  P_NAME=$(php_quote "$ZBX_DB_NAME")
  P_USER=$(php_quote "$ZBX_DB_USER")
  P_PASS=$(php_quote "$ZBX_DB_PASSWORD")

  cat >"$WEB_CONF" <<PHPEOF
<?php
// Zabbix GUI configuration file.
// Generated by install-zabbix.sh -- 手で編集して構いません。

\$DB['TYPE']       = 'POSTGRESQL';
\$DB['SERVER']     = '${P_HOST}';
\$DB['PORT']       = '${ZBX_DB_PORT}';
\$DB['DATABASE']   = '${P_NAME}';
\$DB['USER']       = '${P_USER}';
\$DB['PASSWORD']   = '${P_PASS}';

// Schema name. Used for PostgreSQL.
\$DB['SCHEMA']     = '';

// Used for TLS connection.
\$DB['ENCRYPTION'] = false;
\$DB['KEY_FILE']   = '';
\$DB['CERT_FILE']  = '';
\$DB['CA_FILE']    = '';
\$DB['VERIFY_HOST'] = false;
\$DB['CIPHER_LIST'] = '';

// Vault configuration.
\$DB['VAULT']         = '';
\$DB['VAULT_URL']     = '';
\$DB['VAULT_DB_PATH'] = '';
\$DB['VAULT_TOKEN']   = '';
\$DB['VAULT_CERT_FILE'] = '';
\$DB['VAULT_KEY_FILE']  = '';

\$ZBX_SERVER      = '127.0.0.1';
\$ZBX_SERVER_PORT = '10051';
\$ZBX_SERVER_NAME = 'Zabbix';

\$IMAGE_FORMAT_DEFAULT = IMAGE_FORMAT_PNG;
PHPEOF

  chown root:www-data "$WEB_CONF"
  chmod 640 "$WEB_CONF"
  ok "${WEB_CONF} を生成"
fi

# ---------------------------------------------------------------- 8. ロケール生成

step "OS ロケールを生成"

# フロントエンドは表示言語ごとに setlocale() を呼ぶ。OS 側に生成されていないと
# 「Locale for language "en_US" is not found on the web server」が Web UI に出る。
apt-get install -y -qq locales

locale_added=0
for loc in $ZBX_LOCALES; do
  if locale -a 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -d '-' |
     grep -qx "$(printf '%s' "$loc" | tr '[:upper:]' '[:lower:]' | tr -d '-')"; then
    ok "${loc} は生成済み"
  else
    ensure_locale_entry "$loc"
    locale_added=1
    info "${loc} を /etc/locale.gen に追加"
  fi
done

if [[ "$locale_added" == "1" ]]; then
  info "locale-gen 実行中 (少し時間がかかります)"
  locale-gen >/dev/null
  ok "ロケールを生成: ${ZBX_LOCALES}"
fi

# ---------------------------------------------------------------- 9. サービス起動

step "サービスを起動"

systemctl restart "$PHP_FPM_UNIT"
systemctl restart nginx
systemctl restart zabbix-server
[[ "$ZBX_INSTALL_AGENT" == "1" ]] && systemctl restart zabbix-agent2

SERVICES=(zabbix-server nginx "$PHP_FPM_UNIT")
# 外部 DB 利用時は postgresql をこのホストに入れていないので対象外
[[ "$DB_IS_LOCAL" == "1" ]] && SERVICES+=(postgresql)
[[ "$ZBX_INSTALL_AGENT" == "1" ]] && SERVICES+=(zabbix-agent2)
systemctl enable "${SERVICES[@]}" >/dev/null 2>&1 || true

for svc in "${SERVICES[@]}"; do
  if systemctl is-active --quiet "$svc"; then
    ok "${svc}: active"
  else
    die "${svc} が起動していません。  journalctl -u ${svc} -n 50 --no-pager"
  fi
done

# ---------------------------------------------------------------- 10. ファイアウォール

if [[ "$ZBX_CONFIGURE_FIREWALL" == "1" ]] && have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
  step "ufw に許可ルールを追加"
  ufw allow "${ZBX_WEB_PORT}/tcp" >/dev/null && ok "${ZBX_WEB_PORT}/tcp (Web UI)"
  ufw allow 10051/tcp >/dev/null && ok "10051/tcp (Zabbix Server)"
  [[ "$ZBX_INSTALL_AGENT" == "1" ]] && ufw allow 10050/tcp >/dev/null && ok "10050/tcp (Zabbix Agent)"
fi

# ---------------------------------------------------------------- 11. 動作確認

step "動作確認"

# Zabbix Server が 10051 を listen するまで待つ
for _ in $(seq 1 60); do
  ss -ltnH 'sport = :10051' 2>/dev/null | grep -q . && break
  sleep 1
done
if ss -ltnH 'sport = :10051' 2>/dev/null | grep -q .; then
  ok "Zabbix Server が 10051/tcp を listen"
else
  warn "10051/tcp を listen していません。 tail -n 50 /var/log/zabbix/zabbix_server.log を確認してください。"
fi

BASE_URL="http://127.0.0.1:${ZBX_WEB_PORT}"

http_code=""
for _ in $(seq 1 30); do
  http_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${BASE_URL}/" || true)
  [[ "$http_code" == "200" || "$http_code" == "302" ]] && break
  sleep 2
done
[[ "$http_code" == "200" || "$http_code" == "302" ]] ||
  die "Web UI が応答しません (HTTP ${http_code:-none} @ ${BASE_URL}/)"
ok "Web UI が応答 (HTTP ${http_code})"

# API 疎通 = フロントエンド ⇔ DB の結線確認
api_response=$(curl -s --max-time 15 -H 'Content-Type: application/json-rpc' \
  -d '{"jsonrpc":"2.0","method":"apiinfo.version","params":{},"id":1}' \
  "${BASE_URL}/api_jsonrpc.php" || true)

# DB に繋がっていないフロントエンドも HTTP 200 で "Database error" を返すため、
# ここが通って初めて「フロントエンド → DB」まで結線できたと言える
if grep -q '"result"' <<<"$api_response"; then
  api_version=$(sed -E 's/.*"result":"([^"]+)".*/\1/' <<<"$api_response")
  ok "Zabbix API 応答: version ${api_version}"
else
  die "Zabbix API が正常に応答しません (フロントエンド ⇔ DB の接続に失敗している可能性があります)。
     応答: ${api_response:-（応答なし）}
     確認: /etc/zabbix/web/zabbix.conf.php と  sudo tail -50 /var/log/nginx/error.log"
fi

# 既定管理者でログインできるか (DB 読み書きまで通ることの確認)
login_response=$(curl -s --max-time 15 -H 'Content-Type: application/json-rpc' \
  -d '{"jsonrpc":"2.0","method":"user.login","params":{"username":"Admin","password":"zabbix"},"id":1}' \
  "${BASE_URL}/api_jsonrpc.php" || true)

if grep -q '"result"' <<<"$login_response"; then
  ok "既定管理者 Admin でのログインに成功"
  ADMIN_PASSWORD_STATE="zabbix (Zabbix 既定値 — 初回ログイン後に変更してください)"
else
  warn "Admin/zabbix でのログインに失敗しました。パスワードが変更済みなら正常です。"
  ADMIN_PASSWORD_STATE="（既定値から変更済みのようです）"
fi

# ---------------------------------------------------------------- 完了

# pipefail 下では `|| true` が無いと、既定ルートが無いホストで
# インストール成功後にここで落ちる
PRIMARY_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1 || true)
[[ -n "$PRIMARY_IP" ]] || PRIMARY_IP="<このホストの IP>"
[[ "$ZBX_WEB_PORT" == "80" ]] && URL_SUFFIX="" || URL_SUFFIX=":${ZBX_WEB_PORT}"

ZBX_INSTALLED_VERSION=$(zabbix_server --version 2>/dev/null | head -1 | awk '{print $3}' || true)

cat <<EOS

${C_GRN}========================================================${C_OFF}
${C_GRN} Zabbix のセットアップが完了しました${C_OFF}
${C_GRN}========================================================${C_OFF}

  Web UI      http://${PRIMARY_IP}${URL_SUFFIX}/
  ログイン    Admin / ${ADMIN_PASSWORD_STATE}

  ${C_DIM}--- 構成 ---${C_OFF}
  Zabbix      ${ZBX_INSTALLED_VERSION:-${ZBX_VERSION}}
  Database    PostgreSQL  db=${ZBX_DB_NAME} user=${ZBX_DB_USER} host=${ZBX_DB_HOST}:${ZBX_DB_PORT}
  Web         nginx :${ZBX_WEB_PORT}  (server_name ${ZBX_SERVER_NAME})
  Timezone    ${ZBX_TIMEZONE}
  Agent 2     $([[ "$ZBX_INSTALL_AGENT" == "1" ]] && echo "インストール済み (10050/tcp)" || echo "なし")

  ${C_DIM}--- 主な設定ファイル ---${C_OFF}
  /etc/zabbix/zabbix_server.conf     Zabbix Server
  /etc/zabbix/web/zabbix.conf.php    フロントエンド ⇔ DB
  /etc/zabbix/nginx.conf             nginx (ポート / server_name)
  /etc/zabbix/php-fpm.conf           PHP-FPM (タイムゾーン)
  /var/log/zabbix/zabbix_server.log  サーバログ

  ${C_YEL}--- 次にやること ---${C_OFF}
  1. Web UI にログインし Admin のパスワードを変更
     (Users → Users → Admin)
  2. DB パスワードを変更 (現在は既定値のまま)
     手順は README.md の「あとから変える」を参照
  3. 本番運用なら HTTPS 化 (certbot 等) を検討

EOS
