#!/usr/bin/env bash
#
# 使わない間、時間で課金されるものを止める（Step 10）。再開は ./scripts/aws-setup.sh のあと ./scripts/ecs-scale.sh up。
#
#   ./scripts/aws-pause.sh          今の状態を表示し、y と入力したら止める
#   ./scripts/aws-pause.sh --yes    確認を飛ばす
#
# 止めるもの（止まっているものは飛ばす。何度実行してもよい）:
#   1. ECS のタスクを 0 にする（./scripts/ecs-scale.sh down。自動スケーリングの最小も 0 にする）
#   2. RDS kakeibo-db を一時停止する（7 日たつと AWS が自動で起動するため、それより長く使わないときはもう一度実行する）
#   3. NAT Gateway kakeibo-nat を削除し、Elastic IP を解放する
#
# 残すもの: ALB（約 1 ドル/日。消すと DNS・証明書・ルールを作り直すことになるため）、RDS のストレージとデータ、
# ECR のイメージ、タスク定義、サービス、自動スケーリングの設定、Parameter Store。
# ルートテーブル kakeibo-rtb-app の 0.0.0.0/0 は、NAT Gateway が無くなって「ブラックホール」で残る。
# 再開のときに aws-setup.sh が新しい NAT Gateway に付け替える。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

# aws-setup.sh と同じ名前
DB_ID="kakeibo-db"
NAT_NAME="kakeibo-nat"

ASSUME_YES=false
[ "${1:-}" = "--yes" ] && ASSUME_YES=true

require_aws

# --- 今の状態を調べる -------------------------------------------------------------------------

# nat_ids STATES — kakeibo-nat の NAT Gateway の ID（STATES はカンマ区切りの状態）
nat_ids() {
    aws ec2 describe-nat-gateways \
        --filter "Name=tag:Name,Values=${NAT_NAME}" "Name=state,Values=$1" \
        --query 'NatGateways[].NatGatewayId' --output text
}
# free_eips — kakeibo-nat の名前の Elastic IP のうち、どこにも付いていないものの割り当て ID
free_eips() {
    aws ec2 describe-addresses --filters "Name=tag:Name,Values=${NAT_NAME}" \
        --query 'Addresses[?!AssociationId].AllocationId' --output text
}
# attached_eips — kakeibo-nat の名前の Elastic IP のうち、まだ何かに付いているものの数
attached_eips() {
    aws ec2 describe-addresses --filters "Name=tag:Name,Values=${NAT_NAME}" \
        --query 'length(Addresses[?AssociationId])' --output text
}
running_tasks() {
    aws ecs describe-services --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE" \
        --query 'services[].[serviceName, to_string(desiredCount), to_string(runningCount)]' --output text 2>/dev/null |
        awk '{ printf "%s 希望 %s・実行中 %s  ", $1, $2, $3 }' || true
}
none() { [ -z "$1" ] || [ "$1" = "None" ]; }
status_line() { printf '  %-36s %s\n' "$1" "$2"; }

DB_STATUS=$(rds_status "$DB_ID")
NAT_LIVE=$(nat_ids "pending,available")
NAT_DELETING=$(nat_ids "deleting")
EIPS=$(free_eips)

echo "アカウント: ************ / リージョン: ${AWS_REGION}"
echo
echo "今の状態と、これからすること:"
status_line "1. ECS のタスク" "$(running_tasks) → 0 にする"
case "$DB_STATUS" in
available) status_line "2. RDS ${DB_ID}" "available → 一時停止する" ;;
stopped | stopping) status_line "2. RDS ${DB_ID}" "${DB_STATUS}（止まっている）" ;;
none) status_line "2. RDS ${DB_ID}" "無し" ;;
*) status_line "2. RDS ${DB_ID}" "${DB_STATUS}（この状態では止められない。あとでもう一度実行する）" ;;
esac
if none "$NAT_LIVE"; then
    status_line "3. NAT Gateway ${NAT_NAME}" "無し${NAT_DELETING:+（削除中 ${NAT_DELETING}）}"
else
    status_line "3. NAT Gateway ${NAT_NAME}" "${NAT_LIVE} → 削除して、Elastic IP を解放する"
