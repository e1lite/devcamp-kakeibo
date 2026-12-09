# Step 10 提出物

種別：**スナップショット**（Step 10 提出時点で固定し、以降は更新しない）。その後の変更は、次の Step 以降の提出物の 0 章に記録する

サービス名：決済メール解析による自動家計簿サービス
リポジトリ：<https://github.com/e1lite/devcamp-kakeibo>
公開 URL：<https://app.autokakeibo.com>（費用を抑えるため、普段は止めている。メンタリングで見せるときに起動する）

| 提出項目 | 場所 |
|---|---|
| 概要 | 本ファイルの ① |
| インフラ構成図 | 本ファイルの ②（画像は [docs/step10-infra-diagram.png](./step10-infra-diagram.png)。提出フォームに添付する） |
| 動作確認（curl による 3 種類の確認） | 本ファイルの ③（出力の全文は [step10-verify-output.txt](./step10-verify-output.txt)） |
| 机上確認（可用性・スケーリング） | 本ファイルの ④（スクリーンショットは [docs/step10-screenshots/](./step10-screenshots/)） |
| まとめ | 本ファイルの ⑤ |
| メンタリングでの報告 | 本ファイルの最後 |
| 構成の設計と、選定の理由 | [docs/step10-container.md](./step10-container.md)（タスク定義の値の理由は [deploy/ecs/README.md](../deploy/ecs/README.md)） |

---

## 0. 前の Step からの変更

### A. Step 8・9 のフィードバックへの対応

| フィードバック | 対応 |
|---|---|
| Step 9 の Tips：`MAIL_CREDENTIAL_KEY` の値が公開リポジトリの `docker-compose.yml` に書かれている | `docker-compose.yml` の `environment` と `Makefile` の既定値から値を消し、`.env.local`（Git に入れない）で渡す形にした。履歴には残るため、**値も新しく作り直した**。README のセットアップに作り方（`openssl rand -base64 32`）を書いた。Step 9 の提出物はスナップショットだが、本物の鍵と見分けがつかない値を残さないよう、その 1 行の値だけを伏せ字にした（コミット `24c89d5`）。本番の値は Step 8 で別に作って Parameter Store にだけ置いており、影響はない |
| Step 8 の相談：拡張画面の設計（Step 5 の要件相当）をいつ整えるか | 回答どおり、Step 12 で非機能要件を整理するときに、設計書とあわせて更新する |

### B. Step 10 のために追加したもの

アプリのコード・API 仕様・DB のスキーマに変更は無い。Step 9 のイメージ（Dockerfile）をそのまま AWS で動かした。

| 追加したもの | 内容 |
|---|---|
| [docs/step10-container.md](./step10-container.md) | ECS on Fargate の構成の設計（生きた文書）。課題の要件ごとの満たし方、選定の理由、費用 |
| [deploy/ecs/](../deploy/ecs/) | タスク定義 3 つ（API・フロント・マイグレーション）と ECR のライフサイクルポリシー。アカウント ID はリポジトリに書かず、登録するときにスクリプトが埋める |
| [scripts/aws-setup.sh](../scripts/aws-setup.sh) | 土台（タスク実行ロール・IP の型のターゲットグループ・ALB のルールの付け替え・クラスター・RDS・NAT Gateway）を作る |
| [scripts/ecr-push.sh](../scripts/ecr-push.sh)・[ecs-deploy.sh](../scripts/ecs-deploy.sh) | イメージの push と、デプロイ（タスク定義の登録 → マイグレーション → サービスの入れ替え） |
| [scripts/ecs-autoscaling.sh](../scripts/ecs-autoscaling.sh) | 自動スケーリング（2〜6、CPU 70% で増やし 30% で減らす）の設定 |
| [scripts/ecs-scale.sh](../scripts/ecs-scale.sh)・[aws-pause.sh](../scripts/aws-pause.sh) | 状態の表示と、使わない間の停止（タスク 0・RDS の一時停止・NAT Gateway の削除） |
| [scripts/verify-ecs.sh](../scripts/verify-ecs.sh) | ③ の動作確認（出力のアカウント ID は伏せる） |
| [scripts/aws-cleanup-step8.sh](../scripts/aws-cleanup-step8.sh) | Step 8 の EC2 の構成だけで使っていたリソースを消す（C） |

どのスクリプトも、**今の状態とこれから行うことを表示し、確認してから実行する**。あるものは飛ばすため、途中で止まっても、もう一度実行すれば続きから進む。

### C. Step 8 の構成から外したもの

