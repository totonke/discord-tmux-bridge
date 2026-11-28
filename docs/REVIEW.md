# Review と改善提案 (discord‑tmux‑bridge)

## 1. 全体評価
| 項目 | 評価 | コメント |
|------|------|----------|
| ドキュメント | ★★★★☆ | README が充実しているが目次・コードブロックの言語指定・英語概要を追加すると更に親切になる |
| セキュリティ | ★★★★★ | 秘密情報は `~/.llm‑secrets/` に配置し `chmod 600`、`log` がトークンを出力しない、`sanitize` が制御文字除去、`umask 077` が新規ファイルをプライベートに保つなど、情報漏洩防止策がしっかり実装されている |
| 信頼性 | ★★★★☆ | 設定ファイルの有無チェック、`429`（レートリミット）時のスリープ、API エラーログ出力などエラー処理が整理されている。レートリミットの再試行ロジックを部屋ごとに指数バックオフ化すると更に安定する |
| コード品質 | ★★★★☆ | `set -u`、関数分割、コメントが豊富で可読性が高いが `shellcheck` の警告（変数のクオート漏れ等）が残っているので全体を `shellcheck` で検査し、警告を解消するとベストプラクティスに近づく |
| 保守性 | ★★★★☆ | API 呼び出しやログ出力の共通化が一部不足。`discord_api` のヘッダー共通化や `log` にスクリプト名を付与すると、変更点が減り保守が楽になる。テスト用の `bats`/`shunit2` スクリプトを `tests/` に追加すれば、将来的なリファクタリング時の安全性が向上する |
| launchd 設定 | ★★★★☆ | テンプレートはシンプルで機能するが、`<EnvironmentVariables>` に `PATH` と `LANG`、`StandardOutPath`・`StandardErrorPath`、バージョンタグ（`CFBundleVersion`）を入れると、起動時環境の差異やデバッグのしやすさが改善できる |

