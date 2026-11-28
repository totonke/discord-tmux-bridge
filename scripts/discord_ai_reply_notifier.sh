#!/bin/bash
# discord_ai_reply_notifier.sh [AI名]
# $BRIDGE_REPLY_DIR/<AI名>.md の最新ターンを読み取り、Discord の部屋へ webhook で投稿する。
# 引数で AI 名が渡されればそのファイルを対象に（reply_capture.sh からの通常経路）、
# 無ければディレクトリ内で最も新しい .md を対象にする（手動実行用のフォールバック）。
set -u
umask 077

# launchd 配下から呼ばれる経路でも jq / curl が見えるように homebrew を明示
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac

SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
# 出力先（BRIDGE_REPLY_DIR）を conf から読む。source で入る変数は export されない
if [ -f "$CONF" ]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi
REPLY_DIR="${BRIDGE_REPLY_DIR:-$HOME/.local/share/ai-reply}"

# ログ（2026-11-07 追加）。この notifier は reply_capture.sh から裏で起動され、画面出力は
# 誰も見ない capture ウィンドウにしか出ない＝失敗が静かに消えていた。notify_hook.sh と同じ置き場所の流儀
if [ "$(uname -s)" = "Darwin" ]; then
    LOG_FILE="$HOME/Library/Logs/discord-tmux-bridge-reply-notifier.log"
else
    LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/discord-tmux-bridge/discord-tmux-bridge-reply-notifier.log"
fi
mkdir -p "$(dirname "$LOG_FILE")"

log() {
    # ログ 1 行（時刻付き）。⚠️ webhook URL 等の秘密は絶対に渡さないこと
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

if [ "${DRY_RUN:-0}" = "1" ] && [ -n "${DRY_RUN_FILE:-}" ]; then
    # 試し運転専用：任意の .md を入力にする（REPLY_DIR は conf が優先されて差し替えられないため）
    LATEST_FILE="$DRY_RUN_FILE"
elif [ -n "${1:-}" ]; then
    # AI 名の検証（ファイルパスに使うため英数字と _ のみ＝ディレクトリ外参照を防ぐ）
    case "$1" in
        *[!A-Za-z0-9_]*)
            echo "Invalid AI name: $1"
            exit 1
            ;;
    esac
    LATEST_FILE="$REPLY_DIR/$1.md"
    if [ ! -f "$LATEST_FILE" ]; then
        echo "Reply file not found: $LATEST_FILE"
        exit 1
    fi
