#!/bin/bash
# translate_follower.sh
# Discord の対象部屋を bot トークンでポーリングし、AI の投稿（bot / webhook 由来）だけを
# 機械翻訳（translate-shell の trans）にかけ、元投稿への返信（reply）として日本語直訳を投稿する。
# 「翻訳フォロワー（translation follower）」＝ bridge 本体・Claude プラグインとは独立した常駐スクリプト。
#
#   [対象部屋] AI の英語投稿 --(10 秒ポーリング)--> このスクリプト --(trans)--> 「📝 直訳：」reply
#
# 設計の要点（計画書 General/topics/2026-09-09-fable-plan-english-bilingual-mt-follower.md）:
#   - 経路非依存: Discord に投稿されたものを見るので、bridge 経由（agy/codex/gemma の webhook）にも
#     Claude 公式プラグイン経由（bot 投稿）にも同じ 1 機構で効く
#   - 行単位で翻訳する: メッセージ全体を一括で trans に渡すと Google エンジンが行順を
#     入れ替えることがある（2026-09-10 実測）。1 行ずつ訳せば順序は構造的に崩れない
#   - コードブロック（``` フェンス）内は訳さずそのまま通す。URL は trans が素通しする（実測済み）
#   - 翻訳は「あれば嬉しい追記」: 全エンジン失敗時はログに残してスキップするだけで、
#     AI の投稿自体には影響しない（本線を止めない）
#
# 設定ファイル: $BRIDGE_SECRETS_DIR/discord_bridge.conf（bridge と共用。追加キーは conf.example 参照）
#   BRIDGE_TRANSLATE_ROOMS="english=<チャンネルID> ..."   ← ここに無い部屋は一切触らない
#   BRIDGE_TRANSLATE_TARGET="ja"                          ← 訳先言語の既定（省略時 ja）
#   BRIDGE_TRANSLATE_TARGET_<部屋名>="en"                 ← 部屋別に上書き（例: general だけ en へ）
#   BRIDGE_TRANSLATE_ENGINE="google bing"                 ← 左から順に試すフォールバック列
#   BRIDGE_TRANSLATE_INTERVAL="10"                        ← ポーリング間隔（秒）
#   BRIDGE_TRANSLATE_SKIP_JA_RATIO="0.2"                  ← →ja: 日本語比率がこれ以上なら訳さない
#   BRIDGE_TRANSLATE_MIN_JA_RATIO="0.1"                   ← →en: 日本語比率がこれ未満なら訳さない
#   BRIDGE_TRANSLATE_MAX_CHARS="4000"                     ← これより長い投稿は訳さない（暴走ガード）
# 状態ファイル: $BRIDGE_SECRETS_DIR/discord_translate_last_id_<部屋名>（bridge の慣習に合わせる）
#             $BRIDGE_SECRETS_DIR/discord_translate_disabled_<部屋名>（!translate off の印）
#
# 使い方:
#   translate_follower.sh              常駐モード（launchd から起動される想定）
#   translate_follower.sh --dry-run 3  各部屋の直近 3 通を訳して stdout に表示（投稿・状態更新なし）
#
# チャット内ライブコマンド（対象部屋で許可ユーザーが投稿する。conf 編集・再起動なしで切替）:
#   !translate       全部屋の ON/OFF と現在の設定を表示（どの部屋が対象かの確認用）
#   !translate on    その部屋の翻訳を ON（= 無効フラグを消す）
#   !translate off   その部屋の翻訳を OFF（フォロワー常駐は続けたまま、その部屋だけ訳さない）
#
# ⚠️ このコマンドを bridge 本体（discord_bridge.sh）でなくフォロワー側に置いた理由:
#    bridge は BRIDGE_ROOMS しかポーリングしないが、翻訳対象（BRIDGE_TRANSLATE_ROOMS）には
#    入力ブリッジ対象でない部屋（Claude 公式プラグイン経由の #english 等）も含まれる。
#    「翻訳対象の部屋すべてで必ず使える」ことを満たせるのはフォロワー側だけ。
# ⚠️ 状態フラグが「無効の印」（enabled でなく disabled）なのは既定 ON を保つため:
#    BRIDGE_TRANSLATE_ROOMS に書いた時点で明示的な opt-in なので、フラグ未作成＝ON が自然。
#    （bridge の !preamble は既定 OFF なので enabled の印を使う。意味が反転している点に注意）
#
# 安全設計（bridge 本体と同じ流儀）:
#   - 自分自身（bridge bot）の投稿は処理しない（フォロワーの reply が再翻訳される無限ループ防止）
#   - 本文先頭の 📝 マーカーでも二重判定（万一の自己再入ガード）
#   - 人間の投稿は対象外（bot / webhook 由来のみ翻訳する）
#   - 本文をシェル解釈しない（eval なし・stdin 経由で trans へ渡す）
#   - トークン・本文をログに出さない（長さのみ記録）
#   - umask 077 ＝このスクリプトが作るファイルは常に所有者専用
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

SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
API="https://discord.com/api/v10"

MARKER="📝"          # フォロワー投稿の先頭マーカー（自己再入ガード兼、見た目の識別）
CHUNK_MAX=1900       # 1 投稿あたりの分割上限（Discord 上限 2000 字にマーカー分の余裕を持たせる）
TRANS_TIMEOUT=30     # trans 1 回あたりの待ち時間上限（秒）。macOS に GNU timeout が無いので perl alarm で実現

log() {
    # ログ 1 行（時刻付き）。⚠️ トークン・本文そのものは絶対に渡さないこと
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# ---- 引数（dry-run モード）----
DRY_RUN=0
DRY_COUNT=3
if [ "${1:-}" = "--dry-run" ]; then
    DRY_RUN=1
    case "${2:-}" in
        *[!0-9]*|"") ;;                # 数字でなければ既定の 3 通
        *) DRY_COUNT="$2" ;;
    esac
fi

# ---- 設定読み込み ----
if [ ! -f "$CONF" ]; then
    log "設定ファイルがありません: ${CONF}（install.sh を実行してください）"
    exit 1
fi
chmod 600 "$CONF" 2>/dev/null
# shellcheck source=/dev/null
. "$CONF"
: "${BRIDGE_BOT_TOKEN:?BRIDGE_BOT_TOKEN が未設定}"

ROOMS="${BRIDGE_TRANSLATE_ROOMS:-}"
if [ -z "$ROOMS" ]; then
    log "対象部屋がありません（conf に BRIDGE_TRANSLATE_ROOMS=\"<部屋名>=<チャンネルID> ...\" を書いてください）"
    exit 1
fi
TARGET_LANG="${BRIDGE_TRANSLATE_TARGET:-ja}"
ENGINES="${BRIDGE_TRANSLATE_ENGINE:-google bing}"
POLL="${BRIDGE_TRANSLATE_INTERVAL:-10}"
SKIP_RATIO="${BRIDGE_TRANSLATE_SKIP_JA_RATIO:-0.2}"
MIN_JA_RATIO="${BRIDGE_TRANSLATE_MIN_JA_RATIO:-0.1}"
MAX_INPUT_CHARS="${BRIDGE_TRANSLATE_MAX_CHARS:-4000}"
case "$MAX_INPUT_CHARS" in
    *[!0-9]*|"") MAX_INPUT_CHARS=4000 ;;
esac
# 全エンジン失敗時の追加リトライ周回数（0 で現行どおりリトライ無し）と待ち時間（秒）
RETRY="${BRIDGE_TRANSLATE_RETRY:-1}"
RETRY_WAIT="${BRIDGE_TRANSLATE_RETRY_WAIT:-5}"
case "$RETRY" in
    *[!0-9]*|"") RETRY=1 ;;
esac
case "$RETRY_WAIT" in
    *[!0-9]*|"") RETRY_WAIT=5 ;;
esac
# ライブコマンド（!translate）の許可ユーザー。bridge 本体と同じキーを使う。
# ⚠️ 未設定なら空のままにし、コマンド処理自体を丸ごと無効化する（fail closed＝
#    「誰でも実行できる」方向には絶対に倒さない）
ALLOWED_USER_ID="${BRIDGE_ALLOWED_USER_ID:-}"
# ポーリング間隔が数字でない場合は既定値に戻す（conf の書き間違いで sleep が死なないように）
case "$POLL" in
    *[!0-9]*|"") POLL=10 ;;
esac

