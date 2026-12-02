variable "project_id" {
  description = "共有 GCP プロジェクト ID"
  type        = string
}

variable "project_number" {
  description = "共有 GCP プロジェクト番号"
  type        = string
}

variable "region" {
  description = "Firestore・Functions・Secret Manager のリージョン"
  type        = string
}

variable "app_id" {
  description = "台帳の app id（例: news-watcher）"
  type        = string
}

variable "app" {
  description = "台帳のエントリ（platform/catalog/apps.yaml の apps.<id>）"
  type        = any
}

variable "enabled" {
  description = "false にすると、このテナントを止める（画面を無効・Security Rules を全拒否・実行 SA を無効。データは消さない）"
  type        = bool
  default     = true
}

variable "site_prefix" {
  description = "Hosting サイト ID の接頭辞"
  type        = string
}

variable "internal_domain" {
  description = "社内ドメイン"
  type        = string
}

variable "rules_file" {
  description = "アプリ独自の Security Rules ファイル（apps/<id>/firestore.rules）。rules_template が custom のときに使う（なければ全拒否の Rules を反映する）"
  type        = string
}

variable "rules_templates_dir" {
  description = "標準の Security Rules テンプレートのディレクトリ（platform/rules-templates）"
  type        = string
}

variable "github_principal_prefix" {
  description = "GitHub Actions の principalSet の先頭（principalSet://.../attribute.repo_ref_env/<repo>:<ref>）。この後ろに :app-<id> を付けたジョブだけが、このテナントのデプロイ SA を借用できる"
  type        = string
}

variable "deployer_extras_role" {
  description = "デプロイ SA に追加で付けるカスタムロール（fgaDeployerExtras）の ID"
  type        = string
}

variable "deployer_impersonators" {
  description = "デプロイ SA にローカルからなりすませるメンバー（エンジニア組織。CI を使う前の初回デプロイ用）"
  type        = list(string)
  default     = []
}

variable "build_service_accounts" {
  description = "firebase-tools が関数のデプロイ時に actAs を確認する既定 SA（Compute Engine の既定 SA＝ビルド用、App Engine の既定 SA＝確認だけ）"
  type        = list(string)
}

variable "log_retention_days" {
  description = "アプリのログバケットの保持日数"
  type        = number
  default     = 30
}

variable "labels" {
  description = "共通ラベル"
  type        = map(string)
  default     = {}
}

variable "auth_handler_domain" {
  description = "Firebase Auth のログイン処理を動かすドメイン（PJ の既定の Hosting サイト）。API キーの許可リファラに加える"
  type        = string
}
