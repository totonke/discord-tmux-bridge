#!/bin/bash
# nightly_restart.sh <prenotice|execute|status> [--dry-run]
#
# 常駐 AI のセッションを毎晩作り直して、コンテキスト肥大（antml 構文ミス・捏造事故の主因）を
# 洗い流す。ただし「引き継ぎが終わっていない夜は絶対に再起動しない」ことを機械的に保証する。
#
#   3:30  prenotice … handoff モードの AI に引き継ぎを依頼する（マーカー削除＋予告時刻の記録）
#   4:00  execute   … AI ごとのモードに応じたゲートを通ったものだけ再起動する
#
# AI ごとの「モード」でゲートの厳しさを変える（N2 で一般化）:
#   handoff … 予告あり ＋ 引き継ぎマーカー ＋ アイドル（Claude 固定。最も厳しい）
#   idle    … 予告なし ＋ アイドルのみ（agy / codex の既定）
#   always  … ゲートなし＝無条件（gemma 用。会話履歴に価値が無いため）
#
# ゲート:
#   A. 引き継ぎ完了マーカー  「予告時刻より新しい」こと（handoff のみ）
#   B. アイドル              直近利用が NIGHTLY_IDLE_MINUTES 分より古いこと（handoff / idle）
#
# A が「存在」でなく「予告時刻より新しい」なのが肝で、前夜のマーカーが残っていても
# 誤発火しない。トークン切れ・API 障害・作業中・応答不能 — どんな理由でも AI がマーカーを
# 書けなければゲートは開かない（fail-safe＝失敗したら何もしない側に倒れる）。
#
# 設計の正本: 作者の設計メモ（非公開）

set -u
umask 077

# launchd 経由では PATH が最小になるので homebrew を明示（Apple Silicon / Intel 両対応）
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac

# 兄弟スクリプト（ai_session.sh）は絶対パスでなくここから辿る
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
AI_SESSION_SCRIPT="$SCRIPT_DIR/ai_session.sh"

# OS 判定（N4: Raspberry Pi / Linux 対応）。macOS は BSD 系・Linux は GNU 系で
# stat / date の引数が違うため、ここで一度だけ判定して各所で分岐する
OS_KIND="$(uname -s)"

CLAUDE_DIR="$HOME/.claude"
CONF="$CLAUDE_DIR/nightly_restart.conf"
LAST_INVOCATION="$CLAUDE_DIR/last_invocation.txt"

# ログの置き場所は OS の流儀に合わせる（macOS=~/Library/Logs、Linux=XDG state）
if [ "$OS_KIND" = "Darwin" ]; then
    LOG_FILE="$HOME/Library/Logs/nightly_restart.log"
else
    LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/discord-tmux-bridge/nightly_restart.log"
fi
mkdir -p "$(dirname "$LOG_FILE")"

# 常駐 Claude の tmux セッション名と、それを起こし直す launchd ラベル。
# ⚠️ 「tmux kill-session だけ」では復活しない：resident スクリプトの while ループが抜けて
#    終了コード 0 になり、KeepAlive の SuccessfulExit=false により launchd が再起動しないため。
#    kickstart -k なら resident スクリプト自身が古いセッションを掃除して作り直す。
#    （agy / codex / gemma は launchd 常駐ではないので ai_session.sh restart を使う）
CLAUDE_SESSION_DEFAULT="claude-discord"
RESIDENT_LABEL="com.claudecode.discord-resident"

# Linux（Pi）で Claude 常駐を systemd ユーザーユニットで管理している場合のユニット名。
# conf で上書きできる。常駐が systemd 管理でない環境は NIGHTLY_CLAUDE_RESTART_CMD を使う
RESIDENT_UNIT_LINUX="claude-discord-resident.service"

# ---- 既定値（conf で上書きできる）------------------------------------
NIGHTLY_ENABLED="on"

# 対象 AI の並び。ここに無い AI は一切触らない
NIGHTLY_AIS="claude agy codex gemma"

# AI 別スイッチ。Claude 以外を既定 off にしてあるのは、INSTALL_NIGHTLY=1 を叩いた瞬間に
# 「同意していない AI の会話まで毎朝消える」ことを避けるため（有効化は conf に 1 行）
NIGHTLY_CLAUDE="on"
NIGHTLY_AGY="off"
NIGHTLY_CODEX="off"
NIGHTLY_GEMMA="off"

# AI 別モード（handoff|idle|always）。Claude は handoff 固定なのでスイッチを持たない
NIGHTLY_AGY_MODE="idle"
NIGHTLY_CODEX_MODE="idle"
NIGHTLY_GEMMA_MODE="always"

NIGHTLY_IDLE_MINUTES="30"

# 「起動してから誰も使っていない AI は、予告も再起動もしない」機能（2026-11-10 追加）。
# 別ユーザー用の環境のように、使われていない日に再起動だけが走ると「引き継ぎました」の返信が
# Discord に溜まるだけで害になるため。全 AI 共通の既定 NIGHTLY_SKIP_IF_UNUSED_DEFAULT と、
# AI 別スイッチ NIGHTLY_SKIP_IF_UNUSED_<AI 名大文字>（こちらが優先）で切り替える。
# 既定は on（2026-11-15 ユーザーの要望）。特定の AI だけ毎晩動かしたいときは
# conf に NIGHTLY_SKIP_IF_UNUSED_<AI 名大文字>="off" を書く。
# 判定＝「最後に動いた時刻」が「セッションを作った時刻 ＋ 余裕」以内なら未使用。
# 余裕は、起動直後の自動処理（auto モード復帰のキー送信・初期表示など）を「利用」と
# 誤判定しないためのもの。誤って「使われた」と判定すると予告が Discord に出るだけ、
# 誤って「未使用」と判定すると再起動が見送られるだけ（どちらも実害は小さい）。
NIGHTLY_SKIP_IF_UNUSED_DEFAULT="on"
NIGHTLY_UNUSED_MARGIN_SECONDS="3600"