| もの | 扱い |
|---|---|
| EC2 の Auto Scaling グループ・起動テンプレート・ターゲットグループ（インスタンスの型）・成果物の S3 バケット・EC2 の IAM ロール | ECS で動作を確かめたあと、12/8 に `aws-cleanup-step8.sh` で消した。消したあとも `/health` は正常 |
| RDS | Step 8 の提出時に削除していた（作成画面の既定値の 200 GiB で作っていたため）。課題の要件どおり Step 8 の RDS を使うため、**同じ名前・同じ設定で、設計どおり gp3 20 GiB で作り直した**（`aws-setup.sh`。PostgreSQL 17.9）。接続先の名前は変わらない |
| リポジトリの `deploy/userdata-*.sh`・`deploy/migrate.sh`・`scripts/build-release.sh` | Step 8 の提出物から参照しているため残した（Step 10 では使わない） |

---

## ① 概要

### 構成の特徴

- **API とフロントを、ECS on Fargate のサービスとして動かす**。サーバ（EC2）を持たず、AWS が用意する実行環境でコンテナ（タスク）を動かす。タスクは 2 つの AZ のプライベートサブネットに分けて置き、各サービス 2〜6 の範囲で CPU 使用率に応じて自動で増減する
- **イメージは ECR に置く**。Step 9 で Docker Compose で動かしたイメージを、そのまま AWS で動かす。タグは git のコミット（12 文字）で、上書きを禁止する
- **入口は Step 8 の ALB のまま**。`/api/*` と `/health` は API のタスクへ、それ以外はフロントのタスクへ振り分ける。ヘルスチェックに通らないタスクは振り分けから外れ、ECS が新しいタスクで数を戻す
- **DB は Step 8 と同じ設定の RDS for PostgreSQL**。秘密情報は Parameter Store に置き、ECS がタスクの起動時に環境変数で渡す（サーバのファイルに書き出さない）
- **デプロイは「イメージを push → タスク定義を登録 → マイグレーション → サービスの入れ替え」**。マイグレーションは同じイメージで 1 回だけ動くタスクとして流し、失敗したら入れ替えに進まない。入れ替えはローリング更新で、新しいタスクが正常になってから古いタスクを止めるため、止まらない

### 採用したサービス

| サービス | 用途 | 主な設定 |
|---|---|---|
| ECR | イメージの置き場所 | `kakeibo-api`（API とマイグレーション）・`kakeibo-web`（フロント）。タグの上書き禁止、push 時の脆弱性スキャン、新しい順に 10 個を残す |
| ECS（Fargate） | コンテナの実行と管理 | クラスター `kakeibo-cluster`。サービス 2 つ（各 2〜6 タスク）。Arm（Graviton）、0.25 vCPU・512 MiB。ローリング更新（最小 100%・最大 200%）、失敗したら前の版に戻す（サーキットブレーカー） |
| Application Auto Scaling・CloudWatch のアラーム | タスクの数の増減 | ステップスケーリング。CPU 70% 超が 3 分続いたら増やし、30% 未満が 15 分続いたら減らす |
| Elastic Load Balancing（ALB） | 入口・パスによる振り分け・ヘルスチェック | Step 8 のまま。ターゲットグループだけ、タスクの IP を登録する型（`kakeibo-tg-api-ip`・`kakeibo-tg-web-ip`）に作り直した |
| RDS for PostgreSQL | DB | PostgreSQL 17、`db.t4g.micro`、単一 AZ、gp3 20 GiB、暗号化。インターネットからの接続なし |
| NAT Gateway・S3 のゲートウェイエンドポイント | タスクの外向きの通信 | NAT は AZ-a に 1 つ（Google・ECR・Parameter Store・CloudWatch Logs）。イメージの中身（ECR が S3 に置いている）は NAT を通らずに取る |
| Systems Manager（Parameter Store） | 秘密情報 | `/kakeibo/prod/api/*`（SecureString）。タスク実行ロールだけが読める |
| IAM | ECS に渡す権限 | タスク実行ロール `kakeibo-ecs-execution`（イメージの取得・ログ・秘密情報の読み取り）。アプリには AWS の権限を持たせない（タスクロールなし） |
| CloudWatch Logs | アプリのログ | `/kakeibo/api`・`/kakeibo/web`（保持 30 日）。ストリームはタスクごと |
| Route 53・ACM | 独自ドメインと HTTPS | Step 8 のまま（`app.autokakeibo.com`） |

### 課題の要件と、この構成での満たし方

