#!/usr/bin/env bash
#
# GitHub Actions が AWS にデプロイするときに使う IAM ロールを作る（Step 11）。
#
#   ./scripts/aws-github-role.sh           今の状態と付ける権限を表示し、確認してから作る
#   ./scripts/aws-github-role.sh --yes     確認を飛ばす
#   ./scripts/aws-github-role.sh --print   信頼ポリシーと権限のポリシーを表示するだけ（AWS に触れない。申請に添える用）
#
# 作るもの（あれば、権限だけ付け直す。何度実行してもよい）:
#   1. IAM の OIDC プロバイダ token.actions.githubusercontent.com
#      アカウントに 1 つしか作れない。共用のアカウントで既にあれば、変えずにそのまま使う
#   2. IAM ロール kakeibo-github-deploy
#      引き受けられるのは、このリポジトリの main ブランチで動くワークフローだけ。
#      できるのは、kakeibo のイメージの push と、kakeibo の ECS のサービスの入れ替えだけ
#      （RDS・NAT Gateway・IAM・Parameter Store・ALB の設定は変えられない）
#
# 長期のアクセスキーは作らない。GitHub Actions は、実行のたびに 1 時間だけ使える認証情報を受け取る。
set -euo pipefail

# shellcheck source=./aws-lib.sh
source "$(dirname "$0")/aws-lib.sh"

ROLE="kakeibo-github-deploy"
POLICY="kakeibo-github-deploy"
EXEC_ROLE="kakeibo-ecs-execution"
MIGRATE_FAMILY="kakeibo-migrate"
OIDC_HOST="token.actions.githubusercontent.com"
AUDIENCE="sts.amazonaws.com"

# トークンの sub（だれが動かしているか）。2026-07-15 より後に作ったリポジトリでは、名前の後ろに
# 変わらない数字の ID が付く（リポジトリを消して同じ名前で作られても、別のものと区別できる）。
# 確かめ方: gh api repos/e1lite/devcamp-kakeibo/actions/oidc/customization/sub の sub_claim_prefix
# main 以外のブランチ・プルリクエスト・environment を指定したジョブでは sub が変わるため、引き受けられない
SUBJECT="repo:e1lite@119770322/devcamp-kakeibo@1372983430:ref:refs/heads/main"

MODE="${1:-}"
case "$MODE" in
"" | --yes) require_aws ;;
--print) ACCOUNT_ID="<アカウント ID>" ;;
*)
    echo "使い方: $0 [--yes | --print]" >&2
    exit 2
    ;;
esac

PROVIDER_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_HOST}"

trust_policy() {
    cat <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "${PROVIDER_ARN}" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "${OIDC_HOST}:aud": "${AUDIENCE}",
          "${OIDC_HOST}:sub": "${SUBJECT}"
        }
      }
    }
  ]
}
JSON
}

# スクリプト ecr-push.sh・ecs-ready.sh・ecs-deploy.sh が呼ぶ API だけを許す。
# Resource が "*" のものは、AWS がリソースを絞れない（または、読み取りだけの）API
permission_policy() {
    local ecs="arn:aws:ecs:${AWS_REGION}:${ACCOUNT_ID}"
    cat <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EcrLogin",
      "Effect": "Allow",
      "Action": "ecr:GetAuthorizationToken",
      "Resource": "*"
    },
    {
      "Sid": "EcrPush",
      "Effect": "Allow",
      "Action": [
        "ecr:DescribeRepositories",
        "ecr:DescribeImages",
        "ecr:BatchCheckLayerAvailability",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer",
        "ecr:InitiateLayerUpload",
        "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload",
        "ecr:PutImage"
      ],
      "Resource": [
        "arn:aws:ecr:${AWS_REGION}:${ACCOUNT_ID}:repository/${API_REPO}",
        "arn:aws:ecr:${AWS_REGION}:${ACCOUNT_ID}:repository/${WEB_REPO}"
      ]
    },
    {
      "Sid": "EcsTaskDefinition",
      "Effect": "Allow",
      "Action": ["ecs:RegisterTaskDefinition", "ecs:TagResource"],
      "Resource": "${ecs}:task-definition/kakeibo-*"
    },
    {
      "Sid": "EcsRunMigration",
      "Effect": "Allow",
      "Action": "ecs:RunTask",
      "Resource": "${ecs}:task-definition/${MIGRATE_FAMILY}:*",
      "Condition": { "ArnEquals": { "ecs:cluster": "${ecs}:cluster/${CLUSTER}" } }
    },
    {
      "Sid": "EcsUpdateService",
      "Effect": "Allow",
      "Action": ["ecs:DescribeServices", "ecs:UpdateService"],
      "Resource": [
        "${ecs}:service/${CLUSTER}/${API_SERVICE}",
        "${ecs}:service/${CLUSTER}/${WEB_SERVICE}"
      ]
    },
    {
      "Sid": "EcsDescribeTasks",
      "Effect": "Allow",
      "Action": "ecs:DescribeTasks",
      "Resource": "${ecs}:task/${CLUSTER}/*"
    },
    {
      "Sid": "EcsListTasks",
      "Effect": "Allow",
      "Action": "ecs:ListTasks",
      "Resource": "*",
      "Condition": { "ArnEquals": { "ecs:cluster": "${ecs}:cluster/${CLUSTER}" } }
    },
    {
      "Sid": "PassExecutionRole",
      "Effect": "Allow",
      "Action": "iam:PassRole",
      "Resource": "arn:aws:iam::${ACCOUNT_ID}:role/${EXEC_ROLE}",
      "Condition": { "StringEquals": { "iam:PassedToService": "ecs-tasks.amazonaws.com" } }
    },
    {
      "Sid": "ReadMigrationLog",
      "Effect": "Allow",
      "Action": "logs:FilterLogEvents",
      "Resource": [
        "arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:/kakeibo/api",
        "arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:/kakeibo/api:*"
      ]
    },
    {
      "Sid": "ReadState",
      "Effect": "Allow",
      "Action": [
        "ec2:DescribeSubnets",
        "ec2:DescribeSecurityGroups",
        "ec2:DescribeNatGateways",
        "elasticloadbalancing:DescribeTargetGroups",
        "elasticloadbalancing:DescribeTargetHealth",
        "rds:DescribeDBInstances"
      ],
      "Resource": "*"
    }
  ]
}
JSON
}

