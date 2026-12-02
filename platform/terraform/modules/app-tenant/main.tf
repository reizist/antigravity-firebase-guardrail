# ==============================================================================
# 1 アプリ分のテナント（共有プロジェクトの中で、アプリごとに分けるもの）
#   名前の付け方は docs/platform_design.md §3.1
#     Hosting サイト   : <site_prefix>-<id>          （例: fga-news-watcher）
#     Firestore DB     : <id>                        （例: news-watcher）
#     Web アプリ・API キー: <site_prefix>-<id>-web   （リファラと API を絞った API キー）
#     実行 SA          : app-<id>@                   （自分の DB・自分のシークレットだけ）
#     デプロイ SA      : deploy-<id>@                （関数・インデックスのデプロイ。借用できる実行 SA は自分の app-<id>@ だけ）
#     ログ             : ログバケット app-<id>       （自分の関数のログ。オーナーはビュー owners から読める）
#     関数名           : <idのcamelCase>-<関数名>    （Cloud Run のサービス名は <idからハイフンを除いたもの>-...）
#     シークレット     : <ID>_<名前>（英大文字・アンダースコア。firebase-tools の制約）
#     Security Rules   : Terraform だけが反映する（§3.3）。台帳の rules_template が
#                        標準テンプレートなら platform/rules-templates/<名前>.rules、custom なら apps/<id>/firestore.rules
#     TTL              : 台帳の ttl_collections に書いたコレクションの expiresAt（期限を過ぎたドキュメントを自動で消す）
# ==============================================================================

locals {
  id_parts       = split("-", var.app_id)
  camel_id       = join("", concat([local.id_parts[0]], [for p in slice(local.id_parts, 1, length(local.id_parts)) : title(p)]))
  service_prefix = "${replace(var.app_id, "-", "")}-" # 第 2 世代の Functions の Cloud Run サービス名（小文字化される）
  site_id        = "${var.site_prefix}-${var.app_id}"
  owners         = try(var.app.owners, [])
  # admins を省くと、owners のうち個人（user:<メール>）がアプリ内の最初の admin になる
  admins          = try(var.app.admins, null) != null ? var.app.admins : [for o in local.owners : trimprefix(o, "user:") if startswith(o, "user:")]
  secret_names    = coalesce(try(var.app.secrets, null), [])
  database_name   = "projects/${var.project_id}/databases/${var.app_id}"
  tier            = tostring(try(var.app.tier, 0))
  department      = lower(replace(try(var.app.department, "unknown"), "/[^a-zA-Z0-9_-]/", "-"))
  data_class      = try(var.app.data_class, "internal")
  rules_template  = try(var.app.rules_template, "internal-team-collab")
  ttl_collections = coalesce(try(var.app.ttl_collections, null), [])
  rules_exists    = fileexists(var.rules_file)
  deny_all_rules  = <<-EOT
    rules_version = '2';
    // apps/${var.app_id}/firestore.rules がまだないため、すべて拒否する（platform の Terraform が反映）
    service cloud.firestore {
      match /databases/{database}/documents {
        match /{document=**} {
          allow read, write: if false;
        }
      }
    }
  EOT

  stopped_rules = <<-EOT
    rules_version = '2';
    // ${var.app_id} は止めてある（台帳の enabled: false か、有効期限切れ）ため、すべて拒否する（platform の Terraform が反映）
    service cloud.firestore {
      match /databases/{database}/documents {
        match /{document=**} {
          allow read, write: if false;
        }
      }
    }
  EOT

  rules_content = (
    !var.enabled ? local.stopped_rules
    : local.rules_template != "custom" ? file("${var.rules_templates_dir}/${local.rules_template}.rules")
    : local.rules_exists ? file(var.rules_file) : local.deny_all_rules
  )

  app_labels = merge(var.labels, {
    app        = var.app_id
    tier       = local.tier
    owner-team = local.department
    data-class = local.data_class
  })
}

# ------------------------------------------------------------------------------
# 1. Firestore（アプリ専用のデータベース。Security Rules とインデックスも DB ごとに独立）
# ------------------------------------------------------------------------------
resource "google_firestore_database" "app" {
  project                           = var.project_id
  name                              = var.app_id
  location_id                       = var.region
  type                              = "FIRESTORE_NATIVE"
  concurrency_mode                  = "OPTIMISTIC"
  app_engine_integration_mode       = "DISABLED"
  point_in_time_recovery_enablement = "POINT_IN_TIME_RECOVERY_DISABLED"
  delete_protection_state           = "DELETE_PROTECTION_DISABLED"
  deletion_policy                   = "DELETE"
}

