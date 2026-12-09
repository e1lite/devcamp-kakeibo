#!/usr/bin/env bash
#
# Step 8 の EC2 の構成でだけ使っていたリソースを消す（Step 10 で ECS に置き換えたため）。
# ECS で動いていることを確かめてから実行する。消したものは戻せない。
#
#   ./scripts/aws-cleanup-step8.sh          今の状態を表示し、delete と入力したら消す
#   ./scripts/aws-cleanup-step8.sh --yes    確認を飛ばす
#
# 消すもの（無ければ飛ばす。何度実行してもよい）:
#   1. Auto Scaling グループ kakeibo-asg-api・kakeibo-asg-web（残っているインスタンスも終了する。
#      ターゲット追跡のポリシーと、その CloudWatch アラームも一緒に消える）
#   2. 起動テンプレート kakeibo-lt-api・kakeibo-lt-web
#   3. ターゲットグループ kakeibo-tg-api・kakeibo-tg-web（インスタンスの型。ECS の -ip は消さない）
#   4. S3 バケット kakeibo-artifacts-<アカウント ID>（Step 8 の成果物。中身ごと）
#   5. IAM ロール kakeibo-api-ec2・kakeibo-web-ec2（インスタンスプロファイルとポリシーも）
#
# 次のときは、何も消さずに止まる: 古いターゲットグループがまだ ALB のルールから使われている・
# 型が instance でない・S3 バケットのバージョニングが有効（古い版まで消す処理は持たない）
#
# 消さないもの: VPC・サブネット・ルートテーブル・セキュリティグループ・ALB・RDS・Parameter Store・
# ロググループ・S3 のゲートウェイエンドポイント（どれも ECS の構成で使い続ける）。
# リポジトリの deploy/userdata-*.sh・deploy/migrate.sh・scripts/build-release.sh も Step 8 の提出物から
# 参照しているため残す。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

ASGS="kakeibo-asg-api kakeibo-asg-web"
LAUNCH_TEMPLATES="kakeibo-lt-api kakeibo-lt-web"
OLD_TARGET_GROUPS="kakeibo-tg-api kakeibo-tg-web"
EC2_ROLES="kakeibo-api-ec2 kakeibo-web-ec2"

ASSUME_YES=false
[ "${1:-}" = "--yes" ] && ASSUME_YES=true

require_aws
BUCKET="kakeibo-artifacts-${ACCOUNT_ID}"
BUCKET_LABEL="kakeibo-artifacts-<アカウント ID>"

# --- 今の状態を調べる -------------------------------------------------------------------------

# asg_state NAME — 「希望の数<TAB>インスタンスの数」。無ければ None
asg_state() {
    aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$1" \
        --query 'AutoScalingGroups[0].[DesiredCapacity, length(Instances)]' --output text
}
launch_template_id() {
    aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$1" \
        --query 'LaunchTemplates[0].LaunchTemplateId' --output text
}
# target_group_state NAME — 「ARN<TAB>型<TAB>使っているロードバランサーの数」。無ければ空
target_group_state() {
    aws elbv2 describe-target-groups --names "$1" \
        --query 'TargetGroups[0].[TargetGroupArn, TargetType, length(LoadBalancerArns)]' \
        --output text 2>/dev/null || true
}
bucket_exists() { aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; }
role_exists() { aws iam get-role --role-name "$1" >/dev/null 2>&1; }

status_line() { printf '  %-44s %s\n' "$1" "$2"; }
none() { [ -z "$1" ] || [ "$1" = "None" ]; }

echo "アカウント: ************ / リージョン: ${AWS_REGION}"
echo
echo "今の状態と、これから消すもの:"
for asg in $ASGS; do
    state=$(asg_state "$asg")
    if none "$state"; then
        status_line "1. Auto Scaling グループ ${asg}" "無し"
    else
        status_line "1. Auto Scaling グループ ${asg}" "あり（希望 $(cut -f1 <<<"$state")・インスタンス $(cut -f2 <<<"$state") 台）→ 消す"
    fi
done
for lt in $LAUNCH_TEMPLATES; do
    if none "$(launch_template_id "$lt")"; then
        status_line "2. 起動テンプレート ${lt}" "無し"
    else
        status_line "2. 起動テンプレート ${lt}" "あり → 消す"
    fi
done
for tg in $OLD_TARGET_GROUPS; do
    state=$(target_group_state "$tg")
    if none "$state"; then
        status_line "3. ターゲットグループ ${tg}" "無し"
        continue
    fi
    type=$(cut -f2 <<<"$state")
    lbs=$(cut -f3 <<<"$state")
    # 念のため: ECS の IP 型や、まだ ALB から転送されているものは消さない
    [ "$type" = "instance" ] || die "${tg} の型が instance ではありません（${type}）。名前を確かめてください"
    [ "$lbs" = "0" ] || die "${tg} はまだ ALB のルールから使われています。先に ./scripts/aws-setup.sh でルールを替えてください"
    status_line "3. ターゲットグループ ${tg}" "あり（instance 型、ALB からは未使用）→ 消す"
done
if bucket_exists; then
    versioning=$(aws s3api get-bucket-versioning --bucket "$BUCKET" --query 'Status' --output text)
    # Step 8 では既定（バージョニング無し）で作った。有効なら古い版も消す必要があるため、何も消さずに止める
    none "$versioning" ||
        die "S3 ${BUCKET_LABEL} のバージョニングが ${versioning} です。コンソールでバケットを「空にする」してから再実行してください"
    objects=$(aws s3api list-objects-v2 --bucket "$BUCKET" --query 'length(Contents || `[]`)' --output text)
    status_line "4. S3 ${BUCKET_LABEL}" "あり（オブジェクト ${objects} 個）→ 中身ごと消す"