# ---- 部屋定義の検証（bridge 本体と同じ規則）----
seen_names=" "
seen_ids=" "
for pair in $ROOMS; do
    name="${pair%%=*}"
    id="${pair#*=}"
    case "$name" in
        *[!A-Za-z0-9_]*|"")
            log "不正な部屋名: '$name'（英数字と _ のみ。書式は <部屋名>=<チャンネルID>）"; exit 1 ;;
    esac
    case "$id" in
        *[!0-9]*|"")
            log "不正なチャンネル ID: '$pair'（ID は数字のみ。書式は <部屋名>=<チャンネルID>）"; exit 1 ;;
    esac
    case "$seen_names" in
        *" $name "*) log "部屋名が重複しています: '$name'"; exit 1 ;;
    esac
    case "$seen_ids" in
        *" $id "*) log "チャンネル ID が重複しています: '$id'"; exit 1 ;;
    esac
    seen_names="$seen_names$name "
    seen_ids="$seen_ids$id "
done

# trans コマンドの存在確認（brew install translate-shell）
if ! command -v trans >/dev/null 2>&1; then
    log "trans コマンドがありません（brew install translate-shell で導入してください）"
    exit 1
fi

# API 応答の一時ファイル（終了時に削除）
RESP="$(mktemp)"
trap 'rm -f "$RESP"' EXIT

