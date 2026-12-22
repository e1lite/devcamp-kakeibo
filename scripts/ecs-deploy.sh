#!/usr/bin/env bash
#
# ECR のイメージを ECS（Fargate）に配る（Step 10）。初回はサービスを作り、2 回目以降は入れ替える。
#
#   ./scripts/ecs-deploy.sh [タグ]      タグを省くと、今のコミットのタグ（ecr-push.sh と同じ）
#   ./scripts/ecs-deploy.sh --skip-migration <前のタグ>    前の版に切り戻す（マイグレーションを流さない）
#
# 切り戻しでマイグレーションを流さないのは、前の版のイメージには新しいマイグレーションのファイルが無く、
# DB の版を見つけられずに失敗するため。DB は新しい版のまま、アプリだけを戻す。
# そのため、マイグレーションは 1 つ前の版のアプリでも動く形で書く（列を足すのが先、消すのは次の版）。
#
# GitHub Actions（.github/workflows/ci-cd.yml）からも、このスクリプトをそのまま呼ぶ（Step 11）。
#
# 順番:
#   1. タスク定義を 3 つ登録する（deploy/ecs/taskdef-{api,web,migrate}.json。アカウント ID とタグを埋める）
#   2. マイグレーションのタスクを 1 回だけ動かし、終了コード 0 を確かめる（失敗したらここで止まり、サービスは変えない）
#   3. サービス kakeibo-api → kakeibo-web を、新しいタスク定義に入れ替える
#      （新しいタスクが ALB のヘルスチェックに通ってから古いタスクを止める。通らなければ前の版に戻る）
#   4. 入れ替えが終わる（サービスが安定する）まで待ち、タスクと ALB のターゲットの状態を表示する
#
# 前提: ./scripts/ecr-push.sh でイメージを push 済みであること。ECS のクラスター、ターゲットグループ（IP）、
# タスク実行ロールは、docs/zh/step10-guide.md の手順で作っておく。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

SKIP_MIGRATION=false
if [ "${1:-}" = "--skip-migration" ]; then
    SKIP_MIGRATION=true
    shift
    [ -n "${1:-}" ] || die "切り戻す版のタグを指定してください: $0 --skip-migration <タグ>"
fi

require_aws
TAG="${1:-$(image_tag)}"

for repo in "$API_REPO" "$WEB_REPO"; do
    image_exists "$repo" "$TAG" || die "ECR に ${repo}:${TAG} がありません。先に ./scripts/ecr-push.sh を実行してください"
done

SUBNETS=$(app_subnet_ids)
API_SG=$(security_group_id "$API_SECURITY_GROUP")
WEB_SG=$(security_group_id "$WEB_SECURITY_GROUP")

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kakeibo-deploy.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# register NAME — deploy/ecs/taskdef-NAME.json を登録し、タスク定義の ARN（リビジョン付き）を出力する
register() {
    local file="${WORK}/taskdef-$1.json"
    render_taskdef "${TASKDEF_DIR}/taskdef-$1.json" "$TAG" >"$file"
    aws ecs register-task-definition --cli-input-json "file://${file}" \
        --query 'taskDefinition.taskDefinitionArn' --output text
}

log "アカウント: ************ / クラスター: ${CLUSTER} / タグ: ${TAG}"

# --- 1. タスク定義 -------------------------------------------------------------------------
log "タスク定義を登録します"
API_TD=$(register api)
WEB_TD=$(register web)
printf '  %s\n' "$API_TD" "$WEB_TD" | mask_account

# --- 2. マイグレーション ---------------------------------------------------------------------
# API と同じサブネット・セキュリティグループで動かす（RDS の kakeibo-sg-db は kakeibo-sg-api からだけ受け付ける）
run_migration() {
    log "マイグレーションのタスクを動かします"
    local MIGRATE_TD TASK_ARN TASK_ID EXIT_CODE STOPPED_REASON
    MIGRATE_TD=$(register migrate)
    printf '  %s\n' "$MIGRATE_TD" | mask_account
    TASK_ARN=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$MIGRATE_TD" \
        --launch-type FARGATE \
        --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[${API_SG}],assignPublicIp=DISABLED}" \
        --started-by "ecs-deploy-${TAG}" \
        --query 'tasks[0].taskArn' --output text)
    [ -n "$TASK_ARN" ] && [ "$TASK_ARN" != "None" ] || die "マイグレーションのタスクを起動できませんでした"
    TASK_ID="${TASK_ARN##*/}"
    echo "  タスク: ${TASK_ID}"

    log "終わるのを待ちます（イメージの取得を含めて 1〜2 分）"
    aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"

    EXIT_CODE=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
        --query 'tasks[0].containers[0].exitCode' --output text)
    STOPPED_REASON=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
        --query 'tasks[0].stoppedReason' --output text)

    echo "  ログ（/kakeibo/api の migrate/migrate/${TASK_ID}）:"
    aws logs tail /kakeibo/api --log-stream-names "migrate/migrate/${TASK_ID}" --since 1h --format short |
        sed 's/^/    /' || echo "    （ログを取得できませんでした）"

    if [ "$EXIT_CODE" != "0" ]; then
        die "マイグレーションが失敗しました（終了コード: ${EXIT_CODE} / 理由: ${STOPPED_REASON}）。サービスは入れ替えていません"
    fi
    log "マイグレーションが成功しました"
}