else
    # 引数なし: ディレクトリ内で最も新しく更新された .md を対象にする
    LATEST_FILE=$(ls -t "$REPLY_DIR"/*.md 2>/dev/null | head -n 1)
    if [ -z "$LATEST_FILE" ]; then
        echo "No reply files found"
        exit 0
    fi
fi

AI_NAME=$(basename "$LATEST_FILE" .md)

# Discord やログに出す用のパス表記。ホームディレクトリを「~」に置き換える
# （/Users/<ユーザー名>/… のままだと、ユーザー名が Discord に出てしまうため）
case "$LATEST_FILE" in
    "$HOME"/*)
        LATEST_FILE_SHOWN="~${LATEST_FILE#"$HOME"}"
        ;;
    *)
        LATEST_FILE_SHOWN="$LATEST_FILE"
        ;;
esac

# AI ごとの専用 webhook（discord_webhook_ai_reply_<AI名>.txt）があればそちらへ投稿し、
# 無ければ共通 webhook（discord_webhook_ai_reply.txt）へ（後方互換・1 部屋運用向け）。
# 部屋を AI 別に分けるための振り分け。
PER_AI_WEBHOOK_FILE="$SECRETS_DIR/discord_webhook_ai_reply_${AI_NAME}.txt"
WEBHOOK_FILE="$SECRETS_DIR/discord_webhook_ai_reply.txt"
if [ "${DRY_RUN:-0}" = "1" ]; then
    # 試し運転：Discord へは送らず、分割結果を画面に出すだけ（webhook が無くても動く）
    WEBHOOK_URL=""
elif [ -f "$PER_AI_WEBHOOK_FILE" ]; then
    WEBHOOK_URL=$(cat "$PER_AI_WEBHOOK_FILE")
elif [ -f "$WEBHOOK_FILE" ]; then
    WEBHOOK_URL=$(cat "$WEBHOOK_FILE")
else
    echo "Webhook URL not found at $PER_AI_WEBHOOK_FILE / $WEBHOOK_FILE"
    log "[$AI_NAME] webhook の設定ファイルが無いため投稿できませんでした"
    exit 1
fi

# 最新ターン（ファイル先頭の「## YYYY-MM-DD HH:MM」見出しから次の ## の手前まで）を取り出す
LATEST_TURN=$(awk '/^## [0-9]{4}-[0-9]{2}-[0-9]{2} /{ if (found) exit; found=1; print; next } found {print}' "$LATEST_FILE")

if [ -z "$LATEST_TURN" ]; then
    echo "No valid turn found in $LATEST_FILE"
    exit 0
fi

# 同じ AI の送信を 1 本ずつに並べるロック（2026-11-07 追加）。
# reply_capture.sh は返信ごとにこの notifier を裏で起動する。分割送信で 1 返信に 10 秒以上かかるようになり、
# その間に次の返信が来ると 2 つの返信の (1/3)(1/2)(2/3)… が交互に並んでいた。
# macOS には flock が無いため、mkdir の原子性（同時に作れるのは 1 人だけ）を使う。
# 本文は上で読み取り済み＝待っている間に .md が更新されても、自分の担当の返信を送る。
# 試し運転（DRY_RUN）は本番の送信とぶつからないようロックを使わない
LOCK_DIR="$REPLY_DIR/.${AI_NAME}.send.lock"
LOCK_WAIT_MAX=180   # 秒。10 通×(送信＋1 秒間隔) より十分長く
if [ "${DRY_RUN:-0}" != "1" ]; then
    waited=0
    got_lock=1
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        # 持ち主のプロセスが落ちて残ったロックは片付けて取り直す
        lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
            log "[$AI_NAME] 持ち主（PID ${lock_pid}）がいない古いロックを片付けました"
            rm -rf "$LOCK_DIR"
            continue
        fi
        if [ "$waited" -ge "$LOCK_WAIT_MAX" ]; then
            log "[$AI_NAME] 前の送信が ${LOCK_WAIT_MAX} 秒たっても終わらないため、待たずに送信します"
            got_lock=0
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    if [ "$got_lock" -eq 1 ]; then
        echo "$$" > "$LOCK_DIR/pid"
        # 終了時（成功・失敗・途中終了どれでも）にロックを外す。
        # 待ち切れずに進んだ場合（got_lock=0）は他人のロックなので触らない
        trap 'rm -rf "$LOCK_DIR"' EXIT
    fi
fi

# Discord の本文上限は 2000 字。超える場合は複数メッセージに分割して順番に投稿する
# （2026-11-07 改修。旧版は末尾 1900 字だけ残して前半を切り捨てていた＝長い回答の結論が消えていた）。
# 分割は jq で行う。理由：bash の ${#var} / ${var:0:N} はロケールが UTF-8 でないとバイト単位になり、
# launchd 経由で起動されたときに日本語が文字の途中で割れ得る。jq は常に文字単位で数える。
#   BODY_MAX : 1 通の本文上限（見出し「**[agy] (2/10)**」とコードブロックの閉じ直し分を引いた値）
#   MAX_POSTS: 1 返信あたりの最大投稿数。capture が境界を見失うと画面のスクロールバック全体
#              （最大 2000 行）を返信と誤認するため、その暴走で数十通流れるのを止める安全装置。
#              AI に短く書かせる制限ではない（上限を超えた分は .md に全文が残っている）
BODY_MAX=1850
MAX_POSTS=10

# 本文をチャンク（1 通分の本文）の JSON 配列に分ける。
#   1) 行に分け、1 行が単体で上限を超える場合は文字数で強制分割する
#   2) 行を順に詰め、上限を超える手前で次のチャンクへ送る
#   3) コードブロック（```）の途中で切れたら、そのチャンクを ``` で閉じ、次のチャンクの先頭で開き直す
CHUNKS_JSON=$(jq -n --arg text "$LATEST_TURN" --argjson max "$BODY_MAX" '
    def split_long($n):
        if length <= $n then [.] else [.[0:$n]] + (.[$n:] | split_long($n)) end;
    ($text | split("\n") | map(split_long($max - 8)) | flatten) as $lines
    | reduce $lines[] as $line (
        {chunks: [], cur: "", in_fence: false};
        (if .cur != "" and ((.cur | length) + 1 + ($line | length)) > $max then
            .chunks += [.cur + (if .in_fence then "\n```" else "" end)]
            | .cur = (if .in_fence then "```" else "" end)
        else . end)
        | .cur = (if .cur == "" then $line else .cur + "\n" + $line end)
        | (if ($line | test("^\\s*```")) then .in_fence = (.in_fence | not) else . end)
    )
    | .chunks + (if .cur != "" then [.cur] else [] end)')

TOTAL=$(printf '%s' "$CHUNKS_JSON" | jq 'length')
if [ "$TOTAL" -gt "$MAX_POSTS" ]; then
    POSTS="$MAX_POSTS"
    OMITTED_CHARS=$(printf '%s' "$CHUNKS_JSON" | jq --argjson n "$MAX_POSTS" '.[$n:] | map(length) | add')
else
    POSTS="$TOTAL"
    OMITTED_CHARS=0
fi

# 1 通を webhook へ送る。成功＝0。429（レート制限）は 1 回だけ待って再送する。
# それ以外の失敗は 1 を返す＝呼び出し側で残りの送信を止める（順番が崩れた投稿を流さないため）
post_content() {
    local content="$1" payload code
    payload=$(jq -n --arg content "$content" '{content: $content}')
    if [ "${DRY_RUN:-0}" = "1" ]; then
        printf '%s\n' "----- [DRY_RUN] $(printf '%s' "$content" | jq -R -s 'length') 字 -----"
        printf '%s\n' "$content"
        return 0
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Content-Type: application/json" -d "$payload" "$WEBHOOK_URL")
    if [ "$code" = "429" ]; then
        sleep 3
        code=$(curl -s -o /dev/null -w '%{http_code}' -H "Content-Type: application/json" -d "$payload" "$WEBHOOK_URL")
    fi
    case "$code" in
        2??)
            return 0
            ;;
        *)
            echo "webhook 投稿に失敗（HTTP ${code}）。残りの投稿を中止します" >&2
            log "[$AI_NAME] webhook 投稿に失敗（HTTP ${code}）。残りの投稿を中止しました（全文は ${LATEST_FILE_SHOWN}）"
            return 1
            ;;
    esac
}

i=0
while [ "$i" -lt "$POSTS" ]; do
    chunk=$(printf '%s' "$CHUNKS_JSON" | jq -r --argjson i "$i" '.[$i]')
    if [ "$TOTAL" -eq 1 ]; then
        header="**[$AI_NAME]**"
    else
        header="**[$AI_NAME] ($((i + 1))/$POSTS)**"
    fi
    # 見出しと本文の間は本物の改行にする（旧版は "\n" を bash の二重引用符に書いていたため、
    # 改行にならず「\n」の 2 文字がそのまま投稿されていた）
    if ! post_content "${header}
${chunk}"; then
        exit 1
    fi
    i=$((i + 1))
    if [ "$i" -lt "$POSTS" ]; then
        sleep 1
    fi
done

if [ "$OMITTED_CHARS" -gt 0 ]; then
    log "[$AI_NAME] ${MAX_POSTS} 通の上限を超えたため残り ${OMITTED_CHARS} 字を省略しました（全文は ${LATEST_FILE_SHOWN}）"
    post_content "**[$AI_NAME]** ⚠️ 長すぎるため残り ${OMITTED_CHARS} 字は省略しました（全文は ${LATEST_FILE_SHOWN} にあります）"
fi
