#!/bin/bash
# discord_bridge.sh
# Discord の「AI 専用部屋」をポーリングし、許可ユーザーのメッセージを
# その部屋に対応する常駐 tmux セッション（agy / codex など）へ入力として流し込む。
# 出力側（reply_capture.sh → discord_ai_reply_notifier.sh）と対になる「入力側ブリッジ」。
#
#   Discord AI部屋 A --(5 秒ポーリング)--> このスクリプト --(tmux paste)--> AI 「A」の TUI
#   Discord AI部屋 B --(5 秒ポーリング)-->      〃        --(tmux paste)--> AI 「B」の TUI
#     ↑                                                                        |
#     └-------- 物理キャプチャ（reply_capture.sh → webhook）-------------------┘
#
# ルーティング＝部屋そのものが宛名（prefix 不要）。部屋と AI の対応は BRIDGE_ROOMS で定義。
#
# 設定ファイル: $BRIDGE_SECRETS_DIR/discord_bridge.conf（シェル形式・chmod 600）
#   BRIDGE_BOT_TOKEN="bot のトークン"
#   BRIDGE_ALLOWED_USER_ID="自分の Discord ユーザー ID"
#   BRIDGE_ROOMS="agy=<チャンネルID> codex=<チャンネルID>"  ← スペース区切りで何部屋でも
#   （旧形式 BRIDGE_CHANNEL_AGY / BRIDGE_CHANNEL_CODEX / BRIDGE_CHANNEL_ID も読める＝後方互換）
# 状態ファイル: $BRIDGE_SECRETS_DIR/discord_bridge_last_id_<AI名>（部屋ごとの処理済みメッセージ ID）
#
# 安全設計:
#   - 許可リスト = BRIDGE_ALLOWED_USER_ID のメッセージだけ処理（bot / webhook 投稿は常に無視
#     ＝キャプチャ返事の再取り込みによる AI 同士の無限ループを構造的に防ぐ）
#   - メッセージ本文は一切シェル解釈しない（eval なし・stdin → tmux load-buffer 経由）
#   - C0 制御文字を除去してから TUI へ渡す（制御シーケンス混入防止）
#   - トークンをログ・エラー出力に出さない
#   - umask 077 ＝このスクリプトが作るファイルは常に所有者専用
#   - 起動時に conf の権限を 600 に矯正（他ユーザーからトークンを読めなくする）
set -u
umask 077

# launchd 下では PATH が最小なので homebrew を明示（Apple Silicon と Intel の両方のパス）
case "$(uname -s)" in
  Darwin) export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ;;
  *) export PATH="$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" ;;
esac
# launchd 下は locale 未設定（C ロケール）になり日本語の文字数計算やパターン照合が
# バイト単位になってしまうため、UTF-8 を明示する
export LANG="${LANG:-en_US.UTF-8}"

# このスクリプト自身のディレクトリ。兄弟スクリプト（nightly_restart.sh 等）は絶対パスを
# 書き込まず、ここから辿る＝リポジトリをどこに clone しても動く
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# OS 判定（mtime 取得は macOS(BSD stat)/Linux(GNU stat) で引数が違う。nightly_restart.sh と同じ流儀）
OS_KIND="$(uname -s)"

# ファイルの mtime を epoch 秒で返す（無ければ 0）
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
# N3（2026-09-25）: !nightly コマンドの実体。夜間リスタートの状態表示と on/off を
# Discord から叩けるようにする。**この操作はマシン全体に効く**（部屋＝AI 単位ではない）
NIGHTLY_SCRIPT="$SCRIPT_DIR/nightly_restart.sh"

# 秘密ファイルの置き場所（環境変数 BRIDGE_SECRETS_DIR で変更可能。既定 ~/.llm-secrets）
SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"

