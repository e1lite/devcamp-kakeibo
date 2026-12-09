#!/usr/bin/env bash
#
# Step 10（ECS）のスクリプトの共通の設定と処理。各スクリプトから source して使う。
# AWS CLI v2 と、PoC 環境のアカウントの認証情報（aws sts get-caller-identity が通ること）が要る。
#
# 名前は docs/step10-container.md と合わせる。変えるときは両方を直す。

AWS_REGION="${AWS_REGION:-ap-northeast-1}"
export AWS_REGION
# ページャー（less）で止まらないようにする
export AWS_PAGER=""

CLUSTER="kakeibo-cluster"
APP_URL="https://app.autokakeibo.com"

# サービス名・ECR のリポジトリ名・ターゲットグループ名（サービスごと）
API_SERVICE="kakeibo-api"
WEB_SERVICE="kakeibo-web"
API_REPO="kakeibo-api"
WEB_REPO="kakeibo-web"
API_TARGET_GROUP="kakeibo-tg-api-ip"
WEB_TARGET_GROUP="kakeibo-tg-web-ip"

# タスクを置くサブネット（プライベート（アプリ））とセキュリティグループの名前（Step 8 で作ったもの）
APP_SUBNET_NAMES="kakeibo-app-a,kakeibo-app-c"
API_SECURITY_GROUP="kakeibo-sg-api"
WEB_SECURITY_GROUP="kakeibo-sg-web"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TASKDEF_DIR="${REPO_ROOT}/deploy/ecs"

log() { echo "[$(date '+%H:%M:%S')] $*"; }
die() {
    echo "ERROR: $*" >&2
    exit 1
}

# require_aws — AWS CLI があり、認証が通ることを確かめ、ACCOUNT_ID・REGISTRY を決める
require_aws() {
    command -v aws >/dev/null 2>&1 || die "AWS CLI がありません（brew install awscli）"
    ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) ||
        die "AWS の認証が通りません。aws sts get-caller-identity が成功する状態にしてください（docs/zh/step10-guide.md の 0-1）"
    REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
}

# recheck_aws — 確認の入力を待つ間に、認証が切れていないか確かめる（aws login の認証は 1 時間ほどで切れる）。
# 確認の直後に呼ぶ。切れたまま進むと、調べるコマンドが次々に失敗して途中で止まる
recheck_aws() {
    aws sts get-caller-identity >/dev/null 2>&1 ||
        die "確認を待つ間に AWS の認証が切れました。まだ何も変えていません。aws login --region ${AWS_REGION} のあと、もう一度実行してください"
}

# image_tag — イメージのタグ（git のコミットの短いハッシュ）。backend/ か frontend/ に
# コミットしていない変更があれば止める（タグとコミットが対応しなくなるため）
image_tag() {
    if [ -n "$(git -C "$REPO_ROOT" status --porcelain -- backend frontend)" ]; then
        die "backend/ か frontend/ にコミットしていない変更があります。コミットしてから実行してください"
    fi
    git -C "$REPO_ROOT" rev-parse --short=12 HEAD
}

# image_exists REPO TAG — ECR にそのタグのイメージがあれば 0
image_exists() {
    aws ecr describe-images --repository-name "$1" --image-ids "imageTag=$2" >/dev/null 2>&1
}

# app_subnet_ids — プライベート（アプリ）のサブネットの ID（カンマ区切り）
app_subnet_ids() {
    local ids
    ids=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=${APP_SUBNET_NAMES}" \
        --query 'Subnets[].SubnetId' --output text | tr '\t' ',')
    [ "$(tr ',' '\n' <<<"$ids" | grep -c .)" = "2" ] ||
        die "サブネット ${APP_SUBNET_NAMES} が 2 つ見つかりません（見つかったもの: ${ids:-なし}）"
    echo "$ids"
}

# security_group_id NAME — セキュリティグループの ID
security_group_id() {
    local id
    id=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$1" \
        --query 'SecurityGroups[0].GroupId' --output text)
    [ -n "$id" ] && [ "$id" != "None" ] || die "セキュリティグループ $1 が見つかりません"
    echo "$id"
}

