#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Hosting のデプロイ（共有の SA fga-hosting@ として実行）
#   ./scripts/deploy_hosting.sh <app-id> [<ビルド済みの画面のディレクトリ>]
#     2 つ目の引数を省くと apps/<app-id>/web/dist（先に pnpm build しておく）
#
# Hosting の権限（firebasehosting.admin）はサイト単位で付けられず、持っていればどのアプリの画面も書き換えられる。
# そこで、この権限を使うのは「アプリのコードを一切実行しない」このスクリプトだけにする：
#   - デプロイ先のサイトは <site_prefix>-<app-id> に固定する（アプリの firebase.json の site は使わない）
#   - アプリの firebase.json からは、配信の設定（headers など）だけをデータとして写す。predeploy などは捨てる
#   - 画面のファイルは、別のジョブ（認証情報なし）でビルドしたものを受け取るだけ
# 関数・インデックスは scripts/deploy_app.sh（テナントごとの SA deploy-<app>@）
#
# デプロイの後、Google ログインの処理が動くドメイン（/__/firebase/init.json の authDomain）が
# API キーのリファラ制限に入っているかを確かめる（入っていなければ直し方を表示する。docs/runbook.md §8）
#
# 認証:
#   CI（.github/workflows/deploy.yml）: Environment "hosting" のジョブで、google-github-actions/auth が
#     WIF で fga-hosting@ の認証情報を用意する
#   ローカル（エンジニア組織だけ。platform/config.json の deployer_impersonators に入っている人）:
#     CLOUDSDK_CONFIG=~/.config/gcloud-fga-hosting gcloud auth application-default login \
#       --impersonate-service-account=fga-hosting@<project>.iam.gserviceaccount.com
# ==============================================================================

APP_ID="${1:?使い方: ./scripts/deploy_hosting.sh <app-id> [<画面のディレクトリ>]}"

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
require_configured
require_app_id "$APP_ID"

# 止めてあるアプリ（台帳の enabled: false か、有効期限切れ）はデプロイしない
if [[ "$(node "$ROOT_DIR/platform/policies/check.mjs" --state "$APP_ID")" == "stopped" ]]; then
  echo "⏸  ${APP_ID}: 止めてあるアプリです（台帳の enabled: false か、有効期限切れ）。デプロイしません"
  exit 0
fi

APP_DIR="$ROOT_DIR/apps/$APP_ID"
DIST_DIR="${2:-$APP_DIR/web/dist}"
SITE="${SITE_PREFIX}-${APP_ID}"

[[ -f "$APP_DIR/firebase.json" ]] || { echo "ERROR: $APP_DIR/firebase.json がありません" >&2; exit 1; }
if [[ ! -d "$DIST_DIR" || -z "$(ls -A "$DIST_DIR" 2>/dev/null)" ]]; then
  echo "✅ ${APP_ID}: 画面のファイルがありません（Hosting はデプロイしない）"
  exit 0
fi
# リンクは受け取らない（ビルドの成果物に、このジョブのファイルを指すリンクを混ぜられないようにする）
if [[ -n "$(find "$DIST_DIR" -type l -print -quit)" ]]; then
  echo "ERROR: $DIST_DIR にシンボリックリンクがあります。画面のファイルは実体だけにしてください" >&2
  exit 1
fi

HOSTING_CREDENTIALS="$(deployer_credentials "${FGA_HOSTING_ADC:-}" "gcloud-fga-hosting")"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
cp -R "$DIST_DIR" "$WORK_DIR/public"

