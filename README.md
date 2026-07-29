# zabbix-quickstart

Ubuntu 上に **Zabbix をワンコマンドで動く状態まで** 持っていくスクリプトです。

セットアップウィザードも飛ばすので、実行が終わったらブラウザで開いて `Admin` / `zabbix` でそのままログインできます。

| | |
|---|---|
| Zabbix | 7.0 LTS |
| データベース | PostgreSQL |
| Web | nginx + PHP-FPM |
| エージェント | Zabbix Agent 2 (同一ホスト) |
| 対象 OS | Ubuntu 20.04 / 22.04 / 24.04 (amd64) ※ |

※ 実行時に Zabbix 公式リポジトリへ問い合わせて、そのバージョンの Ubuntu 向けパッケージが存在するか確認します。将来の Ubuntu でも公式が対応していればそのまま通ります。

ユーザ名・DB 名・パスワードはすべて `zabbix` を既定値にしてあります。あとから変える前提の設定なので、環境変数で上書きするか、生成された設定ファイルを直接編集してください。

---

## 使い方

```bash
git clone https://github.com/nnnnnnnnnke/zabbix-quickstart.git
cd zabbix-quickstart
sudo ./install-zabbix.sh
```

10 分ほどで終わります。最後に URL とログイン情報が表示されます。

```
  Web UI      http://192.0.2.10/
  ログイン    Admin / zabbix
```

> **初回ログイン後に `Admin` のパスワードを必ず変更してください。**

### 途中で失敗しても大丈夫

このスクリプトは冪等です。原因を直してそのまま再実行できます。既に作成済みの DB やスキーマはスキップされます。

---

## 設定を変える

環境変数で上書きします。

```bash
sudo ZBX_WEB_PORT=8080 \
     ZBX_DB_PASSWORD="$(openssl rand -base64 24)" \
     ZBX_TIMEZONE=Asia/Tokyo \
     ./install-zabbix.sh
```

| 変数 | 既定値 | 説明 |
|---|---|---|
| `ZBX_VERSION` | `7.0` | Zabbix のメジャーバージョン |
| `ZBX_DB_NAME` | `zabbix` | データベース名 |
| `ZBX_DB_USER` | `zabbix` | DB ユーザ名 |
| `ZBX_DB_PASSWORD` | `zabbix` | DB パスワード |
| `ZBX_DB_HOST` | `127.0.0.1` | DB ホスト。`127.0.0.1`/`localhost` 以外を指定すると PostgreSQL 本体は入れず、DB とロールが作成済みである前提で動きます |
| `ZBX_DB_PORT` | `5432` | DB ポート |
| `ZBX_WEB_PORT` | `80` | Web UI のポート。`80` の場合 nginx の既定サイトを無効化します |
| `ZBX_SERVER_NAME` | `_` | nginx の `server_name` |
| `ZBX_TIMEZONE` | ホストの設定 | PHP のタイムゾーン。取得できなければ `Asia/Tokyo` |
| `ZBX_LOCALES` | `en_US.UTF-8 ja_JP.UTF-8` | 生成する OS ロケール（スペース区切り）。フロントエンドの表示言語に対応するものが必要 |
| `ZBX_INSTALL_AGENT` | `1` | `0` にすると Agent 2 を入れない |
| `ZBX_SKIP_SETUP_WIZARD` | `1` | `0` にするとブラウザ上のセットアップウィザードを使う |
| `ZBX_CONFIGURE_FIREWALL` | `1` | ufw が有効なら必要ポートを開放 |

---

## 生成されるもの

| パス | 内容 |
|---|---|
| `/etc/zabbix/zabbix_server.conf` | Zabbix Server 本体 (DB 接続情報) |
| `/etc/zabbix/web/zabbix.conf.php` | フロントエンド → DB 接続情報 |
| `/etc/zabbix/nginx.conf` | nginx のポート / `server_name` |
| `/etc/zabbix/php-fpm.conf` | PHP-FPM のタイムゾーン |
| `/var/log/zabbix/zabbix_server.log` | サーバログ |

上書きした設定ファイルは同じ場所に `.orig` として退避しています。

開くポート:

| ポート | 用途 |
|---|---|
| `ZBX_WEB_PORT` (既定 80) | Web UI |
| 10051 | Zabbix Server (エージェントからの接続) |
| 10050 | Zabbix Agent 2 |

---

## あとから変える

### Admin のパスワード

Web UI → **Users → Users → Admin** から変更。

### DB のパスワード

```bash
NEW='新しいパスワード'
sudo -u postgres psql -c "ALTER ROLE zabbix WITH PASSWORD '${NEW}';"
sudo sed -i "s/^DBPassword=.*/DBPassword=${NEW}/" /etc/zabbix/zabbix_server.conf
sudo sed -i "s/\$DB\['PASSWORD'\].*/\$DB['PASSWORD']   = '${NEW}';/" /etc/zabbix/web/zabbix.conf.php
sudo systemctl restart zabbix-server 'php*-fpm.service'
```

### Web UI のポート

```bash
sudo sed -i 's/listen .*/listen 8080;/' /etc/zabbix/nginx.conf
sudo systemctl restart nginx
```

---

## Docker で試す

Ubuntu 以外や arm64 の環境、あるいはホストを汚したくない場合はこちら。

```bash
cd docker
cp .env.example .env
docker compose up -d
```

→ <http://localhost:8080/> に `Admin` / `zabbix` でログイン。

```bash
docker compose down      # 停止
docker compose down -v   # データごと削除
```

---

## アンインストール

```bash
sudo ./uninstall-zabbix.sh            # 確認プロンプトあり
sudo ./uninstall-zabbix.sh --keep-db  # DB は残す
sudo ./uninstall-zabbix.sh --yes      # 無確認
```

Zabbix のパッケージ・設定・(既定では) データベースを削除します。PostgreSQL と nginx 本体は残します。

---

## トラブルシューティング

```bash
# サービスの状態
systemctl status zabbix-server nginx postgresql

# サーバログ
sudo tail -f /var/log/zabbix/zabbix_server.log

# フロントエンドが 502 を返す
systemctl status 'php*-fpm.service'
sudo tail -f /var/log/nginx/error.log

# DB に繋がるか
PGPASSWORD=zabbix psql -h 127.0.0.1 -U zabbix -d zabbix -c 'SELECT count(*) FROM users;'
```

**「Zabbix server is not running」と Web UI に出る**
`/etc/zabbix/web/zabbix.conf.php` の `$ZBX_SERVER` / `$ZBX_SERVER_PORT` と、`zabbix-server` が 10051 を listen しているかを確認してください。

**Web UI に「Locale for language "en_US" is not found on the web server」が出る**

OS 側にロケールが生成されていません（最小構成の Ubuntu には `C.UTF-8` しか無いことがあります）。インストーラは自動で生成しますが、古いバージョンで入れた場合は手動で:

```bash
sudo apt-get install -y locales
sudo sed -i 's/^# *\(en_US\.UTF-8 UTF-8\)/\1/; s/^# *\(ja_JP\.UTF-8 UTF-8\)/\1/' /etc/locale.gen
sudo locale-gen
sudo systemctl restart 'php*-fpm.service'
```

> `.service` を省いた `systemctl restart 'php*-fpm'` は **何も再起動せずに終了コード 0 を返します**（systemd のグロブは `.service` 付きのユニット名と照合するため）。ロケールを生成しても php-fpm を再起動しないとエラーは消えません。

生成済みかどうかは `locale -a | grep -Ei 'en_us|ja_jp'` で確認できます。

**ポート 80 が使えない**
Apache などが先に掴んでいます。`sudo ZBX_WEB_PORT=8080 ./install-zabbix.sh` で別ポートに。

**amd64 以外で動かしたい**
Zabbix 公式の Ubuntu リポジトリは amd64 のみの配布です。`docker/` のコンテナ版を使ってください。

---

## 動作確認について

パッケージの中身 (`zabbix-nginx-conf` / `zabbix-frontend-php` / `zabbix-sql-scripts` の実ファイルと postinst) と公式リポジトリのパス構成を実際に取得して確認したうえで書いています。CI では shellcheck と `docker compose config` を回しています。

ただし **クリーンな Ubuntu 実機での通し実行はまだ行っていません。** 動かない箇所があれば Issue でお知らせください。

---

## ライセンス

MIT