| 要件 | 満たし方 | 確かめた箇所 |
|---|---|---|
| Step 9 で作ったバックエンドのイメージを使う | Step 9 のイメージ（distroless・非 root、API とマイグレーションの 2 つのコマンド）をそのまま ECR に push した | ③ の 1（`version` = イメージのタグ） |
| Step 8 で構築した RDS を使う | Step 8 と同じ名前・設定で作り直した RDS を使う（0 章 C） | ③ の 2・3 |
| イメージをコンテナレジストリに置き、コンテナ実行環境で動かす | ECR と ECS on Fargate | ④ の 8・1 |
| インターネットから使える | Step 8 の ALB と独自ドメイン（HTTPS） | ③ |
| ALB で振り分け、異常なコンテナを切り離す | ターゲットグループのヘルスチェック（`/health`、5 回続けて失敗で異常） | ④ の 3・4・9 |
| 一部のコンテナに障害が起きても応答し続ける | 各サービス 2 タスク以上を 2 つの AZ に置く。ECS が異常なタスクを入れ替える | ④ の 2・9 |
| 最小 2・最大 6、CPU 70% 超で増やし 30% 未満で減らす | ステップスケーリング | ④ の 6・7 |
| （任意）フロントもコンテナで配る | Step 8 ではフロントも EC2 に配っていたため、Step 9 のイメージ `kakeibo-web` を同じ形で ECS に配った | ③ の 4、④ の 1 |

### デプロイの手順

```bash
./scripts/aws-setup.sh        # 土台を作る（初回と、止めたあとの再開のとき）
./scripts/ecr-push.sh         # イメージを linux/arm64 で作って ECR に push（タグ = コミット）
./scripts/ecs-deploy.sh       # タスク定義の登録 → マイグレーションのタスク（終了コード 0 を確かめる）→ サービスの入れ替え
./scripts/ecs-autoscaling.sh  # 自動スケーリングの設定（初回だけ）
```

Step 11 の GitHub Actions は、この順番を自動にする。

### 費用

| 形 | 月額の目安 | 1 日あたり |
|---|---|---|
| 動かしているとき（タスク 4・NAT 1・RDS 単一 AZ・ALB） | 約 132 ドル | 約 4.3 ドル |
| 止めているとき（`./scripts/aws-pause.sh`。ALB とホストゾーンなどが残る） | — | 約 1 ドル |

Step 8 の形（約 111 ドル）より増えたのは、課題の要件に合わせてタスクを各層 2 つにしたため。再開は `./scripts/aws-setup.sh` のあと `./scripts/ecs-scale.sh up` で、15〜20 分ほど。

---

## ② インフラ構成図

構築したあとの最終的な構成。提出フォームには [step10-infra-diagram.png](./step10-infra-diagram.png) を添付する（元の SVG は [step10-infra-diagram.svg](./step10-infra-diagram.svg)）。

![Step 10 で構築した形](./step10-infra-diagram.png)

### Step 9（Docker Compose）からの発展

Step 9 で手元に組んだ構成の各部分を、AWS のサービスに置き換えた。

| Step 9（手元の Docker Compose） | Step 10（AWS） |
|---|---|
| サービス `api`・`web`（各 1 コンテナ） | ECS のサービス `kakeibo-api`・`kakeibo-web`（各 2〜6 タスク、2 つの AZ） |
| サービス `migrate`（起動時に 1 回だけ動いて終了） | 1 回だけ動くタスク `kakeibo-migrate`（デプロイのたびに、サービスを入れ替える前に動かす） |
| サービス `db`（PostgreSQL のコンテナ）とボリューム `db-data` | RDS for PostgreSQL（Step 8 と同じ設定） |
| `docker compose build`（手元のイメージ） | ECR（タグ = コミット、上書き禁止） |
| `.env.local` の秘密情報 | Parameter Store（ECS が起動時に環境変数で渡す） |
| Compose のネットワークの名前解決（`web` → `api:8080`） | ALB のパスによる振り分け（`/api/*` → API のタスク） |
| コンテナのヘルスチェック（`/app/api healthcheck`・`wget`） | 同じヘルスチェックをタスク定義に書き、加えて ALB のヘルスチェックで振り分けから外す |
| `depends_on` で起動の順番を待つ | デプロイのスクリプトが、マイグレーションの終了コード → サービスの安定を待つ |

---

## ③ 動作確認

### 確認の方法

```bash
# ブラウザで https://app.autokakeibo.com を開き、Google でログインして、トークンを .token に保存する
./scripts/verify-ecs.sh 2>&1 | tee docs/step10-verify-output.txt
```

Step 9 と同じく、ユーザ登録は Google ログイン（ブラウザで Google の画面を操作する）で行うため、curl での書き込みの確認には**取引の登録（API-011 `POST /api/v1/transactions`）**を使った。curl に付けるトークンは、ECS のフロントからログインして取った（このログインで、API のタスクから RDS の `users` テーブルへの書き込みも起きている）。