# Claude 常駐の再起動コマンド（N4: Linux 対応の吸収口）。
# 空（既定）なら OS ごとの標準経路を使う＝macOS: launchctl kickstart -k ／
# Linux: systemctl --user restart $RESIDENT_UNIT_LINUX。
# 常駐のさせ方が標準と違う環境（例: Pi で tmux 直起動）は、ここに実コマンドを書けば
# それが最優先で使われる（sh -c で実行される）
NIGHTLY_CLAUDE_RESTART_CMD=""

# N3（2026-09-25）: 実行結果／スキップを Discord へ通知する。
# 朝起きて「昨夜どうなったか」を Discord だけで分かるようにするためのもの。
# off にすると log だけになる（log は常に書かれる）
NIGHTLY_NOTIFY="${NIGHTLY_NOTIFY:-on}"

# 通知先 webhook を書いたファイル。空なら
#   $BRIDGE_SECRETS_DIR/discord_webhook_nightly.txt（あれば）
#   → 無ければ ai-reply 用の共通 webhook（discord_webhook_ai_reply.txt）
# の順で探す。**webhook が見つからない場合は log に警告を残す**（黙って諦めない＝
# 「通知が来ない」と「何も起きなかった」を区別できるようにする）
NIGHTLY_WEBHOOK_FILE="${NIGHTLY_WEBHOOK_FILE:-}"

# 投入先セッション名。既定は Claude が claude-discord、他は AI 名そのまま。
# conf で別名を指定できるようにしてあるのは、本番セッションを触らずに使い捨てセッションで
# 動作確認するため（テスト用の逃げ道。他の AI は NIGHTLY_SESSION_<AI 名大文字> で同じことができる）
NIGHTLY_SESSION="$CLAUDE_SESSION_DEFAULT"

if [ -f "$CONF" ]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi

SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
if [ -z "$NIGHTLY_WEBHOOK_FILE" ]; then
    if [ -f "$SECRETS_DIR/discord_webhook_nightly.txt" ]; then
        NIGHTLY_WEBHOOK_FILE="$SECRETS_DIR/discord_webhook_nightly.txt"
    else
        NIGHTLY_WEBHOOK_FILE="$SECRETS_DIR/discord_webhook_ai_reply.txt"
    fi
fi

ACTION="${1:-}"
DRY_RUN="no"
MANUAL_AI=""
if [ "$ACTION" = "manual-restart" ]; then
    # manual-restart だけ第 2 引数が AI 名なので --dry-run は第 3 引数になる
    MANUAL_AI="${2:-}"
    if [ "${3:-}" = "--dry-run" ]; then
        DRY_RUN="yes"
    fi
else
    if [ "${2:-}" = "--dry-run" ]; then
        DRY_RUN="yes"
    fi
fi

usage() {
    echo "Usage: $0 <prenotice|execute|status|enable|disable> [--dry-run]"
    echo "       $0 manual-restart <ai名> [--dry-run]"
    echo "  enable / disable ... conf の NIGHTLY_ENABLED を書き換える（Discord の !nightly on|off の実体）"
    echo "  manual-restart    ... 今すぐ再起動したい時用（!restart の実体候補）。handoff モードの"
    echo "                        AI には予告を送って引き継ぎマーカーを待つが、nightly と違い"
    echo "                        待ち切れなくても最終的には再起動する（不調を直す目的を優先）"
    exit 1
}

log() {
    # 画面と追記ログの両方へ。launchd 実行時は画面が無いのでログだけが証跡になる
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE"
}

# ---- N3: Discord 通知 -------------------------------------------------
# 1 回の実行で 1 通だけ投げたいので、行を溜めて最後に flush する
# （AI ごとに投げると毎晩 4 通届いてノイズになる）
NOTIFY_LINES=""

notify_add() {
    NOTIFY_LINES="${NOTIFY_LINES}
- $1"
}

notify_flush() {
    # $1: 見出し（例 "execute"）
    local heading webhook payload code
    heading="$1"

    [ "$NIGHTLY_NOTIFY" = "on" ] || return 0
    [ -n "$NOTIFY_LINES" ] || return 0

    if [ ! -f "$NIGHTLY_WEBHOOK_FILE" ]; then
        # ここを黙って return 0 にすると「通知が来ない」と「何も起きなかった」が
        # 区別できなくなる（silent-failure）。log に残して気付ける状態にする
        log "notify: webhook が無いので通知を送れない（${NIGHTLY_WEBHOOK_FILE}）"
        return 0
    fi
    webhook="$(cat "$NIGHTLY_WEBHOOK_FILE")"

    payload="$(jq -n --arg content "**[nightly $heading]** $(date '+%Y-%m-%d %H:%M')${NOTIFY_LINES}" \
        '{content: (if ($content | length) > 1900 then ($content[0:1900] + " …(truncated)") else $content end)}')"
    code="$(curl -s -o /dev/null -w '%{http_code}' -H "Content-Type: application/json" \
        -d "$payload" "$webhook" 2>/dev/null || echo "000")"
    case "$code" in
        2*) log "notify: 送信した（HTTP ${code}）" ;;
        *)  log "notify: 送信失敗（HTTP ${code}）" ;;
    esac
    NOTIFY_LINES=""
}

# ファイルの最終更新時刻を epoch 秒で返す（無ければ 0）。
# macOS は BSD stat（-f %m）、Linux は GNU stat（-c %Y）と引数が違う
mtime_of() {
    if [ ! -f "$1" ]; then
        echo 0
        return 0
    fi
    if [ "$OS_KIND" = "Darwin" ]; then
        stat -f %m "$1" 2>/dev/null || echo 0
    else
        stat -c %Y "$1" 2>/dev/null || echo 0
    fi
}

# epoch 秒を人間向けの日時文字列にする（status 表示用）。
# macOS は BSD date（-r <epoch>）、Linux は GNU date（-d @<epoch>）と引数が違う
fmt_epoch() {
    if [ "$OS_KIND" = "Darwin" ]; then
        date -r "$1" '+%Y-%m-%d %H:%M:%S'
    else
        date -d "@$1" '+%Y-%m-%d %H:%M:%S'
    fi
}

