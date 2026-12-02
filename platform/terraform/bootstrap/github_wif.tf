# ==============================================================================
# GitHub Actions → Google Cloud の鍵なし認証（Workload Identity Federation）
#   - リポジトリ local.github_repository の Actions のトークンだけを受け付ける
#   - SA の借用は「リポジトリ × ブランチ × GitHub Environment」の 3 つが合うジョブだけに許す（attribute.repo_ref_env）
#       terraform-sa          : Environment "platform"（承認つきの apply）と "platform-auto"（plan と、セルフサービスの自動反映）
#       deploy-<app>（各テナント）: Environment "app-<app>"（../modules/app-tenant）
#       fga-hosting           : Environment "hosting"（../deployer.tf）
#     ブランチだけで絞ると、アプリのコード（ビルド・テスト・関数の読み込み）が動くジョブからも terraform-sa を借用できてしまう。
#     Environment はジョブの定義（.github/workflows/。CODEOWNERS でレビュー必須）で決まり、ジョブの中で動くコードからは変えられない
#   - Environment を指定しないジョブのトークンには environment がないので、どの SA も借用できない
#   - SA キーは発行しない
# ==============================================================================

resource "google_iam_workload_identity_pool" "github" {
  project                   = local.effective_project_id
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"
  description               = "GitHub Actions からのデプロイ用（${local.github_repository}）"
  depends_on                = [google_project_service.bootstrap_apis]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  project                            = local.effective_project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-actions"
  display_name                       = "GitHub Actions OIDC"
  attribute_mapping = {
    "google.subject"        = "assertion.sub"
    "attribute.repository"  = "assertion.repository"
    "attribute.ref"         = "assertion.ref"
    "attribute.actor"       = "assertion.actor"
    "attribute.workflow"    = "assertion.workflow"
    "attribute.environment" = "assertion.environment"
    # リポジトリ・ブランチ・Environment を 1 つの属性にまとめる（principalSet は属性を 1 つしか指定できないため）
    "attribute.repo_ref_env" = "assertion.repository + ':' + assertion.ref + ':' + assertion.environment"
  }
  # このリポジトリの、デプロイ用ブランチで動くジョブのトークンだけを受け付ける
  # （別のブランチに書き換えたワークフローを置いて手動実行しても、ref が合わないので借用できない）
  attribute_condition = "assertion.repository == '${local.github_repository}' && assertion.ref == '${local.deploy_ref}'"
  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account_iam_member" "terraform_sa_github" {
  for_each           = toset(["platform", "platform-auto"])
  service_account_id = google_service_account.terraform_sa.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repo_ref_env/${local.github_repository}:${local.deploy_ref}:${each.key}"
}
