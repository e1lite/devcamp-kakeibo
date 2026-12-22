#!/usr/bin/env bash
#
# デプロイのあと、公開 URL（https://app.autokakeibo.com）の疎通を確かめる（Step 11）。
# ログインが要らない範囲だけを見るため、GitHub Actions からそのまま実行できる。データは書き込まない。
# ログインが要る API の書き込み・読み取りは ./scripts/verify-ecs.sh（ブラウザで取ったトークンが要る）で確かめる。
#
#   ./scripts/smoke-test.sh [タグ]    タグを付けると、API（/health の version）とフロント（ログイン画面のバージョン）が
#                                 そのタグであることも確かめる
#
# 確認すること:
#   1. GET /health            API が動き、DB に繋がっている。配った版が動いている（4 回。どのタスクに当たっても同じ）
#   2. GET /api/v1/...        主要な API が、トークンなしの呼び出しを 401 で断る（ルーティングと認証が働いている）
#   3. GET /login             フロントがログイン画面の HTML を返す。配った版が動いている。HTTP は HTTPS へリダイレクトされる
set -uo pipefail

# shellcheck source=./lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

BASE_URL="$APP_URL"
EXPECTED_VERSION="${1:-}"

banner "公開 URL の疎通確認"
echo "URL: ${BASE_URL}${EXPECTED_VERSION:+ / 配った版: ${EXPECTED_VERSION}}"

for i in 1 2 3 4; do
    check_noauth "API-001 ヘルスチェック（${i} 回目）" 200 /health
    expect "data.status" ok "$(json_value status <<<"$LAST_PAYLOAD")"
    expect "data.database" ok "$(json_value database <<<"$LAST_PAYLOAD")"
    if [ -n "$EXPECTED_VERSION" ]; then
        expect "data.version" "$EXPECTED_VERSION" "$(json_value version <<<"$LAST_PAYLOAD")"
    fi
done

for path in /api/v1/auth/me /api/v1/transactions /api/v1/categories; do
    check_noauth "トークンなしでは断られる" 401 "$path"
done

echo "--------------------------------------------------------------------"
echo "# フロント：ログイン画面"
echo "\$ curl ${BASE_URL}/login"
html=$(curl -sS -w '\n%{http_code}' "${BASE_URL}/login")
expect "HTTP ステータス" 200 "$(tail -n1 <<<"$html")"
expect "画面のタイトル" ログイン "$(grep -o '<title>[^<]*</title>' <<<"$html" | head -n1 | grep -o 'ログイン' | head -n1)"
if [ -n "$EXPECTED_VERSION" ]; then
    web_version=$(grep -o 'バージョン: [0-9A-Za-z-]*' <<<"$html" | head -n1 | sed 's/^バージョン: //')
    if [ -n "$web_version" ]; then
        expect "画面のバージョン" "$EXPECTED_VERSION" "$web_version"
    else
        # 81fb7eee71eb までのイメージは、画面に版を出さない。そこへ切り戻したときに失敗にしないよう、知らせるだけにする。
        # ECS が配った版を動かしていることは、この前に ecs-deploy.sh が確かめている
        echo "  -- 画面にバージョンがありません（版を出す前のイメージ）。フロントの版の確認を省きます"
    fi
fi

http_url="${BASE_URL/https:/http:}/login"
echo "\$ curl -I ${http_url}"
expect "HTTP から HTTPS へのリダイレクト" 301 "$(curl -sS -o /dev/null -w '%{http_code}' "$http_url")"

summary
