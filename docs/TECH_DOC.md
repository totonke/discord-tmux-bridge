# Discord‑tmux‑bridge 技術・学習ドキュメント

---

## 1. このリポジトリの概要
`discord-tmux-bridge` は、**Discord のテキストチャンネル** と **macOS 上で動く CLI AI**（例: `agy`, `codex`）をつなぐ軽量ブリッジです。Discord に書いたメッセージが自動的に tmux セッションへペーストされ、AI の返答は同じ部屋に戻ります。

- **対象 OS**: macOS（launchd を利用した常駐）
- **主要言語**: Bash (POSIX シェル)
- **外部サービス**: Discord REST API（HTTP）
- **永続化**: `~/.llm-secrets/` にトークン・設定ファイルを保存し、権限は `600` に固定

---

## 2. 使われている主な技術要素
| 技術 | 役割 | 初学者向け学習ポイント |
|------|------|-----------------------|
| **Bash** | 全体のロジック・ファイル操作・API 呼び出し | 変数展開、関数定義、`set -u`、`umask`、`trap` などの安全なシェルプログラミング |
| **curl** | Discord API への HTTP GET/POST/PUT | HTTP ヘッダーの付与、ステータスコード取得、認証トークンの送信 |
| **jq** | JSON パース・整形 | JSON の抽出 (`.id`, `.content` など)、配列操作、文字列整形 |
| **tmux** | バックグラウンドで CLI AI を実行し、文字列を貼り付ける UI | セッション/ウィンドウ管理、`load-buffer`/`paste-buffer`、キー送信 (`send-keys`) |
| **launchd** | macOS の常駐サービス (起動・停止管理) | `plist` の書式、`launchctl` によるインストール／再起動、環境変数設定 |
| **Discord Bot** | メッセージ取得・リアクション・返信投稿 | Bot Token の取得方法、Message Content Intent の有効化、Webhook の利用 |

---

## 3. コンポーネント構成図（テキスト版）
```
[Discord]
   │   (Webhook / Bot API)
   ▼
[discord_bridge.sh]  ← ポーリング (5 秒ごと)

   │   ├─ curl → Discord API (取得・投稿)
   │   └─ tmux  → AI セッションに文字列貼り付け
   ▼
[AI (agy / codex / ...)]   ← tmux 内で動作
   │   └─ 出力 → reply_capture.sh → discord_ai_reply_notifier.sh → Discord (返信)
```

- **discord_bridge.sh**: メインループ。部屋ごとに `poll_channel` を呼び、未読メッセージを取得・処理。
- **reply_capture.sh**: tmux 画面の「物理キャプチャ」(画面文字列取得) を行い、AI の返答をテキスト化。
- **discord_ai_reply_notifier.sh**: 取得した返答を Discord の webhook に投げ、部屋へ投稿。
- **launchd plist**: `./install.sh` が `~/Library/LaunchAgents/com.user.discord_bridge.plist` を生成し、macOS 起動時に自動実行。

---

## 4. 学習者向けポイント解説
### 4.1 Bash の安全な書き方
- `set -u` → 未設定変数の使用をエラーにする。
- `umask 077` → 作成ファイルはオーナーだけが読める。
- `trap 'rm -f "$RESP"' EXIT` → 一時ファイルの自動削除。
- 変数は必ず **クオート** (`"$var"`) して word‑splitting を防止。

### 4.2 HTTP API の呼び方
```bash
curl -s -o "$RESP" -w '%{http_code}' \
  -X POST \
  -H "Authorization: Bot $BRIDGE_BOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d "$json_body" \
  "$API/channels/$channel_id/messages"
```
- `-s` でサイレント、`-o` で出力ファイル、`-w` でステータスコード取得。
- 認証ヘッダーに `Bot <token>` を必ず付与。

### 4.3 JSON の扱い (jq)
```bash
# メッセージ配列を古い順に並べ替えてループ
msgs=$(jq -c 'sort_by([(.id|length), .id]) | .[]' "$RESP")
while IFS= read -r line; do
  msg_id=$(jq -r '.id' <<<"$line")
  content=$(jq -r '.content' <<<"$line")
  # ここで処理
 done <<<"$msgs"
```
- `-c` で1行 JSON、`<<<` でヒアストリング。

### 4.4 tmux で文字列を貼り付ける
```bash
printf '%s' "$text" | tmux load-buffer -b bridge -
# -p は bracketed paste、-d はバッファ削除
 tmux paste-buffer -p -t "$target" -b bridge -d
# 確実に入力させるために Enter を送信
 tmux send-keys -t "$target" Enter
```
- `resolve_target` で `session_name:window_index` を取得し、正しいウィンドウへ送る。

### 4.5 launchd の基本
- `plist` では `ProgramArguments` に実行コマンドと引数を配列で書く。
- `RunAtLoad` を `true` にすると macOS 起動時に自動実行。
- `StandardOutPath`/`StandardErrorPath` でログファイルを指定すると、`launchctl list` で状態確認がしやすい。

---

## 5. 既存レビュー要約（抜粋）
- **セキュリティ**: 秘密は `~/.llm-secrets/` に保存、`chmod 600`、`log` がトークンを出力しない、`sanitize` が制御文字除去。十分安全。
- **改善点**: README に目次・英語概要追加、コードブロックに言語指定、`discord_api` の共通 `curl` オプション化、`log` にスクリプト名付与、`429` の指数バックオフ、`shellcheck` 警告全消去、launchd plist に環境変数・ログパス・バージョンタグ、テスト (`bats`) と CI の導入。
- **評価**: ★★★★☆ 全体としては良好だが、保守性と自動テストを整えることでさらに品質向上が期待できる。

---

## 6. 参考リンク・学習リソース
- Bash スクリプト入門: https://www.gnu.org/software/bash/manual/bash.html
- curl マニュアル: https://curl.se/docs/manpage.html
- jq チュートリアル: https://stedolan.github.io/jq/tutorial/
- tmux 公式ドキュメント: https://github.com/tmux/tmux/wiki
- macOS launchd 入門: https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/Introduction.html
- Discord Bot 開発ガイド: https://discord.com/developers/docs/intro

---

*このドキュメントは `TECH_DOC.md` としてリポジトリ直下に保存しました。*