else
    status_line "4. S3 ${BUCKET_LABEL}" "無し"
fi
for role in $EC2_ROLES; do
    if role_exists "$role"; then
        attached=$(aws iam list-attached-role-policies --role-name "$role" --query 'length(AttachedPolicies)' --output text)
        inline=$(aws iam list-role-policies --role-name "$role" --query 'length(PolicyNames)' --output text)
        status_line "5. IAM ロール ${role}" "あり（管理ポリシー ${attached}・インライン ${inline}）→ 消す"
    else
        status_line "5. IAM ロール ${role}" "無し"
    fi
done
running=$(aws ecs describe-services --cluster "$CLUSTER" --services "$API_SERVICE" "$WEB_SERVICE" \
    --query 'services[].[serviceName, to_string(runningCount)]' --output text 2>/dev/null | tr '\t\n' ': ' || true)
status_line "（参考）ECS で実行中のタスク" "${running:-サービスが見つかりません}"
echo
echo "消さないもの: VPC・セキュリティグループ・ALB・RDS・Parameter Store・ロググループ（ECS で使う）"
echo

if [ "$ASSUME_YES" != "true" ]; then
    echo "消したものは戻せません。ECS で動いていることを確かめてから進めてください。"
    read -r -p "消すなら delete と入力: " answer
    if [ "$answer" != "delete" ]; then
        echo "やめました"
        exit 0
    fi
    recheck_aws
fi

# --- 1. Auto Scaling グループ ------------------------------------------------------------------
# ターゲットグループは Auto Scaling グループから外れるまで消せないため、先に消して、無くなるまで待つ

for asg in $ASGS; do
    if ! none "$(asg_state "$asg")"; then
        log "1. Auto Scaling グループ ${asg} を消します（インスタンスがあれば終了する）"
        aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$asg" --force-delete
    fi
done
for asg in $ASGS; do
    waited=0
    while ! none "$(asg_state "$asg")"; do
        [ "$waited" -lt 600 ] || die "${asg} が 10 分たっても消えません。コンソールの「アクティビティ」を確かめてください"
        [ "$waited" -eq 0 ] && log "1. ${asg} が消えるのを待ちます（数分）"
        sleep 10
        waited=$((waited + 10))
    done
done

# --- 2. 起動テンプレート ----------------------------------------------------------------------------

for lt in $LAUNCH_TEMPLATES; do
    if ! none "$(launch_template_id "$lt")"; then
        log "2. 起動テンプレート ${lt} を消します"
        aws ec2 delete-launch-template --launch-template-name "$lt" >/dev/null
    fi
done

# --- 3. ターゲットグループ（インスタンスの型） ------------------------------------------------------

for tg in $OLD_TARGET_GROUPS; do
    state=$(target_group_state "$tg")
    if ! none "$state"; then
        log "3. ターゲットグループ ${tg} を消します"
        aws elbv2 delete-target-group --target-group-arn "$(cut -f1 <<<"$state")"
    fi
done

# --- 4. S3 バケット -------------------------------------------------------------------------------

if bucket_exists; then
    log "4. S3 ${BUCKET_LABEL} を中身ごと消します"
    aws s3 rb "s3://${BUCKET}" --force >/dev/null
fi

# --- 5. IAM ロール ---------------------------------------------------------------------------------
# ロールを消す前に、管理ポリシーを外し、インラインポリシーとインスタンスプロファイルを消す

for role in $EC2_ROLES; do
    role_exists "$role" || continue
    log "5. IAM ロール ${role} を消します"
    for arn in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
        aws iam detach-role-policy --role-name "$role" --policy-arn "$arn"
    done
    for name in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text); do
        aws iam delete-role-policy --role-name "$role" --policy-name "$name"
    done
    for profile in $(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
        aws iam remove-role-from-instance-profile --instance-profile-name "$profile" --role-name "$role"
        aws iam delete-instance-profile --instance-profile-name "$profile"
    done
    aws iam delete-role --role-name "$role"
done

# --- 結果 -------------------------------------------------------------------------------------------

echo
log "完了。残っていないことを確かめます:"
left=0
still() {
    status_line "$1" "まだある"
    left=1
}
for asg in $ASGS; do
    if ! none "$(asg_state "$asg")"; then still "$asg"; fi
done
for lt in $LAUNCH_TEMPLATES; do
    if ! none "$(launch_template_id "$lt")"; then still "$lt"; fi
done
for tg in $OLD_TARGET_GROUPS; do
    if ! none "$(target_group_state "$tg")"; then still "$tg"; fi
done
if bucket_exists; then still "$BUCKET_LABEL"; fi
for role in $EC2_ROLES; do
    if role_exists "$role"; then still "$role"; fi
done
alarms=$(aws cloudwatch describe-alarms --alarm-name-prefix "TargetTracking-kakeibo-asg-" \
    --query 'length(MetricAlarms)' --output text)
status_line "Step 8 のターゲット追跡のアラーム" "${alarms} 個"
if [ "$left" = "0" ]; then
    status_line "Step 8 の EC2 のリソース" "すべて消えました"
fi
echo
log "ECS のターゲットグループ（-ip）と ALB のルールはそのまま:"
aws elbv2 describe-target-groups --names "$API_TARGET_GROUP" "$WEB_TARGET_GROUP" \
    --query 'TargetGroups[].{name:TargetGroupName,type:TargetType,port:Port}' --output table
