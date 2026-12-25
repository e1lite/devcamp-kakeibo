#!/usr/bin/env bash
#
# 課題が終わったあと、kakeibo のために AWS に作ったものをすべて消す。消したものは戻せない。
# 一時的に止めるだけなら ./scripts/aws-pause.sh を使う。
#
#   ./scripts/aws-teardown.sh    今の状態を表示し、delete と入力したら消す（ほかの入力なら何もしない）
#
# 消すもの（無ければ飛ばす。途中で止まっても、もう一度実行すれば残りから進む）:
#   1. Route 53 のレコードとホストゾーン autokakeibo.com
#      ドメインのネームサーバーがまだこのホストゾーンを指しているときは、レコードだけ消してゾーンは残す
#      （指したまま消すと、他人が同じ名前のゾーンを作ってドメインを乗っ取れることがあるため）
#   2. ECS の自動スケーリング・CloudWatch アラーム・サービス・タスク定義・クラスター
#   3. ALB とターゲットグループ
#   4. RDS kakeibo-db（最後のスナップショットは取らない。自動バックアップも消す）と DB サブネットグループ
#   5. NAT Gateway と Elastic IP
#   6. VPC kakeibo-vpc（サブネット・ルートテーブル・セキュリティグループ・エンドポイント・インターネットゲートウェイ）
#   7. ACM の証明書・Parameter Store の /kakeibo/prod/*・ロググループ・ECR のリポジトリ（イメージごと）
#   8. IAM ロール kakeibo-ecs-execution・kakeibo-github-deploy と、GitHub の OIDC プロバイダ
#      OIDC プロバイダはアカウントに 1 つなので、ほかのロールが使っているか、自分のタグが無ければ残す
#
# アカウントは共用のため、kakeibo の名前で決め打ちしたものだけを消す。VPC の中に知らないものがあれば、何も消さずに止まる。
# 消したあとに aws-setup.sh では作り直せない（VPC・ALB・証明書・ドメインは Step 8 で手で作ったため）。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

DOMAIN="autokakeibo.com"
APP_HOST="app.autokakeibo.com"
ALB_NAME="kakeibo-alb"
VPC_NAME="kakeibo-vpc"
NAT_NAME="kakeibo-nat"
DB_ID="kakeibo-db"
DB_SUBNET_GROUP="kakeibo-db-subnets"
PARAM_PREFIX="/kakeibo/prod/"
OIDC_HOST="token.actions.githubusercontent.com"

[ $# -eq 0 ] || die "引数はありません。実行すると今の状態を表示し、delete と入力するまで何も消しません"

require_aws
OIDC_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_HOST}"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kakeibo-teardown.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# --- 共通の処理 -------------------------------------------------------------------------------

# lookup NOT_FOUND COMMAND... — 結果を空白区切りの 1 行で出す。NOT_FOUND（正規表現）のエラーなら空。
# それ以外のエラー（認証切れ・権限不足）は止める（「無い」と取り違えないため）
lookup() {
    local not_found=$1 out
    shift
    if out=$("$@" 2>"${WORK}/err"); then
        tr '\t ' '\n\n' <<<"$out" | awk 'NF && $0 != "None" { printf "%s%s", sep, $0; sep = " " }'
        return 0
    fi
    if [ -n "$not_found" ] && grep -qE "$not_found" "${WORK}/err"; then
        return 0
    fi
    die "調べられません（${2} ${3}）: $(mask_account <"${WORK}/err")"
}

# retry PATTERN SECONDS COMMAND... — エラーが PATTERN（ほかがまだ使っている、など）の間は、SECONDS 秒まで待ってやり直す
retry() {
    local pattern=$1 limit=$2 waited=0
    shift 2
    until "$@" >/dev/null 2>"${WORK}/err"; do
        if [ -z "$pattern" ] || ! grep -qE "$pattern" "${WORK}/err" || [ "$waited" -ge "$limit" ]; then
            die "失敗しました（${2} ${3}）: $(mask_account <"${WORK}/err")"
        fi
        [ "$waited" -gt 0 ] || log "   まだ使われているため、空くのを待ちます（${2} ${3}）"
        sleep 15
        waited=$((waited + 15))
    done
}
run() { retry "" 0 "$@"; }

