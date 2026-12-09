#!/usr/bin/env bash
#
# Step 10 の ECS で動かす前に要る AWS のリソースを作る（または、止めていたものを起こす）。
# Step 8 で作ったネットワーク・ALB・セキュリティグループ・Parameter Store を前提にする。
#
#   ./scripts/aws-setup.sh          今の状態を表示し、確認してから作る
#   ./scripts/aws-setup.sh --yes    確認を飛ばす
#
# 作るもの（あれば飛ばす。何度実行してもよい）:
#   1. IAM のタスク実行ロール kakeibo-ecs-execution（ECR からイメージを取る・ログを書く・/kakeibo/prod/api/* を読む）
#   2. ターゲットグループ kakeibo-tg-api-ip・kakeibo-tg-web-ip（IP の型）
#   3. ALB の HTTPS のルールの転送先を、2 のターゲットグループに替える（/api/*・/health → API、既定 → フロント）
#   4. ECS のクラスター kakeibo-cluster
#   5. RDS kakeibo-db（Step 7 の 3.6。単一 AZ・db.t4g.micro・gp3 20 GiB）。止まっていれば起動する
#      パスワードは作って Parameter Store の /kakeibo/prod/db/MASTER_PASSWORD に置き、
#      使えるようになったら /kakeibo/prod/api/DATABASE_URL を新しい接続先で書き換える（値は画面に出さない）
#   6. NAT Gateway kakeibo-nat（AZ-a）と Elastic IP。ルートテーブル kakeibo-rtb-app の 0.0.0.0/0 をそこに向ける
#
# 5・6 は時間で課金される（RDS 約 0.7 ドル/日、NAT Gateway 約 1.5 ドル/日 ＋ IP）。
# 使わない間の止め方は docs/zh/step10-guide.md の「开关」。
# RDS ができるまで 10〜20 分かかる。途中で止めても、もう一度実行すれば続きから進む。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

EXEC_ROLE="kakeibo-ecs-execution"
VPC_NAME="kakeibo-vpc"
PUBLIC_SUBNET_A="kakeibo-public-a"
APP_ROUTE_TABLE="kakeibo-rtb-app"
NAT_NAME="kakeibo-nat"
ALB_NAME="kakeibo-alb"
DB_ID="kakeibo-db"
DB_SUBNET_GROUP="kakeibo-db-subnets"
DB_SECURITY_GROUP="kakeibo-sg-db"
DB_MASTER_USER="kakeibo_admin"
DB_NAME="kakeibo"
DB_PASSWORD_PARAM="/kakeibo/prod/db/MASTER_PASSWORD"
DATABASE_URL_PARAM="/kakeibo/prod/api/DATABASE_URL"

ASSUME_YES=false
[ "${1:-}" = "--yes" ] && ASSUME_YES=true

require_aws

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kakeibo-setup.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# --- 今の状態を調べる -------------------------------------------------------------------------

role_exists() { aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; }
tg_exists() { aws elbv2 describe-target-groups --names "$1" >/dev/null 2>&1; }
cluster_active() {
    [ "$(aws ecs describe-clusters --clusters "$CLUSTER" \
        --query "length(clusters[?status=='ACTIVE'])" --output text 2>/dev/null)" = "1" ]
}
nat_id() {
    aws ec2 describe-nat-gateways \
        --filter "Name=tag:Name,Values=${NAT_NAME}" "Name=state,Values=pending,available" \
        --query 'NatGateways[0].NatGatewayId' --output text
}
https_listener_arn() {
    local lb
    lb=$(aws elbv2 describe-load-balancers --names "$ALB_NAME" \
        --query 'LoadBalancers[0].LoadBalancerArn' --output text) || die "ALB ${ALB_NAME} が見つかりません"
    aws elbv2 describe-listeners --load-balancer-arn "$lb" \
        --query 'Listeners[?Port==`443`].ListenerArn | [0]' --output text
}
# listener_rules — HTTPS のリスナーのルールを「ルールの ARN<TAB>既定か<TAB>パス<TAB>転送先のターゲットグループ名」で出す
listener_rules() {
    aws elbv2 describe-rules --listener-arn "$LISTENER_ARN" \
        --query 'Rules[].[RuleArn, to_string(IsDefault), join(`,`, Conditions[?Field==`path-pattern`].PathPatternConfig.Values[] || `[]`) || `"-"`, Actions[0].TargetGroupArn || `"-"`]' \
        --output text |
        while IFS=$'\t' read -r arn is_default paths tg; do
            # ターゲットグループの ARN の「targetgroup/<名前>/<ID>」から名前を取り出す
            tg_name=$(sed -n 's#.*:targetgroup/\([^/]*\)/.*#\1#p' <<<"$tg")
            printf '%s\t%s\t%s\t%s\n' "$arn" "$is_default" "${paths:--}" "${tg_name:-?}"
        done
}

