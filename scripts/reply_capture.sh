#!/bin/bash
# reply_capture.sh <セッション名>
# tmux セッション "<セッション名>" のペインを監視し、返信本文を物理キャプチャして
# $BRIDGE_REPLY_DIR/<セッション名>.md に書く（最新 3 ターン・新しい順）。
# 書けたら discord_ai_reply_notifier.sh を起動して Discord の部屋へ転送する（出力側ブリッジ）。
set -u
umask 077

# launchd 下では PATH が最小なので homebrew/tmux を明示
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac

if [ -z "${1:-}" ]; then
  echo "Usage: $0 <session_name>"
  exit 1
fi

SESSION="$1"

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

# ollama モード判定（AI 別ゲート）：この部屋が ollama 系のときだけ、
# 抽出側の ">>> " プロンプト対応を有効にする。
# 理由：他 AI（agy 等）の応答内に列 0 の ">>> " 行（Python 対話例など）が出ても
# 境界と誤認しないため。パターンの誤作動を部屋単位に閉じ込める（codex 事故の教訓）。
# 判定は 2 段（2026-07-12 Phase 2 RAG で拡張・後方互換）：
#   (1) conf の明示フラグ BRIDGE_CAPTURE_MODE_<AI名>="ollama" が最優先
#       （rag_repl.py など、コマンド名が ollama で始まらない ">>> " 互換 REPL 用）
#   (2) フラグが無ければ従来どおり起動コマンド（BRIDGE_CMD_<AI名>）の名前から推定
# ${!変数名} は間接展開（indirect expansion）＝ai_session.sh の BRIDGE_CMD 参照と同じ書き方
CMD_VAR="BRIDGE_CMD_${SESSION}"
MODE_VAR="BRIDGE_CAPTURE_MODE_${SESSION}"
if [ "${!MODE_VAR:-}" = "ollama" ]; then
  OLLAMA_MODE=1
else
  case "${!CMD_VAR:-}" in
    ollama*) OLLAMA_MODE=1 ;;
    *)       OLLAMA_MODE=0 ;;
  esac
fi

OUT="$REPLY_DIR/${SESSION}.md"
STATE="$SECRETS_DIR/${SESSION}_capture_state"   # 投稿済み返信の sha（1 行 1 件・直近 STATE_KEEP 件）
POLL=4              # 秒
STABLE_NEEDED=2     # 連続無変化回数（POLL*STABLE_NEEDED=約8秒 idle で確定）
SCROLLBACK=2000
STATE_KEEP=5        # 重複判定に使う投稿済みハッシュの保持数。1 件だけだと画面が
                    # A↔B の 2 状態で交互に揺れた時（端末リサイズの往復等）に毎回
                    # 「新規」と誤判定してピンポン再投稿するため、直近 N 件と照合する

mkdir -p "$REPLY_DIR"
[ -f "$STATE" ] || : > "$STATE"

