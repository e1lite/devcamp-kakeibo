# ECS（Fargate）の定義

Step 10 で、API とフロントを ECS（Fargate）で動かすための定義。設計は [docs/step10-container.md](../../docs/step10-container.md)。
このディレクトリのファイルは直接 AWS に貼らず、`scripts/` のスクリプトが読み込んで使う。

| ファイル | 中身 | 使うスクリプト |
|---|---|---|
| [taskdef-api.json](./taskdef-api.json) | API サーバのタスク定義（`kakeibo-api`）。0.25 vCPU・512 MiB・Arm。秘密情報は Parameter Store から渡す | `scripts/ecs-deploy.sh` |
| [taskdef-web.json](./taskdef-web.json) | フロント（Next.js）のタスク定義（`kakeibo-web`）。ポートは Step 7・8 と同じ 5173 | `scripts/ecs-deploy.sh` |
| [taskdef-migrate.json](./taskdef-migrate.json) | マイグレーションを 1 回だけ流すタスク定義（`kakeibo-migrate`）。API と同じイメージで、コマンドだけ `/app/migrate up` に変える | `scripts/ecs-deploy.sh` |
| [ecr-lifecycle-policy.json](./ecr-lifecycle-policy.json) | ECR のライフサイクルポリシー。新しい順に 10 個を残し、古いイメージを消す | `scripts/ecr-push.sh`（リポジトリを作るとき） |

タスク定義の `__ACCOUNT_ID__`・`__REGION__`・`__IMAGE_TAG__` は、登録するときにスクリプトが置き換える
（アカウント ID をリポジトリに書かないため。イメージのタグは git のコミットの短いハッシュ）。

JSON にはコメントを書けないため、値の理由をここに書く。

| 項目 | 値 | 理由 |
|---|---|---|
| `runtimePlatform.cpuArchitecture` | `ARM64` | Graviton。x86 より約 2 割安い。Step 8 の EC2（`t4g`）と同じ Arm。イメージも Arm の Mac でそのまま作れる |
| `cpu` / `memory` | `256`（0.25 vCPU）/ `512`（MiB） | Fargate の最小。Go の API は数十 MB、Next.js の standalone は 100〜200 MB で動く。足りなければ 1024 に上げる |
| `DB_MAX_OPEN_CONNS` | `10` | 1 タスクが持つ DB 接続の上限。最大 6 タスク × 10 = 60 本で、`db.t4g.micro` の上限に余裕を残す（Step 8 は最大 4 台 × 15 = 60 本） |
| `secrets` | Parameter Store の ARN | タスクの起動時に ECS（タスク実行ロール）が読んで、環境変数として渡す。値はタスク定義にもログにも出ない |
| `healthCheck`（API） | `/app/api healthcheck`、30 秒ごと、5 回続けて失敗で異常 | distroless に curl が無いため、API 自身のサブコマンドで `/health` を呼ぶ（Step 9）。約 2 分半で異常とするのは、DB の一時的な切断で全タスクを入れ替えないため（Step 7 の 7.3 と同じ考え方） |
| `healthCheck`（web） | `wget --spider http://127.0.0.1:5173/login` | Alpine のイメージにある BusyBox の wget を使う（Step 9 の Compose と同じ） |
| `HOSTNAME`（web） | `0.0.0.0` | Next.js の standalone は `HOSTNAME` のアドレスで待ち受ける。イメージにも `0.0.0.0` を入れてあるが、Fargate はタスクのホスト名（`ip-10-0-…`）で上書きするため、タスクの IP でしか待ち受けなくなる。ALB からは届くが、コンテナのヘルスチェック（127.0.0.1）が通らず、ECS がタスクを入れ替え続けた（12/8 の初回デプロイ）。タスク定義の `environment` はそれより優先されるため、ここで指定する |
| `readonlyRootFilesystem` | API・migrate は `true` | API はファイルを書かない。書き込めないようにして、乗っ取られたときに道具を置かれにくくする。Next.js はキャッシュ（`.next/cache`）を書くため web は外す |
| `stopTimeout` | 30 秒 | 止めるときに SIGTERM を送ってから待つ時間。API は SIGTERM で処理中のリクエストを最大 10 秒待って止まる（`cmd/api/main.go`） |
| `logConfiguration` | `awslogs` → `/kakeibo/api`・`/kakeibo/web` | Step 8 と同じロググループ（保持 30 日）。ストリーム名は `ecs/api/<タスク ID>`、マイグレーションは `migrate/migrate/<タスク ID>` |
| タスクロール | 付けない | API は実行中に AWS の API を呼ばない（秘密情報は起動時に実行ロールが渡す）。権限を持たせない |