LISTENER_ARN=$(https_listener_arn)
[ -n "$LISTENER_ARN" ] && [ "$LISTENER_ARN" != "None" ] || die "ALB ${ALB_NAME} に HTTPS:443 のリスナーがありません"
DB_STATUS=$(rds_status "$DB_ID")
NAT_ID=$(nat_id)

status_line() { printf '  %-44s %s\n' "$1" "$2"; }

echo "アカウント: ${ACCOUNT_ID} / リージョン: ${AWS_REGION}"
echo
echo "今の状態と、これからすること:"
if role_exists; then status_line "1. IAM ロール ${EXEC_ROLE}" "あり（権限だけ付け直す）"; else status_line "1. IAM ロール ${EXEC_ROLE}" "→ 作る"; fi
for tg in "$API_TARGET_GROUP" "$WEB_TARGET_GROUP"; do
    if tg_exists "$tg"; then status_line "2. ターゲットグループ ${tg}" "あり"; else status_line "2. ターゲットグループ ${tg}" "→ 作る"; fi
done
echo "  3. ALB のルール（HTTPS:443）:"
listener_rules | while IFS=$'\t' read -r _ is_default paths tg_name; do
    if [ "$is_default" = "true" ]; then
        printf '       %-22s 今: %-22s → %s\n' "既定" "$tg_name" "$WEB_TARGET_GROUP"
    else
        case "$paths" in
        *"/api/*"* | *"/health"*) printf '       %-22s 今: %-22s → %s\n' "$paths" "$tg_name" "$API_TARGET_GROUP" ;;
        *) printf '       %-22s 今: %-22s （変えない）\n' "$paths" "$tg_name" ;;
        esac
    fi
done
if cluster_active; then status_line "4. ECS クラスター ${CLUSTER}" "あり"; else status_line "4. ECS クラスター ${CLUSTER}" "→ 作る"; fi
case "$DB_STATUS" in
none) status_line "5. RDS ${DB_ID}" "→ 作る（課金が始まる。10〜20 分）" ;;
stopped) status_line "5. RDS ${DB_ID}" "停止中 → 起動する（課金が始まる）" ;;
*) status_line "5. RDS ${DB_ID}" "あり（${DB_STATUS}）" ;;
esac
if [ "$NAT_ID" = "None" ] || [ -z "$NAT_ID" ]; then
    status_line "6. NAT Gateway ${NAT_NAME}" "→ 作る（課金が始まる。2〜3 分）"
else
    status_line "6. NAT Gateway ${NAT_NAME}" "あり（${NAT_ID}）"
fi
echo

if [ "$ASSUME_YES" != "true" ]; then
    read -r -p "続けますか？ [y/N] " answer
    case "$answer" in
    y | Y | yes) ;;
    *)
        echo "やめました"
        exit 0
        ;;
    esac
    recheck_aws
fi

# --- 1. IAM のタスク実行ロール ------------------------------------------------------------------

if ! role_exists; then
    log "1. IAM ロール ${EXEC_ROLE} を作ります"
    aws iam create-role --role-name "$EXEC_ROLE" \
        --description "ECS task execution role for kakeibo (pull images, write logs, read /kakeibo/prod/api/*)" \
        --assume-role-policy-document '{
            "Version": "2012-10-17",
            "Statement": [{
                "Effect": "Allow",
                "Principal": { "Service": "ecs-tasks.amazonaws.com" },
                "Action": "sts:AssumeRole"
            }]
        }' \
        --tags Key=Project,Value=kakeibo >/dev/null