discord_api() {
    # Discord REST API を呼ぶ共通関数（bridge 本体と同型）
    #   $1: HTTP メソッド（GET / POST）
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

# ---- 自分自身の bot ID を取得（自己投稿の除外に使う）----
SELF_ID=""
code="$(discord_api GET "/users/@me" "")"
if [ "$code" = "200" ]; then
    SELF_ID="$(jq -r '.id // empty' "$RESP")"
fi
if [ -z "$SELF_ID" ]; then
    log "bot 自身の ID を取得できませんでした（HTTP ${code}。トークン・ネットワークを確認してください）"
    exit 1
fi

room_target() {
    # その部屋の訳先言語を返す（部屋別上書き BRIDGE_TRANSLATE_TARGET_<部屋名> → 無ければ既定 TARGET_LANG）
    #   $1: 部屋名
    # ⚠️ 呼び出し場所が重要: 必ず process_message() の中で解決すること。poll_channel() の
    #    先頭で解決すると、dry_run_channel() は process_message を直接呼ぶだけの別経路なので
    #    影響しないが、逆に poll 側にだけ解決ロジックを置くと dry-run が別経路を通ってしまい
    #    「--dry-run だけ既定言語に落ちる」空振り検証になる（設計書の罠）
    local room="$1" var
    var="BRIDGE_TRANSLATE_TARGET_${room}"
    printf '%s' "${!var:-$TARGET_LANG}"
}

translate_guard_skip() {
    # 本文の日本語文字（ひらがな・カタカナ・漢字）比率から、その target には
    # 訳す価値が無いと判定できるなら 0（真）を返す。判定式は向きで反転する:
    #   target=ja（EN→JA）: 比率 >= SKIP_RATIO なら「もう日本語」とみなしスキップ
    #   target=en（JA→EN）: 比率 <  MIN_JA_RATIO なら「訳す日本語が無い」とみなしスキップ
    # 新しい言語判定は作らず、既存の日本語比率 1 本を使い回す（日本語の技術投稿は ASCII
    # だらけなのでラテン文字比率では判定できないため）。比率計算は perl（macOS 標準搭載）で行う。
    # bash 3.2 には Unicode プロパティ照合が無いため
    local target="$1" text="$2" ratio
    ratio="$(printf '%s' "$text" | perl -CS -ne '
        $j += () = /[\p{Hiragana}\p{Katakana}\p{Han}]/g;
        $t += () = /\S/g;
        END { printf "%.3f", ($t ? $j / $t : 0) }')"
    # bash は小数を比較できないので awk で比較する（真なら exit 0）
    if [ "$target" = "ja" ]; then
        awk -v r="$ratio" -v th="$SKIP_RATIO" 'BEGIN { exit !(r >= th) }'
    else
        awk -v r="$ratio" -v th="$MIN_JA_RATIO" 'BEGIN { exit !(r < th) }'
    fi
}

line_has_source_chars() {
    # この行を訳す価値があるか（＝訳したい言語の文字を含むか）を target 別に判定する
    #   $1: target  $2: 行
    #   target=ja: 英字（A-Za-z）を含む行を訳す ← 現行のまま
    #   target=en: 日本語文字（ひらがな・カタカナ・漢字）を含む行を訳す
    # ⚠️ ここを向きで切り替え忘れると、逆方向では純粋な日本語の行が 1 行も訳されないまま
    #    エラーにもならず無言で素通しする（設計段階で見つかった一番踏みやすい罠）
    local target="$1" line="$2"
    if [ "$target" = "ja" ]; then
        case "$line" in
            *[A-Za-z]*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    printf '%s' "$line" | perl -CS -ne 'exit((/[\p{Hiragana}\p{Katakana}\p{Han}]/) ? 0 : 1)'
}

translate_line() {
    # 1 行を翻訳して標準出力に返す。ENGINES を左から順に試し、全滅なら
    # RETRY_WAIT 秒待って ENGINES をもう 1 周（最大 RETRY 回）、それでも全滅なら 1 を返す
    #   $1: 原文 1 行  $2: 訳先言語（target）
    # target はグローバル TARGET_LANG を直接読まず引数で受け取る＝室ごとの上書きに対応するため
    # （room_target() の解決結果を process_message() から translate_content() 経由で渡す）
    # 本文は引数でなく stdin で trans に渡す（シェル解釈・引数長の問題を避ける）。
    # macOS に GNU timeout が無いため、perl の alarm + exec でタイムアウトを実現する
    local line="$1" target="$2" engine out attempt=0
    while :; do
        for engine in $ENGINES; do
            out="$(printf '%s' "$line" | perl -e "alarm $TRANS_TIMEOUT; exec @ARGV" \
                trans -b -e "$engine" ":$target" 2>/dev/null)"
            if [ $? -eq 0 ] && [ -n "$out" ]; then
                printf '%s' "$out"
                return 0
            fi
            # ⚠️ この関数の stdout は訳文としてコマンド置換で捕捉されるため、ログは stderr へ出す
            #    （stdout に書くと失敗ログが訳文に混入する）
            log "翻訳失敗 engine=${engine} target=${target}（次のエンジンを試します）" >&2
        done
        if [ "$attempt" -ge "$RETRY" ]; then
            break
        fi
        attempt=$((attempt + 1))
        log "全エンジン失敗 → ${RETRY_WAIT} 秒後に再試行 (${attempt}/${RETRY})" >&2
        sleep "$RETRY_WAIT"
    done
    return 1
}

translate_content() {
    # メッセージ本文全体を行単位で翻訳して標準出力に返す。翻訳不能なら 1 を返す
    #   $1: 本文（複数行）  $2: 訳先言語（target）
    # 行単位にする理由: 全文一括だと Google エンジンが行順を入れ替えることがある（実測）。
    # ``` フェンス内（コードブロック）と line_has_source_chars() が偽を返す行はそのまま通す
    local content="$1" target="$2" line translated result="" in_fence=0
    while IFS= read -r line; do
        case "$line" in
            '```'*)
                # フェンス行そのもの＝開閉トグル。行自体は訳さない
                if [ "$in_fence" = "1" ]; then in_fence=0; else in_fence=1; fi
                result="${result}${line}
"
                continue
                ;;
        esac
        if [ "$in_fence" = "1" ] || [ -z "$line" ]; then
            result="${result}${line}
"
            continue
        fi
        if line_has_source_chars "$target" "$line"; then
            if ! translated="$(translate_line "$line" "$target")"; then
                return 1
            fi
            result="${result}${translated}
"
            # エンジン側（非公式エンドポイント）への連続アクセスを緩める
            sleep 0.3
        else
            # 訳す価値のない行（target=ja なら英字なし、target=en なら日本語なし）はそのまま通す
            result="${result}${line}
"
        fi
    done <<< "$content"
    printf '%s' "$result"
}

post_reply() {
    # 翻訳結果を元投稿への返信（reply）として投稿する
    #   $1: チャンネル ID  $2: 元メッセージ ID  $3: 本文
    # dry-run 時は投稿せず stdout に表示する
    local channel_id="$1" ref_id="$2" text="$3" body code
    if [ "$DRY_RUN" = "1" ]; then
        printf -- '----- 投稿内容（dry-run・実際には送信しない）-----\n%s\n' "$text"
        return 0
    fi
    body="$(jq -n --arg content "$text" --arg mid "$ref_id" \
        '{content: $content, message_reference: {message_id: $mid, fail_if_not_exists: false}}')"
    code="$(discord_api POST "/channels/$channel_id/messages" "$body")"
    if [ "$code" != "200" ]; then
        log "投稿失敗 HTTP ${code} (channel ${channel_id}, ref ${ref_id})"
        return 1
    fi
    return 0
}