# wait_empty LABEL SECONDS FUNCTION — FUNCTION の出力が空になるまで待つ
wait_empty() {
    local label=$1 limit=$2 waited=0 left
    shift 2
    left=$("$@") || exit 1
    while [ -n "$left" ]; do
        [ "$waited" -lt "$limit" ] || die "${label}が $((limit / 60)) 分たっても残っています: ${left}"
        [ "$waited" -gt 0 ] || log "   ${label}が消えるのを待ちます（数分）"
        sleep 15
        waited=$((waited + 15))
        left=$("$@") || exit 1
    done
}

count() { wc -w <<<"$1" | tr -d ' '; }

# --- 今の状態を調べる -------------------------------------------------------------------------

live_services() {
    lookup 'ClusterNotFoundException' aws ecs describe-services --cluster "$CLUSTER" \
        --services "$API_SERVICE" "$WEB_SERVICE" \
        --query "services[?status!='INACTIVE'].serviceName" --output text
}
running_tasks() {
    lookup 'ClusterNotFoundException' aws ecs list-tasks --cluster "$CLUSTER" --query 'taskArns' --output text
}
# task_definitions STATUS — タスク定義のリビジョン（family:revision）
task_definitions() {
    local family arns
    for family in kakeibo-api kakeibo-web kakeibo-migrate; do
        arns=$(lookup '' aws ecs list-task-definitions --family-prefix "$family" --status "$1" \
            --query 'taskDefinitionArns' --output text) || exit 1
        [ -z "$arns" ] || tr ' ' '\n' <<<"$arns" | sed 's#.*/##'
    done | tr '\n' ' ' | sed 's/ $//'
}
# nat_ids STATES — kakeibo-nat の NAT Gateway の ID（STATES はカンマ区切りの状態）
nat_ids() {
    lookup '' aws ec2 describe-nat-gateways \
        --filter "Name=tag:Name,Values=${NAT_NAME}" "Name=state,Values=$1" \
        --query 'NatGateways[].NatGatewayId' --output text
}
vpc_interfaces() {
    lookup '' aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=${VPC_ID}" \
        --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
}
vpc_endpoints() {
    lookup '' aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=${VPC_ID}" \
        --query "VpcEndpoints[?State!='deleted' && State!='Deleted'].VpcEndpointId" --output text
}
# zone_delegation — ドメインのネームサーバーが今どこを指しているか。
#   here: このホストゾーン／elsewhere: 別の場所（または登録なし）／unknown: 調べられない
# 変更がすぐ見えるよう .com のサーバーに直接聞き、届かないネットワークでは、ふだん使う DNS に聞く（こちらは古い答えが 2 日ほど残る）。
# 途中の DNS が関係のない答えを返しても「別の場所」と取り違えないよう、このドメインの NS（未登録なら com の SOA）だけを見る
zone_delegation() {
    local answer ns
    answer=$(dig +norecurse +time=3 +tries=2 +noall +answer +authority NS "$DOMAIN" @a.gtld-servers.net 2>/dev/null |
        awk -v domain="${DOMAIN}." '(tolower($1) == domain && $4 == "NS") || (tolower($1) == "com." && $4 == "SOA")') || answer=""
    [ -n "$answer" ] || answer=$(dig +time=3 +tries=2 +noall +answer NS "$DOMAIN" 2>/dev/null |
        awk -v domain="${DOMAIN}." 'tolower($1) == domain && $4 == "NS"') || answer=""
    [ -n "$answer" ] || {
        echo unknown
        return
    }
    for ns in $ZONE_NS; do
        if grep -qiF -- "$ns" <<<"$answer"; then
            echo here
            return
        fi
    done
    echo elsewhere
}