fi
log "1. ${EXEC_ROLE} に権限を付けます"
aws iam attach-role-policy --role-name "$EXEC_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam put-role-policy --role-name "$EXEC_ROLE" --policy-name kakeibo-ecs-read-secrets \
    --policy-document "{
        \"Version\": \"2012-10-17\",
        \"Statement\": [{
            \"Sid\": \"ReadApiSecrets\",
            \"Effect\": \"Allow\",
            \"Action\": \"ssm:GetParameters\",
            \"Resource\": \"arn:aws:ssm:${AWS_REGION}:${ACCOUNT_ID}:parameter/kakeibo/prod/api/*\"
        }]
    }"

# --- 5. RDS（時間がかかるので先に始める） -----------------------------------------------------------

case "$DB_STATUS" in
none)
    log "5. RDS ${DB_ID} を作ります"
    DB_SG_ID=$(security_group_id "$DB_SECURITY_GROUP")
    # ローカル（postgres:17）と同じメジャーバージョン 17 の、RDS の既定のマイナーバージョン。取れなければ 17 の最新
    ENGINE_VERSION=$(aws rds describe-db-engine-versions --engine postgres --engine-version 17 --default-only \
        --query 'DBEngineVersions[0].EngineVersion' --output text 2>/dev/null || true)
    if [ -z "$ENGINE_VERSION" ] || [ "$ENGINE_VERSION" = "None" ]; then
        ENGINE_VERSION=$(aws rds describe-db-engine-versions --engine postgres \
            --query 'DBEngineVersions[?starts_with(EngineVersion, `17.`)].EngineVersion | [-1]' --output text)
    fi
    [ -n "$ENGINE_VERSION" ] && [ "$ENGINE_VERSION" != "None" ] || die "PostgreSQL 17 のバージョンが見つかりません"
    log "   PostgreSQL ${ENGINE_VERSION}"

    # パスワードは英数字だけにする（接続文字列にそのまま入れられる）。先に Parameter Store に置いてから RDS を作る
    # （途中で止まっても失わない）。値はコマンドの引数に載せず、権限 600 の一時ファイル経由で渡す
    if aws ssm get-parameter --name "$DB_PASSWORD_PARAM" >/dev/null 2>&1; then
        log "   ${DB_PASSWORD_PARAM} が既にあるため、そのパスワードを使います"
    else
        password=$(openssl rand -hex 16)
        cat >"${WORK}/password.json" <<EOF
{ "Name": "${DB_PASSWORD_PARAM}", "Type": "SecureString", "Value": "${password}",
  "Description": "RDS kakeibo-db master password",
  "Tags": [{ "Key": "Project", "Value": "kakeibo" }] }
EOF
        aws ssm put-parameter --cli-input-json "file://${WORK}/password.json" >/dev/null
        rm -f "${WORK}/password.json"
        unset password
    fi
    password=$(aws ssm get-parameter --name "$DB_PASSWORD_PARAM" --with-decryption \
        --query 'Parameter.Value' --output text)
    cat >"${WORK}/rds.json" <<EOF
{
  "DBInstanceIdentifier": "${DB_ID}",
  "DBInstanceClass": "db.t4g.micro",
  "Engine": "postgres",
  "EngineVersion": "${ENGINE_VERSION}",
  "AllocatedStorage": 20,
  "StorageType": "gp3",
  "MasterUsername": "${DB_MASTER_USER}",
  "MasterUserPassword": "${password}",
  "DBName": "${DB_NAME}",
  "DBSubnetGroupName": "${DB_SUBNET_GROUP}",
  "VpcSecurityGroupIds": ["${DB_SG_ID}"],
  "PubliclyAccessible": false,
  "MultiAZ": false,
  "BackupRetentionPeriod": 7,
  "StorageEncrypted": true,
  "DeletionProtection": false,
  "CopyTagsToSnapshot": true,
  "Tags": [{ "Key": "Project", "Value": "kakeibo" }]
}
EOF
    unset password
    aws rds create-db-instance --cli-input-json "file://${WORK}/rds.json" >/dev/null
    rm -f "${WORK}/rds.json"
    ;;
