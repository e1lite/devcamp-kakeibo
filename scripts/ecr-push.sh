#!/usr/bin/env bash
#
# API とフロントのイメージを Arm（linux/arm64）で作り、ECR に push する（Step 10）。
#
#   ./scripts/ecr-push.sh
#
# - タグは git のコミットの短いハッシュ（例: 24c89d5a1b2c）。backend/ か frontend/ にコミットしていない
#   変更があると止まる。同じタグのイメージが ECR に既にあれば、作り直さずに飛ばす
#   （リポジトリはタグの上書きを禁止している）
# - ECR のリポジトリ（kakeibo-api・kakeibo-web）が無ければ作る（タグの上書き禁止・push 時のスキャン・
#   古いイメージを消すライフサイクルポリシー）
# - API の /health の version には、このタグが出る
#
# 前提: Docker Desktop が起動していること、AWS CLI の認証が通ること（aws sts get-caller-identity）。
# 続けて ./scripts/ecs-deploy.sh を実行すると、このタグで ECS に配る。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

require_aws
TAG=$(image_tag)
docker info >/dev/null 2>&1 || die "Docker が動いていません（Docker Desktop を起動してください）"

# ensure_repo NAME — ECR のリポジトリが無ければ作る
ensure_repo() {
    local name=$1
    if aws ecr describe-repositories --repository-names "$name" >/dev/null 2>&1; then
        return 0
    fi
    log "ECR のリポジトリ ${name} を作ります"
    aws ecr create-repository --repository-name "$name" \
        --image-tag-mutability IMMUTABLE \
        --image-scanning-configuration scanOnPush=true \
        --encryption-configuration encryptionType=AES256 \
        --tags Key=Project,Value=kakeibo >/dev/null
    aws ecr put-lifecycle-policy --repository-name "$name" \
        --lifecycle-policy-text "file://${TASKDEF_DIR}/ecr-lifecycle-policy.json" >/dev/null
}

# build_and_push REPO CONTEXT — イメージを作って push する（既にあれば飛ばす）
build_and_push() {
    local repo=$1 context=$2
    local image="${REGISTRY}/${repo}:${TAG}"
    if image_exists "$repo" "$TAG"; then
        log "${repo}:${TAG} は ECR に既にあるため飛ばします"
        return 0
    fi
    log "${repo}:${TAG} を作ります（linux/arm64）"
    # --provenance=false: 来歴証明（attestation）を付けない。付けると 1 回の push が
    # 「タグ付きのインデックス＋タグ無しのイメージ＋タグ無しの証明」の 3 つになり、
    # ライフサイクルポリシーの「10 個残す」が実質 3 版ぶんになってしまう
    docker build --platform linux/arm64 --provenance=false --build-arg "VERSION=${TAG}" -t "$image" "${REPO_ROOT}/${context}"
    log "${repo}:${TAG} を push します"
    docker push "$image"
}

log "アカウント: ${ACCOUNT_ID} / リージョン: ${AWS_REGION} / タグ: ${TAG}"
ensure_repo "$API_REPO"
ensure_repo "$WEB_REPO"

log "ECR にログインします"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"

build_and_push "$API_REPO" backend
build_and_push "$WEB_REPO" frontend

echo
log "ECR のイメージ（新しい順に 3 つずつ。サイズは圧縮後のバイト数）"
for repo in "$API_REPO" "$WEB_REPO"; do
    aws ecr describe-images --repository-name "$repo" \
        --query 'reverse(sort_by(imageDetails,&imagePushedAt))[:3].{repository:repositoryName,tag:imageTags[0],pushedAt:imagePushedAt,bytes:imageSizeInBytes}' \
        --output table
done

echo
log "完了。次は ECS に配る:  ./scripts/ecs-deploy.sh ${TAG}"
