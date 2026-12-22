# Step 11 提出物

種別：**スナップショット**（Step 11 提出時点で固定し、以降は更新しない）。その後の変更は、次の Step の提出物の 0 章に記録する

サービス名：決済メール解析による自動家計簿サービス
リポジトリ：<https://github.com/e1lite/devcamp-kakeibo>
公開 URL：<https://app.autokakeibo.com>（費用を抑えるため、普段は止めている）

| 提出項目 | 場所 |
|---|---|
| 概要 | ① |
| 実装コード | ② |
| 動作確認 | ③ |
| 机上確認（任意課題） | ④ |
| まとめ | ⑤ |
| メンタリングでの報告 | 最後 |
| 設計と判断の理由 | [docs/step11-cicd.md](./step11-cicd.md) |

---

## 0. 前の Step からの変更

### A. Step 10 のフィードバックへの対応

| フィードバック | 対応 |
|---|---|
| 相談：GitHub Actions の認証に OIDC と IAM ロールを使う | 回答どおり、main ブランチだけが引き受けられるロールにし、`aws-setup.sh` の権限とは分けた。OIDC プロバイダとロールを作ることは、アカウントの管理者に確認済み |
| 同：`sub` を `repo:e1lite/devcamp-kakeibo:ref:refs/heads/main` に絞る | main だけに絞る方針はそのままで、値を `repo:e1lite@119770322/devcamp-kakeibo@1372983430:ref:refs/heads/main` にした。2026-07-15 より後に作ったリポジトリでは、GitHub が名前の後ろに数字の ID を付けるため（⑤） |
| Tips：RDS のセキュリティグループに Step 8 のルールが残っていないか | ECS のタスクは Step 8 の `kakeibo-sg-api` を引き続き使っているため、`kakeibo-sg-db` の「`kakeibo-sg-api` から 5432」のルールは今も必要なもの。2026-12-22 に確認し、入ってくる通信のルールはこの 1 つだけだった |
| Tips：増える分のタスクに Fargate Spot を使う | 見送った。普段は止めていて効果が小さいため。本番として動かし続けるときに検討する |

### B. Step 11 のために変えたもの

アプリの変更は、ログイン画面の下にバージョン（コミットの先頭 12 文字）を出したことだけ。どの版が動いているかを画面で確かめられるようにした。API 仕様・DB のスキーマに変更は無い。

| ファイル | 内容 |
|---|---|
| [.github/workflows/ci-cd.yml](../.github/workflows/ci-cd.yml) | ワークフロー（新規） |
| [.github/rulesets/main.json](../.github/rulesets/main.json) | main ブランチの保護の設定（新規） |
| [scripts/aws-github-role.sh](../scripts/aws-github-role.sh) | GitHub Actions 用の IAM ロールを作る（新規） |
| [scripts/ecs-ready.sh](../scripts/ecs-ready.sh) | 本番の環境が動いているかを確かめる（新規） |
| [scripts/smoke-test.sh](../scripts/smoke-test.sh) | 公開 URL の疎通確認（新規） |
| [frontend/src/app/login/page.tsx](../frontend/src/app/login/page.tsx)・[frontend/Dockerfile](../frontend/Dockerfile)・[docker-compose.yml](../docker-compose.yml) | ログイン画面にバージョンを出す。値はイメージのビルドのときに渡す |
| [scripts/ecs-deploy.sh](../scripts/ecs-deploy.sh) | 切り戻し（`--skip-migration`）と、ECS が前の版に戻したことの検知を足した |

---

## ① 概要

main ブランチへの push をきっかけに、API とフロントの**静的解析 → 自動テスト → イメージのビルドと ECR への push → ECS へのデプロイ → 公開 URL の疎通確認**を、GitHub Actions が順に行う。前の段が失敗すると、次には進まない。プルリクエストでは、静的解析と自動テストだけを行う。

```mermaid
flowchart LR
    A["push（main）"] --> B["静的解析・自動テスト<br>backend / frontend / scripts"]
    B --> C["build<br>イメージを ECR へ push"]
    C --> D["deploy<br>マイグレーション → 入れ替え<br>→ 疎通確認"]
    D --> E["https://app.autokakeibo.com"]
```

| 要件 | バックエンド | フロントエンド |
|---|---|---|
| 静的解析（Step 3 のツール） | `go vet`・`golangci-lint` | `tsc`・ESLint |
| 自動テスト（Step 3 のテスト） | `go test`（PostgreSQL 17 に接続する統合テストを含む） | Vitest |
| イメージのビルドと push | `kakeibo-api` を ECR へ | `kakeibo-web` を ECR へ |
| デプロイ（Step 10 の環境） | ECS のサービス `kakeibo-api`（先にマイグレーション） | ECS のサービス `kakeibo-web` |