stopped)
    log "5. RDS ${DB_ID} を起動します"
    aws rds start-db-instance --db-instance-identifier "$DB_ID" >/dev/null
    ;;
available | starting | creating | backing-up | modifying | configuring-enhanced-monitoring | rebooting) ;;
*)
    die "RDS ${DB_ID} の状態が ${DB_STATUS} です。落ち着いてからもう一度実行してください"
    ;;
esac

# --- 2. ターゲットグループ ------------------------------------------------------------------------

VPC_ID=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${VPC_NAME}" --query 'Vpcs[0].VpcId' --output text)
[ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ] || die "VPC ${VPC_NAME} が見つかりません"

# create_target_group NAME PORT HEALTH_PATH
create_target_group() {
    local name=$1 port=$2 path=$3 arn
    if ! tg_exists "$name"; then
        log "2. ターゲットグループ ${name} を作ります"
        aws elbv2 create-target-group --name "$name" --target-type ip \
            --protocol HTTP --port "$port" --vpc-id "$VPC_ID" \
            --health-check-protocol HTTP --health-check-path "$path" \
            --health-check-interval-seconds 30 --health-check-timeout-seconds 5 \
            --healthy-threshold-count 2 --unhealthy-threshold-count 5 \
            --matcher HttpCode=200 \
            --tags Key=Project,Value=kakeibo >/dev/null
    fi
    arn=$(target_group_arn "$name")
    # 台を外すときに処理中のリクエストを待つ時間（Step 7 の 3.4。既定の 300 秒は長い）
    aws elbv2 modify-target-group-attributes --target-group-arn "$arn" \
        --attributes Key=deregistration_delay.timeout_seconds,Value=30 >/dev/null
}
create_target_group "$API_TARGET_GROUP" 8080 /health
create_target_group "$WEB_TARGET_GROUP" 5173 /login

# --- 3. ALB のルールの転送先 ----------------------------------------------------------------------
# ECS のサービスを作るときに、ターゲットグループが ALB に繋がっている必要があるため、ここで替える

API_TG_ARN=$(target_group_arn "$API_TARGET_GROUP")
WEB_TG_ARN=$(target_group_arn "$WEB_TARGET_GROUP")
listener_rules >"${WORK}/rules.tsv"
while IFS=$'\t' read -r rule_arn is_default paths _; do
    if [ "$is_default" = "true" ]; then
        log "3. ALB の既定のルール → ${WEB_TARGET_GROUP}"
        aws elbv2 modify-listener --listener-arn "$LISTENER_ARN" \
            --default-actions "Type=forward,TargetGroupArn=${WEB_TG_ARN}" >/dev/null
    else
        case "$paths" in
        *"/api/*"* | *"/health"*)
            log "3. ALB のルール ${paths} → ${API_TARGET_GROUP}"
            aws elbv2 modify-rule --rule-arn "$rule_arn" \
                --actions "Type=forward,TargetGroupArn=${API_TG_ARN}" >/dev/null
            ;;
        esac
    fi
done <"${WORK}/rules.tsv"

# --- 4. ECS のクラスター --------------------------------------------------------------------------

if ! cluster_active; then
    log "4. ECS クラスター ${CLUSTER} を作ります"
    aws ecs create-cluster --cluster-name "$CLUSTER" \
        --settings name=containerInsights,value=disabled \
        --tags key=Project,value=kakeibo >/dev/null
fi

# --- 6. NAT Gateway とルート ----------------------------------------------------------------------

if [ "$NAT_ID" = "None" ] || [ -z "$NAT_ID" ]; then
    log "6. NAT Gateway ${NAT_NAME} を作ります"
    SUBNET_A=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=${PUBLIC_SUBNET_A}" \
        --query 'Subnets[0].SubnetId' --output text)
    [ -n "$SUBNET_A" ] && [ "$SUBNET_A" != "None" ] || die "サブネット ${PUBLIC_SUBNET_A} が見つかりません"
    ALLOCATION_ID=$(aws ec2 allocate-address --domain vpc \
        --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=${NAT_NAME}},{Key=Project,Value=kakeibo}]" \
        --query 'AllocationId' --output text)
    NAT_ID=$(aws ec2 create-nat-gateway --subnet-id "$SUBNET_A" --allocation-id "$ALLOCATION_ID" \
        --connectivity-type public \
        --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=${NAT_NAME}},{Key=Project,Value=kakeibo}]" \
        --query 'NatGateway.NatGatewayId' --output text)
