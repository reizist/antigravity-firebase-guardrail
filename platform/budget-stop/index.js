// ==============================================================================
// 予算を使い切ったら、共有プロジェクトの課金を止める（platform/terraform/budget_stop.tf がデプロイする）
//   予算アラートの通知（Pub/Sub トピック fga-budget-alerts）を受け取り、プロジェクト全体の予算で
//   「実績 >= 予算」になったら、プロジェクトから課金アカウントを外す。
//
//   課金を外すと、同居する全アプリが止まる（関数・Firestore の有料枠など）。放置するとリソースが消されることもある。
//   再開は、管理者が課金アカウントを付け直す（docs/runbook.md）。
//   アプリごとの予算（budget_jpy）の通知では何もしない（通知だけ。止めるなら台帳に enabled: false）。
//
//   課金データは数時間遅れて届くので、止まるまでに予算を少し超えることがある。
//   その間の上限は、関数の maxInstances（CI が上限を確かめる）と API のクォータで決める。
//
// 依存を増やさないため、npm パッケージは使わない（認証はメタデータサーバー、HTTP は Node.js の fetch）。
// ==============================================================================

const PROJECT_ID = process.env.TARGET_PROJECT_ID;
const BUDGET_NAME = process.env.PROJECT_BUDGET_NAME;
const BILLING_INFO_URL = `https://cloudbilling.googleapis.com/v1/projects/${PROJECT_ID}/billingInfo`;

/** この通知で課金を止めるか（プロジェクト全体の予算で、実績が予算に達したときだけ） */
function shouldStop(notification, budgetName = BUDGET_NAME) {
  return (
    notification?.budgetDisplayName === budgetName &&
    typeof notification.costAmount === "number" &&
    typeof notification.budgetAmount === "number" &&
    notification.budgetAmount > 0 &&
    notification.costAmount >= notification.budgetAmount
  );
}

async function accessToken() {
  const res = await fetch("http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token", {
    headers: { "Metadata-Flavor": "Google" },
  });
  if (!res.ok) throw new Error(`アクセストークンを取れません（${res.status}）`);
  return (await res.json()).access_token;
}

async function billingApi(method, body) {
  const res = await fetch(BILLING_INFO_URL, {
    method,
    headers: { Authorization: `Bearer ${await accessToken()}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`Cloud Billing API ${method} が失敗しました（${res.status}）: ${await res.text()}`);
  return res.json();
}

exports.shouldStop = shouldStop;

exports.stopBilling = async (cloudEvent) => {
  const notification = JSON.parse(Buffer.from(cloudEvent.data.message.data, "base64").toString("utf8"));
  if (!shouldStop(notification)) {
    console.log(`何もしない: ${notification.budgetDisplayName} 実績 ${notification.costAmount} / 予算 ${notification.budgetAmount}`);
    return;
  }
  const info = await billingApi("GET");
  if (!info.billingEnabled) {
    console.log("課金はすでに止まっている");
    return;
  }
  await billingApi("PUT", { billingAccountName: "" });
  console.error(`予算（${notification.budgetAmount}）を使い切ったため、${PROJECT_ID} の課金を止めた（外した課金アカウント: ${info.billingAccountName}）`);
};