AWS の認証は OIDC で受け取る一時的なもので、アクセスキーは GitHub に置いていない。

## ② 実装コード

- リポジトリ：<https://github.com/e1lite/devcamp-kakeibo>
- ワークフロー：[.github/workflows/ci-cd.yml](../.github/workflows/ci-cd.yml)
- パイプラインを入れたコミット：`a9e4c89`

## ③ 動作確認

### 1. push からデプロイまでが自動で行われる

- 変更した内容：ログイン画面の下に、動いている版（コミットの先頭 12 文字）を表示した（コミット `f053e06`）
- 実行結果：<https://github.com/e1lite/devcamp-kakeibo/actions/runs/51003181556>（2026-12-22。push から疎通確認の終わりまで 6 分 38 秒）
- 動いている版：push の前は `24c89d5c83e5`（Step 10 でデプロイしたもの）、後は `f053e068fd1d`

| ジョブ | 結果 | 時間 |
|---|---|---|
| `backend`・`frontend`・`scripts`（並列） | 成功 | 35 秒・28 秒・14 秒 |
| `build` | 成功。2 つのイメージを `f053e068fd1d` のタグで ECR に push した | 1 分 30 秒 |
| `deploy` | 成功。マイグレーション → 入れ替え → 疎通確認 | 4 分 23 秒 |

![main への push で動いたパイプライン。5 つのジョブがすべて成功](./step11-screenshots/01-pipeline.png)

![deploy ジョブのログ。マイグレーションのあと、API とフロントを入れ替えている](./step11-screenshots/02-deploy-log.png)

### 2. 公開 URL の疎通確認

`deploy` ジョブの最後に、[smoke-test.sh](../scripts/smoke-test.sh) が 23 項目を確かめる。

| 対象 | 確認 | 期待する結果 |
|---|---|---|
| バックエンド | `GET /health` を 4 回 | 200。`status`・`database` が `ok`、`version` が push したコミットと同じ |
| バックエンド | `GET /api/v1/auth/me`・`/transactions`・`/categories` をトークンなしで呼ぶ | 401 |
| フロントエンド | `GET /login` | 200。タイトルが「ログイン」、画面のバージョンが push したコミットと同じ |
| 入口 | `http://` で開く | 301 で HTTPS へ |

```
====================================================================
 公開 URL の疎通確認  2026-12-22 07:51:04
====================================================================
URL: https://app.autokakeibo.com / 配った版: f053e068fd1d
--------------------------------------------------------------------
# API-001 ヘルスチェック（1 回目）
$ curl https://app.autokakeibo.com/health    # Authorization ヘッダなし
{"data":{"status":"ok","version":"f053e068fd1d","database":"ok","checked_at":"2026-12-22T16:51:05+09:00"}}
=> 200 OK
   => data.status=ok OK
   => data.database=ok OK
   => data.version=f053e068fd1d OK
--------------------------------------------------------------------
# API-001 ヘルスチェック（2 回目）
$ curl https://app.autokakeibo.com/health    # Authorization ヘッダなし
{"data":{"status":"ok","version":"f053e068fd1d","database":"ok","checked_at":"2026-12-22T16:51:05+09:00"}}
=> 200 OK
   => data.status=ok OK
   => data.database=ok OK
   => data.version=f053e068fd1d OK
--------------------------------------------------------------------
# API-001 ヘルスチェック（3 回目）
$ curl https://app.autokakeibo.com/health    # Authorization ヘッダなし
{"data":{"status":"ok","version":"f053e068fd1d","database":"ok","checked_at":"2026-12-22T16:51:06+09:00"}}
=> 200 OK
   => data.status=ok OK
   => data.database=ok OK
   => data.version=f053e068fd1d OK
--------------------------------------------------------------------
# API-001 ヘルスチェック（4 回目）
$ curl https://app.autokakeibo.com/health    # Authorization ヘッダなし
{"data":{"status":"ok","version":"f053e068fd1d","database":"ok","checked_at":"2026-12-22T16:51:06+09:00"}}
=> 200 OK
   => data.status=ok OK
   => data.database=ok OK
   => data.version=f053e068fd1d OK
--------------------------------------------------------------------
# トークンなしでは断られる
$ curl https://app.autokakeibo.com/api/v1/auth/me    # Authorization ヘッダなし
{"error":{"code":"INVALID_TOKEN","message":"Authorization ヘッダが不正です"}}
=> 401 OK
--------------------------------------------------------------------
# トークンなしでは断られる
$ curl https://app.autokakeibo.com/api/v1/transactions    # Authorization ヘッダなし
{"error":{"code":"INVALID_TOKEN","message":"Authorization ヘッダが不正です"}}
=> 401 OK
--------------------------------------------------------------------
# トークンなしでは断られる
$ curl https://app.autokakeibo.com/api/v1/categories    # Authorization ヘッダなし
{"error":{"code":"INVALID_TOKEN","message":"Authorization ヘッダが不正です"}}
=> 401 OK
--------------------------------------------------------------------
# フロント：ログイン画面
$ curl https://app.autokakeibo.com/login
   => HTTP ステータス=200 OK
   => 画面のタイトル=ログイン OK
   => 画面のバージョン=f053e068fd1d OK
$ curl -I http://app.autokakeibo.com/login
   => HTTP から HTTPS へのリダイレクト=301 OK
====================================================================
 成功: 23 件 / 失敗: 0 件
====================================================================
```