if [ "$MODE" = "--print" ]; then
    echo "# 信頼ポリシー（だれが引き受けられるか）"
    trust_policy
    echo
    echo "# 権限のポリシー（何ができるか）"
    permission_policy
    exit 0
fi

# --- 今の状態 ---------------------------------------------------------------------------------

# exists_or_die LABEL COMMAND... — あれば 0、無ければ 1。認証切れ・権限不足で調べられないときは止める
exists_or_die() {
    local label=$1 err
    shift
    if err=$("$@" 2>&1 >/dev/null); then
        return 0
    fi
    case "$err" in
    *NoSuchEntity*) return 1 ;;
    *) die "${label} を調べられません: $(printf '%s' "$err" | mask_account)" ;;
    esac
}

status_line() { printf '  %-52s %s\n' "$1" "$2"; }

PROVIDER_EXISTS=false
ROLE_EXISTS=false
if exists_or_die "OIDC プロバイダ" aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN"; then
    PROVIDER_EXISTS=true
    # 共用のアカウントで他の人が作ったものかもしれないため、足りなくても書き換えない
    audiences=$(aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" \
        --query 'ClientIDList' --output text)
    grep -qw -- "$AUDIENCE" <<<"$audiences" ||
        die "既にある OIDC プロバイダの対象者（audience）に ${AUDIENCE} がありません。アカウントの管理者に相談してください"
fi
if exists_or_die "IAM ロール ${ROLE}" aws iam get-role --role-name "$ROLE"; then ROLE_EXISTS=true; fi
exists_or_die "IAM ロール ${EXEC_ROLE}" aws iam get-role --role-name "$EXEC_ROLE" ||
    die "IAM ロール ${EXEC_ROLE} がありません。先に ./scripts/aws-setup.sh を実行してください"

echo "アカウント: ************ / リージョン: ${AWS_REGION}"
echo
echo "今の状態と、これからすること:"
if $PROVIDER_EXISTS; then status_line "1. OIDC プロバイダ ${OIDC_HOST}" "あり（変えずに使う）"; else status_line "1. OIDC プロバイダ ${OIDC_HOST}" "→ 作る（アカウント全体で 1 つ）"; fi
if $ROLE_EXISTS; then status_line "2. IAM ロール ${ROLE}" "あり（信頼と権限を付け直す）"; else status_line "2. IAM ロール ${ROLE}" "→ 作る"; fi
echo
echo "引き受けられるもの: ${SUBJECT}"
echo "できること:         ECR（${API_REPO}・${WEB_REPO}）への push、ECS（${CLUSTER}）の ${API_SERVICE}・${WEB_SERVICE} の入れ替え、マイグレーションの実行"
echo "ポリシーの全文:     $0 --print"
echo
echo "共用のアカウントに IAM のロールと OIDC プロバイダを作ります。アカウントの管理者の了承を得てから進めてください。"

if [ "$MODE" != "--yes" ]; then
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

# --- 作る -------------------------------------------------------------------------------------

if ! $PROVIDER_EXISTS; then
    log "1. OIDC プロバイダを作ります"
    # サムプリントは省く（IAM が自分で取得する）
    aws iam create-open-id-connect-provider --url "https://${OIDC_HOST}" \
        --client-id-list "$AUDIENCE" --tags Key=Project,Value=kakeibo >/dev/null
fi

if $ROLE_EXISTS; then
    log "2. ${ROLE} の信頼ポリシーを付け直します"
    aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "$(trust_policy)"
else
    log "2. IAM ロール ${ROLE} を作ります"
    aws iam create-role --role-name "$ROLE" \
        --description "GitHub Actions (e1lite/devcamp-kakeibo, main) deploys kakeibo to ECR and ECS" \
        --assume-role-policy-document "$(trust_policy)" \
        --max-session-duration 3600 \
        --tags Key=Project,Value=kakeibo >/dev/null
fi
log "2. ${ROLE} に権限を付けます"
aws iam put-role-policy --role-name "$ROLE" --policy-name "$POLICY" --policy-document "$(permission_policy)"

echo
log "完了。次に、GitHub の Secrets にアカウント ID を登録する（値は画面に出ない）:"
echo "  aws sts get-caller-identity --query Account --output text | gh secret set AWS_ACCOUNT_ID --repo e1lite/devcamp-kakeibo"