12/8 22:10 に実行し、**19 件すべて成功**した。最後に、登録した取引を削除した（API-014）。出力の全文は [step10-verify-output.txt](./step10-verify-output.txt)（アカウント ID は `*` で伏せた）。

| # | 確認 | 方法 | 結果 |
|---|---|---|---|
| 0 | タスクが動いている | ECS のサービス・タスク、ALB のターゲットの状態 | OK。API・フロントとも 2 タスクが実行中（1a と 1c に 1 つずつ）、コンテナのヘルスチェックは HEALTHY、ALB のターゲット 4 つが healthy |
| 1 | 疎通確認 | `GET /health`（API-001）。インターネット → ALB → API のタスク → RDS | OK。200 で `status`・`database` とも `ok`。`version` は ECR のイメージのタグ（`24c89d5c83e5`）。HTTP は HTTPS へリダイレクト |
| 2 | 書き込み確認 | `POST /api/v1/transactions`（API-011） | OK。201 で登録され、RDS に保存された（3 で読める） |
| 3 | 読み取り確認 | `GET /api/v1/transactions/{id}`（API-012）を 4 回 | OK。4 回とも 200 で、登録した金額・メモが返る。CloudWatch Logs のストリーム（タスクごと）を見ると、**2 つのタスクが応答しており**、どちらも同じ RDS から読めている |
| 4 | （追加）フロント | `GET /login`（ALB → フロントのタスク） | OK。200、`x-powered-by: Next.js` |

### 1. 疎通確認

```
# API-001 ヘルスチェック（インターネット → ALB → API のタスク → RDS）
$ curl https://app.autokakeibo.com/health    # Authorization ヘッダなし
{"data":{"status":"ok","version":"24c89d5c83e5","database":"ok","checked_at":"2026-12-08T22:10:27+09:00"}}
=> 200 OK
   => data.status=ok OK
   => data.database=ok OK
   （version は ECR のイメージのタグ = git のコミット）

# HTTP は HTTPS へリダイレクトされる（ALB の 80 番のリスナー）
$ curl -sI http://app.autokakeibo.com/health
HTTP/1.1 301 Moved Permanently
Location: https://app.autokakeibo.com:443/health
```

`/health` は DB への疎通まで確かめ、つながらなければ `503` を返す。`version` が ECR に push したタグと同じため、どのコミットのイメージが動いているかを外から確かめられる。

### 2. 書き込み確認

```
# API-011 取引を登録する
$ curl -X POST https://app.autokakeibo.com/api/v1/transactions -d '{"occurred_at":"2026-12-08T22:10:27+09:00","amount_minor":1280,"note":"Step 10 ECS の書き込み確認"}'
{"data":{"id":1,"occurred_at":"2026-12-08T22:10:27+09:00","amount_minor":1280,"currency":"JPY","merchant":null,"category":null,"payment_method":null,"source":"manual","status":"confirmed","is_possible_duplicate":false,"event_count":0,"amount_jpy_minor":1280,"category_source":"default","is_user_edited":true,"note":"Step 10 ECS の書き込み確認","payment_events":[]}}
=> 201 OK
```

ID が 1 なのは、RDS を作り直したため（0 章 C）。

### 3. 読み取り確認

```
# API-012 登録した取引を取得する（1 回目。4 回とも同じ結果）
$ curl -X GET https://app.autokakeibo.com/api/v1/transactions/1
{"data":{"id":1,"occurred_at":"2026-12-08T22:10:27+09:00","amount_minor":1280,"currency":"JPY",...,"note":"Step 10 ECS の書き込み確認","payment_events":[]}}
=> 200 OK
   => amount_minor=1280 OK
   => note=Step 10 ECS の書き込み確認 OK

# どのタスクが応答したか（CloudWatch Logs の /kakeibo/api。ログのストリーム = タスク）
# ALB が 2 つのタスクに振り分け、どちらのタスクも同じ RDS から同じ取引を読めている
      2 ecs/api/ab1e7133cdb749c685d9ede27c7679d3
      3 ecs/api/bc1883bdfa50436fa57eeae278990ed6
```

書き込んだタスクと読み取ったタスクが違っても同じ取引が返ることから、データはタスクではなく RDS に保存されている。

---

## ④ 机上確認

AWS のコンソールで、可用性とスケーリングの設定が反映されていることを確かめた。スクリーンショットではアカウント ID を `*` に替え、画面上部のアカウント名を写していない。

### 可用性：一部のコンテナに障害が起きても応答し続ける