normalize_command() {
    # コマンド判定用に本文を正規化する（判定にだけ使い、翻訳する本文には手を付けない）
    #   - 全角スペース（U+3000）→ 半角スペース
    #   - タブ → 半角スペース、連続スペースを 1 個に、前後の空白を除去
    # ⚠️ 全角スペース対応は必須。日本語 IME で `!translate off` と打つと単語間が全角になりやすく、
    #    完全一致だけだと「打ったのに無反応・ログにも残らない」という最悪の壊れ方をする
    #    （2026-09-18 の実使用 1 回目で即踏んだ）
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

room_disabled_file() {
    # その部屋の「翻訳 OFF」フラグのパス（!translate off で作られ、on で消える）
    printf '%s' "$SECRETS_DIR/discord_translate_disabled_$1"
}

handle_command() {
    # 許可ユーザーの !translate コマンドを処理する（対象は下の 3 形と完全一致するものだけ）
    #   $1: チャンネル ID  $2: 部屋名  $3: メッセージ ID  $4: 本文
    # ⚠️ 未知の ! コマンドには何も返さない（bridge 対象でもある部屋で !status 等を打ったとき、
    #    bridge の応答に加えてフォロワーまで「不明なコマンド」と言い出さないようにするため）
    local channel_id="$1" room="$2" msg_id="$3" cmd="$4"
    local flag pair other_name other_flag other_target lines st
    flag="$(room_disabled_file "$room")"
    case "$cmd" in
        "!translate on")
            rm -f "$flag"
            log "${room}: !translate on（翻訳を有効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 翻訳 ON（AI の投稿に直訳 reply を付けます）"
            ;;
        "!translate off")
            : > "$flag"
            log "${room}: !translate off（翻訳を無効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 翻訳 OFF（この部屋だけ訳しません。常駐は継続）"
            ;;
        "!translate")
            # 「今どの部屋が翻訳対象か」を 1 回で見たいので、打った部屋だけでなく全部屋を並べる
            log "${room}: !translate（状態表示）"
            lines=""
            for pair in $ROOMS; do
                other_name="${pair%%=*}"
                other_flag="$(room_disabled_file "$other_name")"
                if [ -f "$other_flag" ]; then st="OFF"; else st="ON"; fi
                other_target="$(room_target "$other_name")"
                lines="${lines}・${other_name}: ${st} (→${other_target})
"
            done
            post_reply "$channel_id" "$msg_id" "$MARKER 翻訳フォロワーの状態
${lines}設定: engines=${ENGINES} / poll=${POLL}s / ガード: →ja は日本語比率 ${SKIP_RATIO} 以上でスキップ・→en は ${MIN_JA_RATIO} 未満でスキップ
切替: !translate on ／ !translate off（打った部屋だけに効きます）"
            ;;
    esac
}

post_translation() {
    # 翻訳全文をマーカー付き・2000 字制限内に分割して投稿する
    #   $1: チャンネル ID  $2: 元メッセージ ID  $3: 翻訳全文  $4: 訳先言語（target・ラベル切替用）
    # ラベルは向きで変える（target=en の投稿に「直訳：」が付くのはおかしいため）。
    # conf での上書きは作らない（設定を増やすほど「ローコスト」から遠ざかるため。設計書 §2-3b）
    local channel_id="$1" ref_id="$2" text="$3" target="$4"
    local chunk="" line piece prefix cont_prefix
    if [ "$target" = "ja" ]; then
        prefix="$MARKER 直訳："
        cont_prefix="$MARKER 直訳（続き）："
    else
        prefix="$MARKER EN:"
        cont_prefix="$MARKER EN (cont.):"
    fi
    while IFS= read -r line; do
        # 1 行単体が上限を超える場合は文字数で強制分割する
        while [ "${#line}" -gt "$CHUNK_MAX" ]; do
            piece="${line:0:$CHUNK_MAX}"
            line="${line:$CHUNK_MAX}"
            if [ -n "$chunk" ]; then
                post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}" || return 1
                prefix="$cont_prefix"
                chunk=""
            fi
            post_reply "$channel_id" "$ref_id" "${prefix}
