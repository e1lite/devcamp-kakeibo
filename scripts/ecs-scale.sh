#!/usr/bin/env bash
#
# 使わない間、ECS のタスクを 0 にして費用を止める／元に戻す（Step 10）。
#
#   ./scripts/ecs-scale.sh down    タスクを 0 にする（自動スケーリングの最小も 0 にする）
#   ./scripts/ecs-scale.sh up      タスクを 2 に戻す（自動スケーリングの最小も 2 に戻す）
#   ./scripts/ecs-scale.sh status  今の状態を表示する
#
# 自動スケーリングの最小が 2 のままタスクを 0 にすると、自動スケーリングが 2 に戻してしまうため、最小も一緒に変える。
# RDS・NAT Gateway まで止めるときは ./scripts/aws-pause.sh（中でこのスクリプトの down を呼ぶ）。起動は ./scripts/aws-setup.sh。
# up の前に RDS が「利用可能」、NAT Gateway がある状態にしておく（無いと、タスクが DB と ECR に届かず起動に失敗し続ける）。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

MAX_TASKS=6

require_aws

# scale SERVICE COUNT — 自動スケーリングの最小と、サービスのタスク数を COUNT にする
scale() {
    local service=$1 count=$2
    service_exists "$service" || die "サービス ${service} がありません"
    if aws application-autoscaling describe-scalable-targets --service-namespace ecs \
        --resource-ids "service/${CLUSTER}/${service}" \
        --query 'length(ScalableTargets)' --output text | grep -q '^1$'; then
        aws application-autoscaling register-scalable-target \
            --service-namespace ecs --scalable-dimension ecs:service:DesiredCount \
            --resource-id "service/${CLUSTER}/${service}" \
            --min-capacity "$count" --max-capacity "$MAX_TASKS" >/dev/null
    fi
    aws ecs update-service --cluster "$CLUSTER" --service "$service" --desired-count "$count" \
        --query 'service.serviceName' --output text >/dev/null
    log "${service}: タスクを ${count} にしました"
}

case "${1:-}" in
down)
    scale "$WEB_SERVICE" 0
    scale "$API_SERVICE" 0
    log "タスクが止まるのを待ちます"
    aws ecs wait services-stable --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE"
    show_services
    ;;
up)
    scale "$API_SERVICE" 2
    scale "$WEB_SERVICE" 2
    log "タスクが起動して ALB のヘルスチェックに通るのを待ちます（数分）"
    aws ecs wait services-stable --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE"
    show_services
    echo
    show_targets "$API_TARGET_GROUP"
    show_targets "$WEB_TARGET_GROUP"
    ;;
status)
    show_services
    echo
    log "API のタスク"
    show_tasks "$API_SERVICE"
    log "フロントのタスク"
    show_tasks "$WEB_SERVICE"
    ;;
*)
    echo "使い方: $0 down | up | status" >&2
    exit 2
    ;;
esac
