# Step 11 CI/CD パイプラインの設計

種別：**生きた文書**（パイプラインを変えたら更新する）

GitHub Actions で、静的解析 → 自動テスト → イメージのビルドと push → ECS へのデプロイ → 公開 URL の疎通確認を自動で行う。
ワークフローは [.github/workflows/ci-cd.yml](../.github/workflows/ci-cd.yml) の 1 つ。

## 1. 全体の流れ

```mermaid
flowchart LR
    PR["プルリクエスト"] --> CHECK
    PUSH["main への push<br>（PR のマージ）"] --> CHECK
    RB["手動実行<br>image_tag を指定"] -->|切り戻し| DEPLOY

    subgraph CHECK["1. 静的解析と自動テスト（並列）"]
        BE["backend<br>go vet・golangci-lint<br>マイグレーション・go test"]
        FE["frontend<br>tsc・ESLint・Vitest"]
        SC["scripts<br>ShellCheck・actionlint"]
    end

    CHECK -->|main だけ| BUILD["2. build<br>linux/arm64 のイメージを作り<br>ECR へ push"]
    BUILD --> DEPLOY["3. deploy<br>環境が動いているか確認<br>→ マイグレーション<br>→ サービスの入れ替え<br>→ 公開 URL の疎通確認"]
```

| きっかけ | 静的解析・テスト | ビルド・push | デプロイ |
|---|---|---|---|
| プルリクエスト | ○ | — | — |
| main への push | ○ | ○ | ○ |
| main への push（`docs/`・`*.md` だけの変更） | — | — | — |
| 手動実行 | ○ | ○ | ○ |
| 手動実行（`image_tag` を指定） | — | — | ○（指定した版へ切り戻す） |

前の段が失敗すると、次の段には進まない。

## 2. 各ジョブ

| ジョブ | 実行環境 | すること |
|---|---|---|
| `backend` | ubuntu-24.04 | `go vet` → `golangci-lint` → 空の PostgreSQL 17 にマイグレーション → `go test`（統合テストを含む）。Step 3 の `make check` と同じ内容 |
| `frontend` | ubuntu-24.04 | `npm ci` → `tsc` → ESLint → Vitest。Step 6 の `npm run check` と同じ内容 |
| `scripts` | ubuntu-24.04 | デプロイに使うシェルスクリプト（ShellCheck）と、ワークフロー自身（actionlint） |
| `build` | ubuntu-24.04-arm | [ecr-push.sh](../scripts/ecr-push.sh)。タグはコミットの先頭 12 文字 |
| `deploy` | ubuntu-24.04 | [ecs-ready.sh](../scripts/ecs-ready.sh) → [ecs-deploy.sh](../scripts/ecs-deploy.sh) → [smoke-test.sh](../scripts/smoke-test.sh) |

## 3. 設計の判断

| 判断 | 理由 |
|---|---|
| Step 10 のスクリプトを、そのまま GitHub Actions から呼ぶ | 手元からのデプロイと自動のデプロイが同じ手順になる。ワークフローに AWS のコマンドを書き直すと、2 つの手順がずれていく |
| ビルドは Arm の実行環境で行う | ECS のタスクが Arm（Graviton）のため。x86 の実行環境では、フロントのビルドをエミュレーションで動かすことになり遅い。公開リポジトリでは Arm も無料 |
| API とフロントを、同じコミットのタグでまとめて配る | どちらか片方だけ古い、という組み合わせを作らない。`/health` の `version` を見れば、両方の版が分かる |
| デプロイは同時に 1 つ、途中で止めない | マイグレーションやサービスの入れ替えの途中で止まると、中途半端な状態が残る |
| アクションはコミットの SHA で固定する | タグは後から付け替えられる。デプロイの権限を持つジョブで、知らないうちに中身が変わらないようにする |
| 環境を止めているときは、配らずに警告を出す | 費用を抑えるため、普段は [aws-pause.sh](../scripts/aws-pause.sh) で止めている。毎回失敗にすると、本当の失敗が埋もれる。イメージは ECR に入るため、起動したあと手動で実行すれば配れる |
| ECS の自動の切り戻しを、失敗として扱う | 新しいタスクが起動できないと ECS は前の版に戻し、サービスは「安定」する。待つだけでは成功に見えるため、動いているタスク定義が配ろうとしたものかを確かめる |

## 4. AWS の認証と権限

長期のアクセスキーは作らない。GitHub が実行ごとに発行する OIDC のトークンを AWS に渡し、1 時間だけ使える認証情報を受け取る。
ロールは [scripts/aws-github-role.sh](../scripts/aws-github-role.sh) で作る（`--print` でポリシーの全文を表示できる）。

### だれが引き受けられるか（信頼ポリシー）

| 条件 | 値 |
|---|---|
| `aud` | `sts.amazonaws.com` |
| `sub` | `repo:e1lite@119770322/devcamp-kakeibo@1372983430:ref:refs/heads/main` |