extract_latest() {
  # stdin: capture-pane の描画テキスト。出力: 最新ターンのアシスタント本文。
  # 入力プロンプト記号は AI ごとに違う点に注意：
  #   agy / claude 系: "> "（ASCII。入力欄が空のときは ">" のみ＝境界にならない）
  #   codex:          "› "（U+203A。入力欄が空でもプレースホルダ例文が表示される）
  #   ollama REPL:    ">>> "（gemma 等のローカル LLM。応答はプレーンテキストで記号なし。
  #                   ollama_mode=1 の部屋だけ有効＝上の OLLAMA_MODE 判定を awk -v で受け取る。
  #                   空の入力欄はプレースホルダ「>>> Send a message (/? for help)」になる
  #                   ＝codex と同種の罠。実画面キャプチャで確認済み 2026-07-11）
  # codex の入力欄（プレースホルダや打ちかけの文字）を「最後のユーザー入力」と
  # 誤認しないため、"› " 行は後ろに応答行（"• " 始まり）がある場合だけ境界に採用する。
  # ollama も同じ理由で「下に内容のある行が続く ">>> " 行」だけを境界に採用する
  # （プレースホルダ・打ちかけは常に画面最下部＝下に本文がないので境界にならない）
  # ⚠️ ollama の応答内に Python 対話例（">>> " 始まり行）があると境界と誤認し得る
  #    （物理キャプチャの既知の限界。agy の "> " 引用行と同種。影響は ollama の部屋に限定）
  awk -v ollama_mode="${OLLAMA_MODE:-0}" '
    { lines[NR]=$0 }
    END {
      start=0; seen=0; content=0
      for (i=NR; i>=1; i--) {
        if (ollama_mode && lines[i] ~ /^>>> [^ ]/ && content) { start=i; break }  # ollama: 下に本文がある行のみ境界
        if (lines[i] ~ /^> [^ ]/) { start=i; break }           # agy/claude: 最後の非空ユーザー入力
        if (lines[i] ~ /^› [^ ]/ && seen) { start=i; break }   # codex: 応答が後続する行のみ境界
        if (lines[i] ~ /^• /) seen=1                           # codex の応答・ツール行
        if (lines[i] ~ /[^ ]/) content=1                       # 内容のある行（ollama 境界判定用：下に本文がある証拠）
      }
      if (start==0) start=1
      skip_next=0
      for (i=start+1; i<=NR; i++) {
        l=lines[i]
        if (skip_next) { skip_next=0; continue }  # Thought行の次1行＝短い要約見出し（文言が毎回変わる）
        if (l ~ /^▸ Thought for /) { skip_next=1; continue }
        # 2026-09-10 実測：「Prioritizing Tool Usage」決め打ちだと同じagyペイン内で
        # 「Prioritizing Tool Specificity」「Prioritizing Specific Tools」等の文言違いが漏れて
        # Discordにノイズとして投稿されていた。Thought行の直後1行を無条件skipする方式に修正。
        # 2026-11-20 実測：点字スピナーは全8フレーム（⣾⣽⣻⢿⡿⣟⣯⣷）あり、⣻ だけ登録だと別フレームの
        # 「⣾  Reading file...」がすり抜けて途中経過として投稿された。先頭空白も許容する。
        if (l ~ /^ *[●○⣾⣽⣻⢿⡿⣟⣯⣷└▸] /) continue  # ツール呼び出し行・Thought行・スピナー行
        # 2026-11-20 実測：CLIのアンケートバナー（2行）が返信末尾に混ざり、消えた時に本文ハッシュが変わって
        # 17分後に返信全文が再送された。バナーの有無で抽出結果が変わらないよう両行を除外する（アポストロフィは . で代用＝awk を '...' で包んでいるため）。
        if (l ~ /^ *How.s the CLI experience so far/) continue
        if (l ~ /^ *\[1\] Good.*\[0\] Skip/) continue
        if (l ~ /^─{10,}/)  continue   # ターン境界の罫線
        if (ollama_mode && l ~ /^>>> /) continue   # ollama の入力プロンプト（空・打ちかけ含む）
        if (ollama_mode && l ~ /^>>>$/) continue   # ollama の空プロンプト（末尾スペースなし描画）
        if (ollama_mode && l ~ /^\.\.\. /) continue  # ollama の複数行入力の継続行（"... " ＝自分の入力エコー。実画面で確認 2026-07-11）
        if (ollama_mode && l ~ /^\.\.\.$/) continue  # 空の継続行
        if (l ~ /^> /)      continue   # 次/末尾の入力プロンプト
        if (l ~ /^>$/)      continue   # 空の入力プロンプト
        if (l ~ /^› /)      continue   # codex の入力欄（プレースホルダ・打ちかけ含む）
        if (l ~ /^›$/)      continue
        if (l ~ /^  [A-Za-z0-9._-]+ [a-z]+ · /) continue  # codex のステータス行（モデル名 effort · cwd）
        if (l ~ /^esc to cancel/) continue # ステータスバー
        if (l ~ /^\? for shortcuts/) continue  # gemini-cli（agy）のフッター行（右端のモデル名表示も同一行ごと除去）
        print l
      }
    }' | sed -e 's/[[:space:]]*$//'
}

