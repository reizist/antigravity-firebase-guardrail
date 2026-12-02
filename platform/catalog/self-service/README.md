# セルフサービスの台帳

標準の型に収まる Tier 0 のアプリは、ここに `<app id>.yaml` を 1 つ置くだけで登録できる。エンジニア組織のレビューも、反映前の承認も要らない（[docs/platform_design.md §3.4](../../../docs/platform_design.md)）。

置けるのは、次をすべて満たすアプリだけ。1 つでも外れると CI のポリシーチェック（`pnpm policy`）が止めるので、そのときは [`../apps.yaml`](../apps.yaml) に登録してレビューを受ける。

- `tier: 0`、`data_class` は `public` か `internal`、`handles_pii: false`
- `rules_template` は標準テンプレート（`internal-team-collab` / `internal-author-only`）、または厳格な静的検査（`email_verified`＋社内ドメイン＋末尾デフォルト拒否＋全 `allow` ガード必須）を通過した社内限定 `apps/<app id>/firestore.rules`（`custom`）
- シークレット（`secrets`）は通知用 Webhook（`slack-webhook-*` / `google-chat-webhook-*`）のみ、外部送信（`external_egress`）は事前許可済み（`rss-feeds-https` と通知用 Webhook）のみ
- `owners`・`admins` は社内ドメインのアドレス
- `github_maintainers` に、このアプリを変更してよい人の GitHub ユーザー名（`@` は付けない）
- HTTP 関数がない、`safeFetch` を通さない `fetch()` がない

**必ず書くのは 2 つだけ。** いちばん小さい台帳はこれで、ほかの項目は安全な側の既定値になる。

```yaml
# platform/catalog/self-service/link-collection.yaml
owners:
  - user:alice@example.com             # 持ち主（Google アカウント）。自分のデータとログを見られる
github_maintainers:
  - alice-gh                           # このアプリを変更してよい人（GitHub のユーザー名）
```

| 省ける項目 | 省いたときの値 |
|---|---|
| `display_name` / `description` / `department` | app id / 空 / `unknown` |
| `tier` / `data_class` / `handles_pii` | `0` / `internal` / `false`（個人情報を扱うなら省かずに書き、`apps.yaml` でレビューを受ける） |
| `rules_template` | `internal-team-collab` |
| `admins` | `owners` のうち個人（`user:<メール>`）。`owners` がグループだけなら書く |
| `expires` | なし（期限なし）。書くと、過ぎた日にアプリが自動で止まる |
| `enabled` | `true`。`false` にするとアプリが止まる（画面・データベース・関数。データは消えない） |
| `budget_jpy` | なし（アプリ別の予算の通知を作らない） |

全部書くとこうなる。

```yaml
# platform/catalog/self-service/link-collection.yaml
display_name: リンク集
description: チームでよく使うリンクとメモを共有する
tier: 0
department: sales
data_class: internal
handles_pii: false
rules_template: internal-team-collab   # 全員で編集。作った本人だけが直せるようにするなら internal-author-only
ttl_collections: [requests]            # （任意）expiresAt を過ぎたドキュメントを自動で消すコレクション
owners:
  - user:alice@example.com
admins:
  - alice@example.com
github_maintainers:                    # このアプリの apps/link-collection/ とこのファイルを変更してよい人
  - alice-gh
expires: "2027-06-30"
```

ファイル名（拡張子 `.yaml` を除いた部分）が app id になる。新しいアプリの台帳は誰でも足せるが、**できた後に変更できるのは `github_maintainers` に入っている人（とエンジニア組織）だけ**。担当者を足すときは、今の担当者が PR を出す。

登録すると、そのアプリ専用のものが払い出される：Hosting サイト、Firestore DB、実行 SA（`app-<id>`）、デプロイ SA（`deploy-<id>`。CI だけが使う）、ログバケット（`app-<id>`。オーナーが自分の関数のログを読める）。データベースが作られると、監査ログから管理者に通知される。
