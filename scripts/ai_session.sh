#!/bin/bash
# ai_session.sh <AI名> <start|restart|stop|status>
# CLI AI の常駐 tmux セッション（AI 本体＋capture ウィンドウ）を 1 か所で管理する。
# 呼び出し元は 2 つ：
#   1. ~/.zshrc のエイリアス（手元のターミナルから。例: alias ag='.../ai_session.sh agy start; tmux attach -t agy'）
#   2. discord_bridge.sh の !restart（Discord から遠隔で。未起動時の起動も兼ねる）
#
# AI 名はそのまま tmux セッション名・起動コマンドになる（例: agy → 「agy」コマンドを起動）。
# コマンド名が AI 名と違う場合は conf に BRIDGE_CMD_<AI名>="実コマンド" を書いて上書きする。
set -u
umask 077

# launchd 経由で呼ばれる場合は PATH が最小なので homebrew を明示（Apple Silicon / Intel 両対応）
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac

# このスクリプト自身のディレクトリ（兄弟スクリプトは絶対パスでなくここから辿る）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CAPTURE_SCRIPT="$SCRIPT_DIR/reply_capture.sh"

# conf があれば読む（BRIDGE_CMD_<AI名> の上書き定義のため。無くても動く）。
# ⚠️ source で入る変数は export されない＝tmux セッション（AI 本体）や子プロセスの
#    環境には BRIDGE_BOT_TOKEN 等が渡らない（秘密を持ち込まない設計）
SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
if [ -f "$CONF" ]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi

# launchd / systemd 下では $SHELL が無いことがあるため既定値を用意する。
# macOS 標準は zsh だが、Linux（Raspberry Pi 等）には zsh が無いことが多いので
# 実在確認してから bash へ倒す（存在しないシェルを指定すると tmux 起動が即失敗する）
if [ -n "${SHELL:-}" ]; then
    USER_SHELL="$SHELL"
elif [ -x /bin/zsh ]; then
    USER_SHELL="/bin/zsh"
else
    USER_SHELL="/bin/bash"
fi

AI_NAME="${1:-}"
ACTION="${2:-}"

usage() {
    echo "Usage: $0 <AI名> <start|restart|stop|status>"
    echo "（AI 名は英数字と _ のみ。例: agy / codex / claude）"
    exit 1
}

# AI 名の検証（tmux セッション名・状態ファイル名・起動コマンドに使うため英数字と _ に限定）
case "$AI_NAME" in
    *[!A-Za-z0-9_]*|"") usage ;;
esac
case "$ACTION" in
    start|restart|stop|status) ;;
    *) usage ;;
esac

# セッション名 = AI 名（discord_bridge.sh の「部屋 → セッション」ルーティングと同じ規約）
SESSION="$AI_NAME"

# 起動コマンドの決定。conf に BRIDGE_CMD_<AI名> があればそれを、無ければ AI 名をそのまま使う。
# ${!変数名} は「間接展開（indirect expansion）」＝変数の中身の文字列を変数名として、
# さらにその中身を取り出す bash の書き方（bash 3.2 でも使える）
CMD_VAR="BRIDGE_CMD_${AI_NAME}"
AI_CMD="${!CMD_VAR:-$AI_NAME}"

# 起動 cwd（作業ディレクトリ）の決定。conf に BRIDGE_CWD_<AI名> があればそこで tmux
# セッションを起動する（省略時は呼び出し元プロセスの cwd をそのまま継承＝従来どおり）。
# 主な用途＝ノート保管庫 を主戦場にする AI（例: agy）を ノート保管庫 ルートで起動し、Claude の
# nested CLAUDE.md 同様に GEMINI.md/AGENTS.md がそのディレクトリ配下のファイルを
# 扱うときだけ自動で効くようにする（base-slimming-plan.md Phase 2 §3 手順 6a）。
CWD_VAR="BRIDGE_CWD_${AI_NAME}"
AI_CWD="${!CWD_VAR:-}"

session_exists() {
    tmux has-session -t "$SESSION" 2>/dev/null
}