fi
log "6. NAT Gateway ${NAT_ID} が使えるようになるのを待ちます"
aws ec2 wait nat-gateway-available --nat-gateway-ids "$NAT_ID"

RTB_ID=$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=${APP_ROUTE_TABLE}" \
    --query 'RouteTables[0].RouteTableId' --output text)
[ -n "$RTB_ID" ] && [ "$RTB_ID" != "None" ] || die "ルートテーブル ${APP_ROUTE_TABLE} が見つかりません"
log "6. ${APP_ROUTE_TABLE} の 0.0.0.0/0 を ${NAT_ID} に向けます"
# 前の NAT Gateway を消したあとのルートは「ブラックホール」で残っているため、置き換える。無ければ作る
if ! aws ec2 replace-route --route-table-id "$RTB_ID" --destination-cidr-block 0.0.0.0/0 \
    --nat-gateway-id "$NAT_ID" 2>/dev/null; then
    aws ec2 create-route --route-table-id "$RTB_ID" --destination-cidr-block 0.0.0.0/0 \
        --nat-gateway-id "$NAT_ID" >/dev/null
fi

# --- 5. RDS が使えるようになるのを待ち、DATABASE_URL を書き換える -----------------------------------------

log "5. RDS ${DB_ID} が使えるようになるのを待ちます（作るときは 10〜20 分）"
aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
    --query 'DBInstances[0].Endpoint.Address' --output text)

if aws ssm get-parameter --name "$DB_PASSWORD_PARAM" >/dev/null 2>&1; then
    log "5. ${DATABASE_URL_PARAM} を新しい接続先で書き換えます（値は表示しない）"
    password=$(aws ssm get-parameter --name "$DB_PASSWORD_PARAM" --with-decryption \
        --query 'Parameter.Value' --output text)
    cat >"${WORK}/url.json" <<EOF
{ "Name": "${DATABASE_URL_PARAM}", "Type": "SecureString", "Overwrite": true,
  "Value": "postgres://${DB_MASTER_USER}:${password}@${DB_HOST}:5432/${DB_NAME}?sslmode=require" }
EOF
    unset password
    aws ssm put-parameter --cli-input-json "file://${WORK}/url.json" >/dev/null
    rm -f "${WORK}/url.json"
else
    echo "注意: ${DB_PASSWORD_PARAM} が無いため、${DATABASE_URL_PARAM} は書き換えていません"
    echo "      （RDS をこのスクリプト以外で作った場合。パスワードに合わせて手で更新してください）"
fi

# --- 結果 -------------------------------------------------------------------------------------

echo
log "完了。今の状態:"
status_line "IAM ロール" "$(aws iam list-attached-role-policies --role-name "$EXEC_ROLE" --query 'AttachedPolicies[].PolicyName' --output text) + $(aws iam list-role-policies --role-name "$EXEC_ROLE" --query 'PolicyNames' --output text)"
status_line "ECS クラスター" "$(aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text)"
status_line "RDS" "$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --query 'DBInstances[0].[DBInstanceStatus,EngineVersion,DBInstanceClass,AllocatedStorage,StorageType,MultiAZ]' --output text)"
status_line "NAT Gateway" "$(aws ec2 describe-nat-gateways --nat-gateway-ids "$NAT_ID" --query 'NatGateways[0].State' --output text)"
echo "  ALB のルール（HTTPS:443）:"
listener_rules | while IFS=$'\t' read -r _ is_default paths tg_name; do
    [ "$is_default" = "true" ] && paths="既定"
    printf '       %-22s → %s\n' "$paths" "$tg_name"
done
echo
log "次は ./scripts/ecr-push.sh"