# collect — 残っているものを調べて、変数に入れる（消す前の表示・消したあとの確認の両方で使う）
collect() {
    local name found

    ZONE_ID=$(lookup '' aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" \
        --query "HostedZones[?Name=='${DOMAIN}.' && !(Config.PrivateZone)].Id" --output text)
    ZONE_RECORDS="" ZONE_NS="" ZONE_POINTS_TO=""
    if [ -n "$ZONE_ID" ]; then
        [ "$(count "$ZONE_ID")" = "1" ] || die "${DOMAIN} のホストゾーンが複数あります。どれを消すか、コンソールで確かめてください"
        ZONE_ID=${ZONE_ID#/hostedzone/}
        ZONE_RECORDS=$(lookup '' aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
            --query "ResourceRecordSets[?Type!='NS' && Type!='SOA'].join(':', [Type, Name])" --output text)
        ZONE_NS=$(lookup '' aws route53 get-hosted-zone --id "$ZONE_ID" \
            --query 'DelegationSet.NameServers' --output text)
        ZONE_POINTS_TO=$(zone_delegation)
    fi

    SCALING_TARGETS=$(lookup '' aws application-autoscaling describe-scalable-targets --service-namespace ecs \
        --resource-ids "service/${CLUSTER}/${API_SERVICE}" "service/${CLUSTER}/${WEB_SERVICE}" \
        --query 'ScalableTargets[].ResourceId' --output text)
    ALARMS=$(lookup '' aws cloudwatch describe-alarms \
        --alarm-names "${API_SERVICE}-cpu-high" "${API_SERVICE}-cpu-low" "${WEB_SERVICE}-cpu-high" "${WEB_SERVICE}-cpu-low" \
        --query 'MetricAlarms[].AlarmName' --output text)
    SERVICES=$(live_services)
    TASK_DEFINITIONS=$(task_definitions ACTIVE)
    TASK_DEFINITIONS_INACTIVE=$(task_definitions INACTIVE)
    CLUSTER_LEFT=$(lookup '' aws ecs describe-clusters --clusters "$CLUSTER" \
        --query "clusters[?status=='ACTIVE'].clusterName" --output text)

    ALB_ARN=$(lookup 'LoadBalancerNotFound' aws elbv2 describe-load-balancers --names "$ALB_NAME" \
        --query 'LoadBalancers[].LoadBalancerArn' --output text)
    TARGET_GROUPS=""
    for name in "$API_TARGET_GROUP" "$WEB_TARGET_GROUP"; do
        found=$(lookup 'TargetGroupNotFound' aws elbv2 describe-target-groups --names "$name" \
            --query 'TargetGroups[].TargetGroupName' --output text)
        TARGET_GROUPS="${TARGET_GROUPS}${found:+ ${found}}"
    done

    DB_STATUS=$(rds_status "$DB_ID")
    DB_SUBNETS_LEFT=$(lookup 'DBSubnetGroupNotFound' aws rds describe-db-subnet-groups \
        --db-subnet-group-name "$DB_SUBNET_GROUP" --query 'DBSubnetGroups[].DBSubnetGroupName' --output text)

    NAT_IDS=$(nat_ids "pending,available,deleting")
    EIPS=$(lookup '' aws ec2 describe-addresses --filters "Name=tag:Name,Values=${NAT_NAME}" \
        --query 'Addresses[].AllocationId' --output text)

    VPC_ID=$(lookup '' aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${VPC_NAME}" \
        --query 'Vpcs[].VpcId' --output text)
    SUBNETS="" ROUTE_TABLES="" SECURITY_GROUPS="" GATEWAYS="" INSTANCES=""
    if [ -n "$VPC_ID" ]; then
        [ "$(count "$VPC_ID")" = "1" ] || die "${VPC_NAME} という名前の VPC が複数あります: ${VPC_ID}"
        SUBNETS=$(lookup '' aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" \
            --query 'Subnets[].SubnetId' --output text)
        # メインのルートテーブルは VPC と一緒に消えるため、それ以外を挙げる
        ROUTE_TABLES=$(lookup '' aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${VPC_ID}" \
            --query 'RouteTables[?!(Associations[?Main])].RouteTableId' --output text)
        SECURITY_GROUPS=$(lookup '' aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" \
            --query "SecurityGroups[?GroupName!='default'].GroupName" --output text)
        GATEWAYS=$(lookup '' aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=${VPC_ID}" \
            --query 'InternetGateways[].InternetGatewayId' --output text)
        INSTANCES=$(lookup '' aws ec2 describe-instances \
            --filters "Name=vpc-id,Values=${VPC_ID}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
            --query 'Reservations[].Instances[].InstanceId' --output text)
    fi

    CERTIFICATES=$(lookup '' aws acm list-certificates \
        --query "CertificateSummaryList[?DomainName=='${APP_HOST}'].CertificateArn" --output text)
    # 値は取らず、名前だけを調べる
    PARAMETERS=$(lookup '' aws ssm describe-parameters \
        --parameter-filters "Key=Name,Option=BeginsWith,Values=${PARAM_PREFIX}" \
        --query 'Parameters[].Name' --output text)
    LOG_GROUPS=$(lookup '' aws logs describe-log-groups --log-group-name-prefix /kakeibo/ \
        --query "logGroups[?logGroupName=='/kakeibo/api' || logGroupName=='/kakeibo/web'].logGroupName" --output text)
    REPOSITORIES=""
    for name in "$API_REPO" "$WEB_REPO"; do
        found=$(lookup 'RepositoryNotFoundException' aws ecr describe-repositories --repository-names "$name" \
            --query 'repositories[].repositoryName' --output text)
        REPOSITORIES="${REPOSITORIES}${found:+ ${found}}"
    done

    ROLES=""
    for name in kakeibo-ecs-execution kakeibo-github-deploy; do
        found=$(lookup 'NoSuchEntity' aws iam get-role --role-name "$name" --query 'Role.RoleName' --output text)
        ROLES="${ROLES}${found:+ ${found}}"
    done
    OIDC_LEFT=$(lookup 'NoSuchEntity' aws iam get-open-id-connect-provider \
        --open-id-connect-provider-arn "$OIDC_ARN" --query 'Url' --output text)
    OIDC_KEEP=""
    if [ -n "$OIDC_LEFT" ]; then
        found=$(lookup 'NoSuchEntity' aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" \
            --query "Tags[?Key=='Project' && Value=='kakeibo'].Value" --output text)
        [ -n "$found" ] || OIDC_KEEP="Project=kakeibo のタグが無く、ほかの人が作ったものかもしれない"
        found=$(lookup '' aws iam list-roles \
            --query "Roles[?contains(to_string(AssumeRolePolicyDocument), '${OIDC_HOST}') && RoleName!='kakeibo-github-deploy'].RoleName" \
            --output text)
        [ -z "$found" ] || OIDC_KEEP="ほかのロールが使っている: ${found}"
    fi
}

LEFT=0
# item LABEL VALUE — 1 行で表示する。VALUE が空なら「無し」
item() {
    if [ -z "${2# }" ]; then
        printf '  %s: 無し\n' "$1"
    else
        printf '  %s: %s %s\n' "$1" "${2# }" "$SUFFIX"
        LEFT=$((LEFT + 1))
    fi
}
kept() { printf '  %s: 残す（%s）\n' "$1" "$2"; }

# print_state SUFFIX — collect の結果を表示し、残っているものの数を LEFT に入れる
print_state() {
    local db="" vpc="" definitions
    SUFFIX=$1
    LEFT=0
    [ "$DB_STATUS" = "none" ] || db="${DB_ID}（${DB_STATUS}）"
    [ -z "$VPC_ID" ] || vpc="${VPC_NAME}（サブネット $(count "$SUBNETS")・ルートテーブル $(count "$ROUTE_TABLES")・セキュリティグループ $(count "$SECURITY_GROUPS")）"
    definitions=$(($(count "$TASK_DEFINITIONS") + $(count "$TASK_DEFINITIONS_INACTIVE")))
    [ "$definitions" != "0" ] || definitions=""

    item "1. Route 53 のレコード" "$ZONE_RECORDS"
    case "$ZONE_POINTS_TO" in
    here) kept "   ホストゾーン ${DOMAIN}" "ドメインのネームサーバーがまだここを指している。約 0.5 ドル/月" ;;
    unknown) kept "   ホストゾーン ${DOMAIN}" "ネームサーバーがどこを指すか調べられない。約 0.5 ドル/月" ;;
    elsewhere) item "   ホストゾーン" "$DOMAIN" ;;
    *) item "   ホストゾーン" "" ;;
    esac
    item "2. ECS の自動スケーリング" "$SCALING_TARGETS"
    item "   CloudWatch アラーム" "$ALARMS"
    item "   ECS のサービス" "$SERVICES"
    item "   タスク定義" "${definitions:+${definitions} 個}"
    item "   ECS クラスター" "$CLUSTER_LEFT"
    item "3. ALB" "${ALB_ARN:+${ALB_NAME}}"
    item "   ターゲットグループ" "$TARGET_GROUPS"
    item "4. RDS" "$db"
    item "   DB サブネットグループ" "$DB_SUBNETS_LEFT"
    item "5. NAT Gateway" "$NAT_IDS"
    item "   Elastic IP" "$EIPS"
    item "6. VPC" "$vpc"
    item "7. ACM の証明書" "${CERTIFICATES:+${APP_HOST}}"
    item "   Parameter Store" "$PARAMETERS"
    item "   ロググループ" "$LOG_GROUPS"
    item "   ECR のリポジトリ" "$REPOSITORIES"
    item "8. IAM ロール" "$ROLES"
    if [ -n "$OIDC_KEEP" ]; then
        kept "   OIDC プロバイダ" "$OIDC_KEEP"
    else
        item "   OIDC プロバイダ" "$OIDC_LEFT"
    fi
}

echo "アカウント: ************ / リージョン: ${AWS_REGION}"
echo "調べています（1 分ほど）..."
collect

# 知らないものがあれば、何も消さずに止める
for name in $SECURITY_GROUPS; do
    case "$name" in
    kakeibo-*) ;;
    *) die "${VPC_NAME} に、知らないセキュリティグループ ${name} があります。だれのものか確かめてください（まだ何も消していません）" ;;
    esac
done
[ -z "$INSTANCES" ] || die "${VPC_NAME} に EC2 インスタンスがあります: ${INSTANCES}（まだ何も消していません）"

echo
echo "今の状態と、これから消すもの:"
print_state "→ 消す"
echo
if [ "$LEFT" = "0" ]; then
    echo "消すものはありません"
    exit 0
fi

echo "消したものは戻せません。RDS の中の取引データも、バックアップごと消えます。"
echo "消したあと公開 URL は開けなくなり、VPC・ALB・証明書・ドメインの設定は手で作り直すことになります。"
read -r -p "消すなら delete と入力: " answer
if [ "$answer" != "delete" ]; then
    echo "やめました"
    exit 0
fi
recheck_aws

# --- 1. Route 53 ------------------------------------------------------------------------------
# ALB を指すレコードが、ALB より長く残らないように先に消す

# delete_records FILTER FIELDS — ゾーンのレコードのうち FILTER に合うものを消す
delete_records() {
    local batch="${WORK}/records.json"
    aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
        --query "{Changes: ResourceRecordSets[?Type!='NS' && Type!='SOA' && $1].{Action: 'DELETE', ResourceRecordSet: {$2}}}" \
        --output json >"$batch"
    grep -q '"DELETE"' "$batch" || return 0
    run aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "file://${batch}"
}
if [ -n "$ZONE_RECORDS" ]; then
    log "1. Route 53 のレコードを消します"
    delete_records 'AliasTarget' 'Name: Name, Type: Type, AliasTarget: AliasTarget'
    delete_records '!AliasTarget' 'Name: Name, Type: Type, TTL: TTL, ResourceRecords: ResourceRecords'
fi
if [ "$ZONE_POINTS_TO" = "elsewhere" ]; then
    log "1. ホストゾーン ${DOMAIN} を消します"
    run aws route53 delete-hosted-zone --id "$ZONE_ID"
fi

# --- 2〜5 のうち、時間のかかるものを先に始める --------------------------------------------------------

for resource in $SCALING_TARGETS; do
    log "2. 自動スケーリング ${resource} を消します"
    run aws application-autoscaling deregister-scalable-target --service-namespace ecs \
        --scalable-dimension ecs:service:DesiredCount --resource-id "$resource"
done
if [ -n "$ALARMS" ]; then
    log "2. CloudWatch アラームを消します"
    # shellcheck disable=SC2086  # 名前を複数の引数として渡す
    run aws cloudwatch delete-alarms --alarm-names $ALARMS
fi
for service in $SERVICES; do
    log "2. ECS のサービス ${service} を消します"
    run aws ecs delete-service --cluster "$CLUSTER" --service "$service" --force
done

if [ -n "$ALB_ARN" ]; then
    log "3. ALB ${ALB_NAME} を消します"
    run aws elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN"
fi

case "$DB_STATUS" in
none | deleting) ;;
*)
    log "4. RDS ${DB_ID} を消します（いまの状態: ${DB_STATUS}）"
    # 停止や起動の途中では消せないため、落ち着くまで待つ
    retry 'InvalidDBInstanceState' 1800 aws rds delete-db-instance --db-instance-identifier "$DB_ID" \
        --skip-final-snapshot --delete-automated-backups
    ;;
