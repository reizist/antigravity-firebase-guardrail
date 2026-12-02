output "project_id" {
  description = "共有 GCP プロジェクト ID"
  value       = local.project_id
}

output "hosting_service_account" {
  description = "Hosting のデプロイ SA（GitHub Environment hosting のジョブが借用する。関数・インデックスのデプロイ SA はテナントごと：tenants.<id>.deployer_service_account）"
  value       = google_service_account.hosting.email
}

output "npm_registry_url" {
  description = ".npmrc の registry に指定する URL"
  value       = "https://${local.region}-npm.pkg.dev/${local.project_id}/${google_artifact_registry_repository.npm_remote.repository_id}/"
}

output "authorized_domains" {
  description = "Firebase Auth の許可ドメイン"
  value       = google_identity_platform_config.this.authorized_domains
}

output "google_sign_in_configured" {
  description = "Google ログインを Terraform で設定したか（false ならコンソールで有効化する）"
  value       = length(google_identity_platform_default_supported_idp_config.google) > 0
}

output "budget_alerts_pubsub_topic" {
  description = "予算アラートの通知先の Pub/Sub トピック（チャットへの通知や、関数を止める処理の購読先）"
  value       = one(google_pubsub_topic.budget_alerts[*].id)
}

output "governance_alerts_pubsub_topic" {
  description = "データベース作成の監査アラートの通知先の Pub/Sub トピック"
  value       = one(google_pubsub_topic.governance_alerts[*].id)
}

output "tenants" {
  description = "テナントごとの情報（apps/<id>/ の firebase.json・関数・画面の設定に使う）"
  value = {
    for id, t in module.tenant : id => {
      url                      = t.url
      state                    = t.state
      site_id                  = t.site_id
      database                 = t.database
      functions_codebase       = t.functions_codebase
      functions_export_group   = t.functions_export_group
      runtime_service_account  = t.runtime_service_account
      deployer_service_account = t.deployer_service_account
      log_view                 = t.log_view
      secrets                  = t.secrets
      rules_mode               = t.rules_mode
      web_config               = t.web_config
    }
  }
}