| # | 確認した画面 | 確かめたこと | なぜ要件を満たすか | スクリーンショット |
|---|---|---|---|---|
| 1 | ECS のクラスターのサービス一覧 | `kakeibo-api`・`kakeibo-web` の 2 つのサービスが、どちらも希望 2・実行中 2 | API もフロントも、常に 2 つ以上のタスクで動いている | [01-ecs-services.png](./step10-screenshots/01-ecs-services.png) |
| 2 | `kakeibo-api` のタスク | 2 つのタスクが `ap-northeast-1a` と `ap-northeast-1c` に 1 つずつ。ヘルスステータスは「正常」 | 1 つのタスク、または 1 つの AZ が止まっても、もう 1 つのタスクが応答する | [02-ecs-api-tasks.png](./step10-screenshots/02-ecs-api-tasks.png) |
| 3 | ターゲットグループ `kakeibo-tg-api-ip` のターゲット | ターゲットはタスクの IP（2 つ）で、どちらも healthy | ALB はヘルスチェックに通ったタスクにだけ振り分ける。タスクの登録・解除は ECS が行う | [03-tg-api-targets.png](./step10-screenshots/03-tg-api-targets.png) |
| 4 | 同じターゲットグループのヘルスチェックの設定 | `/health`、30 秒ごと、2 回続けて成功で正常、**5 回続けて失敗で異常**、成功コード 200 | `/health` は DB への疎通まで確かめるため、応答できないタスクを切り離せる。約 2 分半の猶予で、DB の短い切断で全タスクを外さない | [04-tg-api-healthcheck.png](./step10-screenshots/04-tg-api-healthcheck.png) |
| 5 | `kakeibo-api` のデプロイ | 12/8 22:03〜22:04 の `kakeibo-api:1` → `:2` の入れ替え。新しいタスクが正常に起動してから古いタスクを止め、失敗したタスクは 0/3 件。設定は**ローリングアップデート、最小 100%・最大 200%、サーキットブレーカー オン** | 新しい版に入れ替える間も、正常なタスクの数が 2 を下回らない。新しい版が起動しなければ、前の版に自動で戻る | [05-ecs-api-deployment.png](./step10-screenshots/05-ecs-api-deployment.png)・[05b-ecs-api-deployment-config.png](./step10-screenshots/05b-ecs-api-deployment-config.png) |
| 9 | **障害を起こして確かめた**：`kakeibo-api` のタスク 1 つ（1a）をコンソールから停止 | 22:20 に停止 → 22:21 に ECS が同じ 1a に新しいタスクを起動し、ターゲットグループに登録して「steady state」に戻った（約 1 分）。止めたタスクは「非アクティブ化中」（ALB から外している途中）で、1c のタスクはその間も動き続けた | 障害の間も 1c のタスクが応答し、ECS が希望の数（2）まで自動で戻す | [09-ecs-api-task-replaced.png](./step10-screenshots/09-ecs-api-task-replaced.png)・[09b-ecs-api-events.png](./step10-screenshots/09b-ecs-api-events.png) |

### スケーリング：最小 2・最大 6、CPU 70% 超で増やし 30% 未満で減らす

| # | 確認した画面 | 確かめたこと | なぜ要件を満たすか | スクリーンショット |
|---|---|---|---|---|
| 6 | `kakeibo-api` のサービスの自動スケーリング | 実行タスク数 **2 - 6**。スケーリングポリシーは `kakeibo-api-cpu-out`（キャパシティを追加、2 個のステップ）と `kakeibo-api-cpu-in`（キャパシティを削除、1 個のステップ）の 2 つで、どちらもステップスケーリング・アクティブ | タスクの数は 2 より減らず、6 より増えない。増やすポリシーと減らすポリシーを分けて、閾値を別々に持つ | [06-ecs-api-autoscaling.png](./step10-screenshots/06-ecs-api-autoscaling.png) |
| 7 | CloudWatch のアラーム | `kakeibo-{api,web}-cpu-high`：**CPUUtilization>70（3 データポイント、3 分以内）**、`kakeibo-{api,web}-cpu-low`：**CPUUtilization<30（15 データポイント、15 分以内）** の 4 つ | 70% 超が 3 分続くと増やすポリシーが、30% 未満が 15 分続くと減らすポリシーが動く。増やすのは早く、減らすのは遅くして、負荷の波のたびに増減を繰り返さない | [07-cloudwatch-alarms.png](./step10-screenshots/07-cloudwatch-alarms.png) |

- 増やす量は、70〜85% なら 1 つ、85% 以上なら 2 つ。増やしたあと 60 秒、減らしたあと 300 秒は、次の増減をしない（[step10-container.md](./step10-container.md) 4.2）
- 平常時は CPU がほぼ 0% のため、`*-cpu-low` は常に「アラーム状態」になっている（07）。タスクは最小の 2 より減らないため、何も起きない
- フロントのサービスにも同じ設定を入れた（07 の `kakeibo-web-*` のアラーム）