esac

NAT_LIVE=$(nat_ids "pending,available")
for id in $NAT_LIVE; do
    log "5. NAT Gateway ${id} を消します"
    run aws ec2 delete-nat-gateway --nat-gateway-id "$id"
done

# --- 2. ECS の残り --------------------------------------------------------------------------------

wait_empty "ECS のサービス" 900 live_services
if [ -n "$CLUSTER_LEFT" ]; then
    TASKS=$(running_tasks)
    for task in $TASKS; do
        run aws ecs stop-task --cluster "$CLUSTER" --task "$task"
    done
    log "2. ECS クラスター ${CLUSTER} を消します"
    retry 'ClusterContains|UpdateInProgress' 600 aws ecs delete-cluster --cluster "$CLUSTER"
fi
if [ -n "${TASK_DEFINITIONS}${TASK_DEFINITIONS_INACTIVE}" ]; then
    log "2. タスク定義を消します"
    for definition in $TASK_DEFINITIONS; do
        run aws ecs deregister-task-definition --task-definition "$definition"
    done
    # 1 回に 10 個まで
    # shellcheck disable=SC2086  # 名前を複数の引数として渡す
    printf '%s\n' $TASK_DEFINITIONS $TASK_DEFINITIONS_INACTIVE | xargs -n 10 >"${WORK}/definitions"
    while read -r definitions; do
        # shellcheck disable=SC2086
        run aws ecs delete-task-definitions --task-definitions $definitions
    done <"${WORK}/definitions"