# 「人間のメッセージを最後に送った時刻」の記録先（2026-11-10 追加）。
# nightly_restart.sh の NIGHTLY_SKIP_IF_UNUSED が「起動してから使われたか」をこれで判定する。
# tmux の #{session_activity} は、誰も attach していないセッションへの send-keys / paste-buffer
# では動かない（2026-11-10 に実測）ので、送った本人＝このブリッジが記録するしかない。
# 秘密ではないので SECRETS_DIR でなく ~/.claude に置く（nightly と同じユーザー・同じ場所）
ACTIVITY_DIR="${BRIDGE_ACTIVITY_DIR:-$HOME/.claude}"
API="https://discord.com/api/v10"
POLL=5          # ポーリング間隔（秒）
MAX_CHARS=4000  # 1 メッセージの文字数上限（暴走ガード。Discord 自体の上限は 2000〜4000）

# リアクション絵文字（URL エンコード済み。色でなく形で区別できるものを使う）
EMOJI_OK="%E2%9C%85"        # ✅ 処理した
EMOJI_ERR="%E2%9D%8C"       # ❌ エラー（セッション停止中など）
EMOJI_QUESTION="%E2%9D%93"  # ❓ 不明コマンド
EMOJI_INBOX="%F0%9F%93%A5"  # 📥 受信・処理中（処理完了後に ✅/❌ へ上書きされる）

log() {
    # ログ 1 行（時刻付き）。⚠️ トークン等の秘密は絶対に渡さないこと
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# ---- 設定読み込み ----
if [ ! -f "$CONF" ]; then
    log "設定ファイルがありません: ${CONF}（install.sh を実行してください）"
    exit 1
fi
# 権限矯正: トークン入りの conf が他ユーザーから読める状態を起動のたびに直す
chmod 600 "$CONF" 2>/dev/null
# shellcheck source=/dev/null
. "$CONF"
: "${BRIDGE_BOT_TOKEN:?BRIDGE_BOT_TOKEN が未設定}"
: "${BRIDGE_ALLOWED_USER_ID:?BRIDGE_ALLOWED_USER_ID が未設定}"

# ---- 部屋一覧の組み立て ----
# 新形式: BRIDGE_ROOMS="agy=123 codex=456"（スペース区切りで <AI名>=<チャンネルID>）
ROOMS="${BRIDGE_ROOMS:-}"
if [ -z "$ROOMS" ]; then
    # 旧形式（後方互換）: 固定 2 枠時代の変数から自動合成する
    legacy_agy="${BRIDGE_CHANNEL_AGY:-${BRIDGE_CHANNEL_ID:-}}"
    legacy_codex="${BRIDGE_CHANNEL_CODEX:-}"
    if [ -n "$legacy_agy" ]; then
        ROOMS="agy=$legacy_agy"
    fi
    if [ -n "$legacy_codex" ]; then
        ROOMS="$ROOMS codex=$legacy_codex"
    fi
    if [ -n "$ROOMS" ]; then
        log "旧形式（BRIDGE_CHANNEL_*）から部屋を組み立てました。conf への移行を推奨: BRIDGE_ROOMS=\"$ROOMS\""
    fi
fi
if [ -z "$ROOMS" ]; then
    log "部屋が 1 つも設定されていません（conf に BRIDGE_ROOMS=\"<AI名>=<チャンネルID> ...\" を書いてください）"
    exit 1
fi

# ---- 部屋定義の検証 ----
# AI 名は tmux セッション名・状態ファイル名・起動コマンドに使うため英数字と _ に限定。
# チャンネル ID は数字のみ。名前・ID の重複も拒否する（状態ファイル衝突と二重配送の防止）
seen_names=" "
seen_ids=" "
for pair in $ROOMS; do
    name="${pair%%=*}"   # 「agy=123」の = より前（AI 名）
    id="${pair#*=}"      # 「agy=123」の = より後（チャンネル ID）
    case "$name" in
        *[!A-Za-z0-9_]*|"")
            log "不正な AI 名: '$name'（英数字と _ のみ。書式は <AI名>=<チャンネルID>）"; exit 1 ;;
    esac
    case "$id" in
        *[!0-9]*|"")
            log "不正なチャンネル ID: '$pair'（ID は数字のみ。書式は <AI名>=<チャンネルID>）"; exit 1 ;;
    esac
    case "$seen_names" in
        *" $name "*) log "AI 名が重複しています: '$name'"; exit 1 ;;
    esac
    case "$seen_ids" in
        *" $id "*) log "チャンネル ID が重複しています: '$id'"; exit 1 ;;
    esac
    seen_names="$seen_names$name "
    seen_ids="$seen_ids$id "