# 1b. TTL（台帳の ttl_collections に書いたコレクション。expiresAt を過ぎたドキュメントを Firestore が消す）
resource "google_firestore_field" "ttl" {
  for_each   = toset(local.ttl_collections)
  project    = var.project_id
  database   = google_firestore_database.app.name
  collection = each.value
  field      = "expiresAt"

  ttl_config {}
}

# ------------------------------------------------------------------------------
# 2. Web アプリ登録・API キー・Hosting サイト
#    Firebase の Web API キーは画面に埋め込まれて公開されるため、
#    このアプリのサイトからの呼び出しと、Firebase の API だけに絞った専用キーを使う
# ------------------------------------------------------------------------------
resource "google_apikeys_key" "web" {
  project      = var.project_id
  name         = "${local.site_id}-web"
  display_name = "${var.app_id} (web)"

  restrictions {
    browser_key_restrictions {
      allowed_referrers = [
        "https://${local.site_id}.web.app/*",
        "https://${local.site_id}.firebaseapp.com/*",
        "https://${local.site_id}--*.web.app/*", # Hosting のプレビューチャネル
        # ログイン処理（/__/auth/handler）は PJ の既定ドメインで動き、そこからこのキーで Auth の設定を読む。
        # ないと、ログインのポップアップが「The requested action is invalid.」になる（2026-11-12）
        "https://${var.auth_handler_domain}/*",
      ]
    }

    dynamic "api_targets" {
      for_each = toset([
        "firebase.googleapis.com",
        "firebaseinstallations.googleapis.com",
        "firebaseappcheck.googleapis.com",
        "firestore.googleapis.com",
        "identitytoolkit.googleapis.com",
        "securetoken.googleapis.com",
      ])
      content {
        service = api_targets.value
      }
    }
  }
}

resource "google_firebase_web_app" "app" {
  provider        = google-beta
  project         = var.project_id
  display_name    = try(var.app.display_name, var.app_id)
  api_key_id      = google_apikeys_key.web.uid
  deletion_policy = "DELETE"
}

data "google_firebase_web_app_config" "app" {
  provider   = google-beta
  project    = var.project_id
  web_app_id = google_firebase_web_app.app.app_id
}

resource "google_firebase_hosting_site" "app" {
  provider = google-beta
  project  = var.project_id
  site_id  = local.site_id
  app_id   = google_firebase_web_app.app.app_id
}

# 2b. 止めたアプリは、画面の配信を止める（Hosting の「サイトを無効にする」リリース）
#     再開するときは、台帳を戻してから画面をデプロイし直す（CI が自動で行う。docs/runbook.md）
resource "google_firebase_hosting_release" "stopped" {
  provider = google-beta
  count    = var.enabled ? 0 : 1
  site_id  = google_firebase_hosting_site.app.site_id
  type     = "SITE_DISABLE"
  message  = "stopped by platform (enabled: false or expired)"
}

# ------------------------------------------------------------------------------
# 3. 実行 SA（関数はすべてこの SA で動かす。CI のポリシーチェックで serviceAccount の指定を必須にする）
# ------------------------------------------------------------------------------
resource "google_service_account" "runtime" {
  project      = var.project_id
  account_id   = "app-${var.app_id}"
  display_name = "${var.app_id} runtime"
  description  = "${var.app_id} の Cloud Functions 実行用。自分の Firestore DB とシークレットだけにアクセスできる"
  # 止めたアプリの関数は、この SA を無効にして動けなくする（Google Cloud の API を呼べず、スケジューラからも起動できない）
  disabled = !var.enabled
}

# 自分の DB だけ読み書きできる（IAM Conditions で DB 名を限定）
resource "google_project_iam_member" "runtime_datastore" {
  project = var.project_id
  role    = "roles/datastore.user"
  member  = "serviceAccount:${google_service_account.runtime.email}"

  condition {
    title       = "only-${var.app_id}-database"
    description = "Firestore DB ${var.app_id} だけ"
    expression  = "resource.name == \"${local.database_name}\" || resource.name.startsWith(\"${local.database_name}/\")"
  }
}

# 関数の起動（run.invoker）は、PJ 単位の IAM Conditions（resource.name）では絞れなかったため、ここでは付けない。
# デプロイの後に scripts/deploy_app.sh が、自分の関数のサービスごとに実行 SA の run.invoker を付ける（docs/platform_design.md §9）

