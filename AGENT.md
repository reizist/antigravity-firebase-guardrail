# AGENT.md — このリポジトリで作業する AI エージェントへ

非エンジニア（業務部門）が AI エージェントと一緒に社内アプリを作り、配布できる環境を、**エンジニア組織の統制（ガバナンス）を保ったまま** Firebase の上に作るリポジトリ。アプリは、1 つの共有 GCP プロジェクトの中の「テナント」（専用の Hosting サイト・Firestore DB・Functions codebase・実行 SA）として同居させる。

応答は日本語で行う。

## まず、依頼の種類を見分ける

| 依頼 | 使う Skill | 相手 |
|---|---|---|
| 「〇〇するアプリを作って」「このアプリを直して」 | [`build-firebase-app`](./.agents/skills/build-firebase-app/SKILL.md) | アプリを作りたい人（エンジニアとは限らない） |
| 「Firebase の初期環境を構築して」「基盤をセットアップして」 | [`init-firebase-platform`](./.agents/skills/init-firebase-platform/SKILL.md) | エンジニア（Google Cloud の管理者） |

どちらか分からないときは聞く。**アプリを作りたい人の依頼で、基盤（`platform/`・`scripts/`・`.github/`）を変更しない。**

## ディレクトリ構成

| パス | 持ち主 | 内容 |
|---|---|---|
| `platform/config.json` | エンジニア組織 | 環境の値（プロジェクト ID・リージョン・社内ドメイン・サイトの接頭辞・GitHub リポジトリ・エンジニア組織の GitHub ユーザー名・予算と監査アラートの通知先）。Terraform・スクリプト・CI・アプリのビルドが、この 1 か所を読む |
| `platform/catalog/apps.yaml` | エンジニア組織 | アプリ台帳（エンジニア組織がレビューするアプリ：独自の Rules・シークレット・外部への送信・Tier 1）。1 件追加すると、テナントが払い出される |
| `platform/catalog/self-service/<app>.yaml` | アプリのオーナー | アプリ台帳（標準の型に収まる Tier 0 のアプリ。1 アプリ 1 ファイル）。レビューも承認もなしで反映される。型から外れた内容は CI が止める |
| `platform/rules-templates/` | エンジニア組織 | 事前に承認した標準の Security Rules（`internal-team-collab` / `internal-author-only`） |
| `platform/terraform/bootstrap/` | エンジニア組織 | 共有 PJ・Terraform SA・tfstate バケット・WIF（最初に 1 回だけ） |
| `platform/terraform/` | エンジニア組織 | 共有 PJ の設定（API・Firebase・Auth・Hosting のデプロイ SA・npm リモートリポジトリ・予算アラート・予算を使い切ったら課金を止める関数（ソースは `platform/budget-stop/`）・データベース作成の監査アラート）と、`modules/app-tenant`（1 アプリ分のテナント。実行 SA・デプロイ SA・ログも含む）の for_each |
| `platform/policies/` | エンジニア組織 | CI のポリシーチェックとレーンの判定（`pnpm policy`）、自動で反映してよい plan かの確認（`plan-guard.mjs`）、依存の許可リスト |
| `apps/<app>/` | アプリのオーナー（台帳の `github_maintainers`） | 1 ディレクトリ ＝ 1 アプリ ＝ 1 テナント。`firebase.json`・`firestore.rules`（独自の Rules のとき）・`web/`・`functions/` |
| `scripts/` | エンジニア組織 | `bootstrap_project.sh` / `deploy_platform.sh` / `deploy_app.sh`（関数・インデックス） / `deploy_hosting.sh`（画面） / `destroy_platform.sh` |
| `.github/` | エンジニア組織 | `ci.yml`（PR の検査と、データの取り扱いの注意・判定のコメント）・`deploy.yml`（main から反映）・`CODEOWNERS`・PR テンプレート |
| `.agents/skills/` | エンジニア組織 | 上の 2 つの Agent Skill |
| `docs/` | エンジニア組織 | [`platform_design.md`](./docs/platform_design.md)（設計）・[`news_watcher_design.md`](./docs/news_watcher_design.md)（見本アプリ）・[`runbook.md`](./docs/runbook.md)（手順） |

## 作業ルール（全員共通）

