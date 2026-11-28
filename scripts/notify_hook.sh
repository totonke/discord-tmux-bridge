#!/bin/bash
# notify_hook.sh <AI名> [JSONペイロード]
# CLI AI のネイティブ通知フックから呼ばれ、turn 完了時の返信本文を
# $BRIDGE_REPLY_DIR/<AI名>.md に書いて Discord へ転送する（出力側ブリッジの notify 経路）。
#
# 現在の利用者は codex。~/.codex/config.toml に以下を書くと、codex が turn 完了ごとに
# 設定した引数の後ろへ JSON を 1 引数追加してこのスクリプトを呼ぶ：
#   notify = ["/path/to/notify_hook.sh", "codex"]
#   JSON 例: {"type":"agent-turn-complete","turn-id":"...",
#             "input-messages":["..."],"last-assistant-message":"..."}
#   （フィールド名は kebab-case。codex-cli 0.142.4 のバイナリ文字列で実確認済み）
#
# reply_capture.sh（画面キャプチャ方式）との違い：
#   - 画面の見た目に依存しない＝リサイズや入力欄プレースホルダの変化で誤発火しない
#   - 本文が正確（TUI の罫線・ステータス行・ツール実行行が混ざらない）
#   - AI 側にフック機構が必要（agy には無いので agy は引き続き capture 方式）
# ⚠️ 両経路の併用は二重投稿になる。notify を使う AI は conf に
#    BRIDGE_CAPTURE_<AI名>="off" を書いて capture ウィンドウを止めること（ai_session.sh 参照）。
set -u
umask 077

# codex から直接 spawn されるため PATH が最小のことがある。jq / shasum 用に明示
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac

# このスクリプト自身のディレクトリ（notifier は絶対パスでなくここから辿る）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NOTIFIER="$SCRIPT_DIR/discord_ai_reply_notifier.sh"

# 出力先（BRIDGE_REPLY_DIR）を conf から読む。source で入る変数は export されない
# ＝子プロセスに秘密（BRIDGE_BOT_TOKEN 等）が渡らない
SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
if [ -f "$CONF" ]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi
REPLY_DIR="${BRIDGE_REPLY_DIR:-$HOME/.local/share/ai-reply}"

# ログは ノート保管庫（Drive 同期下）でも秘密ディレクトリでもない場所へ。
# 置き場所は OS の流儀に合わせる（macOS=~/Library/Logs、Linux=XDG state。nightly_restart.sh と同じ流儀）
if [ "$(uname -s)" = "Darwin" ]; then
    LOG_FILE="$HOME/Library/Logs/discord-tmux-bridge-notify.log"
else
    LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/discord-tmux-bridge/discord-tmux-bridge-notify.log"
fi
mkdir -p "$(dirname "$LOG_FILE")"

log() {
    # ログ 1 行（時刻付き）。⚠️ トークン等の秘密は絶対に渡さないこと
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# ---- 引数の検証 ----
AI_NAME="${1:-}"
case "$AI_NAME" in
    *[!A-Za-z0-9_]*|"")
        log "不正な AI 名: '${AI_NAME}'（英数字と _ のみ）"
        exit 1
        ;;
esac

# ---- ペイロード取得 ----
# codex は「最終引数」に JSON を渡す仕様だが、将来の呼び出し元の差異（stdin 渡し）も
# 吸収する：最終引数が JSON として解釈できなければ標準入力を読む
PAYLOAD="${!#}"   # ${!#} は間接展開＝「最後の位置パラメータ」（$# 番目の引数）
if [ "$#" -lt 2 ] || ! printf '%s' "$PAYLOAD" | jq -e . >/dev/null 2>&1; then
    PAYLOAD="$(cat 2>/dev/null || true)"
fi
if ! printf '%s' "$PAYLOAD" | jq -e . >/dev/null 2>&1; then
    log "$AI_NAME: JSON ペイロードが引数にも stdin にも無いため終了"
    exit 0
fi

# ---- イベント種別と本文の抽出（ペイロードは「データ」として扱う。eval しない）----
EVENT_TYPE="$(printf '%s' "$PAYLOAD" | jq -r '.type // empty')"
if [ "$EVENT_TYPE" != "agent-turn-complete" ]; then
    log "$AI_NAME: type='$EVENT_TYPE' は対象外（agent-turn-complete のみ処理）"
    exit 0
fi
REPLY="$(printf '%s' "$PAYLOAD" | jq -r '."last-assistant-message" // empty')"
if [ -z "$REPLY" ]; then
    log "$AI_NAME: last-assistant-message が空のため何もしない"
    exit 0
fi

# ---- 重複ガード ----
# 同一本文の連続通知を弾く。ハッシュ置き場は capture 方式と同じファイル
# ＝ !status の「最終キャプチャ」時刻（このファイルの mtime）も引き続き機能する
STATE="$SECRETS_DIR/${AI_NAME}_capture_state"
RH="$(printf '%s' "$REPLY" | shasum -a 256 | cut -d' ' -f1)"
if [ "$RH" = "$(cat "$STATE" 2>/dev/null)" ]; then
    log "$AI_NAME: 直前と同一本文のため送信スキップ"
    exit 0
fi

# ---- reply ファイルへ書き込み（最新 3 ターン・新しい順）→ Discord 転送 ----
OUT="$REPLY_DIR/${AI_NAME}.md"
mkdir -p "$REPLY_DIR" 2>/dev/null
TS="$(date '+%Y-%m-%d %H:%M')"
TMPF="$(mktemp)"
{
    printf '## %s\n%s\n\n' "$TS" "$REPLY"
    # 既存の最新 2 ターンを残す（新規＋2＝計 3）
    [ -f "$OUT" ] && awk 'BEGIN{c=0} /^## [0-9]{4}-/{c++} c>=1 && c<=2 {print}' "$OUT"
} > "$TMPF"
if cat "$TMPF" > "$OUT" 2>/dev/null; then
    rm -f "$TMPF"
    printf '%s' "$RH" > "$STATE"
    log "$AI_NAME: 返信 ${#REPLY} 字を記録 → Discord 転送"
    "$NOTIFIER" "$AI_NAME" >/dev/null 2>&1
else
    rm -f "$TMPF"
    log "$AI_NAME: $OUT へ書き込めず転送中止（Drive 未マウント？）"
fi
