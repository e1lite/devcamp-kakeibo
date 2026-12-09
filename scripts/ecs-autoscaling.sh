#!/usr/bin/env bash
#
# ECS のサービス（kakeibo-api・kakeibo-web）に、CPU 使用率でタスクの数を増減する設定を入れる（Step 10）。
# 何度実行しても同じ状態になる（あれば上書きする）。
#
#   ./scripts/ecs-autoscaling.sh
#
# Step 10 の数値要件（課題 2.7）に合わせる:
#   タスクの数        最小 2 / 最大 6
#   スケールアウト    サービスの平均 CPU 使用率が 70% を超えた状態が 3 分続いたら、タスクを増やす
#                     （70〜85% なら +1、85% 以上なら +2。増やしたあと 60 秒は次の追加をしない）
#   スケールイン      30% を下回った状態が 15 分続いたら、タスクを 1 つ減らす（減らしたあと 300 秒は次の削減をしない）
#
# 「ターゲット追跡」ではなく「ステップスケーリング」にしているのは、増やす閾値（70%）と減らす閾値（30%）を
# 別々に決めるため。ターゲット追跡は目標値を 1 つ決め、減らすタイミングは AWS が決める（docs/step10-container.md の 5 章）。
#
# 作るもの（サービスごと。<svc> は api か web）:
#   スケーリングの対象      service/kakeibo-cluster/kakeibo-<svc>（ECS のサービスのタスク数）
#   ポリシー                kakeibo-<svc>-cpu-out・kakeibo-<svc>-cpu-in（ステップスケーリング）
#   CloudWatch のアラーム   kakeibo-<svc>-cpu-high（> 70%）・kakeibo-<svc>-cpu-low（< 30%）
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

MIN_TASKS=2
MAX_TASKS=6
HIGH_THRESHOLD=70
LOW_THRESHOLD=30

require_aws

# setup SERVICE — 1 つのサービスに設定を入れる
setup() {
    local service=$1
    local resource="service/${CLUSTER}/${service}"
    local dims="Name=ClusterName,Value=${CLUSTER} Name=ServiceName,Value=${service}"
    local out_arn in_arn

    service_exists "$service" || die "サービス ${service} がありません。先に ./scripts/ecs-deploy.sh を実行してください"

    log "${service}: タスク数の範囲を ${MIN_TASKS}〜${MAX_TASKS} にします"
    aws application-autoscaling register-scalable-target \
        --service-namespace ecs --scalable-dimension ecs:service:DesiredCount \
        --resource-id "$resource" --min-capacity "$MIN_TASKS" --max-capacity "$MAX_TASKS" >/dev/null

    # ステップの範囲は、アラームの閾値（70%）からの差。0〜15 → 70〜85%、15〜 → 85% 以上
    log "${service}: スケールアウトのポリシー（> ${HIGH_THRESHOLD}%）"
    out_arn=$(aws application-autoscaling put-scaling-policy \
        --service-namespace ecs --scalable-dimension ecs:service:DesiredCount --resource-id "$resource" \
        --policy-name "${service}-cpu-out" --policy-type StepScaling \
        --step-scaling-policy-configuration '{
            "AdjustmentType": "ChangeInCapacity",
            "MetricAggregationType": "Average",
            "Cooldown": 60,
            "StepAdjustments": [
                { "MetricIntervalLowerBound": 0, "MetricIntervalUpperBound": 15, "ScalingAdjustment": 1 },
                { "MetricIntervalLowerBound": 15, "ScalingAdjustment": 2 }
            ]
        }' \
        --query 'PolicyARN' --output text)

    log "${service}: スケールインのポリシー（< ${LOW_THRESHOLD}%）"
    in_arn=$(aws application-autoscaling put-scaling-policy \
        --service-namespace ecs --scalable-dimension ecs:service:DesiredCount --resource-id "$resource" \
        --policy-name "${service}-cpu-in" --policy-type StepScaling \
        --step-scaling-policy-configuration '{
            "AdjustmentType": "ChangeInCapacity",
            "MetricAggregationType": "Average",
            "Cooldown": 300,
            "StepAdjustments": [
                { "MetricIntervalUpperBound": 0, "ScalingAdjustment": -1 }
            ]
        }' \
        --query 'PolicyARN' --output text)

    # ECS の CPUUtilization は 1 分ごと。サービスの全タスクの平均
    log "${service}: アラーム ${service}-cpu-high（1 分ごと、3 回続けて > ${HIGH_THRESHOLD}%）"
    # shellcheck disable=SC2086  # dims は 2 つの引数として渡す
    aws cloudwatch put-metric-alarm --alarm-name "${service}-cpu-high" \
        --alarm-description "Scale out ${service} when average CPU > ${HIGH_THRESHOLD}% for 3 minutes" \
        --namespace AWS/ECS --metric-name CPUUtilization --dimensions $dims \
        --statistic Average --period 60 --evaluation-periods 3 --datapoints-to-alarm 3 \
        --threshold "$HIGH_THRESHOLD" --comparison-operator GreaterThanThreshold \
        --treat-missing-data notBreaching \
        --alarm-actions "$out_arn" \
        --tags Key=Project,Value=kakeibo

    log "${service}: アラーム ${service}-cpu-low（1 分ごと、15 回続けて < ${LOW_THRESHOLD}%）"
    # shellcheck disable=SC2086
    aws cloudwatch put-metric-alarm --alarm-name "${service}-cpu-low" \
        --alarm-description "Scale in ${service} when average CPU < ${LOW_THRESHOLD}% for 15 minutes" \
        --namespace AWS/ECS --metric-name CPUUtilization --dimensions $dims \
        --statistic Average --period 60 --evaluation-periods 15 --datapoints-to-alarm 15 \
        --threshold "$LOW_THRESHOLD" --comparison-operator LessThanThreshold \
        --treat-missing-data notBreaching \
        --alarm-actions "$in_arn" \
        --tags Key=Project,Value=kakeibo
}

setup "$API_SERVICE"
setup "$WEB_SERVICE"

echo
log "スケーリングの対象（最小・最大）"
aws application-autoscaling describe-scalable-targets --service-namespace ecs \
    --resource-ids "service/${CLUSTER}/${API_SERVICE}" "service/${CLUSTER}/${WEB_SERVICE}" \
    --query 'ScalableTargets[].{resource:ResourceId,min:MinCapacity,max:MaxCapacity}' --output table

log "アラーム"
aws cloudwatch describe-alarms --alarm-name-prefix kakeibo- \
    --query 'MetricAlarms[?Namespace==`AWS/ECS`].{alarm:AlarmName,operator:ComparisonOperator,threshold:Threshold,periods:EvaluationPeriods,state:StateValue}' \
    --output table

echo
log "完了。タスクの CPU はほぼ 0% のため、*-cpu-low は数分後に「アラーム状態」になる（最小の 2 より減らないので問題ない）"