# 基盤が作る firebase.json（サイトは固定。アプリの firebase.json からは配信の設定だけを写す）
node -e '
  const fs = require("node:fs");
  const [appConfig, site, out] = process.argv.slice(1);
  const fb = JSON.parse(fs.readFileSync(appConfig, "utf8"));
  const src = (Array.isArray(fb.hosting) ? fb.hosting[0] : fb.hosting) ?? {};
  const hosting = { site, public: "public", ignore: ["**/.*", "**/node_modules/**"] };
  for (const key of ["headers", "redirects", "cleanUrls", "trailingSlash", "i18n", "appAssociation"]) {
    if (src[key] !== undefined) hosting[key] = src[key];
  }
  // rewrites は、画面の中の行き先（destination）だけ。関数・Cloud Run への rewrites はこの SA では反映できない
  const rewrites = src.rewrites ?? [];
  const unsupported = rewrites.filter((r) => typeof r.destination !== "string" || Object.keys(r).some((k) => !["source", "regex", "destination"].includes(k)));
  if (unsupported.length > 0) {
    console.error("ERROR: hosting.rewrites に、関数・Cloud Run への rewrites があります。共有の Hosting デプロイでは反映できません（エンジニア組織に相談してください）");
    process.exit(1);
  }
  if (rewrites.length > 0) hosting.rewrites = rewrites;
  fs.writeFileSync(out, JSON.stringify({ hosting }, null, 2));
' "$APP_DIR/firebase.json" "$SITE" "$WORK_DIR/firebase.json"

echo "===> [1/2] firebase deploy --only hosting:${SITE}"
(
  cd "$WORK_DIR"
  export GOOGLE_APPLICATION_CREDENTIALS="$HOSTING_CREDENTIALS"
  unset GOOGLE_OAUTH_ACCESS_TOKEN CLOUDSDK_CONFIG FIREBASE_TOKEN
  if [[ -z "${GITHUB_ACTIONS:-}" ]]; then
    # この端末に残っている `firebase login`（個人のアカウント）を使わない（scripts/deploy_app.sh と同じ理由）
    export XDG_CONFIG_HOME="$WORK_DIR/config"
    mkdir -p "$XDG_CONFIG_HOME"
  fi
  "$ROOT_DIR/node_modules/.bin/firebase" deploy --only "hosting:${SITE}" --config "$WORK_DIR/firebase.json" \
    --project "$PROJECT_ID" --non-interactive ${FGA_FIREBASE_DEBUG:+--debug}
)

# Google ログインの処理は、PJ の既定の Hosting サイトのドメイン（init.json の authDomain）で動く。
# プロジェクト ID に予約語（firebase など）を含むと <project_id>.firebaseapp.com とは別のドメインになり、
# API キーのリファラ制限に入っていないと、ログインが「The requested action is invalid.」で失敗する
echo "===> [2/2] ログイン処理のドメイン（authDomain）を確認"
EXPECTED_AUTH_DOMAIN="$(node -e '
  const c = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  console.log(c.auth_handler_domain || `${c.project_id}.firebaseapp.com`);
' "$CONFIG_FILE")"
ACTUAL_AUTH_DOMAIN="$(curl -fsS --retry 3 --max-time 20 "https://${SITE}.web.app/__/firebase/init.json" 2>/dev/null | node -e '
  let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => { try { console.log(JSON.parse(s).authDomain ?? ""); } catch { console.log(""); } });
' || true)"
if [[ -z "$ACTUAL_AUTH_DOMAIN" ]]; then
  echo "  ? init.json を読めませんでした（確認を省略）"
elif [[ "$ACTUAL_AUTH_DOMAIN" == "$EXPECTED_AUTH_DOMAIN" ]]; then
  echo "  = ${ACTUAL_AUTH_DOMAIN}"
else
  echo "  ⚠ ログイン処理のドメインは ${ACTUAL_AUTH_DOMAIN} ですが、API キーが許可しているのは ${EXPECTED_AUTH_DOMAIN} です。" >&2
  echo "    このままだと Google ログインが「The requested action is invalid.」で失敗します。" >&2
  echo "    platform/config.json に \"auth_handler_domain\": \"${ACTUAL_AUTH_DOMAIN}\" を足し、./scripts/deploy_platform.sh で反映してください（docs/runbook.md §8）" >&2
fi
echo "✅ ${APP_ID} の画面を https://${SITE}.web.app にデプロイしました"