`sub` を完全一致で比べるため、他のリポジトリ・main 以外のブランチ・プルリクエスト（フォークを含む）からは引き受けられない。
名前の後ろの数字は、GitHub が 2026-07-15 より後に作られたリポジトリに付ける、変わらない ID（[GitHub の説明](https://docs.github.com/en/actions/reference/security/oidc)）。
数字の無い書き方（`repo:e1lite/devcamp-kakeibo:ref:...`）では一致しない。

### 何ができるか（権限のポリシー）

| 対象 | できること |
|---|---|
| ECR の `kakeibo-api`・`kakeibo-web` | イメージの push と参照 |
| ECS の `kakeibo-*` のタスク定義 | 登録 |
| ECS の `kakeibo-cluster` | `kakeibo-migrate` の実行、`kakeibo-api`・`kakeibo-web` の入れ替え |
| `kakeibo-ecs-execution` | ECS のタスクに渡すこと（`iam:PassRole`） |
| `/kakeibo/api` のログ | 読み取り（マイグレーションの結果を表示する） |
| サブネット・セキュリティグループ・NAT Gateway・ターゲットグループ・RDS | 状態の参照だけ |

RDS・NAT Gateway・ALB・IAM の変更と、Parameter Store の値の読み取りはできない。それらは、手元から実行する `aws-setup.sh` の役割として分ける。

ただし、次の経路は残る。登録するタスク定義には任意のイメージと秘密情報の参照を書けるため、main に悪意のあるコードが入れば、タスクの中から秘密情報を読める。main に入るものを確かめること（6 章）が、この経路の守りになる。

### 公開リポジトリでの扱い

- アカウント ID は Secrets の `AWS_ACCOUNT_ID` に置く。ログの中でも `***` になる
- プルリクエストのジョブには `id-token` の権限も Secrets も渡さない
- ワークフローの既定の権限は、リポジトリの読み取りだけ

## 5. デプロイ方式

**ECS のローリング更新**（最小 100%・最大 200%、サーキットブレーカーあり）を使う。Blue/Green デプロイメントは採用していない。

| 観点 | ローリング更新（採用） | Blue/Green |
|---|---|---|
| 無停止 | できる。新しいタスクが ALB のヘルスチェックに通ってから、古いタスクを止める | できる |
| 新旧の混在 | 入れ替えの数分間、両方の版が応答する | 一度に切り替わる |
| 失敗したとき | 起動できなければ、ECS が自動で前の版に戻す | 同じ |
| 切り替えたあとの切り戻し | 前のタグでもう一度デプロイする（数分） | 古い環境が残っている間は、すぐに戻せる |
| 追加で要るもの | なし | ターゲットグループが倍、ALB のルールを ECS が書き換えるためのロール、切り替えの間のタスク 2 倍 |

このサービスは利用者が少なく、普段は止めている。切り戻しが数分で済めば足りるため、構成を増やさないほうを選んだ。
切り替える前に本番と同じ環境で確かめたくなったら、Blue/Green を検討する。

### 切り戻しの手順

Actions の「CI/CD」→「Run workflow」で、`image_tag` に戻したい版（コミットの先頭 12 文字）を入れる。ECR には新しい順に 10 個のイメージが残っている。

切り戻しでは**マイグレーションを流さない**。DB は新しい版のまま、アプリだけを戻す。このため、また、ローリング更新では新旧の版が同時に動くため、マイグレーションは**1 つ前の版のアプリでも動く形**で書く（列は先に足し、使わなくなった列は次の版で消す）。

## 6. main ブランチの保護

設定は [.github/rulesets/main.json](../.github/rulesets/main.json)（GitHub のルールセット）。

| ルール | 理由 |
|---|---|
| 直接の push を禁止し、プルリクエストを必須にする | main への push がそのまま本番に出るため |
| `backend`・`frontend`・`scripts` の成功を必須にする | 検査に通らないものを main に入れない |
| main の最新を取り込んでからマージする | 別々には通っていた変更が、合わさって壊れるのを防ぐ |
| 指摘のスレッドをすべて解決してからマージする | 見落としを防ぐ |
| 強制 push とブランチの削除を禁止する | 履歴とデプロイした版の対応を守る |
| 承認の必要数は **0** | 一人で開発しており、GitHub では自分の PR を自分で承認できないため。チームで使うときは 1 以上にする |

管理者も例外にしていない。

## 7. 初回の準備

1. AWS のアカウントの管理者に、OIDC プロバイダとロールを作ってよいか確認する（`./scripts/aws-github-role.sh --print` の出力を添える）
2. `./scripts/aws-github-role.sh` でロールを作る
3. Secrets に `AWS_ACCOUNT_ID` を登録する
4. ワークフローを main に入れたあと、ルールセットを作る

## 8. 限界

- 疎通確認で見るのは、ログインが要らない範囲だけ。ログインは Google の画面での操作が要るため、書き込みと読み取りの確認は手元の [verify-ecs.sh](../scripts/verify-ecs.sh) で行う
- 疎通確認が失敗しても、自動では切り戻さない（ワークフローは失敗になる）。人が内容を見て、切り戻すか直すかを決める
- フロントの版は画面からは分からない。ECS のタスク定義で確かめる
