#!/usr/bin/env bash
#
# 本番の環境（RDS・NAT Gateway・ECS のサービス）が、デプロイできる状態か確かめる（Step 11）。何も変えない。
#
#   ./scripts/ecs-ready.sh
#
# 終了コード: 0 = デプロイできる / 3 = 止めている（aws-pause.sh のあと） / それ以外 = 調べられなかった
#
# 止めている間にデプロイすると、NAT Gateway が無いためタスクがイメージを取れず、マイグレーションが失敗する。
# GitHub Actions は、デプロイの前にこれを呼んで、止めているときは配らずに終わる。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

require_aws

status_line() { printf '  %-28s %s\n' "$1" "$2"; }
ready=true

db=$(rds_status kakeibo-db)
status_line "RDS kakeibo-db" "$db"
# backing-up: 毎日の自動バックアップの間も接続できる
case "$db" in available | backing-up) ;; *) ready=false ;; esac

nat=$(aws ec2 describe-nat-gateways \
    --filter "Name=tag:Name,Values=kakeibo-nat" "Name=state,Values=available" \
    --query 'length(NatGateways)' --output text)
status_line "NAT Gateway kakeibo-nat" "使えるもの ${nat} 個"
[ "$nat" -ge 1 ] || ready=false

for service in "$API_SERVICE" "$WEB_SERVICE"; do
    # 認証切れなどで調べられないときは、service_exists の中で止まる
    if ! service_exists "$service"; then
        status_line "ECS ${service}" "無し"
        ready=false
        continue
    fi
    desired=$(aws ecs describe-services --cluster "$CLUSTER" --services "$service" \
        --query 'services[0].desiredCount' --output text)
    status_line "ECS ${service}" "希望するタスク ${desired}"
    [ "$desired" -ge 1 ] || ready=false
done

if [ "$ready" = "true" ]; then
    log "デプロイできます"
    exit 0
fi
log "止めているものがあります。起動: ./scripts/aws-setup.sh のあと ./scripts/ecs-scale.sh up"
exit 3