last_h=""; last_processed_h=""; stable=0
primed=0   # 起動時プライム＝起動後最初の安定画面を投稿しないためのフラグ（下のコメント参照）
while true; do
  if ! tmux has-session -t "$SESSION" 2>/dev/null; then sleep "$POLL"; continue; fi
  cur="$(tmux capture-pane -p -t "$SESSION:0" -S -"$SCROLLBACK" 2>/dev/null)"
  h="$(printf '%s' "$cur" | shasum -a 256 | cut -d' ' -f1)"
  if [ "$h" = "$last_h" ]; then stable=$((stable+1)); else stable=0; fi

  if [ "$stable" -ge "$STABLE_NEEDED" ] && [ "$h" != "$last_processed_h" ]; then
    reply="$(printf '%s\n' "$cur" | extract_latest)"
    reply="$(printf '%s' "$reply" | sed -e '/./,$!d' )"   # 先頭空行trim
    # 長さはここでは切り詰めない（2026-11-07）。旧版は末尾 1900 字だけ残していたため、
    # .md にも前半が残らず長い回答の結論が消えていた。Discord の 2000 字制限への対応は
    # discord_ai_reply_notifier.sh 側で複数メッセージに分割して行う
    # 端末リサイズで行の折り返し位置が変わっただけの画面を「新しい返信」と誤認しないため、
    # 重複判定用ハッシュは空白（改行・スペース類）を除いた本文から取る（投稿する本文は整形のまま）
    reply_norm="$(printf '%s' "$reply" | tr -d '[:space:]')"
    if [ -n "$reply_norm" ]; then
      rh="$(printf '%s' "$reply_norm" | shasum -a 256 | cut -d' ' -f1)"
      if [ "$primed" -eq 0 ]; then
        # 起動時プライム：capture 起動後の最初の安定画面は「過去の会話の残像」なので
        # 投稿せず、STATE をこのハッシュで初期化するだけにする（STATE はここで
        # 新フォーマット＝1 行 1 ハッシュに作り直される）。旧版はこの区別が無く、
        # capture を再起動するたびに直前の返信をもう一度 Discord へ再投稿していた。
        # ⚠️ AI が返答を書いている最中に capture を再起動すると、その 1 件は
        #    プライムに吸われて投稿されない（レアケースとして許容）
        printf '%s\n' "$rh" > "$STATE"
      elif ! grep -F -x -q "$rh" "$STATE" 2>/dev/null; then
        # 直近 STATE_KEEP 件のどれとも一致しない＝本当に新しい返信
        ts="$(date '+%Y-%m-%d %H:%M')"
        tmpf="$(mktemp)"
        {
          printf '## %s\n%s\n\n' "$ts" "$reply"
          # 既存の最新2ターンを残す（新規＋2＝計3）
          [ -f "$OUT" ] && awk 'BEGIN{c=0} /^## [0-9]{4}-/{c++} c>=1 && c<=2 {print}' "$OUT"
        } > "$tmpf"
        cat "$tmpf" > "$OUT" && rm -f "$tmpf"
        # 投稿済みハッシュをリングに追記し、直近 STATE_KEEP 件だけ残す
        printf '%s\n' "$rh" >> "$STATE"
        tail -n "$STATE_KEEP" "$STATE" > "${STATE}.tmp" && mv "${STATE}.tmp" "$STATE"
        # Discord へ即時転送（どの AI の分かを引数で渡す＝複数 AI 同時返信でも取り違えない）
        "$NOTIFIER" "$SESSION" &
      fi
    fi
    primed=1
    last_processed_h="$h"
  fi
  last_h="$h"; sleep "$POLL"
done