done

# API 応答の一時ファイル（終了時に削除）
RESP="$(mktemp)"
trap 'rm -f "$RESP"' EXIT

discord_api() {
    # Discord REST API を呼ぶ共通関数
    #   $1: HTTP メソッド（GET / POST / PUT）
    #   $2: パス（/channels/... 以降）
    #   $3: JSON ボディ（不要なら空文字）
    # 応答ボディを $RESP に書き、HTTP ステータスコードを標準出力へ返す
    if [ -n "${3:-}" ]; then
        curl -s -o "$RESP" -w '%{http_code}' -X "$1" \
            -H "Authorization: Bot $BRIDGE_BOT_TOKEN" \
            -H "Content-Type: application/json" \
            -d "$3" \
            "$API$2"
    else
        curl -s -o "$RESP" -w '%{http_code}' -X "$1" \
            -H "Authorization: Bot $BRIDGE_BOT_TOKEN" \
            "$API$2"
    fi
}

post_message() {
    # 部屋にブリッジからのお知らせを投稿する（$1: チャンネル ID、$2: 本文）
    local channel_id="$1" body code
    body="$(jq -n --arg content "**[bridge]** $2" '{content: $content}')"
    code="$(discord_api POST "/channels/$channel_id/messages" "$body")"
    if [ "$code" != "200" ]; then
        log "投稿失敗 HTTP $code (channel $channel_id)"
    fi
}

react() {
    # 処理結果をリアクションで返す（$1: チャンネル ID、$2: メッセージ ID、$3: URL エンコード済み絵文字）
    local channel_id="$1" msg_id="$2" emoji="$3" code
    code="$(discord_api PUT "/channels/$channel_id/messages/$msg_id/reactions/$emoji/@me" "")"
    if [ "$code" != "204" ]; then
        log "リアクション失敗 HTTP $code (msg $msg_id)"
    fi
}

sanitize() {
    # C0 制御文字（改行・タブ以外）と DEL を除去。TUI への制御シーケンス混入を防ぐ
    tr -d '\000-\010\013\014\016-\037\177'
}

normalize_command() {
    # メタコマンド判定用に本文を正規化する（判定にだけ使い、AI へ渡す本文は元のまま）
    #   - 全角スペース（U+3000）→ 半角スペース
    #   - タブ → 半角スペース、連続スペースを 1 個に、前後の空白を除去
    # ⚠️ 全角スペース対応は必須。日本語 IME で `!preamble on` と打つと単語間が全角になりやすく、
    #    完全一致だけだと「打ったのに無反応」になる（2026-09-18 に翻訳フォロワー側で実際に発生）
    #   - 全角エクスクラメーション（U+FF01 `！`）→ 半角 `!`
    #     ⚠️ 2026-09-18 の全角スペース対応は**スペースだけ**で止まっていた。日本語入力モードでは
    #        `!` も全角になるため、`！preamble on` が無反応になる（2026-09-24 に phrase_follower の
    #        実装中に発見。docs/buglog.md 参照）
    local s="$1"
    s="${s//　/ }"
    s="${s//！/!}"
    s="${s//$'\t'/ }"
    while [ "$s" != "${s//  / }" ]; do
        s="${s//  / }"
    done
    while [ "${s# }" != "$s" ]; do
        s="${s# }"
    done
    while [ "${s% }" != "$s" ]; do
        s="${s% }"
    done
    printf '%s' "$s"
}

resolve_target() {
    # セッション内で AI 本体が動くウィンドウを特定して "セッション名:ウィンドウ番号" を返す
    # （capture ウィンドウに打ち込んでしまわないため。見つからなければ空文字）
    tmux list-windows -t "$1" -F '#{window_index} #{window_name}' 2>/dev/null \
        | awk -v s="$1" '$2 != "capture" { print s ":" $1; exit }'
}