# 数値以外（空・欠損・壊れたファイル）を 0 に丸める。epoch を扱う箇所で必ず通す
sanitize_epoch() {
    local value
    value="$1"
    case "$value" in
        ''|*[!0-9]*) echo 0 ;;
        *)           echo "$value" ;;
    esac
}

# $HOME 配下のパスを ~ 表記にする（AI へ見せるメッセージ用。実処理には使わない）
tilde_path() {
    case "$1" in
        "$HOME"/*) echo "~${1#"$HOME"}" ;;
        *)         echo "$1" ;;
    esac
}

# AI 名を大文字に（conf の変数名 NIGHTLY_<AI> を組み立てるため）。
# bash 3.2 には ${var^^} が無いので tr で変換する
ai_upper() {
    echo "$1" | tr '[:lower:]' '[:upper:]'
}

# ---- AI ごとの属性（すべて「AI 名 → 値」の 1 引数関数に揃える）--------
# ${!var:-既定値} は「間接展開（indirect expansion）」＝変数の中身の文字列を変数名として
# さらにその中身を取り出す bash の書き方（ai_session.sh と同じ手口。bash 3.2 でも使える）

switch_of() {
    local var
    var="NIGHTLY_$(ai_upper "$1")"
    echo "${!var:-off}"
}

mode_of() {
    local var
    # Claude は ノート保管庫 への引き継ぎ能力があるので、最も厳しい handoff に固定する
    # （ここを conf で緩められると「引き継がずに消える」事故になり得るため）
    if [ "$1" = "claude" ]; then
        echo "handoff"
        return 0
    fi
    var="NIGHTLY_$(ai_upper "$1")_MODE"
    echo "${!var:-idle}"
}

session_of() {
    local var
    if [ "$1" = "claude" ]; then
        echo "$NIGHTLY_SESSION"
        return 0
    fi
    # ai_session.sh の規約＝セッション名は AI 名そのまま
    var="NIGHTLY_SESSION_$(ai_upper "$1")"
    echo "${!var:-$1}"
}

# セッションが落ちている（クラッシュ）ときにゲートを無視して即再起動するかどうか。
# systemd の Type=forking が PID 追跡に失敗する等、自前で death detection ができない
# 環境向けの機能。既定は off＝安全側（従来通り「停止中はユーザーの意図」として
# スキップする）。常駐先を切り替える運用（claude ⇔ agy 等）を想定し、AI 名には
# ハードコードしない＝conf 側で NIGHTLY_CRASH_RECOVER_<AI名> を on にした AI だけ効く
crash_recover_of() {
    local var
    var="NIGHTLY_CRASH_RECOVER_$(ai_upper "$1")"
    echo "${!var:-off}"
}

# 引き継ぎ完了マーカー。Claude は N1 の実績があるパスをそのまま使う（予告文にも
# 載っている文字列なので変えない）。他の AI は _<AI 名> を付けて衝突を避ける
#
# 置き場所の上書き（別ユーザー用の環境への対応）：
#   conf に NIGHTLY_MARKER_DIR_<AI 名大文字>="/path/to/dir" があれば、その AI のマーカーは
#   "<dir>/.nightly_handoff_ok" になる。理由＝agy はサンドボックスで「作業フォルダ（部屋）」の
#   中にしか書けず、既定の $CLAUDE_DIR（~/.claude）には touch できないため。
#   部屋のフォルダに置く場合、先頭が「.」のファイルなので Obsidian 閲覧用ミラーや Drive
#   バックアップ（どちらも隠しファイルを除外）には出ない。
marker_path() {
    local dir_var dir
    if [ "$1" = "claude" ]; then
        echo "$CLAUDE_DIR/nightly_handoff_ok"
        return 0
    fi
    dir_var="NIGHTLY_MARKER_DIR_$(ai_upper "$1")"
    dir="${!dir_var:-}"
    if [ -n "$dir" ]; then
        echo "$dir/.nightly_handoff_ok"
    else
        echo "$CLAUDE_DIR/nightly_handoff_ok_$1"
    fi
}

prenotice_path() {
    if [ "$1" = "claude" ]; then
        echo "$CLAUDE_DIR/nightly_prenotice_ts"
    else
        echo "$CLAUDE_DIR/nightly_prenotice_ts_$1"
    fi
}

# 直近に使われた時刻（epoch 秒）。0 は「記録なし」
last_active_of() {
    local ai session value
    ai="$1"
    if [ "$ai" = "claude" ]; then
        # Claude は UserPromptSubmit hook が毎メッセージ更新するファイルが最も正確。
        # hook を入れていない環境（例: Pi の初期構築直後）ではファイルが無く 0 になる
        # ため、その時だけ他 AI と同じ tmux の #{session_activity} へフォールバックする
        # （両方 0 なら従来どおり fail-safe＝「判定不能なので再起動しない」）
        value="$(sanitize_epoch "$(cat "$LAST_INVOCATION" 2>/dev/null || echo 0)")"
        if [ "$value" -eq 0 ]; then
            session="$(session_of "$ai")"
            value="$(tmux display-message -p -t "$session" '#{session_activity}' 2>/dev/null || echo 0)"
        fi
    else
        # 他の AI には hook が無いので tmux のセッション最終活動時刻で代用する。
        # capture ウィンドウのポーリングでは更新されないことを実測で確認済み
        # （tmux 3.x の #{session_activity} は epoch 秒）
        session="$(session_of "$ai")"
        value="$(tmux display-message -p -t "$session" '#{session_activity}' 2>/dev/null || echo 0)"
    fi
    sanitize_epoch "$value"
}

# ---- 「起動後に誰も使っていない」判定（NIGHTLY_SKIP_IF_UNUSED）--------------
# tmux のセッション属性を epoch 秒で返す（取れなければ 0）。
#   $1: AI 名   $2: tmux のフォーマット（'#{session_created}' か '#{session_activity}'）
tmux_epoch_of() {
    local session value
    session="$(session_of "$1")"
    value="$(tmux display-message -p -t "$session" "$2" 2>/dev/null || echo 0)"
    sanitize_epoch "$value"
}

# AI 別スイッチ。既定 off＝従来どおり毎晩動く（Mac 側の既存の動作を変えない）
skip_if_unused_of() {
    local var
    var="NIGHTLY_SKIP_IF_UNUSED_$(ai_upper "$1")"
    echo "${!var:-$NIGHTLY_SKIP_IF_UNUSED_DEFAULT}"
}

# discord_bridge.sh が人間のメッセージを送るたびに書く「最終投入時刻」のファイル。
# ファイル名はセッション名で決まる（ブリッジの宛先＝セッション名のため）。
# ⚠️ tmux の #{session_activity} は、誰も attach していないセッションへの send-keys /
#    paste-buffer では動かない（2026-11-10 に実測）。Discord からしか使われない部屋は
#    tmux の値だけでは「ずっと未使用」に見えてしまうので、claude 以外はこの記録で判定する
BRIDGE_ACTIVITY_DIR="${BRIDGE_ACTIVITY_DIR:-$CLAUDE_DIR}"
bridge_last_input_path() {
    echo "$BRIDGE_ACTIVITY_DIR/bridge_last_input_$(session_of "$1")"
}

# 判定結果の説明（log と status に使う）。関数の中で書き換えるグローバル変数
UNUSED_DETAIL=""

# 0 = 起動してから誰も使っていない（予告も再起動も不要） / 1 = 使われた、または判定不能
#
# 判定不能のとき（時刻が取れない等）は必ず 1 を返す＝従来どおり動く側に倒す。
# 「未使用」と誤判定して永久に再起動されなくなる事故のほうが、予告が 1 通余計に出るより重いため。
#
# 「最後に使われた時刻」は、次のうち一番新しいものを採る（古い記録に引きずられて
# 「未使用」側に倒れないようにするため）：
#   claude    ＝ hook の記録（last_invocation.txt）と tmux の最終活動
#   それ以外 ＝ ブリッジの最終投入時刻（bridge_last_input_<セッション名>）と tmux の最終活動
#              （tmux の値は、画面に attach して直接打った分を拾うために残す）
# ブリッジの記録ファイルが無い＝記録するブリッジが動いていない（pull 後にブリッジを
# 再起動していない等）。この場合は使われたかどうか分からないので「判定不能」＝従来どおり動く。
# ファイルの中身が 0 ＝新しいブリッジは動いているが、まだ一度も送っていない＝未使用と判定してよい。
is_unused_since_start() {
    local ai created last_input last_tmux last margin input_file src_label
    ai="$1"
    UNUSED_DETAIL=""

    # 第 2 引数 force は status 用＝スイッチが off でも判定の中身だけ見たいとき
    if [ "${2:-}" != "force" ] && [ "$(skip_if_unused_of "$ai")" != "on" ]; then
        return 1
    fi

    if [ "$ai" = "claude" ]; then
        last_input="$(last_active_of "$ai")"
        src_label="hook"
    else
        input_file="$(bridge_last_input_path "$ai")"
        if [ ! -f "$input_file" ]; then
            UNUSED_DETAIL="ブリッジの記録（${input_file}）が無いので判定不能（従来どおり動く。pull 後にブリッジを再起動したか確認）"
            return 1
        fi
        last_input="$(cat "$input_file" 2>/dev/null || true)"
        case "$last_input" in
            *[!0-9]*|"")
                # 空・壊れた中身を 0（まだ送信なし）に丸めると「未使用」側に倒れてしまう。
                # 中身が信用できないときは判定不能＝従来どおり動く側に倒す
                UNUSED_DETAIL="ブリッジの記録（${input_file}）の中身が数字でないので判定不能（従来どおり動く）"
                return 1
                ;;
        esac
        src_label="ブリッジ"
    fi

    created="$(tmux_epoch_of "$ai" '#{session_created}')"
    last_tmux="$(tmux_epoch_of "$ai" '#{session_activity}')"

    last="$last_input"
    if [ "$last_tmux" -gt "$last" ]; then
        last="$last_tmux"
    fi

    if [ "$created" -eq 0 ] || [ "$last" -eq 0 ]; then
        UNUSED_DETAIL="作成時刻か最終活動が取れないので判定不能（従来どおり動く）"
        return 1
    fi

    margin="$(sanitize_epoch "$NIGHTLY_UNUSED_MARGIN_SECONDS")"

    # 内訳（どちらの時刻で決まったかを status とログで見えるようにする）
    local input_label
    if [ "$last_input" -eq 0 ]; then
        input_label="${src_label} まだ送信なし"
    else
        input_label="${src_label} $(fmt_epoch "$last_input")"
    fi
    UNUSED_DETAIL="作成 $(fmt_epoch "$created") / 最終利用（${input_label}・tmux $(fmt_epoch "$last_tmux")）"

    if [ "$last" -le $(( created + margin )) ]; then
        UNUSED_DETAIL="${UNUSED_DETAIL} → 作成＋余裕 ${margin} 秒より後の利用なし"
        return 0
    fi

    UNUSED_DETAIL="${UNUSED_DETAIL} → 作成から $(( last - created )) 秒後に利用あり（余裕 ${margin} 秒を超える）"
    return 1
}

resolve_target() {
    # セッション内で AI 本体が動くウィンドウを "セッション名:ウィンドウ番号" で返す
    # （capture ウィンドウに打ち込まないため。discord_bridge.sh と同じ規約）
    local session
    session="$1"
    # ウィンドウ名にスペースが入っても壊れないよう区切り文字をコロンにする
    # （スペース区切りだと awk の $2 がウィンドウ名の前半だけになり得る）
    tmux list-windows -t "$session" -F '#{window_index}:#{window_name}' 2>/dev/null \
        | awk -F: -v s="$session" '$2 != "capture" { print s ":" $1; exit }'
}

# 全体スイッチ。conf は実行時に毎回読むので、切り替えは即反映される
global_enabled() {
    if [ "$NIGHTLY_ENABLED" != "on" ]; then
        log "skip: NIGHTLY_ENABLED=${NIGHTLY_ENABLED}"
        return 1
    fi
    return 0
}

ai_enabled() {
    local ai switch
    ai="$1"
    switch="$(switch_of "$ai")"
    if [ "$switch" != "on" ]; then
        log "[${ai}] skip: NIGHTLY_$(ai_upper "$ai")=${switch}"
        return 1
    fi
    return 0
}

# ---- prenotice（3:30）-------------------------------------------------
#
# 予告文の差し替え（別ユーザー用の環境への対応）：
#   conf に NIGHTLY_PRENOTICE_FILE_<AI 名大文字>="/path/to/予告文.txt" があれば、その AI にはこの
#   ファイルの中身を送る。本文の「__MARKER__」はマーカーの実パス（絶対パス）に置き換える。
#   既定文は Claude/ノート保管庫 前提の言い回しで、別の用途（ノート保管庫 を持たない AI・やさしい日本語が要る
#   相手向けの部屋など）には合わないため。ファイルが読めなければ既定文に戻る。
prenotice_message() {
    local marker_display marker ai tpl_var tpl_file
    marker="$1"
    ai="${2:-}"
    if [ -n "$ai" ] && [ "$ai" != "claude" ]; then
        tpl_var="NIGHTLY_PRENOTICE_FILE_$(ai_upper "$ai")"
        tpl_file="${!tpl_var:-}"
        if [ -n "$tpl_file" ]; then
            if [ -r "$tpl_file" ]; then
                sed "s|__MARKER__|${marker}|g" "$tpl_file"
                return 0
            fi
            # $(...) の中なので画面出力が本文に混ざらないよう /dev/null へ（ログファイルには残る）
            log "[${ai}] prenotice: 予告文ファイルが読めないので既定文を使う（${tpl_file}）" >/dev/null
        fi
    fi
    marker_display="$(tilde_path "$marker")"
    echo "【夜間メンテ 3:30】4:00 にこのセッションを再起動します（コンテキスト肥大の解消のため）。未保存の進捗を ノート保管庫 へ引き継ぎ保存し、完了したら Bash で touch ${marker_display} を実行してください。既に保存済みなら touch だけで構いません。作業中で引き継げない場合は何もしなくて大丈夫です（再起動はスキップされます）。"
}

prenotice_one() {
    local ai session target marker prenotice_file message
    ai="$1"
    session="$(session_of "$ai")"

    if ! tmux has-session -t "$session" 2>/dev/null; then
        log "[${ai}] prenotice: セッション '${session}' が無いので予告しない"
        return 0
    fi

    target="$(resolve_target "$session")"
    if [ -z "$target" ]; then
        log "[${ai}] prenotice: '${session}' に投入先ウィンドウが見つからない"
        return 0
    fi

    marker="$(marker_path "$ai")"
    prenotice_file="$(prenotice_path "$ai")"
    message="$(prenotice_message "$marker" "$ai")"

    if [ "$DRY_RUN" = "yes" ]; then
        log "[${ai}] prenotice[dry-run]: '${target}' へ投入するはずの本文:"
        echo "----"
        echo "$message"
        echo "----"
        return 0
    fi

    # 先に古いマーカーを消す。ここを飛ばすと前夜のマーカーで今夜のゲートが開いてしまう
    # （mtime 比較でも防げるが、二重の保険として物理的にも消しておく）
    rm -f "$marker"
    date +%s > "$prenotice_file"

    # bracketed paste（-p）で「ペースト」として渡す：複数行でも 1 行ごとの送信にならず、
    # TUI の補完ポップアップも起こしにくい（discord_bridge.sh の deliver_text と同じ手口）
    printf '%s' "$message" | tmux load-buffer -b nightly -
    tmux paste-buffer -p -t "$target" -b nightly -d
    sleep 0.3   # TUI がペーストを取り込む猶予
    tmux send-keys -t "$target" Enter

    log "[${ai}] prenotice: 予告を投入した（target=${target}）"
}

do_prenotice() {
    local ai mode
    global_enabled || return 0

    for ai in $NIGHTLY_AIS; do
        ai_enabled "$ai" || continue
        mode="$(mode_of "$ai")"
        if [ "$mode" != "handoff" ]; then
            # idle / always は引き継ぎを求めないので、予告そのものが無い
            continue
        fi
        if is_unused_since_start "$ai"; then
            # 予告を送らない＝Discord にも何も出ない。4:00 の execute 側も同じ判定で
            # 再起動をスキップする（予告の記録は更新しないので、古い記録は使われない）
            log "[${ai}] prenotice: 起動後に利用が無いので予告しない（${UNUSED_DETAIL}）"
            continue
        fi
        prenotice_one "$ai"
    done
}

# ---- ゲート判定 -------------------------------------------------------
# 0 = 通った / 1 = どこかで落ちた。理由は log に残す
gate_check() {
    local ai mode marker prenotice_file prenotice_at marker_at last_at now idle_limit idle_seconds
    ai="$1"
    mode="$(mode_of "$ai")"

    if [ "$mode" = "always" ]; then
        log "[${ai}] gate OK: モード always（ゲートなし）"
        return 0
    fi

    if [ "$mode" = "handoff" ]; then
        prenotice_file="$(prenotice_path "$ai")"
        marker="$(marker_path "$ai")"

        prenotice_at="$(sanitize_epoch "$(cat "$prenotice_file" 2>/dev/null || echo 0)")"
        if [ "$prenotice_at" -eq 0 ]; then
            log "[${ai}] gate NG: 予告の記録が無い（prenotice が走っていない）"
            return 1
        fi

        # ゲート A: 引き継ぎマーカーが予告より新しいか
        marker_at="$(mtime_of "$marker")"
        if [ "$marker_at" -eq 0 ]; then
            log "[${ai}] gate NG: 引き継ぎマーカーが無い（AI が引き継ぎを完了していない）"
            return 1
        fi
        if [ "$marker_at" -le "$prenotice_at" ]; then
            log "[${ai}] gate NG: マーカーが予告より古い（前夜の残り物）"
            return 1
        fi
    fi

    # ゲート B: アイドルか（深夜に作業していたら巻き込まない。handoff / idle 共通）
    now="$(date +%s)"
    idle_limit=$(( NIGHTLY_IDLE_MINUTES * 60 ))
    last_at="$(last_active_of "$ai")"

    if [ "$last_at" -eq 0 ]; then
        # 記録が無い＝直近の稼働が確認できない。他のゲート判定と同じ fail-safe に揃え、
        # 「わからない時は再起動しない」側に倒す（フックの不備等で誤って
        # 深夜作業中に再起動してしまう事故を避けるため。agy レビュー 2026-09-05 指摘）
        log "[${ai}] gate NG: 直近利用の記録が無い（判定不能のため安全側でスキップ）"
        return 1
    else
        idle_seconds=$(( now - last_at ))
        if [ "$idle_seconds" -lt "$idle_limit" ]; then
            log "[${ai}] gate NG: 直近 ${idle_seconds}s 前に利用あり（閾値 ${idle_limit}s）"
            return 1
        fi
    fi

    log "[${ai}] gate OK: モード ${mode} の条件を満たした"
    return 0
}

# ---- execute（4:00）---------------------------------------------------
# Claude 常駐を再起動する実コマンドを 1 か所で決める（実行と dry-run 表示で共用）。
# 優先順: conf の NIGHTLY_CLAUDE_RESTART_CMD ＞ OS ごとの標準経路
claude_restart_cmd() {
    if [ -n "$NIGHTLY_CLAUDE_RESTART_CMD" ]; then
        echo "$NIGHTLY_CLAUDE_RESTART_CMD"
    elif [ "$OS_KIND" = "Darwin" ]; then
        echo "launchctl kickstart -k gui/$(id -u)/$RESIDENT_LABEL"
    else
        echo "systemctl --user restart $RESIDENT_UNIT_LINUX"
    fi
}

restart_ai() {
    # $1: AI 名  $2: notify に添える追加コンテキスト（省略可。manual-restart の引き継ぎ状況等）
    local ai session cmd suffix
    ai="$1"
    suffix="${2:-}"
    [ -n "$suffix" ] && suffix=" ${suffix}"

    # 戻り値は「起動完了まで確認できたか」を呼び出し元（discord_bridge.sh の !restart 等）
    # へ正しく伝えるために明示する（execute_one 側は従来どおり戻り値を見ないので影響なし）
    if [ "$ai" = "claude" ]; then
        cmd="$(claude_restart_cmd)"
        if sh -c "$cmd" >> "$LOG_FILE" 2>&1; then
            log "[${ai}] execute: 再起動した（${cmd}）"
            notify_add "${ai}: 再起動した${suffix}"
            return 0
        else
            log "[${ai}] execute: 再起動に失敗した（非ゼロ終了: ${cmd}）"
            notify_add "${ai}: ⚠️ 再起動に失敗（非ゼロ終了）${suffix}"
            return 1
        fi
    fi

    session="$(session_of "$ai")"
    if "$AI_SESSION_SCRIPT" "$ai" restart >> "$LOG_FILE" 2>&1; then
        log "[${ai}] execute: 再起動した（ai_session.sh ${ai} restart / session=${session}）"
        notify_add "${ai}: 再起動した（session=${session}）${suffix}"
        return 0
    else
        log "[${ai}] execute: 再起動に失敗した（ai_session.sh が非ゼロ終了）"
        notify_add "${ai}: ⚠️ 再起動に失敗（ai_session.sh が非ゼロ終了）${suffix}"
        return 1
    fi
}

# ---- manual-restart（ユーザーが「今すぐ再起動したい」と言った時用）-----------
# nightly の execute と違いゲート判定（アイドルか）はしない＝本人が意図して選んだ操作
# なので、作業中でも遠慮しない。ただし handoff モードの AI には可能な限り猶予を与える：
#   1. 予告を送る（prenotice_one と同じ経路）
#   2. 引き継ぎマーカーが（予告より新しく）付くのを一定時間だけ待つ
#   3. 待ち切れなくても最終的には再起動する（「不調だから直したい」目的を優先。
#      マーカーが間に合ったかどうかは notify に残すので後から分かる）
# idle / always モードの AI は元々マーカーを持たないので素通しで即再起動でよい
MANUAL_WAIT_SECONDS="${NIGHTLY_MANUAL_WAIT_SECONDS:-180}"
MANUAL_POLL_INTERVAL=5

manual_restart_one() {
    local ai mode marker prenotice_file waited marker_at prenotice_at handoff_note

    ai="$1"
    mode="$(mode_of "$ai")"
    handoff_note=""

    if [ "$mode" = "handoff" ]; then
        prenotice_file="$(prenotice_path "$ai")"
        marker="$(marker_path "$ai")"
        rm -f "$marker"
        date +%s > "$prenotice_file"
        prenotice_at="$(cat "$prenotice_file")"

        if [ "$DRY_RUN" = "yes" ]; then
            log "[${ai}] manual-restart[dry-run]: 予告を投入するはず"
        else
            prenotice_one "$ai"
        fi

        waited=0
        handoff_note="（⚠️ ${MANUAL_WAIT_SECONDS}秒待っても引き継ぎ確認できず・未確認のまま続行）"
        while [ "$waited" -lt "$MANUAL_WAIT_SECONDS" ]; do
            marker_at="$(mtime_of "$marker")"
            if [ "$marker_at" -gt "$prenotice_at" ]; then
                handoff_note="（引き継ぎ確認OK・${waited}秒で完了）"
                break
            fi
            [ "$DRY_RUN" = "yes" ] && break   # dry-run は待たない
            sleep "$MANUAL_POLL_INTERVAL"
            waited=$((waited + MANUAL_POLL_INTERVAL))
        done
        rm -f "$marker"
    fi

    log "[${ai}] manual-restart: 引き継ぎ状況＝${handoff_note:-対象外（${mode}モード）}"

    if [ "$DRY_RUN" = "yes" ]; then
        log "[${ai}] manual-restart[dry-run]: ここで再起動する"
        notify_add "${ai}: dry-run ${handoff_note}"
        return 0
    fi

    restart_ai "$ai" "$handoff_note"
    return $?
}

do_manual_restart() {
    local ai rc
    ai="$MANUAL_AI"

    if [ -z "$ai" ]; then
        echo "Usage: $0 manual-restart <ai名> [--dry-run]"
        echo "  ai名の候補: ${NIGHTLY_AIS}"
        exit 1
    fi

    case " $NIGHTLY_AIS " in
        *" $ai "*) ;;
        *)
            echo "不明な AI 名: '${ai}'（NIGHTLY_AIS=${NIGHTLY_AIS} のどれかを指定）"
            exit 1
            ;;
    esac

    manual_restart_one "$ai"
    rc=$?

    if [ "$DRY_RUN" = "yes" ]; then
        notify_flush "manual-restart[dry-run]"
    else
        notify_flush "manual-restart"
    fi

    return "$rc"
}

execute_one() {
    local ai session marker
    ai="$1"
    session="$(session_of "$ai")"

    # セッションが既に落ちている場合の扱いは crash_recover_of（conf の
    # NIGHTLY_CRASH_RECOVER_<AI名>）で切り替える：
    #   on  ＝ 常駐前提。「落ちている」＝クラッシュとみなし、ゲート（引き継ぎ確認／
    #         アイドル確認）を待たずに即座に再起動する（systemd の Type=forking が
    #         PID 追跡に失敗すると Restart=on-failure が二度と効かなくなる／非常駐扱いだと
    #         last_active_of がセッション活動時刻頼みでセッションが無いと 0 になり
    #         gate_check が永久に NG になる、という詰みを避けるため）
    #   off（既定）＝ ai_session.sh restart は stop→start なので、停止中のセッションに
    #         対して呼ぶと「再起動」ではなく「新規起動」になる。ユーザーが意図的に止めた
    #         AI を夜中に立ち上げてしまわないよう、居ないものはスキップする
    if ! tmux has-session -t "$session" 2>/dev/null; then
        if [ "$(crash_recover_of "$ai")" = "on" ]; then
            log "[${ai}] execute: セッション '${session}' が既に落ちている（クラッシュ）ためゲートを無視して再起動する"
        else
            log "[${ai}] execute: セッション '${session}' が停止中なのでスキップ（restart は新規起動になるため）"
            notify_add "${ai}: スキップ（セッション ${session} が停止中）"
            return 0
        fi
    elif is_unused_since_start "$ai"; then
        # 起動してから誰も使っていない＝引き継ぐ会話が無い。再起動しない（通知で「ゲート不通過」と区別する）
        log "[${ai}] execute: スキップ（起動後に利用なし・${UNUSED_DETAIL}）"
        notify_add "${ai}: スキップ（前回の再起動以降に利用なし）"
        return 0
    elif ! gate_check "$ai"; then
        log "[${ai}] execute: スキップ（翌晩に再挑戦）"
        notify_add "${ai}: スキップ（ゲート不通過・翌晩に再挑戦）"
        return 0
    fi

    if [ "$DRY_RUN" = "yes" ]; then
        if [ "$ai" = "claude" ]; then
            log "[${ai}] execute[dry-run]: ここで $(claude_restart_cmd) を実行する"
        else
            log "[${ai}] execute[dry-run]: ここで ai_session.sh ${ai} restart を実行する（session=${session}）"
        fi
        notify_add "${ai}: dry-run（ゲート通過・実際の再起動はしない）"
        return 0
    fi

    # 使い終わったマーカーは消す（次の夜に持ち越さない）
    marker="$(marker_path "$ai")"
    rm -f "$marker"

    restart_ai "$ai"
}

# ---- Google Drive の再起動／2 重起動ウォッチ（相乗り）------------------
# 専用の定期ジョブを新設せず、毎晩必ず動くこのジョブに相乗りさせている。
# 成立する理由＝痕跡（孤児 crashpad_handler）が数日残るので 1 日 1 回で取りこぼさない。
# 逆に頻繁に見ても同じ孤児を数え直すだけで無駄（2026-09-25 の実測で確認）。
# タイミングも噛み合っている＝Drive の自己再起動は HH:01 に集中し、このジョブは 04:00。
# 検知専用で kill はしない（実働側は正常なので誤射のリスクだけが残る）。
gdrive_watch() {
    local script out
    # macOS 専用（ps の lstart 形式と date -j に依存）。Linux 側では黙って飛ばす
    [ "$OS_KIND" = "Darwin" ] || return 0

    script="$(dirname "$0")/gdrive_restart_watch.sh"
    [ -x "$script" ] || return 0

    # --notable は「前回から変化があった夜」だけ 1 行返す（毎晩同じ数を通知しても意味がない）。
    # ログ追記は毎回されるので、通知が無い夜の記録も残る
    out="$("$script" --notable 2>/dev/null || true)"
    if [ -n "$out" ]; then
        log "gdrive: ${out}"
        notify_add "$out"
    fi
}

do_execute() {
    local ai
    # NIGHTLY_ENABLED=off のときは通知もしない（本人が止めている状態で毎晩通知が来るのは
    # ノイズ。状態は !nightly status で見られる）
    global_enabled || return 0

    for ai in $NIGHTLY_AIS; do
        ai_enabled "$ai" || continue
        execute_one "$ai"
    done

    gdrive_watch

    if [ "$DRY_RUN" = "yes" ]; then
        notify_flush "execute[dry-run]"
    else
        notify_flush "execute"
    fi
}

# ---- status（人が見る用）----------------------------------------------
# ---- enable / disable（Discord の !nightly on|off の実体）-------------
# conf の NIGHTLY_ENABLED 行だけを書き換える。conf を「唯一の正本」のままにしたいので、
# 別の状態ファイルで上書きする方式は採らない（conf を見ても本当の状態が分からなくなる）
set_enabled() {
    local value tmp current
    value="$1"

    mkdir -p "$CLAUDE_DIR"
    if [ ! -f "$CONF" ]; then
        printf '# nightly_restart.conf（%s に自動生成）\nNIGHTLY_ENABLED="%s"\n' \
            "$(date '+%Y-%m-%d %H:%M')" "$value" > "$CONF"
        log "conf を新規作成し NIGHTLY_ENABLED=${value} を書いた（${CONF}）"
    else
        cp "$CONF" "$CONF.bak"   # 上書き前に 1 世代退避
        if grep -q '^NIGHTLY_ENABLED=' "$CONF"; then
            tmp="$(mktemp)"
            sed "s/^NIGHTLY_ENABLED=.*/NIGHTLY_ENABLED=\"${value}\"/" "$CONF" > "$tmp" && mv "$tmp" "$CONF"
        else
            printf 'NIGHTLY_ENABLED="%s"\n' "$value" >> "$CONF"
        fi
        log "NIGHTLY_ENABLED=${value} に変更（${CONF}・退避 ${CONF}.bak）"
    fi

    # 書けたことを読み戻して確かめる（「成功」を戻り値でなく実データで裏取りする）
    current="$(grep -m1 '^NIGHTLY_ENABLED=' "$CONF" | cut -d= -f2- | tr -d '"')"
    if [ "$current" = "$value" ]; then
        echo "夜間リスタート: ${value}（conf 反映を確認）"
        return 0
    fi
    echo "⚠️ 書き換えたつもりが conf は ${current} のまま（${CONF} を手で確認してください）"
    return 1
}