${piece}" || return 1
            prefix="$cont_prefix"
        done
        # この行を足すと上限を超えるなら、いったん今のかたまりを投稿する
        if [ -n "$chunk" ] && [ $(( ${#chunk} + ${#line} + 1 )) -gt "$CHUNK_MAX" ]; then
            post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}" || return 1
            prefix="$cont_prefix"
            chunk=""
        fi
        if [ -n "$chunk" ]; then
            chunk="${chunk}
${line}"
        else
            chunk="$line"
        fi
    done <<< "$text"
    if [ -n "$chunk" ]; then
        post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}" || return 1
    fi
    return 0
}

process_message() {
    # AI 投稿 1 通を判定 → 翻訳 → 投稿する
    #   $1: チャンネル ID  $2: 部屋名（ログ用）  $3: メッセージ ID  $4: 本文
    local channel_id="$1" room="$2" msg_id="$3" content="$4" translated target
    # ⚠️ target の解決はここ（process_message）で行うこと。poll_channel() の先頭で解決すると、
    #    dry_run_channel() は poll_channel を通らず process_message を直接呼ぶため、
    #    「--dry-run だけ既定言語に落ちる」空振り検証になる（room_target() のコメント参照）
    target="$(room_target "$room")"

    # !translate off 中の部屋は訳さない（常駐は続けたまま、この部屋だけ黙る）
    # ログを残すのは他のスキップ理由と揃えるため＝「OFF だから静か」なのか「壊れて静か」なのかを
    # ログだけで切り分けられるようにする（状態フラグは秘密ディレクトリ配下で覗きに行きにくい）
    if [ -f "$(room_disabled_file "$room")" ]; then
        log "${room}: !translate off のためスキップ (msg ${msg_id})"
        return
    fi

    # 自己再入ガード（自分の投稿は poll 側で除外済みだが、マーカーでも二重に見る）
    case "$content" in
        "$MARKER"*)
            log "${room}: マーカー付き投稿をスキップ (msg ${msg_id})"
            return ;;
    esac
    if [ -z "$content" ]; then
        log "${room}: 本文が空の投稿をスキップ (msg ${msg_id})"
        return
    fi
    if [ "${#content}" -gt "$MAX_INPUT_CHARS" ]; then
        log "${room}: 長すぎる投稿をスキップ (msg ${msg_id}, ${#content} 字 > ${MAX_INPUT_CHARS})"
        return
    fi
    # 日本語比率ガード＝AI が既にバイリンガルで書いている場合の二重翻訳防止（向きで判定式が反転）
    if translate_guard_skip "$target" "$content"; then
        log "${room}: 日本語比率ガードによりスキップ (msg ${msg_id}, target=${target})"
        return
    fi
    if ! translated="$(translate_content "$content" "$target")"; then
        # 全エンジン失敗 → 翻訳は「あれば嬉しい追記」なのでスキップするだけ（本線を止めない）
        log "${room}: 全エンジンで翻訳失敗のためスキップ (msg ${msg_id}, ${#content} 字)"
        return
    fi
    if [ "$translated" = "$content" ]; then
        # 日本語比率ガードは閾値ギリギリ（例: 0.197 vs SKIP_RATIO 0.2）で素通しすることがあり、
        # その場合エンジン側が「既に target 言語」と判定して無変化のまま返すことがある。
        # 訳文が原文と一致するなら複製投稿になるだけで無意味なのでここで弾く
        # （2026-09-20 の実例：日本語比率0.197が0.2をわずかに下回り素通し→原文丸ごと複製）
        log "${room}: 訳文が原文と同一のためスキップ (msg ${msg_id}, target=${target})"
        return
    fi
    if post_translation "$channel_id" "$msg_id" "$translated" "$target"; then
        log "${room}: 訳文を投稿 (msg ${msg_id}, target=${target}, 原文 ${#content} 字 → 訳文 ${#translated} 字)"
    fi
}