# PJ 単位でしか付けられないもの（Gemini の呼び出し・ログ出力・Eventarc のイベント受信）
resource "google_project_iam_member" "runtime_project_roles" {
  for_each = toset([
    "roles/aiplatform.user",
    "roles/logging.logWriter",
    "roles/eventarc.eventReceiver",
  ])
  project = var.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.runtime.email}"
}

# ------------------------------------------------------------------------------
# 3b. デプロイ SA（deploy-<id>@。関数・インデックスのデプロイ用。Hosting は fga-hosting が別のジョブで行う）
#     firebase deploy は関数のコードを読み込んで実行するので、デプロイのジョブではアプリのコードが動く。
#     そのため SA をテナントごとに分け、次の 2 つで「自分のテナントの中だけ」にする
#       - 借用できる実行 SA は自分の app-<id>@ だけ（他のアプリの実行 SA で関数を作る・更新することができない
#         ＝ 他のアプリの DB・シークレットに届かない）
#       - この SA を借用できるのは、GitHub Environment "app-<id>" のジョブだけ
#     関数の作成・スケジューラ・Eventarc・インデックスのロールは PJ 単位でしか付けられないので、
#     他のアプリの関数を消す・止めることは IAM では防げない（docs/platform_design.md §3.2）
# ------------------------------------------------------------------------------
resource "google_service_account" "deployer" {
  project      = var.project_id
  account_id   = "deploy-${var.app_id}"
  display_name = "${var.app_id} deployer (GitHub Actions)"
  description  = "${var.app_id} の関数・インデックスのデプロイ用。Security Rules・Hosting・他のアプリの実行 SA の権限は持たない"
}

resource "google_project_iam_member" "deployer" {
  for_each = toset([
    "roles/datastore.indexAdmin",     # Firestore のインデックス
    "roles/cloudfunctions.developer", # Functions のデプロイ
    "roles/cloudscheduler.admin",     # スケジュール関数のジョブ
    "roles/eventarc.developer",       # Firestore トリガー
    "roles/run.viewer",               # 第 2 世代の Functions の状態確認
    "roles/artifactregistry.reader",  # npm リモートリポジトリからの取得
    "roles/secretmanager.viewer",     # 関数が使うシークレットの存在確認（値は読まない）
    "roles/firebase.viewer",          # firebase CLI がプロジェクト情報を読む
    "roles/serviceusage.serviceUsageConsumer",
  ])
  project = var.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

# スケジュール関数の invoker 設定・Rules のコンパイル確認（カスタムロール fgaDeployerExtras。../../deployer.tf）
resource "google_project_iam_member" "deployer_extras" {
  project = var.project_id
  role    = var.deployer_extras_role
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

# 関数に割り当てられる実行 SA は、自分の app-<id>@ だけ
resource "google_service_account_iam_member" "deployer_act_as_runtime" {
  service_account_id = google_service_account.runtime.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}

# firebase-tools が関数のデプロイ前に actAs を確認する既定 SA（ビルド用の Compute Engine の既定 SA と、
# ロールを何も持たない App Engine の既定 SA。docs/platform_design.md §9）
resource "google_service_account_iam_member" "deployer_act_as_build" {
  for_each           = toset(var.build_service_accounts)
  service_account_id = "projects/${var.project_id}/serviceAccounts/${each.key}"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}

# GitHub Actions からの借用（このリポジトリの、デプロイ用ブランチの、Environment "app-<id>" のジョブだけ）
resource "google_service_account_iam_member" "deployer_github" {
  service_account_id = google_service_account.deployer.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "${var.github_principal_prefix}:app-${var.app_id}"
}

# エンジニア組織によるローカルからの借用（CI を作る前の初回デプロイと、権限が足りるかの確認用）
#   gcloud auth application-default login --impersonate-service-account=deploy-<id>@<project>.iam.gserviceaccount.com
resource "google_service_account_iam_member" "deployer_impersonators" {
  for_each           = toset(var.deployer_impersonators)
  service_account_id = google_service_account.deployer.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.key
}

# ------------------------------------------------------------------------------
# 4. シークレットの入れ物（値はオーナーが登録する。Firestore やコードには書かない）
# ------------------------------------------------------------------------------
resource "google_secret_manager_secret" "app" {
  for_each = toset(local.secret_names)
  project  = var.project_id
  # firebase-tools はシークレット名に英大文字・数字・アンダースコアしか認めない（defineSecret の名前＝環境変数名）
  secret_id = upper(replace("${var.app_id}_${each.key}", "-", "_"))
  labels    = local.app_labels

  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }
}

resource "google_secret_manager_secret_iam_member" "runtime_accessor" {
  for_each  = google_secret_manager_secret.app
  project   = var.project_id
  secret_id = each.value.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runtime.email}"
}