- **アプリの名前は [`platform_design.md` §3.1](./docs/platform_design.md) に従う**：サイト `<site_prefix>-<app>`、DB `<app>`、codebase `<app>`、関数は `<appのcamelCase>-<関数名>`、実行 SA `app-<app>@`、シークレット `<APP>_<名前>`（英大文字とアンダースコア）
- **Tier 0 のアプリでは HTTP 関数（`onRequest` / `onCall`）を作らない**。画面からは Firestore に書き込むだけにし、処理は Firestore トリガーと定期実行（`onSchedule`）の関数で行う
- **アプリを作る前に、扱うデータを確かめる**（個人情報・社外秘・外部への送信・保持期間）。標準の型に収まるなら `platform/catalog/self-service/` に、それ以外は `platform/catalog/apps.yaml` に登録する。Tier 0 に個人情報・社外秘を入れない
- **Security Rules の本番への反映は、platform の Terraform だけが行う**。標準テンプレートを使うか、`apps/<app>/firestore.rules` を書き、確かめ、PR を出すところまでがアプリ側の作業。`firebase deploy` に Rules を含めない。デプロイ SA に `firebaserules.*` の反映権限を付けない
- **他のアプリを変更しない**。変更してよいのは、台帳の `github_maintainers` に依頼者の GitHub ユーザー名があるアプリだけ（PR を出した人・push した人を CI が確かめる）。他のアプリの `apps/<app>/` や `self-service/<app>.yaml` を直す必要があれば、そのアプリの担当者かエンジニア組織に頼む
- **`firebase.json` に `predeploy` / `postdeploy` を書かない**。ビルドは `pnpm build` で行う（CI では、認証情報のないジョブが先にビルドする）
- **`(default)` データベースと既定のバケットは作らない・使わない**。Firestore は必ずアプリの名前の DB を指定する
- **秘密情報（Webhook URL など）は Secret Manager にだけ保存する**。コード・Firestore・`firebase.json`・`web/`・Git に書かない。`*.tfvars`・`*.tfstate`・`.secret.local`・サービスアカウントの鍵を commit しない
- 言語は TypeScript（Node.js 24。`.nvmrc`）。ローカルでは Firebase Emulator Suite（Java 21 以上が必要）で確かめ、**プロジェクト ID は必ず `demo-<app>`** にする（本物のプロジェクトにつながらない）
- **本番へのデプロイは GitHub Actions からだけ行う**。ローカルから `firebase deploy` しない（例外：基盤を構築するエンジニアが、デプロイ SA になりすまして行う初回の確認）。デプロイ SA はテナントごと（`deploy-<app>`）で、他のアプリの実行 SA を関数に割り当てることはできない
- **パッケージ管理は pnpm だけを使う**（`npm` / `npx` / `yarn` は使わない）。firebase-tools はグローバルに入れず、`pnpm exec firebase` で使う
- **依存を増やさない**。`pnpm-workspace.yaml` の `minimumReleaseAge`（7 日）・`trustPolicy`・`blockExoticSubdeps`・`strictDepBuilds`・`allowBuilds` を緩めない。依存の追加や設定の例外は、理由を書いてエンジニア組織の承認を得る（[`platform_design.md` §7.2](./docs/platform_design.md)）
- 関数は esbuild で `lib/index.js` の 1 ファイルにまとめる。`functions/package.json` の `dependencies` は `firebase-admin` と `firebase-functions` だけ（版は固定）、残りは `devDependencies`
- **クラウドのリソースを変更する操作（`terraform apply` / `destroy`・`firebase deploy`・IAM の変更）は、内容を見せてユーザーの承認を得てから行う**
- `main` に直接 push しない。作業ブランチに commit して PR を出す
- 設計を変えるときは、先に `docs/` を更新する

## 変更したら確かめる

```bash
pnpm install --frozen-lockfile
pnpm policy        # ポリシーチェック（台帳・担当範囲・HTTP 関数の禁止・Rules・依存・秘密情報）とレーンの判定
                   # 担当者の検査も手元で確かめるなら: FGA_PR_ACTORS=<GitHub ユーザー名> FGA_BASE_REF=origin/main pnpm policy
pnpm typecheck && pnpm test && pnpm build
terraform fmt -check -recursive platform/terraform   # Terraform を変えたとき
```