ブラウザで開いた画面。下に、push したコミットと同じ版が出ている。

![公開 URL のログイン画面。下に「バージョン: f053e068fd1d」と出ている](./step11-screenshots/03-login.png)

## ④ 机上確認（任意課題）

### デプロイ方式

**ECS のローリング更新**を使う（最小 100%・最大 200%、サーキットブレーカーあり）。新しいタスクが ALB のヘルスチェックに通ってから古いタスクを止めるため、止まらない。

課題の例にある Blue/Green は採用していない。利用者が少なく普段は止めているサービスで、ターゲットグループやロールを増やすほどの効果が無いと判断した。課題の目的の「すぐ切り戻せる」は、前の版のタグを指定してワークフローを手動で実行することで、約 4 分で戻せるようにした（下の「切り戻しの確認」）。Blue/Green との比較は [step11-cicd.md の 5 章](./step11-cicd.md#5-デプロイ方式)。

実際の設定（`aws ecs describe-services` の出力。`breaker` はサーキットブレーカー、`rollback` は失敗したときに自動で前の版へ戻す設定）：

```
+---------+------+------+-----------+----------------+
| breaker | max  | min  | rollback  |    service     |
+---------+------+------+-----------+----------------+
|  True   |  200 |  100 |  True     |  kakeibo-api   |
|  True   |  200 |  100 |  True     |  kakeibo-web   |
+---------+------+------+-----------+----------------+
```

#### 切り戻しの確認

2026-12-22 に、公開中の環境で 1 つ前の版へ戻し、そのあと最新の版へ戻した。どちらも `image_tag` を指定した手動の実行で、検査とビルドは飛ばし、ECR にあるイメージを使う。マイグレーションは流さない。

| 操作 | 実行 | 時間 | 公開 URL で確かめたこと |
|---|---|---|---|
| `81fb7eee71eb`（1 つ前の版）へ切り戻す | [51008206410](https://github.com/e1lite/devcamp-kakeibo/actions/runs/51008206410) | 4 分 2 秒 | `/health` の `version` が `81fb7eee71eb` になり、ログイン画面の版の表示も消えた（この版には表示の機能が無い） |
| `f053e068fd1d`（最新の版）へ戻す | [51009003943](https://github.com/e1lite/devcamp-kakeibo/actions/runs/51009003943) | 3 分 35 秒 | `/health` の `version` とログイン画面の版が、`f053e068fd1d` に戻った |

### ブランチ保護

![main のルールセット。有効で、ブランチの削除と強制 push を禁止している](./step11-screenshots/04-ruleset.png)

| ルール | 内容 |
|---|---|
| 強制 push の禁止 | 履歴と、デプロイした版（コミット）の対応を守る。管理者も例外にしない |
| ブランチの削除の禁止 | デプロイの起点が無くなるのを防ぐ |

課題の例にある「レビューの通過・CI の成功・直接の push の禁止」は入れていない。一人で開発しており、プルリクエストを必須にしても確かめる人が増えないため。検査に通らないコミットは main には入るが、パイプラインが検査で止まるため、本番には出ない。複数人で開発するようになったら必須にする。比較は [step11-cicd.md の 6 章](./step11-cicd.md#6-main-ブランチの保護)。

## ⑤ まとめ

### 苦労したこと

**OIDC の `sub` の形が、よく見る例と違ったこと。** 多くの資料では `repo:<所有者>/<リポジトリ>:ref:...` と書かれていますが、2026-07-15 より後に作られたリポジトリでは、名前の後ろに数字の ID が付きます。このリポジトリは 9 月に作ったため、例のとおりに書くと一致しません。GitHub の API でこのリポジトリの設定を確かめてから、信頼ポリシーを書きました。

**「成功」に見える失敗を見つけること。** 2 つありました。ECS は、新しいタスクが起動できないと自動で前の版に戻します。このときサービスは「安定」するため、安定を待つだけのスクリプトは成功で終わってしまいます。もう 1 つは、疎通確認の出力を `tee` に渡していたことで、GitHub Actions の既定のシェルでは、確認が失敗しても `tee` の成功が全体の結果になります。前者は動いているタスク定義を比べる処理を足し、後者は `pipefail` が付くシェルを指定しました。

**「緑」でも、配られたとは限らないこと。** 最初の実行は、アカウント ID を Secrets に登録する前だったため `build` で失敗し、`deploy` は動きませんでした。登録してやり直すとすべて緑になりましたが、環境を止めていたため、このときも配られていません。止めているときは警告を出す設計どおりの動きですが、色だけを見ると配られたように見えます。どの版が動いているかを画面でも確かめられるように、ログイン画面に版を出しました。この変更を push して、初めて本番まで届きました。

### 工夫したこと

- **手元と同じスクリプトを使った。** Step 10 のデプロイのスクリプトを、ワークフローからそのまま呼びます。手元からのデプロイと自動のデプロイがずれません
- **止めている環境に配ろうとしない。** 費用を抑えるため、普段は RDS と NAT Gateway を止めています。止めているときはイメージの push までで終わり、警告を出します
- **権限を分けた。** GitHub Actions のロールは、イメージの push とサービスの入れ替えしかできません。環境を作ったり消したりする権限は渡していません
- **切り戻しをワークフローに入れた。** 前の版のタグを入れて実行すると、その版に戻ります

### 学んだこと

- 自動化すると、人が画面を見て気づいていたことも、機械が判定できる形にする必要がある
- main への push がそのまま本番に出るようになると、デプロイの前に置いた検査が本番を守ることになる。手元で確かめたつもりでも、検査に通らなければ止まる
- 新旧の版が同時に動くこと、切り戻すことを考えると、マイグレーションは前の版でも動く形で書く必要がある

---

## メンタリングでの報告

### 1. 講座の振り返り

| 要素 | 概要 | 何ができるのか | 導入するメリット |
|---|---|---|---|
| CI/CD パイプラインの概念 | コードの変更を、検査・ビルド・デプロイまで決まった順番で自動で流す仕組み | 変更のたびに同じ手順で検査し、本番に出す | 小さい変更をすぐ出せる。手順の抜けや、人による違いが無くなる |
| GitHub Actions | GitHub に組み込まれた自動化の仕組み。リポジトリの YAML に書く | push や PR をきっかけに、GitHub の用意したマシンで処理を動かす | サーバを用意しなくてよい。設定もコードと一緒にレビューできる |
| 静的解析・自動テストの自動化 | Step 3 で入れた検査を、push のたびに動かす | 問題のある変更を、本番に出す前に見つける | 実行し忘れが無い。空の DB と新しい環境で動かすため、「自分の PC でだけ動く」も見つかる |
| コンテナビルド・デプロイの自動化 | イメージを作って ECR に置き、ECS のサービスを入れ替える | push したコミットを、そのまま本番に出す | どのコミットが動いているかが必ず分かる。手元の PC の状態や認証情報に頼らない |
| Blue/Green デプロイメント | 新しい環境（Green）を並べて作り、入口を一度に切り替える方式 | 切り替える前に確かめ、問題があれば古い環境（Blue）へすぐ戻す | 新旧が混ざらず、切り戻しが速い。その間の費用は倍かかる |
| 保護ブランチ | 特定のブランチへの変更に条件を付ける設定 | 直接の push を禁止し、検査の成功やレビューを必須にする | 確認していない変更が本番に出るのを、仕組みで防ぐ |

### 2. 提出課題の説明

- **設計意図**：main に入ったものは必ず検査を通り、そのコミットのまま本番に出る。途中で問題があれば、そこで止まる。使う手順は手元と同じにした
- **手動運用と比べたメリット**：手元では、検査・push・デプロイ・確認の 4 つを順に実行し、AWS へのログインと Docker の起動も要った。今は push するだけで済む。push から公開まで 6 分 38 秒で、その間に人の操作は要らない
- **工夫・苦労**：⑤
- **デプロイ方式の選定理由**：④。ローリング更新で止まらずに入れ替わり、切り戻しも約 4 分で済むため（実際に試した）
- **ブランチ保護の内容**：④