resource "google_secret_manager_secret_iam_member" "owner_version_adder" {
  for_each = {
    for pair in setproduct(local.secret_names, local.owners) : "${pair[0]}|${pair[1]}" => {
      secret = pair[0]
      member = pair[1]
    }
  }
  project   = var.project_id
  secret_id = google_secret_manager_secret.app[each.value.secret].secret_id
  role      = "roles/secretmanager.secretVersionAdder"
  member    = each.value.member
}

# ------------------------------------------------------------------------------
# 5. オーナー（業務部門）の権限：自分の DB の閲覧と、自分の関数のログの閲覧（デプロイ権限は付けない。デプロイは CI から）
# ------------------------------------------------------------------------------
resource "google_project_iam_member" "owner_datastore_viewer" {
  for_each = toset(local.owners)
  project  = var.project_id
  role     = "roles/datastore.viewer"
  member   = each.key

  condition {
    title       = "only-${var.app_id}-database"
    description = "Firestore DB ${var.app_id} だけ"
    expression  = "resource.name == \"${local.database_name}\" || resource.name.startsWith(\"${local.database_name}/\")"
  }
}

# 5b. ログ：自分の関数のログだけを集めたログバケットと、オーナーが読むためのビュー
#     Log View の絞り込みには関数（Cloud Run サービス）の名前を使えないので、アプリごとにログバケットを作り、
#     シンクで自分の関数のログだけを写す（_Default にも残る。エンジニア組織はこれまでどおり全体を見られる）
#     オーナーの見方: Logs Explorer の「範囲を絞り込む」でビュー owners を選ぶ（docs/runbook.md）
resource "google_logging_project_bucket_config" "app" {
  project        = var.project_id
  location       = var.region
  bucket_id      = "app-${var.app_id}"
  retention_days = var.log_retention_days
  description    = "${var.app_id} の関数のログ（オーナーの閲覧用）"
}

resource "google_logging_project_sink" "app" {
  project     = var.project_id
  name        = "app-${var.app_id}"
  description = "${var.app_id} の関数（Cloud Run サービス ${local.service_prefix}*）のログを、アプリのログバケットに写す"
  destination = "logging.googleapis.com/${google_logging_project_bucket_config.app.id}"
  filter      = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=~\"^${local.service_prefix}\""

  unique_writer_identity = true
}

resource "google_logging_log_view" "owners" {
  name        = "owners"
  bucket      = google_logging_project_bucket_config.app.id
  description = "${var.app_id} のオーナーが読むビュー"
}

resource "google_project_iam_member" "owner_log_view" {
  for_each = toset(local.owners)
  project  = var.project_id
  role     = "roles/logging.viewAccessor"
  member   = each.key

  condition {
    title       = "only-${var.app_id}-logs"
    description = "ログバケット app-${var.app_id} のビュー owners だけ"
    expression  = "resource.name == \"${google_logging_log_view.owners.id}\""
  }
}

# ------------------------------------------------------------------------------
# 6. Security Rules（本番への反映は Terraform だけ。デプロイ SA（deploy-<id>・fga-hosting）は権限を持たない）
# ------------------------------------------------------------------------------
resource "google_firebaserules_ruleset" "firestore" {
  project = var.project_id

  source {
    files {
      name    = "firestore.rules"
      content = local.rules_content
    }
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_firebaserules_release" "firestore" {
  project      = var.project_id
  name         = "cloud.firestore/${google_firestore_database.app.name}"
  ruleset_name = "projects/${var.project_id}/rulesets/${google_firebaserules_ruleset.firestore.name}"

  lifecycle {
    replace_triggered_by = [google_firebaserules_ruleset.firestore]
  }
}

# ------------------------------------------------------------------------------
# 7. アプリ内の最初の admin（members/{email}。以降の追加・変更はアプリの画面から行うので、Terraform は作成だけ）
# ------------------------------------------------------------------------------
resource "google_firestore_document" "initial_admin" {
  for_each    = toset([for e in local.admins : lower(e)])
  project     = var.project_id
  database    = google_firestore_database.app.name
  collection  = "members"
  document_id = each.key
  fields = jsonencode({
    email     = { stringValue = each.key }
    role      = { stringValue = "admin" }
    createdBy = { stringValue = "terraform" }
  })

  lifecycle {
    ignore_changes = [fields]
  }
}