status_one() {
    local ai mode session switch marker marker_at prenotice_file prenotice_at last_at now
    ai="$1"
    now="$2"

    switch="$(switch_of "$ai")"
    mode="$(mode_of "$ai")"
    session="$(session_of "$ai")"

    echo "  [${ai}] スイッチ=${switch} / モード=${mode} / セッション=${session}"

    if tmux has-session -t "$session" 2>/dev/null; then
        echo "      tmux              : 稼働中"
    else
        echo "      tmux              : 停止中"
    fi

    if [ "$mode" = "handoff" ]; then
        prenotice_file="$(prenotice_path "$ai")"
        marker="$(marker_path "$ai")"

        prenotice_at="$(sanitize_epoch "$(cat "$prenotice_file" 2>/dev/null || echo 0)")"
        if [ "$prenotice_at" -eq 0 ]; then
            echo "      直近の予告        : なし"
        else
            echo "      直近の予告        : $(fmt_epoch "$prenotice_at")"
        fi

        marker_at="$(mtime_of "$marker")"
        if [ "$marker_at" -eq 0 ]; then
            echo "      引き継ぎマーカー  : なし"
        else
            echo "      引き継ぎマーカー  : $(fmt_epoch "$marker_at")"
            if [ "$marker_at" -gt "$prenotice_at" ]; then
                echo "                          → 予告より新しい（ゲート A 通過）"
            else
                echo "                          → 予告より古い（ゲート A 不通過）"
            fi
        fi
    fi

    if [ "$mode" = "always" ]; then
        echo "      アイドル判定      : 不要（無条件で再起動）"
    else
        last_at="$(last_active_of "$ai")"
        if [ "$last_at" -eq 0 ]; then
            echo "      直近の利用        : 記録なし"
        else
            echo "      直近の利用        : $(fmt_epoch "$last_at")（$(( (now - last_at) / 60 )) 分前）"
        fi
    fi

    # 起動後の利用（NIGHTLY_SKIP_IF_UNUSED）。スイッチが off でも判定の中身を見せる＝
    # 有効にする前に、起動直後の自動処理で最終活動がどれだけ動くかを実測できるようにするため
    if tmux has-session -t "$session" 2>/dev/null; then
        if is_unused_since_start "$ai" force; then
            echo "      起動後の利用      : なし（未使用と判定）"
        else
            echo "      起動後の利用      : あり、または判定不能"
        fi
        echo "                          ${UNUSED_DETAIL}"
        echo "      未使用スキップ    : $(skip_if_unused_of "$ai")（NIGHTLY_SKIP_IF_UNUSED_$(ai_upper "$ai")・余裕 ${NIGHTLY_UNUSED_MARGIN_SECONDS} 秒）"
        # スイッチを on にする前に「ブリッジの記録が出来ているか」をここで確かめる
        if [ "$ai" != "claude" ]; then
            if [ -f "$(bridge_last_input_path "$ai")" ]; then
                echo "      ブリッジの記録    : あり（$(bridge_last_input_path "$ai")）"
            else
                echo "      ブリッジの記録    : なし（$(bridge_last_input_path "$ai")）＝on にしても従来どおり動く"
            fi
        fi
    fi
}