### イメージの置き場所

| # | 確認した画面 | 確かめたこと | スクリーンショット |
|---|---|---|---|
| 8 | ECR のリポジトリ | `kakeibo-api`・`kakeibo-web` の 2 つ。タグのイミュータビリティ（上書き禁止）が有効、プッシュ時のスキャンが有効 | [08-ecr-repositories.png](./step10-screenshots/08-ecr-repositories.png) |

### スクリーンショット

#### 1. ECS のサービス一覧

![ECS のサービス一覧](./step10-screenshots/01-ecs-services.png)

#### 2. API のタスク（2 つの AZ）

![API のタスク](./step10-screenshots/02-ecs-api-tasks.png)

#### 3. API のターゲットグループのターゲット

![API のターゲットグループのターゲット](./step10-screenshots/03-tg-api-targets.png)

#### 4. API のターゲットグループのヘルスチェック

![API のターゲットグループのヘルスチェック](./step10-screenshots/04-tg-api-healthcheck.png)

#### 5. API のデプロイ（ローリング更新）

![API のデプロイ](./step10-screenshots/05-ecs-api-deployment.png)

![API のデプロイの設定](./step10-screenshots/05b-ecs-api-deployment-config.png)

#### 6. API の自動スケーリング

![API の自動スケーリング](./step10-screenshots/06-ecs-api-autoscaling.png)

#### 7. CloudWatch のアラーム

![CloudWatch のアラーム](./step10-screenshots/07-cloudwatch-alarms.png)

#### 8. ECR のリポジトリ

![ECR のリポジトリ](./step10-screenshots/08-ecr-repositories.png)

#### 9. タスクを 1 つ止めたあと（自動で入れ替わる）

![タスクを 1 つ止めたあとのタスク一覧](./step10-screenshots/09-ecs-api-task-replaced.png)

![タスクを 1 つ止めたあとのイベント](./step10-screenshots/09b-ecs-api-events.png)

---

## ⑤ まとめ

### 苦労したこと

**フロントのタスクが、正常なのに入れ替わり続けたこと。** 初回のデプロイで、フロントのタスクが起動しては止められ、また起動することを繰り返しました。ALB のヘルスチェックは healthy なのに、コンテナのヘルスチェック（タスクの中から `127.0.0.1:5173` に `wget`）だけが失敗していました。Next.js の standalone は環境変数 `HOSTNAME` のアドレスで待ち受けます。イメージには `HOSTNAME=0.0.0.0` を入れてありましたが、Fargate はタスクのホスト名でこの値を上書きするため、フロントはタスクの IP でしか待ち受けていませんでした。ALB はタスクの IP に届くので通り、`127.0.0.1` 宛てのコンテナのヘルスチェックだけが通らなかったのです。タスク定義の環境変数はそれより優先されるため、そこで `HOSTNAME=0.0.0.0` を渡して入れ替えると、HEALTHY になりました。Step 9 の Docker Compose では、イメージの値がそのまま使われるため起きませんでした。

**ECR に、1 回の push で 3 つのイメージが入ったこと。** 最初の push のあと、ECR にタグの無いイメージが 2 つ増えていました。Docker の既定では、イメージに来歴の証明（provenance attestation）が付き、「タグ付きの一覧・タグ無しのイメージ・タグ無しの証明」の 3 つが入るためでした。このままでは、ライフサイクルポリシーの「新しい順に 10 個を残す」が 3 版分にしかなりません。ビルドに `--provenance=false` を付けました。

**手元の AWS CLI の認証。** 社内ではコンソールに My Apps（SAML）から入るため、AWS CLI に渡すアクセスキーがありませんでした。長期のアクセスキーは作らず、`aws login` でコンソールのセッションから一時的な認証情報を受け取りました。この認証情報は時間がたつと切れ、12/8 の作業の途中でも 1 度切れました。スクリプトは「あるものは飛ばす」作りにしていたため、ログインし直して同じコマンドを実行し直すだけで済みました。

### 工夫したこと