start_session() {
    if session_exists; then
        echo "session '$SESSION': already running"
    else
        # AI_CWD が指定されていて実在するディレクトリならそこで起動、それ以外は
        # 従来どおり cwd 指定なし（fail-safe＝指定ミスで起動失敗にはしない）。
        # ⚠️ 空配列 "${arr[@]}" を `set -u` 下で展開すると bash 3.2（macOS 既定）では
        # "unbound variable" で落ちる（4.4 以降で修正済みの既知の互換性の穴）。
        # このスクリプトは bash 3.2 対応を明言しているため、配列でなく分岐で組み立てる。
        # -l = ログインシェル（PATH や環境変数を通常のターミナルと揃えるため）。
        # AI_CMD はスペースを含み得るのでシングルクォートで包む（' を含むコマンドは非対応）
        if [ -n "$AI_CWD" ] && [ -d "$AI_CWD" ]; then
            tmux new-session -d -s "$SESSION" -c "$AI_CWD" "$USER_SHELL -lc '$AI_CMD'"
            echo "session '$SESSION': started ($AI_CMD, cwd=$AI_CWD)"
        else
            if [ -n "$AI_CWD" ]; then
                echo "warning: BRIDGE_CWD_${AI_NAME}='$AI_CWD' はディレクトリではありません。無視して既定の cwd で起動します"
            fi
            tmux new-session -d -s "$SESSION" "$USER_SHELL -lc '$AI_CMD'"
            echo "session '$SESSION': started ($AI_CMD)"
        fi
    fi
    # capture ウィンドウ（返信の物理キャプチャ）。既にあれば作らない＝重複防止。
    # ネイティブ notify フックで返信を送る AI（例: codex → notify_hook.sh）は、conf に
    # BRIDGE_CAPTURE_<AI名>="off" を書くと capture を作らない（notify 経路との二重投稿防止）
    CAP_VAR="BRIDGE_CAPTURE_${AI_NAME}"
    if [ "${!CAP_VAR:-on}" = "off" ]; then
        echo "capture window: skipped (BRIDGE_CAPTURE_${AI_NAME}=off)"
    elif ! tmux list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null | grep -q '^capture$'; then
        tmux new-window -d -t "${SESSION}:" -n capture "$CAPTURE_SCRIPT $AI_NAME"
        echo "capture window: started"
    fi
}

stop_session() {
    if session_exists; then
        tmux kill-session -t "$SESSION"
        echo "session '$SESSION': stopped"
    else
        echo "session '$SESSION': not running"
    fi
}

# ---- 起動後ヘルスチェック（2026-09-29 追加）----------------------------
# 「tmux new-session が成功した」と「中の AI が実際に使える状態になった」は別物。
# agy（Antigravity CLI）は起動直後に許可ダイアログ（「commands that start with 'agy' を
# 常に許可しますか？」）で止まることがあり、これに答える人間がいない夜間自動再起動では
# 永遠に固まったまま「再起動成功」の扱いになっていた（見た目は動いてるのに使えない）。
#
# 方針：
#   1. 既知の許可ダイアログ（"Persist to settings.json" を含む選択肢）を検出したら、
#      自動で「3」（常に許可・settings.json へ保存）を選ぶ。一度答えれば以後その
#      コマンド接頭辞については二度と聞かれなくなるはずなので、実質的な恒久対策になる
#   2. それ以外は「画面が一定時間変化しなくなったら起動完了とみなす」フォールバックで
#      判定する（agy/Gemini CLI 系の `for shortcuts` フッターが見えればより早く確定できる）
#   3. タイムアウトしても「起動完了とは確認できなかった」を非ゼロ終了で返す（fail-safe＝
#      分からない時は成功と言わない。CLAUDE.md の「結果として在るべきものが在るか」方針）
AI_STARTUP_TIMEOUT_VAR="AI_STARTUP_TIMEOUT_${AI_NAME}"
AI_STARTUP_TIMEOUT="${!AI_STARTUP_TIMEOUT_VAR:-${AI_STARTUP_TIMEOUT:-90}}"

wait_for_startup() {
    local target interval elapsed pane last_pane stable_count
    target="${SESSION}:0"
    interval=3
    elapsed=0
    last_pane=""
    stable_count=0

    while [ "$elapsed" -lt "$AI_STARTUP_TIMEOUT" ]; do
        if ! tmux has-session -t "$SESSION" 2>/dev/null; then
            echo "startup: セッションが消えている（起動直後にクラッシュした可能性）" >&2
            return 1
        fi

        pane="$(tmux capture-pane -p -t "$target" 2>/dev/null || echo "")"

        # 既知の許可ダイアログを検出 → 自動応答（3 = 常に許可・settings.json へ保存）
        if echo "$pane" | grep -q "Persist to settings.json"; then
            echo "startup: 許可ダイアログを検出、自動応答（3 = persist）" >&2
            tmux send-keys -t "$target" "3"
            sleep 0.2
            tmux send-keys -t "$target" Enter
            sleep 2
            elapsed=$((elapsed + 2))
            last_pane=""
            stable_count=0
            continue
        fi

        # agy/Gemini CLI 系の入力プロンプトのフッターが見えたら早期確定
        if echo "$pane" | grep -q "for shortcuts"; then
            echo "startup: 入力プロンプトを検出、起動完了" >&2
            return 0
        fi

        # フォールバック：画面が 3 回連続（約 interval*3 秒）変化しなければ起動完了とみなす
        if [ -n "$pane" ] && [ "$pane" = "$last_pane" ]; then
            stable_count=$((stable_count + 1))
            if [ "$stable_count" -ge 3 ]; then
                echo "startup: 画面が安定、起動完了とみなす" >&2
                return 0
            fi
        else
            stable_count=0
        fi
        last_pane="$pane"

        sleep "$interval"
        elapsed=$((elapsed + interval))
    done

    echo "startup: ${AI_STARTUP_TIMEOUT}s 待っても起動完了を確認できなかった" >&2
    return 1
}

