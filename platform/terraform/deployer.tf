# ==============================================================================
# デプロイの ID（GitHub Actions が Workload Identity Federation で借用する）
#
#   deploy-<app>（テナントごと。modules/app-tenant）
#       関数・インデックスのデプロイ。firebase deploy は関数のコードを読み込んで実行するので、
#       このジョブではアプリのコードが動く。そこで SA をテナントごとに分け、
#       借用できる実行 SA を自分の app-<app>@ だけにする（他のアプリの実行 SA で関数を動かせない
#       ＝ 他のアプリの DB・シークレットに届かない）。
#       借用できるのは Environment "app-<app>" のジョブだけ
#   fga-hosting（共有。このファイル）
#       Hosting のデプロイ。Hosting の権限はサイト単位で付けられない（PJ 単位）ので、
#       アプリのコードを一切実行しないジョブ（scripts/deploy_hosting.sh）だけに持たせ、
#       デプロイ先のサイトは台帳の app id から基盤が決める。
#       借用できるのは Environment "hosting" のジョブだけ
#
#   どちらにも付けないもの: Security Rules の反映（firebaserules.*）・DB の作成・PJ の IAM の変更・
#   シークレットの値の読み取り。Rules の反映は Terraform（terraform-sa）だけ（docs/platform_design.md §3.3）
#
#   このファイルには、テナントごとのデプロイ SA が共通で使うもの（カスタムロール・ビルド SA・
#   サービスエージェントのロール）と fga-hosting を置く
# ==============================================================================

locals {
  # principalSet の先頭（この後ろに GitHub Environment の名前を付ける）
  github_principal_prefix = "principalSet://iam.googleapis.com/${local.github_wif_pool_name}/attribute.repo_ref_env/${local.github_repository}:${local.deploy_ref}"
}

# ------------------------------------------------------------------------------
# Hosting のデプロイ SA（fga-hosting）
# ------------------------------------------------------------------------------
resource "google_service_account" "hosting" {
  project      = local.project_id
  account_id   = "fga-hosting"
  display_name = "Citizen apps hosting deployer (GitHub Actions)"
  description  = "Hosting のデプロイ専用。アプリのコードを実行しないジョブだけが借用する"

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "hosting" {
  for_each = toset([
    "roles/firebasehosting.admin", # Hosting のデプロイ（サイト単位の IAM はない）
    "roles/firebase.viewer",       # firebase CLI がプロジェクト情報を読む
    "roles/serviceusage.serviceUsageConsumer",
  ])
  project = local.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.hosting.email}"
}

resource "google_service_account_iam_member" "hosting_github" {
  service_account_id = google_service_account.hosting.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "${local.github_principal_prefix}:hosting"
}

# エンジニア組織によるローカルからの借用（CI を作る前の初回デプロイ用）
resource "google_service_account_iam_member" "hosting_impersonators" {
  for_each           = toset(local.deployer_impersonators)
  service_account_id = google_service_account.hosting.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.key
}

# ------------------------------------------------------------------------------
# Functions（第 2 世代）のビルド SA
#   Cloud Functions のビルドは既定で Compute Engine の既定 SA で実行されるが、
#   組織ポリシー（iam.automaticIamGrantsForDefaultServiceAccounts）で既定 SA への自動付与を止めている組織では、
#   既定 SA にロールが付かない。ビルドに必要なロールだけを付ける。
#   （関数の実行 SA は各アプリの app-<id>@ を必ず指定させるので、既定 SA が実行に使われることはない）
#   各テナントのデプロイ SA がこの SA を使えるようにする設定は modules/app-tenant
# ------------------------------------------------------------------------------
locals {
  compute_default_sa = "${data.google_project.this.number}-compute@developer.gserviceaccount.com"
  appspot_default_sa = "${local.project_id}@appspot.gserviceaccount.com"
}

resource "google_project_iam_member" "functions_builder" {
  project = local.project_id
  role    = "roles/cloudbuild.builds.builder"
  member  = "serviceAccount:${local.compute_default_sa}"

  depends_on = [google_project_service.apis]
}

# firebase-tools は PJ で最初に関数をデプロイするとき、次のプロジェクト IAM を確認し、なければ自分で付けようとする
# （checkIam.js の ensureServiceAgentRoles）。デプロイ SA にはプロジェクト IAM を変える権限がないので、ここで付けておく。
#   - Pub/Sub のサービスエージェント: Eventarc（Pub/Sub 経由）が関数を呼ぶときの OIDC トークンの発行に必要
#   - Compute Engine の既定 SA: firebase-tools がトリガーの既定 SA とみなして確認する。この基盤の関数は app-<app>@ で
#     実行・呼び出しされるので使われないが、確認を通すために必要（ビルドはこの SA で動くので、リスクは docs/platform_design.md §9）
resource "google_project_iam_member" "functions_service_agents" {
  for_each = {
    pubsub_token_creator   = { role = "roles/iam.serviceAccountTokenCreator", member = "serviceAccount:service-${data.google_project.this.number}@gcp-sa-pubsub.iam.gserviceaccount.com" }
    compute_run_invoker    = { role = "roles/run.invoker", member = "serviceAccount:${local.compute_default_sa}" }
    compute_event_receiver = { role = "roles/eventarc.eventReceiver", member = "serviceAccount:${local.compute_default_sa}" }
  }
  project = local.project_id
  role    = each.value.role
  member  = each.value.member

  depends_on = [google_project_service.apis]
}

# 既定のロールにない、関数のデプロイに必要な最小限の権限（docs/platform_design.md §9）。各テナントのデプロイ SA に付ける
#   - run.services.setIamPolicy: firebase-tools がスケジュール関数の Cloud Run サービスに invoker（実行 SA）を設定する
#   - firebaserules.rulesets.test: firebase.json に rules があると、インデックスのデプロイでも Rules のコンパイル確認が呼ばれる
#     （コンパイルの確認だけで、Rules の作成・反映はできない。反映は terraform-sa だけ）
# destroy すると削除済み（7 日間）になるが、同じ role_id で作り直すと provider が復元する
resource "google_project_iam_custom_role" "deployer_extras" {
  project     = local.project_id
  role_id     = "fgaDeployerExtras"
  title       = "FGA deployer extras"
  description = "テナントのデプロイ SA（deploy-<app>）に追加で必要な権限（スケジュール関数の invoker 設定・Rules のコンパイル確認）"
  permissions = [
    "run.services.getIamPolicy",
    "run.services.setIamPolicy",
    "firebaserules.rulesets.test",
  ]
}