do_status() {
    local ai now

    echo "設定:"
    echo "  conf                  : $CONF $([ -f "$CONF" ] && echo '(あり)' || echo '(無し＝既定値)')"
    echo "  NIGHTLY_ENABLED       : $NIGHTLY_ENABLED"
    echo "  NIGHTLY_AIS           : $NIGHTLY_AIS"
    echo "  NIGHTLY_IDLE_MINUTES  : $NIGHTLY_IDLE_MINUTES"
    echo ""
    echo "AI ごとの状態:"

    now="$(date +%s)"
    for ai in $NIGHTLY_AIS; do
        status_one "$ai" "$now"
    done

    echo ""
    echo "Google Drive ウォッチ:"
    if [ "$OS_KIND" = "Darwin" ] && [ -x "$(dirname "$0")/gdrive_restart_watch.sh" ]; then
        "$(dirname "$0")/gdrive_restart_watch.sh" | sed 's/^/  /'
    else
        echo "  （macOS 以外、または gdrive_restart_watch.sh が無いため未実施）"
    fi

    echo ""
    echo "ログ: $LOG_FILE"
}

case "$ACTION" in
    prenotice)      do_prenotice ;;
    execute)        do_execute ;;
    status)         do_status ;;
    enable)         set_enabled "on" ;;
    disable)        set_enabled "off" ;;
    manual-restart) do_manual_restart ;;
    *)              usage ;;
esac