- **構築・デプロイ・停止・片付けを、すべてスクリプトにした。** Step 8 はコンソールで手作業で作り、RDS のストレージを既定値の 200 GiB のまま作ってしまいました。Step 10 は、作るものと設定をスクリプトに書き、実行する前に今の状態とこれから行うことを表示して、確認してから作ります。設定がリポジトリに残り、作り直しても同じ形になり、Step 11 でそのまま自動化できます
- **動いている版を、外から確かめられるようにした。** イメージのタグを git のコミットにし、上書きを禁止しました。`/health` の `version` にも同じ値が出るため、どのコミットが動いているかが分かります
- **マイグレーションを「1 回だけ動くタスク」にした。** API の起動時に流すと、タスクが 2 つ以上同時に起動したときに同時に流れてしまいます。デプロイの中で、サービスを入れ替える前に 1 回だけ流し、失敗したら入れ替えに進まないようにしました
- **アプリに AWS の権限を持たせない。** 秘密情報は ECS が起動時に渡すため、アプリのタスクには権限を付けていません。RDS のマスターパスワードは、タスクが読めない場所に置きました
- **閾値が設定画面で見えるスケーリングにした。** 目標値を 1 つ決める方式（Step 8）ではなく、70% と 30% のアラームを別々に持つステップスケーリングにし、課題の数値をそのまま設定しました
- **使わない間は 1 日約 1 ドルに下げられる。** `aws-pause.sh` でタスク・RDS・NAT Gateway を止め、`aws-setup.sh` で戻せます
- **提出物にアカウント ID を出さない。** スクリプトの出力とスクリーンショットでは、アカウント ID を伏せました

### 学んだこと

**同じイメージでも、実行環境が渡すものは違うこと。** 「どこでも同じに動く」のがコンテナの利点ですが、環境変数のように実行環境がコンテナに渡すものは、Docker と Fargate で違いました。Step 9 のタイムゾーンと同じく、アプリが外から受け取っている値を意識し、必要なものは自分で指定する必要があると学びました。

**オーケストレーションは「宣言した状態に戻し続ける」仕組みであること。** タスクを 1 つ止めても、ECS は 1 分ほどで希望の数に戻しました（④ の 9）。一方で、ヘルスチェックの設定が実態と合っていないと、正常なタスクまで入れ替え続けます（苦労したことの 1 つ目）。自動で直す仕組みは、何をもって「異常」とするかの判断が正しいことが前提だと分かりました。

**ヘルスチェックは、見ている場所によって意味が違うこと。** コンテナのヘルスチェックはタスクの中から、ALB のヘルスチェックはネットワークの外から確かめます。片方だけ通る状態がありうるため、それぞれ何を確かめているかを分けて考える必要があります。

**手作業をコードにすると、確かめる・やり直す・自動にすることができること。** スクリプトにしたことで、認証が切れてもログインし直して実行し直すだけで済み、Step 8 の片付けも消す前に一覧を見て確かめられました。設定がコードに残るため、Step 8 のような既定値のままの作成も起きにくくなります。

---

## メンタリングでの報告

### 1. 講座の振り返り

#### コンテナレジストリ

- **概要**：コンテナのイメージを保存し、配る場所。イメージをタグで区別して push・pull する。Docker Hub、Amazon ECR、GitHub Container Registry など
- **何ができるのか**：手元・CI で作ったイメージを、実行環境（ECS など）が同じものとして取れる。版を残しておき、前の版に戻せる。脆弱性のスキャン、古いイメージの自動削除、IAM による読み書きの制限ができる
- **リスク**：タグを上書きできると、同じタグの中身が後から変わる（`latest` など）。公開範囲の設定を誤ると、イメージが外から取れる。イメージに秘密情報を入れると、イメージを取れる人に漏れる。外部の公開イメージを土台にすると、その中身に依存する（サプライチェーン）。レジストリやそこへの経路が止まると、新しいコンテナを起動できない
- **本課題では**：ECR のプライベートリポジトリ。タグは git のコミットで上書きを禁止し、push 時にスキャンし、新しい順に 10 個を残す

#### コンテナオーケストレーション

- **概要**：たくさんのコンテナを、どこで・いくつ・どの版で動かすかを管理する仕組み。あるべき状態（タスク定義・タスクの数）を宣言すると、実際の状態をそれに合わせ続ける。Amazon ECS、Kubernetes（Amazon EKS）など
- **何ができるのか**：コンテナを複数の AZ に分けて配置する。止まったコンテナを入れ替える。負荷に応じて数を増減する。新しい版へ止めずに入れ替え、失敗したら戻す。ロードバランサーへの登録・解除、秘密情報やログの受け渡しを自動で行う
- **リスク**：設定項目と固有の概念が多く、1 つの設定の誤りが全体に効く（本課題では、ヘルスチェックが通らずタスクを入れ替え続けた）。ヘルスチェックの判定が厳しすぎると、一時的な不調で全部のコンテナを入れ替えてしまう。入れ替えの間は新旧の版が同時に動くため、DB の変更は両方の版で動くようにする必要がある。オーケストレーターの決まりに依存し、ほかの環境へ移しにくい
- **本課題では**：ECS のサービス 2 つ（各 2〜6 タスク）。ローリング更新・サーキットブレーカー・ALB への登録解除を ECS に任せた

