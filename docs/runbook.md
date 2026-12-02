# runbook — 共有プロジェクトの構築・テナントの追加・破棄

コマンドはすべてリポジトリのルートで実行する。クラウドのリソースを変更する手順（★）は、実行前に内容（plan）を確認する。
AI エージェントに任せる場合は、Skill [`init-firebase-platform`](../.agents/skills/init-firebase-platform/SKILL.md) がこの手順を案内する。

## 0. 前提

- Google Cloud：プロジェクトを作成でき、課金アカウントを紐付けられるアカウント（組織の配下を推奨）
- 手元のツール：`gcloud`、`terraform`（1.5 以上）、Node.js 24（`.nvmrc`）、`pnpm`（`corepack enable pnpm`）
- GitHub：このリポジトリをテンプレートからコピーした、自分のリポジトリ（**業務で使うなら private にする**）

## 1. 共有プロジェクトを作る（初回だけ）

| # | 手順 |
|---|---|
| 1 | [`platform/config.json`](../platform/config.json) を自分の環境の値に書き換える（下記） |
| 2 | `apps/news-watcher/firestore.rules` と標準テンプレート `platform/rules-templates/*.rules` の `isInternal()` のドメイン、`platform/catalog/apps.yaml` の `owners` / `admins` を書き換え、`pnpm policy` が通ることを確かめる |
| 3 ★ | `gcloud auth login` の後、`./scripts/bootstrap_project.sh`（`--plan` で差分だけ、`--yes` で確認の入力なし） — PJ 作成・課金紐付け・Terraform SA（予算アラート用に、課金アカウントの `roles/billing.costsManager` も付ける）・tfstate バケット・WIF。`platform/terraform/bootstrap/terraform.tfvars` が作られる（Git 管理外） |
| 4 | Terraform SA の借用権限が効くまで 1〜2 分待つ |
| 5 | `./scripts/deploy_platform.sh --plan` — 変更内容を確認する |
| 6 ★ | `./scripts/deploy_platform.sh`（`--yes` で確認の入力なし。plan を見て承認した後に使う） — API の有効化 → サービスエージェントの作成 → plan → 確認 → apply |
| 7 | **Google ログインを有効にする**（下記） |
| 8 | GitHub の設定（[§6](#6-github-actions-からデプロイする)） |

### platform/config.json

| キー | 内容 |
|---|---|
| `project_id` | 共有 GCP プロジェクトの ID（世界で一意） |
| `region` | Firestore・Functions・Artifact Registry のリージョン（既定 `asia-northeast1`） |
| `internal_domain` | 社内ドメイン（Google Workspace のドメイン）。Security Rules の `isInternal()` と画面のログイン制限に使う |
| `site_prefix` | Hosting サイト ID の接頭辞（サイトは `<site_prefix>-<app>`）。サイト ID は世界で一意なので、衝突したら変える。変えたら各アプリの `firebase.json` の `hosting.site` も合わせる（`pnpm policy` が確認する） |
| `github_repository` | Workload Identity Federation で受け付ける GitHub リポジトリ（`owner/repo`） |
| `deploy_ref` | SA を借用できるブランチ（既定 `refs/heads/main`）。SA の借用は、このブランチで動く、決まった GitHub Environment のジョブだけに許される（[§6](#6-github-actions-からデプロイする)） |
| `auth_handler_domain` | （任意）Firebase Auth のログイン処理を動かすドメイン。既定は `<project_id>.firebaseapp.com`（[§8](#8-ハマりどころ)） |
| `deployer_impersonators` | デプロイ SA（各テナントの `deploy-<app>` と、Hosting 用の `fga-hosting`）にローカルからなりすませるメンバー。CI を使う前の初回デプロイ用（例: `["user:alice@example.com"]`）。業務部門は入れない |
| `platform_maintainers` | エンジニア組織の GitHub ユーザー名の一覧（例: `["alice", "bob"]`）。ここに入っている人は、どのアプリの `apps/<app>/` も変更できる。入っていない人は、台帳の `github_maintainers` に自分がいるアプリだけ（`pnpm policy` が PR で確かめる） |
| `enable_budgets` | （任意。既定 `true`）予算アラートを作るか。課金アカウントの権限をもらえない環境だけ `false` にする |
| `project_budget_jpy` | （任意。既定 `30000`）共有プロジェクト全体の月額予算（円） |
| `budget_alert_emails` | （任意）予算アラートを受け取るメールアドレスの一覧。空でも、課金アカウントの管理者と Pub/Sub トピック `fga-budget-alerts` には通知される |
| `stop_billing_at_budget` | （任意。既定 `false`）`true` にすると、プロジェクト全体の実績が `project_budget_jpy` に達したときに、関数 `fga-budget-stop` がプロジェクトから課金アカウントを外す。**同居する全アプリが止まる**（[platform_design.md §3.5](./platform_design.md)） |
| `max_instances_per_function` | （任意。既定 `3`）関数 1 つの `maxInstances` の上限。超えると `pnpm policy` が止める |
| `enable_db_audit_alerts` | （任意。既定 `true`）Firestore のデータベース作成の監査アラートを作るか |
| `security_alert_emails` | （任意）監査アラートを受け取るメールアドレスの一覧。**空だと Pub/Sub トピック `fga-governance-alerts` にしか届かない**ので、1 つは入れる |

予算アラートそのものは通知だけで、課金は止まらない。請求に上限を付けるなら `stop_billing_at_budget` を `true` にする（[platform_design.md §3.5](./platform_design.md)）。

### Google ログインの有効化

Google ログインには OAuth クライアントが必要だが、API（Terraform）からは作れない。次のどちらかで行う。

- **A. Firebase コンソールで有効化する（簡単）**：Firebase コンソール → Authentication → ログイン方法 → Google を有効にする。OAuth クライアントは自動で作られる。
  Terraform の `google_identity_platform_config` は Google プロバイダを管理していないので、apply しても元に戻らない。
- **B. Terraform で管理する**：Google Cloud コンソール → API とサービス → 認証情報で「OAuth クライアント ID（ウェブ アプリケーション）」を作り、承認済みのリダイレクト URI に `https://<project_id>.firebaseapp.com/__/auth/handler` を追加する。ID とシークレットを `platform/terraform/terraform.tfvars`（Git 管理外）の `google_oauth_client_id` / `google_oauth_client_secret` に書いて、手順 6 をもう一度実行する。CI から apply するなら、同じ値をリポジトリのシークレット `GOOGLE_OAUTH_CLIENT_ID` / `GOOGLE_OAUTH_CLIENT_SECRET` にも登録する（登録しないと、CI の apply が Google プロバイダの設定を消す）。

## 2. 反映後の確認

```bash
terraform -chdir=platform/terraform output -json tenants
```

- `url`（`https://<site_prefix>-news-watcher.web.app`）・`database`・`runtime_service_account`・`deployer_service_account`・`log_view`・`web_config` が出ていること
- Firebase コンソール → Firestore → DB `news-watcher` → ルール に、`apps/news-watcher/firestore.rules` の内容が反映されていること
- 台帳の `admins` に書いたメールアドレスで `members/<email>`（role = admin）ができていること
- **分離の確認**（[platform_design.md §9](./platform_design.md#9-実機で分かったこと未確認事項)）：2 つ目のテナントを作ったら、①実行 SA が他のアプリの DB・関数にアクセスできないこと、②`deploy-<app>` で、関数の `serviceAccount` に他のアプリの実行 SA を書いたデプロイが `iam.serviceAccounts.actAs` のエラーになること、を確かめる

## 3. テナントを追加する

台帳は 2 か所ある（[platform_design.md §3.4](./platform_design.md)）。どちらに置くかは、`pnpm policy` が確かめる。

**セルフサービス**（Tier 0・非機密。標準の Rules テンプレートか、静的検査を通る社内限定の `firestore.rules`。シークレットは通知用 Webhook だけ）

1. `platform/catalog/self-service/<id>.yaml` を追加する PR を出す（レビュー不要。CI が通ればマージしてよい）。`github_maintainers` に、このアプリを変更してよい人の GitHub ユーザー名を書く
2. マージすると `deploy.yml` が plan を取り、中身がそのアプリのテナントの作成・変更だけなら、承認なしで apply する（`platform-apply-auto`）。ほかの変更が混ざっていれば、承認つきのレーンに回る
3. データベースが作られると、`security_alert_emails` に通知が届く。台帳のオーナー・データ区分を確かめる

台帳に必ず書くのは `owners` と `github_maintainers` の 2 つ。ほかは省くと安全な側の既定値になる（[self-service/README.md](../platform/catalog/self-service/README.md)）。

**アプリを止める・再開する**

- 止める：台帳のそのアプリに `enabled: false` を足してマージする。画面・データベース（Rules を全拒否）・関数（実行 SA を無効）が止まる。データは消えない
- 再開する：`enabled: false` を消してマージする。セルフサービスのアプリは、CI が画面をデプロイし直す。`apps.yaml` のアプリは、Actions の deploy を `app=<id>` で手動実行する
- 有効期限（`expires`）を過ぎたアプリは、毎日の定期実行（`deploy.yml` の `schedule`）が同じ方法で止める。続けるなら `expires` を延ばす

**予算を使い切って課金が止まったとき**（`stop_billing_at_budget: true` の環境）

1. 何が費用を使ったかを、請求レポート（ラベル `app`）で確かめ、原因のアプリを `enabled: false` で止める
2. ★ 課金アカウントを付け直す：`gcloud billing projects link <project_id> --billing-account=<課金アカウント ID>`（課金アカウントの管理者が行う）
3. 同じ月のうちは、通知が届くたびにまた止まる。続けるなら `project_budget_jpy` を上げて反映する

**エンジニア確認**（独自の Rules・シークレット・外部への送信・Tier 1）

1. `platform/catalog/apps.yaml` に 1 件追加する PR を出す（エンジニア組織が承認。CODEOWNERS）。`rules_template: custom` なら、同じ PR で `.github/CODEOWNERS` に `/apps/<id>/firestore.rules  <エンジニア組織のチーム>` の行を足す（なければ `pnpm policy` が止める）
2. `rules_template: custom` で `apps/<id>/firestore.rules` がまだなければ、全拒否の Rules が反映される
3. ★ マージすると `deploy.yml` の platform ジョブが plan を表示し、Environment `platform` の承認後に apply する（ローカルなら `./scripts/deploy_platform.sh`）

## 4. Security Rules を変更する

1. アプリ作成者が `apps/<id>/firestore.rules` を変更し、エミュレータで確かめて PR を出す
2. セルフサービスのアプリ：`pnpm policy` の静的検査（`isInternal()`・末尾のデフォルト拒否）が通れば、レビューなしでマージしてよい。レビューする台帳（`apps.yaml`）のアプリ：エンジニア組織がレビューしてマージ（CODEOWNERS）
3. ★ `deploy.yml` の platform ジョブが反映する（セルフサービスは承認なし、`apps.yaml` のアプリは Environment `platform` の承認の後。ローカルなら `./scripts/deploy_platform.sh`）。デプロイ SA は Rules を反映できない

## 5. アプリをデプロイする

- 通常：`main` へのマージで、変更のあったアプリだけを `deploy.yml` が 3 つのジョブでデプロイする
  1. `app-build`：テストとビルド（Google Cloud の認証情報を取れないジョブ）
  2. `app-deploy`：関数・インデックス（`scripts/deploy_app.sh <app>` を、そのテナントの `deploy-<app>` として実行）
  3. `app-hosting`：画面（`scripts/deploy_hosting.sh <app>` を、共有の `fga-hosting` として実行。アプリのコードは実行しない）
- 初回や CI を使わない検証：`deployer_impersonators` に入っているエンジニアが、デプロイ SA になりすましてローカルから実行する

```bash
pnpm install --frozen-lockfile && pnpm build

# 関数・インデックス（テナントのデプロイ SA）
CLOUDSDK_CONFIG=~/.config/gcloud-fga-deploy-news-watcher gcloud auth application-default login \
  --impersonate-service-account=deploy-news-watcher@<project_id>.iam.gserviceaccount.com
./scripts/deploy_app.sh news-watcher

# 画面（Hosting のデプロイ SA）
CLOUDSDK_CONFIG=~/.config/gcloud-fga-hosting gcloud auth application-default login \
  --impersonate-service-account=fga-hosting@<project_id>.iam.gserviceaccount.com
./scripts/deploy_hosting.sh news-watcher
```

- どちらのスクリプトも、ローカルでは端末に残っている `firebase login` を使わない（デプロイ SA のなりすましだけを使う）。`pnpm exec firebase deploy` を直接実行しない
- `firebase.json` に `predeploy` は書けない（`pnpm policy` が止める）。先に `pnpm build` を実行する
- 失敗の原因を調べるときは `FGA_FIREBASE_DEBUG=1 ./scripts/deploy_app.sh <app>`（firebase-tools の `--debug`）
- news-watcher の配信先：台帳の `secrets` で作られたシークレット（`NEWS_WATCHER_SLACK_WEBHOOK_GENERAL`）に、オーナーが Webhook URL を登録する。**関数が参照するシークレットに値（バージョン）が 1 つもないと、デプロイは `has no latest version of the secret` で止まる**ので、初回のデプロイの前に登録する

```bash
printf '%s' 'https://hooks.slack.com/services/…' | gcloud secrets versions add NEWS_WATCHER_SLACK_WEBHOOK_GENERAL --data-file=- --project <project_id>
```

## 6. GitHub Actions からデプロイする

| 設定 | 内容 |
|---|---|
| リポジトリの変数 `GCP_WIF_PROVIDER` | `bootstrap_project.sh` の最後に表示される値（`projects/<番号>/locations/global/workloadIdentityPools/github/providers/github-actions`）。**未設定の間は、デプロイのジョブは何もしない** |
| Environment `platform-auto`・`hosting`・`app-<app>` | **作らなくてよい**（最初の実行で GitHub が自動で作る。保護も要らない）。SA の借用を「どのジョブか」で分けるための名前で、`platform-auto` は plan とセルフサービスの自動反映、`hosting` は画面のデプロイ、`app-<app>` はそのアプリの関数のデプロイが使う。絞りたければ、各 Environment の Deployment branches を `main` だけにする |
| Environment `platform` | Settings → Environments で作り、Required reviewers にエンジニア組織を入れる。Terraform の apply（Security Rules の反映を含む）は、plan を見た人が承認するまで実行されない（セルフサービスのアプリのテナントの払い出しだけは、承認なしで進む）。private リポジトリでは、GitHub のプランによって Required reviewers を設定できない。その場合は PR のレビューだけが歯止めになる |
| ブランチ保護（`main`） | PR を必須にし、「Require review from Code Owners」と CI（`CI` ワークフローの `policy / test / build`）の成功を必須にする。**CI の成功を必須にしないと、担当者の検査（他人のアプリを変える PR を止める）が効かない** |
| `platform/config.json` の `platform_maintainers` | エンジニア組織の GitHub ユーザー名を入れる（どのアプリも変更できる人） |
| `.github/CODEOWNERS` | 雛形の所有者を、自分の組織のチーム（例: `@your-org/platform-engineers`）に書き換える |
| シークレット（任意） | Google ログインを Terraform で管理する場合の `GOOGLE_OAUTH_CLIENT_ID` / `GOOGLE_OAUTH_CLIENT_SECRET` |

SA を借用できるのは、`deploy_ref`（既定 `main`）で動く、決まった Environment のジョブだけ（[platform_design.md §4.3](./platform_design.md#43-スコープの作り方どのジョブがどの-sa-を借用できるか)）。PR のブランチで動くワークフローや、Environment を指定しないジョブは、Google Cloud の認証情報を取得できない。

| Environment | 借用できる SA | 使うジョブ |
|---|---|---|
| `platform`（Required reviewers） | `terraform-sa` | `platform-apply` |
| `platform-auto` | `terraform-sa` | `platform-plan`・`platform-apply-auto` |
| `hosting` | `fga-hosting` | `app-hosting`（アプリのコードを実行しない） |
| `app-<app>` | `deploy-<app>` | `app-deploy`（そのアプリの関数のコードが動く） |

## 7. 破棄する

| 手順 | 内容 |
|---|---|
| ★ `./scripts/destroy_platform.sh` | テナントと共有 PJ の設定を destroy（**全アプリのデータが消える**）。firebase deploy で作った Functions・Hosting のリリースは残る |
| ★ `./scripts/destroy_platform.sh --delete-project` | さらにブートストラップを destroy して、GCP プロジェクトごと削除する |

## 8. ハマりどころ

- **サービスエージェントの作成が遅れる**：`deploy_platform.sh` が `generateServiceIdentity` を先に呼ぶ。それでも「Service agent does not exist」が出たら 1〜2 分待って再実行する
- **Terraform SA の借用が効かない**：bootstrap の直後は 1〜2 分待つ
- **Hosting のサイト ID が使われている**：サイト ID は世界で一意。`platform/config.json` の `site_prefix` を変える（Auth の許可ドメインと API キーのリファラも自動で追従する）
- **既存のプロジェクトを使うとき**：`platform/config.json` の `project_id` には、表示名ではなくプロジェクト ID を書く（`gcloud projects list` の `PROJECT_ID` 列。コンソールで作ると `<名前>-<数字>` になっていることが多い）
- **ローカルのデプロイが `iam.serviceAccounts.ActAs` の不足で止まる（権限は付いているのに）**：firebase-tools は、端末に残っている `firebase login`（個人のアカウント）を ADC より優先して使う。`scripts/deploy_app.sh`・`scripts/deploy_hosting.sh` は、ローカルでは設定の置き場所（`XDG_CONFIG_HOME`）を空の一時ディレクトリに切り替えて、デプロイ SA のなりすましだけが使われるようにしている（個人のログインは消さない）
- **デプロイが `Cloud Secret Manager has no latest version of the secret ...` で止まる**：関数が `defineSecret` で参照するシークレットに、値が登録されていない。オーナーが値を登録してから再実行する（[§5](#5-アプリをデプロイする)）
- **初回の関数デプロイで Firestore トリガーだけ失敗する**（`Permission denied while using the Eventarc Service Agent`）：Eventarc のサービスエージェントの権限が反映されるまで数分かかる。数分待って再実行する（成功した関数はそのまま残る）
- **画面の配信先（「どこへ」）が空**：配信先は Secret Manager ではなく Firestore の `channels` から読む。監視リストを反映する（[news_watcher_design.md §5.1](./news_watcher_design.md)）
- **Google ログインのポップアップが `The requested action is invalid.` になる**：ログイン処理は PJ の既定ドメインで動く。プロジェクト ID に `firebase` などの予約語を含むと既定サイトの ID が変わるので（例: `firebase-xxx` → `fir-xxx`）、`platform/config.json` に `auth_handler_domain` を足して `/__/firebase/init.json` の `authDomain` を指定し、`./scripts/deploy_platform.sh` で反映する（API キーの許可リファラが変わる。反映に数分かかる）。`scripts/deploy_hosting.sh` は、Hosting をデプロイした後にこの食い違いを確かめて、直し方を表示する
- **予算アラートの作成が権限エラーになる**（`billing.budgets.create`）：Terraform SA に、課金アカウントの `roles/billing.costsManager` が要る。`bootstrap_project.sh` が付けるが、実行する人に課金アカウントの IAM を変える権限がないと失敗する。課金アカウントの管理者に付けてもらうか、もらえない環境だけ `platform/config.json` に `"enable_budgets": false` を書く
- **監査アラートの Pub/Sub の権限付与が `does not exist` で失敗する**：Cloud Monitoring の通知用サービスエージェントは、最初の Pub/Sub 通知チャネルを作ったときにできる。1〜2 分待って `./scripts/deploy_platform.sh` を再実行する
- **0.1.0 の構成で作った環境に、予算・監査アラートを取り込むとき**：先に `./scripts/bootstrap_project.sh` を再実行する（Terraform SA に、アラートと Pub/Sub・課金アカウントの権限を足す。`--plan` で、追加だけで削除がないことを確かめる）。その後で `./scripts/deploy_platform.sh`。台帳には `handles_pii` と `rules_template` を足す（`pnpm policy` が指摘する）
- **0.2.0 までの構成（共有のデプロイ SA `fga-deployer`）で作った環境を移行するとき**：①`./scripts/bootstrap_project.sh --plan` で、Workload Identity Federation のプロバイダの変更（`attribute.repo_ref_env` の追加・`ref` の条件）と `terraform-sa` の借用元の差し替えだけであることを確かめて再実行する。②台帳に `github_maintainers` を、`platform/config.json` に `platform_maintainers` を足し、各アプリの `firebase.json` から `predeploy` を消す（`pnpm policy` が指摘する）。③`./scripts/deploy_platform.sh --plan` で、`fga-deployer` の削除と、`deploy-<app>`・`fga-hosting`・ログバケットの作成であることを確かめて反映する。④`main` にマージして、`deploy.yml` の 3 つのジョブが通ることを確かめる（①の後、③が終わるまでの間は CI からデプロイできない）
- **`app-deploy` が `Permission 'iam.serviceAccounts.getAccessToken' denied` / `unauthorized_client` で止まる**：そのアプリのテナント（`deploy-<app>`）がまだ払い出されていないか、Environment の名前が `app-<app>` と合っていない。`terraform output -json tenants` の `deployer_service_account` を確かめる
- **オーナーが自分の関数のログを見る**：Logs Explorer の「範囲を絞り込む（Refine scope）」→「ログビュー」で、ログバケット `app-<app>` のビュー `owners` を選ぶ。既定の範囲（`_Default`）は見られない。ログは `_Default` とアプリのログバケットの両方に入るので、ログの量が多いアプリでは取り込みの費用が 2 重になる
- **ログバケットを消した直後に、同じ app id で作り直せない**：削除したログバケットは 7 日間「削除待ち」で残る。待つか、コンソールで復元してから `terraform import` する
- **最小権限の `firebase deploy` が止まる**：[platform_design.md §9](./platform_design.md#9-実機で分かったこと未確認事項) に、原因と Terraform 側の対処をまとめている