fi
none "$EIPS" || status_line "   どこにも付いていない Elastic IP" "${EIPS} → 解放する"
echo
echo "残すもの: ALB（約 1 ドル/日）・RDS のデータ・ECR のイメージ・サービスと自動スケーリングの設定"
echo

if [ "$ASSUME_YES" != "true" ]; then
    read -r -p "止めますか？ [y/N] " answer
    case "$answer" in
    y | Y | yes) ;;
    *)
        echo "やめました"
        exit 0
        ;;
    esac
    recheck_aws
fi

# --- 1. ECS のタスクを 0 に -------------------------------------------------------------------
# DB と NAT Gateway を止める前に、タスクを止める（止めないと DB に届かず、入れ替えを繰り返す）

if service_exists "$API_SERVICE" && service_exists "$WEB_SERVICE"; then
    log "1. ECS のタスクを 0 にします"
    "$(dirname "$0")/ecs-scale.sh" down
else
    log "1. ECS のサービスが無いため、飛ばします"
fi

# --- 2. RDS を一時停止 ----------------------------------------------------------------------------

DB_STATUS=$(rds_status "$DB_ID")
case "$DB_STATUS" in
available)
    log "2. RDS ${DB_ID} を一時停止します（止まるまで数分。待たずに次へ進む）"
    aws rds stop-db-instance --db-instance-identifier "$DB_ID" >/dev/null
    ;;
stopped | stopping | none) ;;
*) log "2. RDS ${DB_ID} は ${DB_STATUS} のため止められません。数分たってからもう一度実行してください" ;;
esac

# --- 3. NAT Gateway の削除と Elastic IP の解放 ---------------------------------------------------
# Elastic IP は NAT Gateway が消えるまで外れないため、消えるのを待ってから解放する

NAT_LIVE=$(nat_ids "pending,available")
if ! none "$NAT_LIVE"; then
    for id in $NAT_LIVE; do
        log "3. NAT Gateway ${id} を削除します"
        aws ec2 delete-nat-gateway --nat-gateway-id "$id" >/dev/null
    done
fi
NAT_WAIT=$(nat_ids "deleting")
if ! none "$NAT_WAIT"; then
    log "3. NAT Gateway が消えるのを待ちます（1〜2 分）"
    # shellcheck disable=SC2086  # ID を複数の引数として渡す
    aws ec2 wait nat-gateway-deleted --nat-gateway-ids $NAT_WAIT
fi
# NAT Gateway が消えても、Elastic IP が外れるまで少しかかる（12/8 は外れる前に調べて 1 個残った）。
# NAT Gateway が残っていなければ、外れるまで最大 2 分待つ
if none "$(nat_ids "pending,available,deleting")"; then
    for _ in $(seq 1 24); do
        [ "$(attached_eips)" = "0" ] && break
        sleep 5
    done
fi
for allocation in $(free_eips); do
    log "3. Elastic IP ${allocation} を解放します"
    aws ec2 release-address --allocation-id "$allocation"
done
if [ "$(attached_eips)" != "0" ]; then
    log "3. Elastic IP がまだ外れていないため、解放していません。数分たってからもう一度実行してください"
fi

# --- 結果 -------------------------------------------------------------------------------------------

echo
log "完了。今の状態:"
status_line "ECS のタスク" "$(running_tasks)"
status_line "RDS ${DB_ID}" "$(rds_status "$DB_ID")"
NAT_LEFT=$(nat_ids "pending,available,deleting")
status_line "NAT Gateway ${NAT_NAME}" "$(none "$NAT_LEFT" && echo "無し" || echo "$NAT_LEFT")"
EIP_LEFT=$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=${NAT_NAME}" \
    --query 'length(Addresses)' --output text)
status_line "Elastic IP（${NAT_NAME}）" "${EIP_LEFT} 個"
echo
RESTART=$(date -v+7d '+%-m/%-d' 2>/dev/null || date -d '+7 days' '+%-m/%-d' 2>/dev/null || echo "7 日後")
echo "残る費用は主に ALB（約 1 ドル/日）。RDS は ${RESTART} ごろに AWS が自動で起動するため、それまでに再開しないなら、もう一度このスクリプトを実行する。"
echo "再開: ./scripts/aws-setup.sh → ./scripts/ecs-scale.sh up"
