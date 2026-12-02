terraform {
  required_version = ">= 1.5.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    # Firebase の一部のリソース（firebase_project / web_app / hosting_site）は beta プロバイダのみ対応
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 6.0"
    }
    # 予算を使い切ったら課金を止める関数のソースを zip にする（budget_stop.tf）
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}