poll_channel() {
    # 1 つの部屋を 1 回ポーリングして AI の新着投稿を処理する（$1: チャンネル ID、$2: 部屋名）
    local channel_id="$1" room="$2"
    local state_file="$SECRETS_DIR/discord_translate_last_id_${room}"
    local last_id code msgs line msg_id author_id is_bot is_webhook content cmd wait_s

    # ---- 状態読み込み（初回は過去ログを再生しないよう「今の最新」を床にする）----
    last_id="$(cat "$state_file" 2>/dev/null || true)"
    if [ -z "$last_id" ]; then
        code="$(discord_api GET "/channels/$channel_id/messages?limit=1" "")"
        if [ "$code" = "200" ]; then
            last_id="$(jq -r '.[0].id // empty' "$RESP")"
        fi
        if [ -z "$last_id" ]; then
            last_id="$channel_id"
        fi
        printf '%s' "$last_id" > "$state_file"
        log "${room} 部屋を初期化: last_id=${last_id}"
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
                # 対象＝AI の投稿（bot または webhook 由来）のうち、自分自身でないもの。
                # 人間の投稿（bot でも webhook でもない）はここで自然に除外される
                if [ "$author_id" != "$SELF_ID" ] && { [ "$is_bot" = "true" ] || [ "$is_webhook" = "true" ]; }; then
                    process_message "$channel_id" "$room" "$msg_id" "$content"
                elif [ -n "$ALLOWED_USER_ID" ] && [ "$author_id" = "$ALLOWED_USER_ID" ] \
                    && [ "$is_bot" != "true" ] && [ "$is_webhook" != "true" ]; then
                    # 許可ユーザー本人の投稿＝ライブコマンドの可能性。正規化後に 3 形と一致した時だけ動く
                    # （ALLOWED_USER_ID 未設定なら条件が成立せず、コマンド機能ごと無効＝fail closed）
                    cmd="$(normalize_command "$content")"
                    case "$cmd" in
                        "!translate"|"!translate on"|"!translate off")
                            handle_command "$channel_id" "$room" "$msg_id" "$cmd" ;;
                    esac
                fi
                # 処理済みとして ID を進める（対象外のメッセージも再読み込みしない）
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
        # ⚠️ bare $var にマルチバイト文字を密着させない（bash 3.2 + UTF-8 の unbound variable 事故）
        log "${room} 部屋 API エラー HTTP ${code}（次周期に再試行）"
    fi
}

dry_run_channel() {
    # dry-run: 部屋の直近 N 通を対象判定 → 翻訳して stdout に表示する（投稿・状態更新なし）
    local channel_id="$1" room="$2"
    local code msgs line msg_id author_id is_bot is_webhook content
    code="$(discord_api GET "/channels/$channel_id/messages?limit=$DRY_COUNT" "")"
    if [ "$code" != "200" ]; then
        log "${room} 部屋 取得失敗 HTTP ${code}"
        return
    fi
    msgs="$(jq -c 'sort_by([(.id | length), .id]) | .[]' "$RESP")"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        msg_id="$(jq -r '.id' <<<"$line")"
        author_id="$(jq -r '.author.id' <<<"$line")"
        is_bot="$(jq -r '.author.bot // false' <<<"$line")"
        is_webhook="$(jq -r 'has("webhook_id")' <<<"$line")"
        content="$(jq -r '.content' <<<"$line")"
        echo "===== ${room} msg=${msg_id} bot=${is_bot} webhook=${is_webhook} ${#content} 字 ====="
        if [ "$author_id" != "$SELF_ID" ] && { [ "$is_bot" = "true" ] || [ "$is_webhook" = "true" ]; }; then
            process_message "$channel_id" "$room" "$msg_id" "$content"
        else
            echo "（対象外: AI の投稿ではない）"
        fi
    done <<< "$msgs"
}

# ---- 起動 ----
enabled=""
for pair in $ROOMS; do
    enabled="$enabled ${pair%%=*}(${pair#*=})"
done

if [ "$DRY_RUN" = "1" ]; then
    log "翻訳フォロワー dry-run（部屋:${enabled} / 各 ${DRY_COUNT} 通 / engines=${ENGINES}）"
    for pair in $ROOMS; do
        dry_run_channel "${pair#*=}" "${pair%%=*}"
    done
    exit 0
fi

log "翻訳フォロワー起動（部屋:${enabled} / poll=${POLL}s / engines=${ENGINES} / target既定=${TARGET_LANG}・部屋別上書きは !translate で確認）"

# ---- メインループ ----
while true; do
    for pair in $ROOMS; do
        poll_channel "${pair#*=}" "${pair%%=*}"
    done
    sleep "$POLL"
done