deliver_text() {
    # 本文を TUI へ投入する（$1: セッション名、$2: 本文）。成功 0 / 失敗 1
    local session="$1" text="$2" target
    target="$(resolve_target "$session")"
    if [ -z "$target" ]; then
        return 1
    fi
    # bracketed paste（-p）で「ペースト」として渡す：
    #   - 複数行メッセージでも 1 行ごとに送信扱いにならない
    #   - TUI の補完ポップアップ（/ 入力時など）を起こしにくい
    printf '%s' "$text" | tmux load-buffer -b bridge -
    tmux paste-buffer -p -t "$target" -b bridge -d
    sleep 0.3   # TUI がペーストを取り込む猶予
    tmux send-keys -t "$target" Enter
    return 0
}

# ---- 最終投入時刻の記録（nightly の NIGHTLY_SKIP_IF_UNUSED 用）----
# ファイル名は bridge_last_input_<セッション名>、中身は epoch 秒（0 ＝まだ一度も送っていない）。
last_input_file() {
    echo "$ACTIVITY_DIR/bridge_last_input_$1"
}

# 人間のメッセージを送った直後に呼ぶ（$1: セッション名）。
# 一時ファイルに書いてから mv する＝nightly が書きかけ（空）を読まないようにするため
record_last_input() {
    local file
    file="$(last_input_file "$1")"
    mkdir -p "$ACTIVITY_DIR"
    if date +%s > "${file}.tmp" && mv -f "${file}.tmp" "$file"; then
        return 0
    fi
    log "$1: 最終投入時刻を記録できない（${file}）"
    return 1
}

# 起動時に呼ぶ（$1: セッション名）。ファイルが無ければ 0 で作る。
# 「ファイルが在る」＝記録するブリッジが動いている証拠になる。nightly は
# ファイルが無いときは「記録係がいない（古いブリッジのまま）」とみなして従来どおり再起動する。
# 既にあるファイルは上書きしない（ブリッジを再起動しただけで「使われた」にならないように）
init_last_input() {
    local file
    file="$(last_input_file "$1")"
    if [ -f "$file" ]; then
        return 0
    fi
    mkdir -p "$ACTIVITY_DIR"
    if echo 0 > "$file"; then
        log "$1: 最終投入時刻の記録を作成（${file}・まだ送信なし）"
    else
        log "$1: 最終投入時刻の記録を作成できない（${file}）"
    fi
}

fetch_attachments() {
    # Discord 添付ファイルをダウンロードし、AI へ渡すパス注記を標準出力に返す
    #   $1: メッセージ JSON（1 通分）
    #   $2: AI 名（保存先サブディレクトリ名に使う）
    # 添付がなければ何も出力しない
    local message_json="$1" ai_name="$2"
    local attach_json attach_dir result="" url filename ts dest attach
    attach_json="$(jq -c '.attachments // []' <<<"$message_json")"
    [ "$attach_json" = "[]" ] && return 0
    attach_dir="${BRIDGE_ATTACHMENT_DIR:-$HOME/.local/share/ai-attachments}/$ai_name"
    mkdir -p "$attach_dir"
    while IFS= read -r attach; do
        url="$(jq -r '.url' <<<"$attach")"
        filename="$(jq -r '.filename' <<<"$attach")"
        ts="$(date +%Y%m%d_%H%M%S)"
        dest="$attach_dir/${ts}_${filename}"
        if curl -fsSL -o "$dest" "$url" 2>/dev/null; then
            log "$ai_name 添付ダウンロード: $dest"
            result="${result}[添付: ${dest}]"$'\n'
        else
            log "$ai_name 添付ダウンロード失敗: $filename"
            result="${result}[添付取得失敗: ${filename}]"$'\n'
        fi
    done < <(jq -c '.[]' <<<"$attach_json")
    printf '%s' "$result"
}