## 2. 主な改善ポイント
### 2.1 README
- **目次（TOC）** を追加し、各章へジャンプしやすくする。
- **コードブロックに言語指定**（例: ```bash） を統一し、シンタックスハイライトを有効化。
- **英語概要** を冒頭に置くことで、海外コントリビュータも参照しやすくする。
- 外部リンクは Markdown 記法で統一例: `[Discord Developer Portal](https://discord.com/developers/applications)`。

### 2.2 launchd plist (`com.user.discord_bridge.plist.template`)
- `<EnvironmentVariables>` に `PATH` と `LANG` を明示し、launchd の最小環境依存を解消。
- `StandardOutPath` / `StandardErrorPath` を設定し、launchd 起動時のログ取得を容易にする。
- `CFBundleVersion` キーを追加し、アップデート時にバージョン管理できるようにする。

### 2.3 シェルスクリプト (`scripts/`)
#### 2.3.1 共通改善
- **変数展開は必ずクオート** (`"$var"`) して word‑splitting を防止。
- `discord_api` の共通 `curl` オプションを変数化し、重複コードを削減。
- `log` にスクリプト名を付与し、複数スクリプトが同じログファイルに出力した際の出所判別を容易にする。
- `429`（レートリミット）時は部屋ごとに指数バックオフ (`sleep $((base * 2**retry)))`) を実装し、連続リクエストでの過負荷を防止。
- `shellcheck` を実行し、警告（未クオート、未定義変数、pipefail 設定漏れ等）をすべて修正。

#### 2.3.2 具体的パッチ例
```diff
--- a/scripts/discord_bridge.sh
+++ b/scripts/discord_bridge.sh
@@
-log() {
-    # ログ 1 行（時刻付き）。⚠️ トークン等の秘密は絶対に渡さないこと
-    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
-}
+log() {
+    # ログ 1 行（時刻＋スクリプト名）。⚠️ トークン等の秘密は絶対に渡さないこと
+    local script_name="$(basename "$0")"
+    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ${script_name}: $1"
+}
```
```diff
--- a/scripts/discord_bridge.sh
+++ b/scripts/discord_bridge.sh
@@
-discord_api() {
-    # Discord REST API を呼ぶ共通関数
-    #   $1: HTTP メソッド（GET / POST / PUT）
-    #   $2: パス（/channels/... 以降）
-    #   $3: JSON ボディ（不要なら空文字）
-    # 応答ボディを $RESP に書き、HTTP ステータスコードを標準出力へ返す
-    if [ -n "${3:-}" ]; then
-        curl -s -o "$RESP" -w '%{http_code}' -X "$1" \
-            -H "Authorization: Bot $BRIDGE_BOT_TOKEN" \
-            -H "Content-Type: application/json" \
-            -d "$3" \
-            "$API$2"
-    else
-        curl -s -o "$RESP" -w '%{http_code}' -X "$1" \
-            -H "Authorization: Bot $BRIDGE_BOT_TOKEN" \
-            "$API$2"
-    fi
-}
+discord_api() {
+    # Discord REST API を呼ぶ共通関数
+    #   $1: HTTP メソッド（GET / POST / PUT）
+    #   $2: パス（/channels/... 以降）
+    #   $3: JSON ボディ（不要なら空文字）
+    # 応答ボディを $RESP に書き、HTTP ステータスコードを標準出力へ返す
+    local method="$1" path="$2" body="${3:-}"
+    local common_opts=(
+        -s -o "$RESP" -w '%{http_code}'
+        -X "$method"
+        -H "Authorization: Bot $BRIDGE_BOT_TOKEN"
+        -H "Content-Type: application/json"
+    )
+    if [ -n "$body" ]; then
+        curl "${common_opts[@]}" -d "$body" "$API$path"
+    else
+        curl "${common_opts[@]}" "$API$path"
+    fi
+}
```

#### 2.3.3 テスト・CI
- `tests/` ディレクトリを作り、`bats` で `sanitize`、`resolve_target`、`discord_api`（モック）等の単体テストを実装。
- GitHub Actions workflow を追加し、プッシュごとに `shellcheck` とテストを自動実行。

## 3. テスト自動化（CI）例（簡易）
```yaml
name: CI
on: [push, pull_request]
jobs:
  lint-and-test:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install shellcheck
        run: brew install shellcheck
      - name: Run shellcheck
        run: shellcheck scripts/*.sh
      - name: Install Bats
        run: brew install bats-core
      - name: Run tests
        run: bats tests/
```

## 4. 実装・導入手順（ユーザー向け）
1. 本リポジトリの `README.md` 先頭に **目次** と **英語概要** を追記。`sed -i ''` 等で自動化も可。例: `awk '/^## /{print "- [" substr($0,4) "](#" tolower(gensub(" ","-","g",$0)) ")"}' README.md` のように生成できる。
2. `scripts/discord_bridge.sh` のパッチを適用（`git apply patches/discord_bridge.patch` など）。
3. `launchd/com.user.discord_bridge.plist.template` に環境変数・ログパス・バージョン情報を追記。例: `<EnvironmentVariables><PATH>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</PATH><LANG>en_US.UTF-8</LANG></EnvironmentVariables>`。
4. `tests/` ディレクトリを作り、上記 Bats テストスクリプトを配置。`install.sh` が実行時に `bats` が無ければ自動インストールするロジックを追加しても良い。
5. CI 用 workflow ファイル (`.github/workflows/ci.yml`) をリポジトリにコミット。

## 5. まとめ
- 現状のセキュリティは十分に保護されているが、**コードの可読性・保守性** を高めるためのリファクタリングと **自動テスト** の整備が次のステップです。
- ドキュメントの改善は利用者のハンドオフをスムーズにし、貢献者が増える土壌を作ります。
- 以上の変更を `REVIEW.md` として保存しておけば、今後の開発ロードマップや Pull Request の説明資料として活用できます。

---
*このファイルは `REVIEW.md` としてプロジェクト直下に保存しました。*