#### サーバレスコンテナ実行環境

- **概要**：コンテナを動かすサーバ（EC2）を利用者が持たず、コンテナ（タスク）ごとに CPU・メモリを指定して、クラウドが用意する環境で動かす。AWS Fargate、Cloud Run など
- **何ができるのか**：OS の更新、サーバの台数の管理、容量の見積もりが要らない。タスクの CPU・メモリ × 動かした時間だけ払う。タスクごとにネットワークの口（ENI）とセキュリティグループを持ち、互いに隔離される。サーバの起動を待たないため、増やすのが早い
- **リスク**：同じ CPU・メモリなら、EC2 より単価が高い（常に動かすサービスでは割高）。サーバに入って調べられず、調べる手段がログとタスクの停止理由に限られる。ホスト名などの実行環境を AWS が決めるため、手元と動きが変わることがある（本課題の `HOSTNAME`）。起動のたびにイメージを取るため、レジストリへの経路（本課題では NAT Gateway）に依存する。使える CPU・メモリの組み合わせや機能に制約がある
- **本課題では**：Fargate の Arm（Graviton）、0.25 vCPU・512 MiB。x86 より約 2 割安い

### 2. 提出課題の説明

| 報告内容 | 対応箇所 |
|---|---|
| どのような意図でこの構成にしたのか | 下記 |
| Step 7・8 の EC2 の構成と比べたメリット・デメリット | 下記 |
| 工夫したこと・苦労したこと | ⑤ |

**構成の意図**

1. **Step 9 のイメージを、そのまま AWS で動かす。** 手元で確かめたものと同じものが本番で動く。環境ごとの値は、タスク定義から渡す
2. **Step 8 で作ったネットワーク・ALB・RDS・秘密情報の置き場所は変えず、サーバ（EC2）だけを ECS に置き換える。** 変える範囲を小さくし、問題が起きたときに原因を絞りやすくする
3. **手順をすべてスクリプトにする。** 設定をリポジトリに残し、Step 11 の CI/CD でそのまま自動にする
4. **Step 8 の費用を抑えた形（NAT Gateway 1 つ・RDS 単一 AZ）を続け、止め方も用意する。** 課題の要件（タスク 2〜6）は満たしたうえで、使わない間は 1 日約 1 ドルにする

**Step 7・8 の EC2 の構成と比べたメリット**

- **デプロイが単純になった。** Step 8 は、成果物を S3 に置き、EC2 の起動のたびにユーザーデータ（約 100 行のシェル）が展開・設定・常駐の登録を行っていた。Step 10 は、イメージを push してサービスを入れ替えるだけ
- **手元と同じものが動く。** サーバの上で何かを組み立てる工程が無くなった
- **起動が速く、増やすのが早い。** EC2 は起動とユーザーデータで 3〜5 分かかったが、タスクは 1 分ほど（④ の 9 では約 1 分で入れ替わった）
- **戻しやすい。** タスク定義はリビジョンとして、イメージは ECR に残る。起動しない版はサーキットブレーカーが自動で戻す
- **OS の管理と、サーバへの接続の設定が要らない。** マイグレーションも、サーバに入って流す手作業から、デプロイのスクリプトの一部になった

**デメリット（リスク）**

- **同じ CPU・メモリなら単価が高い。** 課題の要件でタスクを各層 2 つにしたこともあり、動かしているときの費用は Step 8 の形より約 2 割高い（1 日約 3.7 ドル → 約 4.3 ドル）
- **中に入って調べられない。** API のイメージ（distroless）にはシェルが無く、調べる手段はログと、ECS が記録するタスクの停止理由だけ
- **ECR と NAT Gateway に依存する。** タスクは起動のたびにイメージを取るため、NAT Gateway（AZ-a に 1 つ）が止まると、新しいタスクを起動できない
- **AWS に固有の概念が増える。** タスク定義・サービス・タスク実行ロール・IP の型のターゲットグループなど、ECS の決まりを知らないと構成を読めない
- **入れ替えの間は新旧の版が同時に動く。** DB の変更（マイグレーション）は、古い版でも壊れない形にする必要がある（列の追加は先に、使わなくなった列の削除は次のリリースで）

---

## 相談させていただきたいこと

1. **Step 11 で GitHub Actions から AWS にデプロイするための権限**
   - Step 11 では、GitHub Actions から ECR への push と ECS の更新を行います。長期のアクセスキーを GitHub に置かず、OIDC で一時的な権限を受け取る IAM ロール（と、GitHub の OIDC プロバイダ）を PoC 環境に作りたいと考えています。共用のアカウントに作ってよいか、また作るときに守るべき決まり（名前・権限の範囲など）があれば教えていただきたいです