fi

# --- 3. ターゲットグループ ----------------------------------------------------------------------------

if [ -n "$ALB_ARN" ]; then
    log "3. ALB が消えるのを待ちます"
    aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB_ARN"
fi
for name in $TARGET_GROUPS; do
    log "3. ターゲットグループ ${name} を消します"
    arn=$(target_group_arn "$name")
    retry 'ResourceInUse' 300 aws elbv2 delete-target-group --target-group-arn "$arn"
done

# --- 5. Elastic IP --------------------------------------------------------------------------------
# NAT Gateway が消えても、Elastic IP が外れるまで少しかかる

if [ -n "$NAT_IDS" ]; then
    log "5. NAT Gateway が消えるのを待ちます"
    # shellcheck disable=SC2086  # ID を複数の引数として渡す
    aws ec2 wait nat-gateway-deleted --nat-gateway-ids $NAT_IDS
fi
for allocation in $EIPS; do
    log "5. Elastic IP ${allocation} を解放します"
    retry 'InvalidIPAddress.InUse|AuthFailure' 300 aws ec2 release-address --allocation-id "$allocation"
done

# --- 4. RDS の残り ---------------------------------------------------------------------------------

if [ "$DB_STATUS" != "none" ]; then
    log "4. RDS が消えるのを待ちます（5〜15 分）"
    aws rds wait db-instance-deleted --db-instance-identifier "$DB_ID"