if [ "$SKIP_MIGRATION" = "true" ]; then
    log "切り戻しのため、マイグレーションは流しません"
else
    run_migration
fi

# --- 3. サービス ---------------------------------------------------------------------------
# deploy_service SERVICE TASKDEF TARGET_GROUP CONTAINER PORT SECURITY_GROUP
deploy_service() {
    local service=$1 taskdef=$2 tg=$3 container=$4 port=$5 sg=$6

    if service_exists "$service"; then
        log "${service} を入れ替えます"
        # タスクの数は変えない（自動スケーリングが決める）
        aws ecs update-service --cluster "$CLUSTER" --service "$service" \
            --task-definition "$taskdef" --query 'service.serviceName' --output text >/dev/null
        return 0
    fi

    log "${service} を作ります（タスク 2 つ）"
    local tg_arn subnets_json
    tg_arn=$(target_group_arn "$tg")
    subnets_json="\"${SUBNETS//,/\",\"}\""
    cat >"${WORK}/service-${service}.json" <<EOF
{
  "cluster": "${CLUSTER}",
  "serviceName": "${service}",
  "taskDefinition": "${taskdef}",
  "desiredCount": 2,
  "launchType": "FARGATE",
  "platformVersion": "LATEST",
  "networkConfiguration": {
    "awsvpcConfiguration": {
      "subnets": [${subnets_json}],
      "securityGroups": ["${sg}"],
      "assignPublicIp": "DISABLED"
    }
  },
  "loadBalancers": [
    { "targetGroupArn": "${tg_arn}", "containerName": "${container}", "containerPort": ${port} }
  ],
  "healthCheckGracePeriodSeconds": 60,
  "deploymentConfiguration": {
    "deploymentCircuitBreaker": { "enable": true, "rollback": true },
    "maximumPercent": 200,
    "minimumHealthyPercent": 100
  },
  "enableECSManagedTags": true,
  "propagateTags": "SERVICE",
  "tags": [{ "key": "Project", "value": "kakeibo" }]
}
EOF
    aws ecs create-service --cli-input-json "file://${WORK}/service-${service}.json" \
        --query 'service.serviceName' --output text >/dev/null
}

deploy_service "$API_SERVICE" "$API_TD" "$API_TARGET_GROUP" api 8080 "$API_SG"
deploy_service "$WEB_SERVICE" "$WEB_TD" "$WEB_TARGET_GROUP" web 5173 "$WEB_SG"

# --- 4. 安定するまで待つ ---------------------------------------------------------------------
log "入れ替えが終わるのを待ちます（新しいタスクが ALB のヘルスチェックに 2 回通るまで。数分〜10 分）"
if ! aws ecs wait services-stable --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE"; then
    echo
    show_services
    die "10 分たっても安定しませんでした。ECS のコンソールでサービスの「デプロイ」と「イベント」を確認してください"
fi

# 新しいタスクが起動に失敗し続けると、ECS が前の版に自動で戻し、サービスは「安定」する。
# 成功と取り違えないよう、今のサービスが、登録したタスク定義で動いていることを確かめる
assert_deployed() {
    local service=$1 expected=$2 actual
    actual=$(aws ecs describe-services --cluster "$CLUSTER" --services "$service" \
        --query "services[0].deployments[?status=='PRIMARY'].taskDefinition | [0]" --output text)
    [ "$actual" = "$expected" ] ||
        die "${service} は新しい版になっていません（ECS が ${actual##*/} に戻しました。配ろうとした版: ${expected##*/}）"
}
assert_deployed "$API_SERVICE" "$API_TD"
assert_deployed "$WEB_SERVICE" "$WEB_TD"

echo
show_services
echo
log "API のタスク"
show_tasks "$API_SERVICE"
log "フロントのタスク"
show_tasks "$WEB_SERVICE"
log "ALB のターゲット（API）"
show_targets "$API_TARGET_GROUP"
log "ALB のターゲット（フロント）"
show_targets "$WEB_TARGET_GROUP"

echo
log "完了。確認: ./scripts/smoke-test.sh ${TAG}  （公開 URL の疎通と、version が ${TAG} になっていること）"
