# ==============================================================================
# 予算を使い切ったら課金を止める（財布の上限。docs/platform_design.md §3.5）
#   既定では作らない。platform/config.json に "stop_billing_at_budget": true を書くと作る。
#
#   予算アラート（budget.tf）は通知だけで、課金は止まらない。そこで、通知先の Pub/Sub トピックを
#   関数 fga-budget-stop（../budget-stop/index.js）が購読し、プロジェクト全体の予算（project_budget_jpy）で
#   「実績 >= 予算」になったら、プロジェクトから課金アカウントを外す。
#
#   止まるのは共有プロジェクト全体（同居する全アプリ）。アプリ 1 つだけを止めたいときは、台帳に enabled: false を書く。
#   課金データは数時間遅れるので、止まるまでに予算を少し超えることがある（その間の上限は maxInstances とクォータ）。
#   再開は、管理者が課金アカウントを付け直す（docs/runbook.md）。
#
#   関数のソースは依存なしの 1 ファイル。関数の SA が持つのは、このプロジェクトの課金の付け外しだけ。
# ==============================================================================

locals {
  stop_billing_at_budget = local.enable_budgets && try(local.platform_config.stop_billing_at_budget, false)
}

data "archive_file" "budget_stop" {
  count       = local.stop_billing_at_budget ? 1 : 0
  type        = "zip"
  source_dir  = "${path.module}/../budget-stop"
  output_path = "${path.module}/.terraform/tmp/budget-stop.zip"
}

resource "google_storage_bucket" "platform_functions" {
  count                       = local.stop_billing_at_budget ? 1 : 0
  project                     = local.project_id
  name                        = "${local.project_id}-fga-platform-functions"
  location                    = local.region
  force_destroy               = true
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket_object" "budget_stop" {
  count  = local.stop_billing_at_budget ? 1 : 0
  bucket = google_storage_bucket.platform_functions[0].name
  name   = "budget-stop-${data.archive_file.budget_stop[0].output_md5}.zip"
  source = data.archive_file.budget_stop[0].output_path
}

resource "google_service_account" "budget_stop" {
  count        = local.stop_billing_at_budget ? 1 : 0
  project      = local.project_id
  account_id   = "fga-budget-stop"
  display_name = "Budget stop (disable billing at budget)"
  description  = "予算を使い切ったときに、このプロジェクトの課金を止める関数の実行用。ほかの権限は持たない"
}

# このプロジェクトの課金アカウントを付け外しする権限（課金アカウント側の権限は要らない）
resource "google_project_iam_member" "budget_stop_billing" {
  count   = local.stop_billing_at_budget ? 1 : 0
  project = local.project_id
  role    = "roles/billing.projectManager"
  member  = "serviceAccount:${google_service_account.budget_stop[0].email}"
}

# Terraform SA が、この SA で動く関数を作れるようにする
resource "google_service_account_iam_member" "budget_stop_terraform" {
  count              = local.stop_billing_at_budget ? 1 : 0
  service_account_id = google_service_account.budget_stop[0].name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${local.terraform_sa_email}"
}

resource "google_cloudfunctions2_function" "budget_stop" {
  count       = local.stop_billing_at_budget ? 1 : 0
  project     = local.project_id
  name        = "fga-budget-stop"
  location    = local.region
  description = "予算を使い切ったら、このプロジェクトの課金を止める"
  labels      = local.labels

  build_config {
    runtime     = "nodejs22"
    entry_point = "stopBilling"
    source {
      storage_source {
        bucket = google_storage_bucket.platform_functions[0].name
        object = google_storage_bucket_object.budget_stop[0].name
      }
    }
  }

  service_config {
    max_instance_count    = 1
    available_memory      = "256M"
    timeout_seconds       = 60
    ingress_settings      = "ALLOW_INTERNAL_ONLY"
    service_account_email = google_service_account.budget_stop[0].email
    environment_variables = {
      TARGET_PROJECT_ID   = local.project_id
      PROJECT_BUDGET_NAME = google_billing_budget.project[0].display_name
    }
  }

  event_trigger {
    trigger_region        = local.region
    event_type            = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic          = google_pubsub_topic.budget_alerts[0].id
    retry_policy          = "RETRY_POLICY_DO_NOT_RETRY"
    service_account_email = google_service_account.budget_stop[0].email
  }

  depends_on = [
    google_project_iam_member.budget_stop_billing,
    google_project_iam_member.budget_stop_invoker,
    google_service_account_iam_member.budget_stop_terraform,
  ]
}

# Pub/Sub（Eventarc）からの起動。Terraform SA はサービス単位の IAM を変えられないので、プロジェクト単位で付ける
# （この SA を使うのは fga-budget-stop だけ）
resource "google_project_iam_member" "budget_stop_invoker" {
  count   = local.stop_billing_at_budget ? 1 : 0
  project = local.project_id
  role    = "roles/run.invoker"
  member  = "serviceAccount:${google_service_account.budget_stop[0].email}"
}