# ---- auto モードの自動復帰（別ユーザー用の環境の agy 向け）----------
# 背景：agy は `--mode auto` を付けて起動しても、起動直後は「auto mode is unavailable,
# falling back to default」で default のまま始まる（ログイン情報の読み込み前に判定されるため。
# 2026-11-08 に使い捨てセッションで実測：起動 20 秒後のフッターに auto が出ない）。
# default のままだと、AI がファイルを書く・コマンドを実行するたびに許可待ちで止まる。
# 人間が居ない（Discord から許可を出せない）夜間の自動再起動では、そこで詰む。
# 手で Shift+Tab を 2 回押すと auto になる（フッターに「auto · <モデル名>」が出る）ので、
# それを起動確認のあとに自動でやる。
#
# 有効化：AI 名ごとに AI_AUTO_MODE_<AI名>="on"（例: AI_AUTO_MODE_talking="on"）。
#   既定は off＝何もしない（従来どおり。Claude／codex など他の AI には影響しない）。
#   設定は秘密を含まない別ファイルに書く（既定: ~/.config/discord-tmux-bridge/ai_session.conf。
#   環境変数 AI_SESSION_CONF で場所を変えられる）。discord_bridge.conf は秘密入りなので触らない。
# 方針：Shift+Tab（tmux のキー名は BTab）を 1 回送るごとに、フッター（"for shortcuts" の行）に
#   " auto " が出たかを見る。出たら成功。最大 AI_AUTO_MAX_PRESSES 回（既定 6）まで。
#   確認できなければ非ゼロで終わる（fail-safe＝「auto になった」と言えない時は成功と言わない。
#   夜間の再起動ではログと通知に「失敗」として出る）。
AI_SESSION_CONF="${AI_SESSION_CONF:-$HOME/.config/discord-tmux-bridge/ai_session.conf}"
if [ -f "$AI_SESSION_CONF" ]; then
    # shellcheck source=/dev/null
    . "$AI_SESSION_CONF"
fi
AI_AUTO_MODE_VAR="AI_AUTO_MODE_${AI_NAME}"
AI_AUTO_MODE="${!AI_AUTO_MODE_VAR:-off}"
AI_AUTO_MAX_PRESSES="${AI_AUTO_MAX_PRESSES:-6}"

ensure_auto_mode() {
    local target pressed footer
    [ "$AI_AUTO_MODE" = "on" ] || return 0
    target="${SESSION}:0"
    pressed=0
    while true; do
        # 入力欄の下のフッター行（"? for shortcuts" を含む行）だけを見る。会話本文は見ない
        footer="$(tmux capture-pane -p -t "$target" 2>/dev/null | grep 'for shortcuts' | tail -1)"
        case "$footer" in
            *" auto "*)
                echo "auto-mode: auto を確認（Shift+Tab ${pressed} 回）" >&2
                return 0
                ;;
        esac
        if [ "$pressed" -ge "$AI_AUTO_MAX_PRESSES" ]; then
            break
        fi
        tmux send-keys -t "$target" BTab
        pressed=$((pressed + 1))
        sleep 2   # 画面（フッター）が切り替わる猶予
    done
    echo "auto-mode: auto を確認できなかった（Shift+Tab を ${AI_AUTO_MAX_PRESSES} 回まで試した）" >&2
    return 1
}

case "$ACTION" in
    start)
        if session_exists; then
            pre_existing="yes"
        else
            pre_existing="no"
        fi
        start_session
        # 新しく起動したときだけ、auto モードの確認まで行う（既に動いている会話には触らない）
        if [ "$AI_AUTO_MODE" = "on" ] && [ "$pre_existing" = "no" ]; then
            if wait_for_startup && ensure_auto_mode; then
                echo "session '$SESSION': startup + auto mode confirmed"
            else
                echo "session '$SESSION': startup/auto mode NOT confirmed"
                exit 1
            fi
        fi
        ;;
    restart)
        # 「新しい会話で再開」＝セッション再作成（圧縮コマンドを持たない CLI AI の遠隔クリア手段）
        stop_session
        start_session
        if wait_for_startup; then
            echo "session '$SESSION': startup confirmed"
        else
            echo "session '$SESSION': startup NOT confirmed within ${AI_STARTUP_TIMEOUT}s"
            exit 1
        fi
        # auto モードの自動復帰（AI_AUTO_MODE_<AI名>=on の AI だけ。off なら即 return 0）
        if ensure_auto_mode; then
            if [ "$AI_AUTO_MODE" = "on" ]; then
                echo "session '$SESSION': auto mode confirmed"
            fi
        else
            echo "session '$SESSION': auto mode NOT confirmed（セッションは起動済み・許可待ちで止まる可能性）"
            exit 1
        fi
        ;;
    stop)
        stop_session
        ;;
    status)
        if session_exists; then
            echo "session '$SESSION': running"
            tmux list-windows -t "$SESSION" -F '  window #{window_index}: #{window_name}'
        else
            echo "session '$SESSION': not running"
        fi
        ;;
esac