handle_message() {
    # 許可ユーザーの 1 メッセージを処理する
    #   $1: チャンネル ID（返信・リアクション先）
    #   $2: 宛先セッション名（＝AI 名。部屋で決まる）
    #   $3: メッセージ ID
    #   $4: 本文
    #   $5: 添付ファイル注記（"[添付: /path]" 形式。なければ空文字）
    local channel_id="$1" target="$2" msg_id="$3" content="$4" attach_text="${5:-}"
    local text cmd st st_p p_info cap capfile tgt preamble_state preamble_file_var preamble_file preamble_content
    local preamble_mode_var preamble_mode preamble_gap_var preamble_gap p_mode_info inject last_msg_state last_ts now_ts
    local nightly_out nightly_act

    # 受信を即座に通知する（処理完了後に ✅ / ❌ へ上書きされる）
    react "$channel_id" "$msg_id" "$EMOJI_INBOX"

    text="$content"
    # メタコマンドの判定は正規化した文字列で行う（全角スペース・余分な空白を吸収）。
    # AI へ投入するのは元の "$text" のままなので、通常テキストは一切加工されない
    cmd="$(normalize_command "$text")"

    # ---- メタコマンド（! 始まり）----
    case "$cmd" in
        "!restart")
            log "$target: restart 要求 (msg $msg_id)"
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            # nightly_restart.sh の manual-restart を使う（2026-09-29）。理由:
            #   - handoff モードの AI（claude）には予告を送って引き継ぎマーカーを待ってから
            #     再起動する（待ち切れなくても最終的には再起動＝「不調だから直したい」を優先）
            #   - idle モードの AI（agy 等）は ai_session.sh 側の起動後ヘルスチェック込みで
            #     再起動される（許可ダイアログが出たら自動応答した上で待つ）
            # いずれも最大 ~3 分かかり得るのでこのループを止めないようバックグラウンドで待つ。
            # NIGHTLY_NOTIFY=off で nightly 側の webhook 通知は抑止し（二重通知防止）、
            # 結果はこの部屋への post_message だけで返す
            (
                if NIGHTLY_NOTIFY=off "$NIGHTLY_SCRIPT" manual-restart "$target" >/dev/null 2>&1; then
                    post_message "$channel_id" "$target: 再起動完了・起動確認OK"
                else
                    post_message "$channel_id" "⚠️ $target: 再起動を試みましたが、起動完了を確認できませんでした（許可ダイアログ等で止まっている可能性・手動確認推奨）"
                fi
            ) &
            post_message "$channel_id" "$target セッションを再作成中…引き継ぎ/起動確認まで待ちます（最大約3分）"
            return
            ;;
        "!status")
            if tmux has-session -t "$target" 2>/dev/null; then
                st="起動中"
            else
                st="停止中"
            fi
            # 最終キャプチャ時刻は capture の状態ファイルの更新時刻で見る
            # （ノート保管庫 の md を launchd 配下から読むと FDA 制限に当たるため使わない）
            capfile="$SECRETS_DIR/${target}_capture_state"
            if [ -f "$capfile" ]; then
                cap_epoch="$(mtime_of "$capfile")"
                if [ "$OS_KIND" = "Darwin" ]; then
                    cap="$(date -r "$cap_epoch" '+%Y-%m-%d %H:%M')"
                else
                    cap="$(date -d "@$cap_epoch" '+%Y-%m-%d %H:%M')"
                fi
            else
                cap="記録なし"
            fi
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            post_message "$channel_id" "$target: $st ／ 最終キャプチャ: $cap"
            return
            ;;
        "!esc"|"!enter")
            tgt="$(resolve_target "$target")"
            if [ -z "$tgt" ]; then
                react "$channel_id" "$msg_id" "$EMOJI_ERR"
                post_message "$channel_id" "$target セッションが起動していません（!restart で起動できます）"
                return
            fi
            if [ "$cmd" = "!esc" ]; then
                tmux send-keys -t "$tgt" Escape
            else
                tmux send-keys -t "$tgt" Enter
            fi
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            return
            ;;
        "!preamble on")
            touch "$SECRETS_DIR/bridge_preamble_enabled_${target}"
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            post_message "$channel_id" "$target: プリアンブル注入 ON（方式・対象ファイルは !preamble で確認）"
            return
            ;;
        "!preamble off")
            rm -f "$SECRETS_DIR/bridge_preamble_enabled_${target}"
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            post_message "$channel_id" "$target: プリアンブル注入 OFF"
            return
            ;;
        "!preamble")
            preamble_state="$SECRETS_DIR/bridge_preamble_enabled_${target}"
            if [ -f "$preamble_state" ]; then st_p="ON"; else st_p="OFF"; fi
            preamble_file_var="BRIDGE_PREAMBLE_${target}"
            preamble_file="${!preamble_file_var:-${BRIDGE_PREAMBLE:-}}"
            # 注入方式の表示（既定 gap。判定ロジック本体は下の通常テキスト処理と同じ規則）
            preamble_mode_var="BRIDGE_PREAMBLE_MODE_${target}"
            preamble_mode="${!preamble_mode_var:-${BRIDGE_PREAMBLE_MODE:-gap}}"
            preamble_gap_var="BRIDGE_PREAMBLE_GAP_${target}"
            preamble_gap="${!preamble_gap_var:-${BRIDGE_PREAMBLE_GAP:-3600}}"
            if [ "$preamble_mode" = "always" ]; then
                p_mode_info="方式: always（毎メッセージ前置）"
            else
                p_mode_info="方式: gap（前回から ${preamble_gap}s 以上空いた最初のメッセージに前置）"
            fi
            if [ -n "$preamble_file" ] && [ -f "$preamble_file" ]; then
                p_info="ファイル: $preamble_file ($(wc -c < "$preamble_file" | tr -d ' ') bytes)"
            elif [ -n "$preamble_file" ]; then
                p_info="ファイル未存在: $preamble_file"
            else
                p_info="conf に BRIDGE_PREAMBLE_${target} 未設定"
            fi
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            post_message "$channel_id" "$target プリアンブル: $st_p ／ $p_mode_info ／ $p_info"
            return
            ;;
        "!nightly"|"!nightly status")
            if [ ! -x "$NIGHTLY_SCRIPT" ]; then
                react "$channel_id" "$msg_id" "$EMOJI_ERR"
                post_message "$channel_id" "nightly_restart.sh が見つかりません（${NIGHTLY_SCRIPT}）"
                return
            fi
            nightly_out="$("$NIGHTLY_SCRIPT" status 2>&1)"
            react "$channel_id" "$msg_id" "$EMOJI_OK"
            # status は 30 行前後あるので、コードブロックに入れて末尾 1500 字だけ出す
            post_message "$channel_id" "夜間リスタートの状態:
\`\`\`
$(printf '%s' "$nightly_out" | tail -c 1500)
\`\`\`"
            return
            ;;
        "!nightly on"|"!nightly off")
            if [ ! -x "$NIGHTLY_SCRIPT" ]; then
                react "$channel_id" "$msg_id" "$EMOJI_ERR"
                post_message "$channel_id" "nightly_restart.sh が見つかりません（${NIGHTLY_SCRIPT}）"
                return
            fi
            if [ "$cmd" = "!nightly on" ]; then
                nightly_act="enable"
            else
                nightly_act="disable"
            fi
            if nightly_out="$("$NIGHTLY_SCRIPT" "$nightly_act" 2>&1)"; then
                react "$channel_id" "$msg_id" "$EMOJI_OK"
            else
                react "$channel_id" "$msg_id" "$EMOJI_ERR"
            fi
            post_message "$channel_id" "$(printf '%s' "$nightly_out" | tail -c 1500)"
            return
            ;;
        "!translate"|"!translate on"|"!translate off")
            # 翻訳フォロワー（translate_follower.sh）が処理するコマンド。
            # 部屋が BRIDGE_ROOMS と BRIDGE_TRANSLATE_ROOMS の両方に入っていると
            # 下の catch-all が「不明なコマンド」と誤反応するので、ここで黙って譲る
            return
            ;;
        "!"*)
            react "$channel_id" "$msg_id" "$EMOJI_QUESTION"
            post_message "$channel_id" "不明なコマンド: ${text}（使えるのは !esc / !enter / !restart / !status / !preamble [on|off] / !translate [on|off] / !phrase [on|off] / !nightly [on|off]。全一覧は CLAUDE.md/AGENTS.md/GEMINI.md 参照）"
            return
            ;;
    esac

    # ---- 通常テキスト → この部屋の AI へ投入 ----
    if ! tmux has-session -t "$target" 2>/dev/null; then
        react "$channel_id" "$msg_id" "$EMOJI_ERR"
        post_message "$channel_id" "$target セッションが起動していません（!restart で起動できます）"
        return
    fi
    text="$(printf '%s' "$text" | sanitize)"
    # 添付ファイルの注記を追記（sanitize 後・長さチェック前）
    if [ -n "$attach_text" ]; then
        if [ -n "$text" ]; then
            text="$text
$attach_text"
        else
            text="$attach_text"
        fi
    fi
    if [ "${#text}" -gt "$MAX_CHARS" ]; then
        react "$channel_id" "$msg_id" "$EMOJI_ERR"
        post_message "$channel_id" "本文が長すぎます（${#text} 字 > 上限 ${MAX_CHARS}）"
        return
    fi
    # プリアンブル前置（ON の場合のみ。ユーザー入力の長さチェック後に実行
    # ＝ルールファイルの長さがユーザー入力の 4000 字上限を圧迫しない）
    preamble_state="$SECRETS_DIR/bridge_preamble_enabled_${target}"
    if [ -f "$preamble_state" ]; then
        preamble_file_var="BRIDGE_PREAMBLE_${target}"
        preamble_file="${!preamble_file_var:-${BRIDGE_PREAMBLE:-}}"
        if [ -n "$preamble_file" ] && [ -f "$preamble_file" ]; then
            # ---- 注入タイミングの判定 ----
            # 既定は gap 方式＝「前回処理メッセージから閾値秒以上空いた最初のメッセージ」
            # にだけ前置する（長期常駐でルールが履歴の奥へ流れた頃合いに再注入する。
            # 毎回前置すると、圧縮コマンドを持たない AI では履歴肥大が蓄積し続けるため）。
            # BRIDGE_PREAMBLE_MODE_<AI名>="always" で従来どおり毎メッセージ前置に切替可。
            preamble_mode_var="BRIDGE_PREAMBLE_MODE_${target}"
            preamble_mode="${!preamble_mode_var:-${BRIDGE_PREAMBLE_MODE:-gap}}"
            preamble_gap_var="BRIDGE_PREAMBLE_GAP_${target}"
            preamble_gap="${!preamble_gap_var:-${BRIDGE_PREAMBLE_GAP:-3600}}"
            # 閾値が数字でない場合は既定値に戻す（conf の書き間違いで算術式が死なないように）
            case "$preamble_gap" in
                *[!0-9]*|"") preamble_gap=3600 ;;
            esac
            inject=1
            if [ "$preamble_mode" != "always" ]; then
                # 前回メッセージの時刻は既存の状態ファイル（処理済み ID）の mtime で判る：
                # poll_channel はメッセージ処理の「後」に last_id を書くので、
                # この時点の mtime ＝ 前回メッセージの処理時刻（追加の状態ファイル不要）
                last_msg_state="$SECRETS_DIR/discord_bridge_last_id_${target}"
                if [ -f "$last_msg_state" ]; then
                    last_ts="$(mtime_of "$last_msg_state")"
                    now_ts="$(date +%s)"
                    if [ $((now_ts - last_ts)) -lt "$preamble_gap" ]; then
                        inject=0
                    fi
                fi
                # 状態ファイルが無い（部屋の初回）は inject=1 のまま＝前置する
                # ⚠️ 許容挙動: !restart 直後（base ファイル再読済み）でも gap 越えなら
                #    次のメッセージに前置される。プリアンブルは小さく保つ前提なので無害
            fi
            if [ "$inject" = "1" ]; then
                preamble_content="$(cat "$preamble_file")"
                if [ -n "$preamble_content" ]; then
                    text="$preamble_content
---
$text"
                    log "$target: プリアンブル前置 (mode=${preamble_mode}, $(wc -c < "$preamble_file" | tr -d ' ') bytes)"
                fi
            fi
        fi
    fi
    if deliver_text "$target" "$text"; then
        record_last_input "$target"
        react "$channel_id" "$msg_id" "$EMOJI_OK"
        log "$target へ投入 (msg $msg_id, ${#text} 字)"
    else
        react "$channel_id" "$msg_id" "$EMOJI_ERR"
        post_message "$channel_id" "$target のウィンドウが見つかりませんでした"
        log "$target: ウィンドウ特定に失敗 (msg $msg_id)"
    fi
}

poll_channel() {
    # 1 つの部屋を 1 回ポーリングして新着を処理する（$1: チャンネル ID、$2: 宛先セッション名）
    local channel_id="$1" target="$2"
    local state_file="$SECRETS_DIR/discord_bridge_last_id_${target}"
    local last_id code msgs line msg_id author_id is_bot is_webhook content attach_text wait_s

    # ---- 状態読み込み（初回は過去ログを再生しないよう「今の最新」を床にする）----
    last_id="$(cat "$state_file" 2>/dev/null || true)"
    if [ -z "$last_id" ]; then
        code="$(discord_api GET "/channels/$channel_id/messages?limit=1" "")"
        if [ "$code" = "200" ]; then
            last_id="$(jq -r '.[0].id // empty' "$RESP")"
        fi
        # 部屋にまだ 1 通も無い場合はチャンネル ID を床にする
        # （Discord の ID は snowflake ＝時刻を含む連番なので、チャンネル ID より新しいものが全メッセージ）
        if [ -z "$last_id" ]; then
            last_id="$channel_id"
        fi
        printf '%s' "$last_id" > "$state_file"
        log "$target 部屋を初期化: last_id=$last_id"
        return
    fi

    code="$(discord_api GET "/channels/$channel_id/messages?after=$last_id&limit=20" "")"
    if [ "$code" = "200" ]; then
        # API は新しい順で返すので古い順に並べ替えて処理する。
        # ⚠️ ID は 19 桁前後で jq の数値（倍精度）では精度落ちするため、
        #    数値化せず「桁数 → 辞書順」の 2 段キーで文字列のまま比較する
        msgs="$(jq -c 'sort_by([(.id | length), .id]) | .[]' "$RESP")"
        if [ -n "$msgs" ]; then
            while IFS= read -r line; do
                msg_id="$(jq -r '.id' <<<"$line")"
                author_id="$(jq -r '.author.id' <<<"$line")"
                is_bot="$(jq -r '.author.bot // false' <<<"$line")"
                is_webhook="$(jq -r 'has("webhook_id")' <<<"$line")"
                content="$(jq -r '.content' <<<"$line")"
                # 許可リスト: 自分のメッセージのみ。bot / webhook 投稿は常に無視
                if [ "$is_bot" != "true" ] && [ "$is_webhook" != "true" ] && [ "$author_id" = "$BRIDGE_ALLOWED_USER_ID" ]; then
                    attach_text="$(fetch_attachments "$line" "$target")"
                    handle_message "$channel_id" "$target" "$msg_id" "$content" "$attach_text"
                else
                    # 診断用: なぜ弾いたかを記録（本文そのものは残さない。長さ 0 = INTENT OFF の疑い）
                    log "$target 部屋 フィルタでスキップ: msg=$msg_id author=$author_id bot=$is_bot webhook=$is_webhook 本文=${#content} 字"
                fi
                # 処理済みとして ID を進める（無視したメッセージも再読み込みしない）
                last_id="$msg_id"
                printf '%s' "$last_id" > "$state_file"
            done <<< "$msgs"
        fi
    elif [ "$code" = "429" ]; then
        # レート制限: Discord が指定する待ち時間だけ休む
        wait_s="$(jq -r '.retry_after // 5' "$RESP")"
        log "レート制限 429: ${wait_s}s 待機"
        sleep "$wait_s"
    else
        # ⚠️ bare $var にマルチバイト文字を密着させない（bash 3.2 + UTF-8 で変数名に
        #    続きのバイトを巻き込み unbound variable で set -u 死する。2026-07-11 実証）
        #    日本語文字列に変数を埋め込む時は必ず ${var} と braces で境界を明示する
        log "$target 部屋 API エラー HTTP ${code}（次周期に再試行）"
    fi
}

# ---- 起動 ----
enabled=""
for pair in $ROOMS; do
    enabled="$enabled ${pair%%=*}(${pair#*=})"
done
log "bridge 起動（部屋:$enabled / poll=${POLL}s）"

for pair in $ROOMS; do
    init_last_input "${pair%%=*}"
done

# ---- メインループ ----
while true; do
    for pair in $ROOMS; do
        poll_channel "${pair#*=}" "${pair%%=*}"
    done
    sleep "$POLL"
done
