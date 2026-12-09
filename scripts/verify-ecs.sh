#!/usr/bin/env bash
#
# Step 10 の動作確認。ECS（Fargate）に配った API とフロントに、公開 URL（https://app.autokakeibo.com）から
# Step 10 の判定基準（3.1）の 3 種類の確認を curl で行う。提出物の「動作確認」に貼る出力はこのスクリプトで取る。
#
#   0. ECS のサービスとタスクの状態（タスクが 2 つの AZ に 2 つずつ動き、ALB のヘルスチェックに通っていること）
#   1. 疎通確認     GET /health（API-001）に API が応答し、RDS にも繋がっていること
#   2. 書き込み確認 POST /api/v1/transactions（API-011）で取引を登録する
#   3. 読み取り確認 GET /api/v1/transactions/{id}（API-012）で、書き込んだ値を読めること。
#                   4 回読み、API のログから、2 つのタスクが応答した（＝どのタスクも同じ RDS を読む）ことを確かめる
#   4. フロント     GET /login が ALB → フロントのタスクから 200 で返ること
#
# このアプリのユーザ登録は Google ログイン（ブラウザでの操作）で行うため、書き込みの確認には取引の登録を使う。
# RDS にはインターネットから届かない（届かないようにしている）ため、Step 9 のように psql では見ない。
# 代わりに、登録した取引を別のタスクからも読めることで、DB に書き込まれたことを確かめる。
#
# 使い方:
#   1. ブラウザで https://app.autokakeibo.com を開き、Google でログインする
#   2. 開発者ツールのコンソールで copy(sessionStorage.getItem("kakeibo.access_token")) を実行し、
#      ターミナルで pbpaste > .token
#   3. ./scripts/verify-ecs.sh 2>&1 | tee docs/step10-verify-output.txt
#
# 登録した取引は最後に削除する（API-014。論理削除）。トークンとユーザの情報は出力しない。
set -uo pipefail

cd "$(dirname "$0")/.."

# shellcheck source=./lib.sh
source ./scripts/lib.sh
# shellcheck source=./aws-lib.sh
source ./scripts/aws-lib.sh

BASE_URL="$APP_URL"

step() {
    echo
    echo "####################################################################"
    echo "# $1"
    echo "####################################################################"
}

token_help() {
    cat >&2 <<EOF

$1

1. ブラウザで ${APP_URL} を開き、Google でログインする
2. 開発者ツールのコンソールで copy(sessionStorage.getItem("kakeibo.access_token")) を実行する
3. ターミナルで pbpaste > .token

トークンの有効期限は 24 時間。ローカル（make run・Docker Compose）でログインしたトークンは、署名の鍵が違うため使えない。
EOF
    exit 1
}

require_aws

[ -s "$TOKEN_FILE" ] || token_help ".token がありません。"
TOKEN=$(tr -d '[:space:]' <"$TOKEN_FILE")
if ! LC_ALL=C grep -Eq '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' <<<"$TOKEN"; then
    token_help ".token の中身がトークンの形になっていません。"
fi
status=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/v1/auth/me")
[ "$status" = "200" ] || token_help "トークンが使えません（GET /api/v1/auth/me が ${status}）。"

banner "Step 10 動作確認（ECS on Fargate）"
echo "公開 URL: ${APP_URL}"

# ==============================================================================================
step "0. ECS のサービスとタスクの状態"
# ==============================================================================================
show_services
echo
echo "# API のタスク（2 つの AZ に 1 つずつ。health はコンテナのヘルスチェック）"
show_tasks "$API_SERVICE"
echo "# フロントのタスク"
show_tasks "$WEB_SERVICE"
echo "# ALB のターゲットグループ（ターゲットはタスクの IP。state は ALB のヘルスチェック）"
show_targets "$API_TARGET_GROUP"
show_targets "$WEB_TARGET_GROUP"

# ==============================================================================================
step "1. 疎通確認：GET /health（API-001）"
# ==============================================================================================
check_noauth "API-001 ヘルスチェック（インターネット → ALB → API のタスク → RDS）" 200 /health
expect "data.status"   ok "$(json_value status <<<"$LAST_PAYLOAD")"
expect "data.database" ok "$(json_value database <<<"$LAST_PAYLOAD")"
echo "   （version は ECR のイメージのタグ = git のコミット）"

echo
echo "# HTTP は HTTPS へリダイレクトされる（ALB の 80 番のリスナー）"
echo "\$ curl -sI ${APP_URL/https:/http:}/health"
curl -sI "${APP_URL/https:/http:}/health" | grep -iE '^(HTTP|location)'

# ==============================================================================================
step "2. 書き込み確認：POST /api/v1/transactions（API-011）"
# ==============================================================================================
START_MS=$(($(date +%s) * 1000))
OCCURRED_AT=$(TZ=Asia/Tokyo date '+%Y-%m-%dT%H:%M:%S+09:00')
NOTE="Step 10 ECS の書き込み確認"
check "API-011 取引を登録する" 201 POST /api/v1/transactions \
    "{\"occurred_at\":\"${OCCURRED_AT}\",\"amount_minor\":1280,\"note\":\"${NOTE}\"}"
TXN_ID=$(json_value id <<<"$LAST_PAYLOAD")
if [ -z "$TXN_ID" ]; then
    echo "登録した取引の ID を取得できませんでした" >&2
    summary
    exit 1
fi
echo
echo "登録した取引の ID: ${TXN_ID}"

# ==============================================================================================
step "3. 読み取り確認：GET /api/v1/transactions/{id}（API-012）"
# ==============================================================================================
for i in 1 2 3 4; do
    check "API-012 登録した取引を取得する（${i} 回目）" 200 GET "/api/v1/transactions/${TXN_ID}"
    expect "amount_minor" 1280 "$(json_value amount_minor <<<"$LAST_PAYLOAD")"
    expect "note"         "$NOTE" "$(json_value note <<<"$LAST_PAYLOAD")"
done

echo
echo "# どのタスクが応答したか（CloudWatch Logs の /kakeibo/api。ログのストリーム = タスク）"
echo "# ALB が 2 つのタスクに振り分け、どちらのタスクも同じ RDS から同じ取引を読めている"
sleep 15 # ログが CloudWatch Logs に届くまで待つ
aws logs filter-log-events --log-group-name /kakeibo/api --log-stream-name-prefix ecs/api/ \
    --start-time "$START_MS" \
    --filter-pattern "{ \$.msg = \"request\" && \$.path = \"/api/v1/transactions*\" }" \
    --query 'events[].logStreamName' --output text | tr '\t' '\n' | sort | uniq -c |
    sed 's/^/   /'

# ==============================================================================================
step "4. フロント：GET /login（ALB → フロントのタスク）"
# ==============================================================================================
echo "\$ curl -sI ${APP_URL}/login"
login_status=$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}/login")
curl -sI "${APP_URL}/login" | grep -iE '^(HTTP|content-type|x-powered-by)'
expect "GET /login の HTTP ステータス" 200 "$login_status"

# ==============================================================================================
step "5. 後始末：登録した取引を削除する（API-014）"
# ==============================================================================================
check "API-014 取引を削除する（論理削除）" 204 DELETE "/api/v1/transactions/${TXN_ID}"
check "削除したあとは 404" 404 GET "/api/v1/transactions/${TXN_ID}"

echo
summary
