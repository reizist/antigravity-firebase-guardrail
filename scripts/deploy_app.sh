#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 関数・インデックスのデプロイ（テナントのデプロイ SA deploy-<app>@ として実行）
#   ./scripts/deploy_app.sh <app-id>
#   FGA_FIREBASE_DEBUG=1 ./scripts/deploy_app.sh <app-id>   # firebase deploy に --debug を付ける（失敗の原因を調べるとき）
#
#   先にビルドしておく（pnpm build）。firebase.json の predeploy は使わない（CI のポリシーチェックが禁止している）
#
#   1. firebase deploy --only functions:<app>,firestore:indexes
#      Security Rules は含めない（反映は platform の Terraform だけ。デプロイ SA には権限もない）
#      Hosting も含めない（scripts/deploy_hosting.sh が、別の SA fga-hosting で行う）
#   2. 自分の関数（Cloud Run サービス <appからハイフンを除いたもの>-*）に、実行 SA app-<app>@ の run.invoker を付ける
#      PJ 単位の IAM Conditions（resource.name で絞る）は関数の呼び出しの判定に効かなかったため、サービス単位で付ける
#      （docs/platform_design.md §9）。スケジュール関数は firebase-tools が付けるが、Firestore トリガーは付けない
#
# このスクリプトの中では、アプリのコードが動く（firebase-tools が関数のコードを読み込んで、関数の一覧を調べる）。
# だから使う SA はテナントごとに分かれていて、借用できる実行 SA は自分の app-<app>@ だけ（docs/platform_design.md §4.2）
#
# 認証:
#   CI（.github/workflows/deploy.yml）: Environment "app-<app>" のジョブで、google-github-actions/auth が
#     WIF で deploy-<app>@ の認証情報を用意する
#   ローカル（エンジニア組織だけ。platform/config.json の deployer_impersonators に入っている人）:
#     CLOUDSDK_CONFIG=~/.config/gcloud-fga-deploy-<app> gcloud auth application-default login \
#       --impersonate-service-account=deploy-<app>@<project>.iam.gserviceaccount.com
#     この端末に `firebase login` が残っていても使わない（下の XDG_CONFIG_HOME）
# ==============================================================================

APP_ID="${1:?使い方: ./scripts/deploy_app.sh <app-id>}"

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
RUNTIME_SA="app-${APP_ID}@${PROJECT_ID}.iam.gserviceaccount.com"
SERVICE_PREFIX="${APP_ID//-/}-"

[[ -d "$APP_DIR" ]] || { echo "ERROR: $APP_DIR がありません" >&2; exit 1; }

DEPLOYER_CREDENTIALS="$(deployer_credentials "${FGA_DEPLOYER_ADC:-}" "gcloud-fga-deploy-${APP_ID}")"

# デプロイするもの（firebase.json にあるものだけ）
ONLY="$(node -e '
  const fb = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const only = [];
  if (fb.functions !== undefined) only.push(`functions:${process.argv[2]}`);
  if (fb.firestore !== undefined) only.push("firestore:indexes");
  console.log(only.join(","));
' "$APP_DIR/firebase.json" "$APP_ID")"
if [[ -z "$ONLY" ]]; then
  echo "✅ ${APP_ID}: 関数もインデックスもありません（デプロイするものなし）"
  exit 0
fi
if [[ "$ONLY" == *functions:* && ! -f "$APP_DIR/functions/lib/index.js" ]]; then
  echo "ERROR: $APP_DIR/functions/lib/index.js がありません。先に pnpm build を実行してください" >&2
  exit 1
fi

echo "===> [1/2] firebase deploy --only ${ONLY}"
(
  cd "$APP_DIR"
  export GOOGLE_APPLICATION_CREDENTIALS="$DEPLOYER_CREDENTIALS"
  unset GOOGLE_OAUTH_ACCESS_TOKEN CLOUDSDK_CONFIG FIREBASE_TOKEN
  if [[ -z "${GITHUB_ACTIONS:-}" ]]; then
    # firebase-tools は、この端末に残っている `firebase login`（個人のアカウント）を ADC より優先して使う。
    # そのアカウントに権限がないと「iam.serviceAccounts.ActAs がない」という紛らわしいエラーで止まり、
    # 権限があると、デプロイ SA ではなく個人の権限でデプロイしてしまう。
    # 設定の置き場所を空の一時ディレクトリに切り替えて、デプロイ SA だけが使われるようにする（個人のログインは消さない）
    FIREBASE_CONFIG_HOME="$(mktemp -d)"
    trap 'rm -rf "$FIREBASE_CONFIG_HOME"' EXIT
    export XDG_CONFIG_HOME="$FIREBASE_CONFIG_HOME"
  fi
  pnpm exec firebase deploy --only "$ONLY" --project "$PROJECT_ID" --non-interactive ${FGA_FIREBASE_DEBUG:+--debug}
)

if [[ "$ONLY" != *functions:* ]]; then
  echo "✅ ${APP_ID} をデプロイしました"
  exit 0
fi

echo "===> [2/2] ${SERVICE_PREFIX}* に ${RUNTIME_SA} の run.invoker を付ける（デプロイ SA の権限で）"
(
  cd "$ROOT_DIR"
  export GOOGLE_APPLICATION_CREDENTIALS="$DEPLOYER_CREDENTIALS"
  unset GOOGLE_OAUTH_ACCESS_TOKEN
  SERVICE_PREFIX="$SERVICE_PREFIX" RUNTIME_SA="$RUNTIME_SA" node --input-type=module -e '
    import { createRequire } from "node:module";
    import { dirname } from "node:path";
    const require = createRequire(import.meta.url);
    // google-auth-library は firebase-tools の依存を使う（依存を増やさない）
    const { GoogleAuth } = require(require.resolve("google-auth-library", { paths: [dirname(require.resolve("firebase-tools/package.json"))] }));
    const { PROJECT_ID, REGION, SERVICE_PREFIX, RUNTIME_SA } = process.env;
    const client = await new GoogleAuth({ scopes: ["https://www.googleapis.com/auth/cloud-platform"] }).getClient();
    const base = `https://run.googleapis.com/v2/projects/${PROJECT_ID}/locations/${REGION}/services`;
    const member = `serviceAccount:${RUNTIME_SA}`;
    const { data } = await client.request({ url: base });
    for (const svc of (data.services ?? []).map((s) => s.name.split("/").pop()).filter((n) => n.startsWith(SERVICE_PREFIX))) {
      const policy = (await client.request({ url: `${base}/${svc}:getIamPolicy` })).data;
      const binding = (policy.bindings ?? []).find((b) => b.role === "roles/run.invoker");
      if (binding?.members?.includes(member)) { console.log(`  = ${svc}`); continue; }
      if (binding) binding.members.push(member);
      else policy.bindings = [...(policy.bindings ?? []), { role: "roles/run.invoker", members: [member] }];
      await client.request({ url: `${base}/${svc}:setIamPolicy`, method: "POST", data: { policy } });
      console.log(`  ✓ ${svc}`);
    }
  '
)

echo "✅ ${APP_ID} の関数・インデックスをデプロイしました"