fi
if [ -n "$DB_SUBNETS_LEFT" ]; then
    log "4. DB サブネットグループ ${DB_SUBNET_GROUP} を消します"
    retry 'InvalidDBSubnetGroupStateFault|InvalidDBSubnetGroupState' 300 \
        aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP"
fi

# --- 6. VPC -----------------------------------------------------------------------------------------
# ALB・RDS・NAT Gateway・タスクのネットワークインターフェイスが無くなってから消す。
# 残っていれば、知らないものが VPC を使っているということなので、VPC には触れずに止まる

if [ -n "$VPC_ID" ]; then
    wait_empty "VPC の中のネットワークインターフェイス" 1200 vpc_interfaces
    log "6. VPC ${VPC_NAME} の中のものを消します"
    ENDPOINTS=$(vpc_endpoints)
    if [ -n "$ENDPOINTS" ]; then
        # shellcheck disable=SC2086  # ID を複数の引数として渡す
        run aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $ENDPOINTS
        wait_empty "VPC エンドポイント" 600 vpc_endpoints
    fi
    # ほかのグループのルールから参照されているものは消せないため、参照している側（db → api・web → alb）から消す
    ORDERED="kakeibo-sg-db kakeibo-sg-api kakeibo-sg-web kakeibo-sg-alb"
    for name in $SECURITY_GROUPS; do
        case " ${ORDERED} " in *" ${name} "*) ;; *) ORDERED="${name} ${ORDERED}" ;; esac
    done
    for name in $ORDERED; do
        group=$(lookup '' aws ec2 describe-security-groups \
            --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${name}" \
            --query 'SecurityGroups[].GroupId' --output text)
        [ -z "$group" ] || retry 'DependencyViolation' 300 aws ec2 delete-security-group --group-id "$group"
    done
    for id in $SUBNETS; do
        retry 'DependencyViolation' 300 aws ec2 delete-subnet --subnet-id "$id"
    done
    for id in $ROUTE_TABLES; do
        retry 'DependencyViolation' 300 aws ec2 delete-route-table --route-table-id "$id"
    done
    for id in $GATEWAYS; do
        retry 'DependencyViolation' 300 aws ec2 detach-internet-gateway --internet-gateway-id "$id" --vpc-id "$VPC_ID"
        run aws ec2 delete-internet-gateway --internet-gateway-id "$id"
    done
    log "6. VPC ${VPC_NAME} を消します"
    retry 'DependencyViolation' 300 aws ec2 delete-vpc --vpc-id "$VPC_ID"
fi

# --- 7. 証明書・Parameter Store・ログ・ECR ----------------------------------------------------------

for arn in $CERTIFICATES; do
    log "7. ACM の証明書 ${APP_HOST} を消します"
    # ALB が消えてから、使用中の扱いが外れるまで少しかかる
    retry 'ResourceInUseException' 900 aws acm delete-certificate --certificate-arn "$arn"
done
for name in $PARAMETERS; do
    log "7. Parameter Store ${name} を消します"
    run aws ssm delete-parameter --name "$name"
done
for name in $LOG_GROUPS; do
    log "7. ロググループ ${name} を消します"
    run aws logs delete-log-group --log-group-name "$name"
done
for name in $REPOSITORIES; do
    log "7. ECR ${name} をイメージごと消します"
    run aws ecr delete-repository --repository-name "$name" --force
done

# --- 8. IAM -----------------------------------------------------------------------------------------
# ロールを消す前に、管理ポリシーを外し、インラインポリシーを消す

for role in $ROLES; do
    log "8. IAM ロール ${role} を消します"
    policies=$(lookup '' aws iam list-attached-role-policies --role-name "$role" \
        --query 'AttachedPolicies[].PolicyArn' --output text)
    for arn in $policies; do
        run aws iam detach-role-policy --role-name "$role" --policy-arn "$arn"
    done
    policies=$(lookup '' aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text)
    for name in $policies; do
        run aws iam delete-role-policy --role-name "$role" --policy-name "$name"
    done
    run aws iam delete-role --role-name "$role"
done
if [ -n "$OIDC_LEFT" ] && [ -z "$OIDC_KEEP" ]; then
    log "8. OIDC プロバイダを消します"
    run aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN"
fi

# --- 結果 -------------------------------------------------------------------------------------------

echo
log "完了。残っていないことを確かめます:"
collect
print_state "まだある"
echo
if [ "$LEFT" = "0" ]; then
    echo "上の「残す」以外は、すべて消えました。"
else
    echo "${LEFT} 件残っています。数分たってから、もう一度実行してください。"
fi

# 名前の決め打ちから漏れたものを、タグで探す（IAM・Route 53 はこの一覧に出ない）
TAGGED=$(lookup '' aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=kakeibo \
    --query 'ResourceTagMappingList[].ResourceARN' --output text)
SNAPSHOTS=$(lookup 'NotFound' aws rds describe-db-snapshots --db-instance-identifier "$DB_ID" --snapshot-type manual \
    --query 'DBSnapshots[].DBSnapshotIdentifier' --output text)
if [ -n "${TAGGED}${SNAPSHOTS}" ]; then
    echo
    echo "Project=kakeibo のタグが付いたもの・手動のスナップショット（消した直後は、しばらく一覧に残ることがある）:"
    # shellcheck disable=SC2086  # 1 つずつ 1 行に出す
    printf '  %s\n' $TAGGED $SNAPSHOTS | mask_account
fi
[ "$LEFT" = "0" ]