# target_group_arn NAME — ターゲットグループの ARN
target_group_arn() {
    aws elbv2 describe-target-groups --names "$1" \
        --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null ||
        die "ターゲットグループ $1 が見つかりません（docs/zh/step10-guide.md の 3-3）"
}

# service_exists SERVICE — クラスターに、動いている（ACTIVE の）サービスがあれば 0。サービスかクラスターが無ければ 1。
# 認証切れ・権限不足で調べられないときは止める（「無い」と取り違えて、飛ばしたり作り直したりしないため）
service_exists() {
    local count err
    if count=$(aws ecs describe-services --cluster "$CLUSTER" --services "$1" \
        --query "length(services[?status=='ACTIVE'])" --output text 2>/dev/null); then
        [ "$count" = "1" ]
        return
    fi
    err=$(aws ecs describe-services --cluster "$CLUSTER" --services "$1" 2>&1 >/dev/null) || true
    case "$err" in
    *ClusterNotFoundException*) return 1 ;;
    *) die "サービス $1 を調べられません: $(printf '%s' "$err" | mask_account)" ;;
    esac
}

# rds_status DB_ID — RDS の状態（available・stopped など）。無ければ none。
# 調べられないとき（認証切れ・権限不足）は止める（service_exists と同じ理由）
rds_status() {
    local state err
    if state=$(aws rds describe-db-instances --db-instance-identifier "$1" \
        --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null); then
        echo "$state"
        return
    fi
    err=$(aws rds describe-db-instances --db-instance-identifier "$1" 2>&1 >/dev/null) || true
    case "$err" in
    *DBInstanceNotFound*) echo "none" ;;
    *) die "RDS $1 を調べられません: $(printf '%s' "$err" | mask_account)" ;;
    esac
}

# render_taskdef FILE TAG — タスク定義のひな形の __ACCOUNT_ID__・__REGION__・__IMAGE_TAG__ を置き換えて出力する
render_taskdef() {
    sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" \
        -e "s/__REGION__/${AWS_REGION}/g" \
        -e "s/__IMAGE_TAG__/$2/g" \
        "$1"
}

# mask_account — 表示の中のアカウント ID を「*」12 個に替える。出力を提出物に貼るため。
# 桁数を変えないので、--output table の罫線はずれない
mask_account() {
    sed "s/${ACCOUNT_ID:-ACCOUNT_ID_UNSET}/************/g"
}

# show_services — 2 つのサービスの状態（希望数・実行中・タスク定義）を表示する
show_services() {
    aws ecs describe-services --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE" \
        --query 'services[].{service:serviceName,status:status,desired:desiredCount,running:runningCount,pending:pendingCount,taskDefinition:taskDefinition}' \
        --output table | mask_account
}

# show_tasks SERVICE — サービスのタスクを、AZ・状態・ヘルスチェックの結果とあわせて表示する
show_tasks() {
    local arns
    arns=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$1" --query 'taskArns' --output text)
    if [ -z "$arns" ] || [ "$arns" = "None" ]; then
        echo "（$1 のタスクはありません）"
        return 0
    fi
    # shellcheck disable=SC2086  # タスクの ARN を複数の引数として渡す
    aws ecs describe-tasks --cluster "$CLUSTER" --tasks $arns \
        --query 'tasks[].{az:availabilityZone,status:lastStatus,health:healthStatus,startedAt:startedAt,taskDefinition:taskDefinitionArn}' \
        --output table | mask_account
}

# show_targets TARGET_GROUP — ターゲットグループに登録されたタスク（IP）と、ALB のヘルスチェックの結果
show_targets() {
    local arn
    arn=$(target_group_arn "$1")
    aws elbv2 describe-target-health --target-group-arn "$arn" \
        --query 'TargetHealthDescriptions[].{ip:Target.Id,port:Target.Port,az:Target.AvailabilityZone,state:TargetHealth.State}' \
        --output table
}
