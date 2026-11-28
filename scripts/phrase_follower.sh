#!/bin/bash
# phrase_follower.sh
# Discord の対象部屋を bot トークンでポーリングし、**本人（BRIDGE_ALLOWED_USER_ID）の日本語投稿**だけを
# ローカル LLM（Ollama）に渡して「実際に使う自然な英語表現」を 2〜3 個生成し、
# 元投稿への返信（reply）として投稿する。
# 「フレーズ提案フォロワー（phrase suggestion follower）」＝ bridge 本体・翻訳フォロワー・
# Claude プラグインのいずれとも独立した常駐スクリプト。
#
#   [対象部屋] 本人の日本語投稿 --(10 秒ポーリング)--> このスクリプト --(Ollama)--> 「💬 英語で言うなら：」reply
#
# 目的（タスク 作者の設計メモ（非公開））:
#   作者の英語学習ルール「私が日本語で書いたとき＝自然な英語表現に 2〜3 個言い換え」を
#   メインの AI（Claude 等）に頼らず機械化する。評価軸は ①ローコスト ②無意識 ③量（精度は評価軸に入れない）。
#
# 翻訳フォロワー（translate_follower.sh）との違い:
#   | 項目       | translate_follower           | phrase_follower（これ）             |
#   |-----------|------------------------------|------------------------------------|
#   | 対象投稿者 | AI（bot / webhook 由来）       | 人間本人（BRIDGE_ALLOWED_USER_ID）   |
#   | 処理       | 機械翻訳（trans コマンド）      | ローカル LLM（Ollama HTTP API）      |
#   | 単位       | 1 行ずつ翻訳                   | **メッセージ全文で 1 回**推論        |
#   | マーカー   | 📝                            | 💬                                  |
#
# ⚠️ 行単位ループを踏襲しなかった理由: trans は 1 行単位でも意味が通るが、LLM に 1 行ずつ投げると
#    (1) 推論回数が行数ぶん増える（ローコストの評価軸に反する）(2) 行ごとに独立した言い換えになり
#    「投稿全体の言い換え」にならない。フレーズ提案は全文 1 回が正しい単位。
#
# 設定ファイル: $BRIDGE_SECRETS_DIR/discord_bridge.conf（bridge・翻訳フォロワーと共用）
#   BRIDGE_PHRASE_ROOMS="english=<チャンネルID> ..."  ← ここに無い部屋は一切触らない
#   BRIDGE_PHRASE_MODEL="gemma4:e4b"                 ← Ollama のモデル名
#   BRIDGE_PHRASE_URL="http://localhost:11434"       ← Ollama のエンドポイント
#   BRIDGE_PHRASE_INTERVAL="10"                      ← ポーリング間隔（秒）
#   BRIDGE_PHRASE_COUNT="3"                          ← 提案の個数
#   BRIDGE_PHRASE_MIN_JA_RATIO="0.1"                 ← 日本語比率がこれ未満なら提案しない
#   BRIDGE_PHRASE_MAX_CHARS="1000"                   ← これより長い投稿は提案しない（暴走ガード）
#   BRIDGE_PHRASE_TIMEOUT="120"                      ← Ollama 1 回あたりの待ち時間上限（秒）
#   BRIDGE_PHRASE_KEEP_ALIVE="30m"                   ← Ollama がモデルを載せたままにする時間
#   BRIDGE_PHRASE_NUM_PREDICT="1000"                 ← 生成させるトークン数の上限
# 状態ファイル: $BRIDGE_SECRETS_DIR/discord_phrase_last_id_<部屋名>
#             $BRIDGE_SECRETS_DIR/discord_phrase_disabled_<部屋名>（!phrase off の印）
#   ⚠️ 翻訳フォロワーの discord_translate_* とは別系統にすること。共用すると
#      「翻訳フォロワーが先に読んだ ID」がこちらの床になり、片方が投稿を取りこぼす
#
# 使い方:
#   phrase_follower.sh              常駐モード（launchd から起動される想定）
#   phrase_follower.sh --dry-run 3  各部屋の直近 3 通を判定・生成して stdout に表示（投稿・状態更新なし）
#
# チャット内ライブコマンド（対象部屋で許可ユーザーが投稿する。conf 編集・再起動なしで切替）:
#   !phrase       全部屋の ON/OFF と現在の設定を表示
#   !phrase on    その部屋のフレーズ提案を ON（= 無効フラグを消す）
#   !phrase off   その部屋のフレーズ提案を OFF（常駐は続けたまま、その部屋だけ黙る）
#   !phrase en on   その部屋で「英語の投稿 → もっと自然な英語」を再開する（既定 ON）
#   !phrase en off  英語→英語だけ止める（日本語→英語はそのまま）
#   !phrase zh on   その部屋で提案の下に中国語（繁体字＋ピンイン＋注音）を付ける（既定 ON）
#   !phrase zh off  中国語だけ止める
#   !phrase pinyin on／off   中国語の下のピンイン行を出す・出さない（既定 ON）
#   !phrase zhuyin on／off   中国語の下の注音行を出す・出さない（既定 ON。両方 off で漢字だけ）
#   !phrase count <1〜5>     その部屋の英語の提案の数（既定＝BRIDGE_PHRASE_COUNT＝3）
#   !phrase zh count <1〜3>  その部屋の中国語の文の数（既定 1）
#   ※ 数は状態ファイル discord_phrase_en_count_<部屋名>／discord_phrase_zh_count_<部屋名> に数字 1 つで持つ
#
# 英語→英語（2026-11-19 追加・ユーザーの要望）:
#   日本語比率が閾値未満で、ラテン文字比率が BRIDGE_PHRASE_EN_MIN_LATIN_RATIO（既定 0.6）以上・
#   単語数が BRIDGE_PHRASE_EN_MIN_WORDS（既定 3）以上の投稿を「英語で書いた」とみなし、
#   文法・綴りを直した自然な英語を候補数ぶん返す。**既定 ON（全部屋）**。
#   #english ではメインの AI の添削と二重になるが、本人の希望で「機械と最新 AI の差を見る」ため
#   あえて並べている（2026-11-19。当初は既定 OFF で作ったが、ユーザーの要望で日本語→英語と同じ形に揃えた）。
#   状態ファイル: $BRIDGE_SECRETS_DIR/discord_phrase_en_disabled_<部屋名>（!phrase en off の印）
#
# 中国語（2026-11-19 追加・ユーザーの要望）:
#   日本語→英語・英語→英語の提案の下に「🀄 中国語なら：」として、台湾の繁体字の文 1 つ＋ピンイン行＋注音行を付ける。
#   中国語→日本語・中国語→中国語はしない（中国語で書いた投稿は、かなも英語も無いので対象外になる）。
#   **既定 ON（全部屋）**。!phrase zh off の部屋は付けない。
#   状態ファイル: $BRIDGE_SECRETS_DIR/discord_phrase_zh_disabled_<部屋名>（!phrase zh off の印）
#   ⚠️ 読み（ピンイン・注音）は LLM に作らせない。scripts/zh_reading.py（pypinyin）で機械的に付ける。
#      その Python は BRIDGE_PHRASE_ZH_PYTHON（既定 ~/.local/share/discord-tmux-bridge/zh-venv/bin/python）。
#      無ければ中国語の文だけ出し、読みが付かない理由をログに残す
#   ⚠️ 2026-11-19 から日本語の判定は「ひらがな・カタカナが 1 文字以上あること」が必須
#      （漢字だけだと中国語と見分けられないため。漢字だけの日本語＝「了解」等には提案が付かない）
#
# 安全設計（翻訳フォロワーと同じ流儀）:
#   - 対象は許可ユーザー本人の投稿だけ。bot / webhook 由来は一切見ない
#     （＝翻訳フォロワーの reply も、自分自身の reply も構造的に対象外＝無限ループしない）
#   - 本文先頭の 💬 マーカーでも二重判定（万一の自己再入ガード）
#   - **`!` で始まる投稿は丸ごとスキップ**。対象部屋は翻訳フォロワーの対象でもあり得るので、
#     そこで打った `!translate off` に英語の言い換え提案が付く事故を防ぐ
#   - 本文をシェル解釈しない（eval なし・JSON は jq -n --arg で組み立てて curl に stdin で渡す）
#   - トークン・本文をログに出さない（長さのみ記録）
#   - 提案は「あれば嬉しい追記」: 生成失敗・パース失敗はログに残してスキップするだけ
#     （利用者への「失敗しました」返信は出さない＝無意識の評価軸を守る）
#   - umask 077 ＝このスクリプトが作るファイルは常に所有者専用
set -u
umask 077

# launchd 下では PATH が最小なので homebrew を明示（Apple Silicon と Intel の両方のパス）
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
# launchd 下は locale 未設定（C ロケール）になり日本語の文字数計算やパターン照合が
# バイト単位になってしまうため、UTF-8 を明示する
export LANG="${LANG:-en_US.UTF-8}"

SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
API="https://discord.com/api/v10"

MARKER="💬"          # フォロワー投稿の先頭マーカー（翻訳フォロワーの 📝 と形で区別できるものを選ぶ）
CHUNK_MAX=1900       # 1 投稿あたりの分割上限（Discord 上限 2000 字にマーカー分の余裕を持たせる）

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

ROOMS="${BRIDGE_PHRASE_ROOMS:-}"
if [ -z "$ROOMS" ]; then
    log "対象部屋がありません（conf に BRIDGE_PHRASE_ROOMS=\"<部屋名>=<チャンネルID> ...\" を書いてください）"
    exit 1
fi

# ⚠️ このフォロワーは「本人の投稿だけを見る」のが存在意義なので、許可ユーザーが未設定なら
#    起動自体を止める（fail closed）。翻訳フォロワーはコマンド機能だけ無効化すれば済むが、
#    こちらは未設定のまま動かすと「誰の投稿を対象にするか」が決まらない
ALLOWED_USER_ID="${BRIDGE_ALLOWED_USER_ID:-}"
if [ -z "$ALLOWED_USER_ID" ]; then
    log "BRIDGE_ALLOWED_USER_ID が未設定です（本人の投稿だけを対象にする設計のため起動できません）"
    exit 1
fi

MODEL="${BRIDGE_PHRASE_MODEL:-gemma4:e4b}"
OLLAMA_URL="${BRIDGE_PHRASE_URL:-http://localhost:11434}"
POLL="${BRIDGE_PHRASE_INTERVAL:-10}"
SUGGEST_COUNT="${BRIDGE_PHRASE_COUNT:-3}"
MIN_JA_RATIO="${BRIDGE_PHRASE_MIN_JA_RATIO:-0.1}"
MAX_INPUT_CHARS="${BRIDGE_PHRASE_MAX_CHARS:-1000}"
# ⚠️ 2026-09-24 に 60 → 120 へ引き上げた。「各候補は入力全体をカバーする」指示で出力量が
#    実質 3 倍になり、長い投稿では生成に 1 分近くかかり得るため（実測: 267 字の入力で 16 秒）
OLLAMA_TIMEOUT="${BRIDGE_PHRASE_TIMEOUT:-120}"
KEEP_ALIVE="${BRIDGE_PHRASE_KEEP_ALIVE:-30m}"

# 数値であるべきキーは、conf の書き間違いでループやタイムアウトが死なないよう既定値に戻す
case "$POLL" in
    *[!0-9]*|"") POLL=10 ;;
esac
case "$SUGGEST_COUNT" in
    *[!0-9]*|""|0) SUGGEST_COUNT=3 ;;
esac
# 部屋ごとに変えられる数の上限（!phrase count／!phrase zh count）と、中国語の既定数
EN_COUNT_MAX=5
ZH_COUNT_MAX=3
ZH_COUNT_DEFAULT=1
# 今処理している投稿で使う数（process_message が部屋の設定から毎回決める）
COUNT_NOW="$SUGGEST_COUNT"
ZH_COUNT_NOW="$ZH_COUNT_DEFAULT"
case "$MAX_INPUT_CHARS" in
    *[!0-9]*|"") MAX_INPUT_CHARS=1000 ;;
esac
case "$OLLAMA_TIMEOUT" in
    *[!0-9]*|"") OLLAMA_TIMEOUT=120 ;;
esac

# 英語→英語の判定に使う値（!phrase en on の部屋だけで使う）
EN_MIN_LATIN_RATIO="${BRIDGE_PHRASE_EN_MIN_LATIN_RATIO:-0.6}"
EN_MIN_WORDS="${BRIDGE_PHRASE_EN_MIN_WORDS:-3}"
case "$EN_MIN_WORDS" in
    *[!0-9]*|"") EN_MIN_WORDS=3 ;;
esac

# 中国語の読みを付ける Python（pypinyin と opencc-python-reimplemented を入れた venv）
ZH_PYTHON="${BRIDGE_PHRASE_ZH_PYTHON:-$HOME/.local/share/discord-tmux-bridge/zh-venv/bin/python}"
ZH_READING_SCRIPT="$(cd "$(dirname "$0")" && pwd)/zh_reading.py"

# 生成させるトークン数の上限。
# ⚠️ 2026-09-24 に 400 → 1000 へ引き上げた。「各候補は入力全体をカバーする」指示を入れたことで、
#    出力量が実質「英訳 × 候補数」になったため（それ以前は候補ごとに入力の一部しか書いておらず
#    400 で足りていた）。上限に当たると候補が途中で切れるが、切れたことは
#    ollama_generate() が done_reason=length をログに残すので気付ける
NUM_PREDICT="${BRIDGE_PHRASE_NUM_PREDICT:-1000}"
case "$NUM_PREDICT" in
    *[!0-9]*|"") NUM_PREDICT=1000 ;;
esac

# ---- 部屋定義の検証（bridge 本体・翻訳フォロワーと同じ規則）----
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

# API 応答の一時ファイル（終了時に削除）
RESP="$(mktemp)"
OLLAMA_RESP="$(mktemp)"
trap 'rm -f "$RESP" "$OLLAMA_RESP"' EXIT

discord_api() {
    # Discord REST API を呼ぶ共通関数（bridge 本体・翻訳フォロワーと同型）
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
# 対象が人間本人だけなので理屈の上では不要だが、トークンとネットワークの疎通確認を
# 起動時に 1 回済ませておく意味がある（翻訳フォロワーと同じ起動チェック）
SELF_ID=""
code="$(discord_api GET "/users/@me" "")"
if [ "$code" = "200" ]; then
    SELF_ID="$(jq -r '.id // empty' "$RESP")"
fi
if [ -z "$SELF_ID" ]; then
    log "bot 自身の ID を取得できませんでした（HTTP ${code}。トークン・ネットワークを確認してください）"
    exit 1
fi

phrase_guard_skip() {
    # 本文の日本語文字（ひらがな・カタカナ・漢字）比率から「言い換える日本語が入っていない」
    # と判定できるなら 0（真）を返す。翻訳フォロワーの translate_guard_skip() の
    # JA→EN 側（MIN_JA_RATIO）と同じ判定式だけを使う（こちらは JA→EN 専用なので向きの分岐は要らない）。
    # 日本語の技術投稿は ASCII だらけでラテン文字比率では判定できないため、日本語比率 1 本で見る。
    # 比率計算は perl（macOS 標準搭載）で行う＝bash 3.2 に Unicode プロパティ照合が無いため
    # ⚠️ 2026-11-19 追加：ひらがな・カタカナが 1 文字も無ければスキップ（漢字だけ＝中国語の可能性）
    local text="$1" result ratio kana_count
    result="$(printf '%s' "$text" | perl -CS -ne '
        $j += () = /[\p{Hiragana}\p{Katakana}\p{Han}]/g;
        $k += () = /[\p{Hiragana}\p{Katakana}]/g;
        $t += () = /\S/g;
        END { printf "%.3f %d", ($t ? $j / $t : 0), $k }')"
    ratio="${result% *}"
    kana_count="${result#* }"
    if [ "$kana_count" -eq 0 ]; then
        return 0
    fi
    # bash は小数を比較できないので awk で比較する（真なら exit 0）
    awk -v r="$ratio" -v th="$MIN_JA_RATIO" 'BEGIN { exit !(r < th) }'
}

classify_text() {
    # 投稿の書かれ方を 1 語で返す（2026-11-19 ユーザーの要望）
    #   en        英語（ラテン文字比率 ≥ EN_MIN_LATIN_RATIO かつ EN_MIN_WORDS 語以上）→ もっと自然な英語
    #   short_en  英語だが短い（ok thanks 等の相槌）→ 何もしない
    #   zh        中国語らしい（漢字があり、かな・ハングルが無く、英語でもない）→ 英語にする（中国語の欄は付けない）
    #   other     それ以外で文字がある（日本語・漢字だけの日本語・韓国語など）→ 英語にする
    #   none      文字が無い（数字・記号だけ）→ 何もしない
    # 比率計算は perl（bash 3.2 に Unicode プロパティ照合が無いため）
    local text="$1" result latin_ratio word_count kana_count han_count hangul_count letter_count
    result="$(printf '%s' "$text" | perl -CS -ne '
        $l += () = /[A-Za-z]/g;
        $t += () = /\S/g;
        $w += () = /[A-Za-z]+/g;
        $k += () = /[\p{Hiragana}\p{Katakana}]/g;
        $h += () = /\p{Han}/g;
        $g += () = /\p{Hangul}/g;
        $a += () = /\p{L}/g;
        END { printf "%.3f %d %d %d %d %d", ($t ? $l / $t : 0), $w, $k, $h, $g, $a }')"
    set -- $result
    latin_ratio="$1"; word_count="$2"; kana_count="$3"; han_count="$4"; hangul_count="$5"; letter_count="$6"
    if [ "$letter_count" -eq 0 ]; then
        printf 'none'
        return
    fi
    if awk -v r="$latin_ratio" -v th="$EN_MIN_LATIN_RATIO" 'BEGIN { exit !(r >= th) }'; then
        if [ "$word_count" -ge "$EN_MIN_WORDS" ]; then
            printf 'en'
        else
            printf 'short_en'
        fi
        return
    fi
    if [ "$han_count" -gt 0 ] && [ "$kana_count" -eq 0 ] && [ "$hangul_count" -eq 0 ]; then
        printf 'zh'
        return
    fi
    printf 'other'
}

english_guard_pass() {
    # 「英語で書いた投稿」とみなせるなら 0（真）を返す（!phrase en on の部屋だけで呼ぶ）
    #   - ラテン文字（a-z / A-Z）が空白以外の文字の EN_MIN_LATIN_RATIO 以上
    #   - 単語（ラテン文字の連なり）が EN_MIN_WORDS 個以上（"ok" "thanks" 程度の相槌には付けない）
    # 比率計算は phrase_guard_skip() と同じく perl（bash 3.2 に Unicode 照合が無いため）
    local text="$1" result latin_ratio word_count
    result="$(printf '%s' "$text" | perl -CS -ne '
        $l += () = /[A-Za-z]/g;
        $t += () = /\S/g;
        $w += () = /[A-Za-z]+/g;
        END { printf "%.3f %d", ($t ? $l / $t : 0), $w }')"
    latin_ratio="${result% *}"
    word_count="${result#* }"
    if [ "$word_count" -lt "$EN_MIN_WORDS" ]; then
        return 1
    fi
    awk -v r="$latin_ratio" -v th="$EN_MIN_LATIN_RATIO" 'BEGIN { exit !(r >= th) }'
}

strip_code_blocks() {
    # ``` フェンスで囲まれた部分を落として標準出力に返す。
    # コードを LLM に渡すと「コードを英語に言い換える」意味不明な提案が返るため、
    # 生成前に落としておく。日本語比率の判定も落とした後の本文で行う
    local text="$1" line in_fence=0 result=""
    while IFS= read -r line; do
        case "$line" in
            '```'*)
                if [ "$in_fence" = "1" ]; then in_fence=0; else in_fence=1; fi
                continue
                ;;
        esac
        if [ "$in_fence" = "1" ]; then
            continue
        fi
        result="${result}${line}
"
    done <<< "$text"
    printf '%s' "$result"
}

build_prompt() {
    # Ollama に渡すプロンプト全文を標準出力に返す（$1: 本人の日本語投稿）
    # 出力形式を厳しく縛るのは、前置き・番号・説明文が混ざるとパースできないため。
    # 語彙レベルの上限（B2）は 作者の英語学習ルール「AI 出力の語彙レベルは ≈ B2 を上限にする」に合わせる
    #
    # ⚠️ 「各候補は入力全体をカバーすること」の指示は必須（2026-09-24 の実運用 1 回目で判明）。
    #    これが無いと、複数の文を含む投稿で**候補 1 つにつき入力の 1 文ずつ**を訳してしまい、
    #    「同じ内容の 3 通りの言い方」ではなく「投稿を 3 分割した英訳」になる。
    #    ユーザーの目的は語感の比較（何パターンか貰えないと意味がない）なので、ここは精度の話ではなく
    #    機能そのものの話。念のため candidates が同じ内容であることを 2 通りの言い方で念押ししている
    local text="$1"
    cat <<PROMPT_END
You are an English phrasing coach for a Japanese learner (CEFR B1-B2, aiming for B2).
The learner wrote the text below, usually in Japanese, but it may also be Chinese, Korean, or another language.
Rewrite it as natural English that a native speaker would actually say.

Rules:
- Output EXACTLY ${COUNT_NOW} candidates, nothing else.
- Every candidate must express the WHOLE input, from the first sentence to the last.
  If the input has several sentences, every candidate must cover all of them.
- The candidates say the SAME thing; they differ only in tone. Never split the input up
  so that each candidate carries a different part of it.
- Each line must start with "- " followed by the English text only.
- No preamble, no numbering, no explanation, English only, no quotation marks.
- Vary the register: neutral, casual, and polite/formal.
- Keep the vocabulary at CEFR B2 level or below.
- Do not translate word by word; write what a native speaker would actually say.

Input:
${text}
PROMPT_END
}

build_prompt_en() {
    # 英語→英語用のプロンプト（$1: 本人が英語で書いた投稿）
    # 出力形式の縛り（"- " 始まり・前置きなし・全文カバー）は build_prompt() と同じ理由で揃える。
    # 違いは「訳す」でなく「直して自然にする」こと。⚠️ 本人の言いたい中身は変えない
    # （内容を足したり、丁寧すぎる別の文に作り替えたりすると、比べて学ぶ材料にならない）
    local text="$1"
    cat <<PROMPT_END
You are an English phrasing coach for a Japanese learner (CEFR B1-B2, aiming for B2).
The learner wrote the text below in English. It may contain grammar, spelling, or article mistakes,
or sound unnatural. Rewrite it as natural English that a native speaker would actually say.

Rules:
- Output EXACTLY ${COUNT_NOW} candidates, nothing else.
- Fix all grammar, spelling, and article (a / the) mistakes in every candidate.
- Keep the learner's meaning. Do not add new information.
- Every candidate must express the WHOLE input, from the first sentence to the last.
- The candidates say the SAME thing; they differ only in tone.
- Each line must start with "- " followed by the English text only.
- No preamble, no numbering, no explanation, English only, no quotation marks.
- Vary the register: neutral, casual, and polite/formal.
- Keep the vocabulary at CEFR B2 level or below.

Learner's English:
${text}
PROMPT_END
}

build_prompt_zh() {
    # 中国語用のプロンプト（$1: 本人の投稿＝日本語か英語）
    # 1 つだけ出させる（英語の候補 3 つの下に並べるので、中国語まで 3 つだと長すぎる）。
    # ⚠️ 「台湾の繁体字」を強く縛る。簡体字が混ざっても機械で繁体字に戻すのは曖昧
    #    （发→發／髮 など）なので、プロンプト側で防ぐ
    local text="$1"
    cat <<PROMPT_END
You are a Chinese phrasing coach for a Japanese learner who lived in Taiwan.
Rewrite the text below as natural Mandarin Chinese that a Taiwanese native speaker would actually say.
Output EXACTLY ${ZH_COUNT_NOW} version(s). If more than one, they say the SAME thing and differ only in tone (neutral, casual, polite).

Rules:
- Use Traditional Chinese characters as used in Taiwan (繁體中文). Never use Simplified characters.
- Use Taiwanese Mandarin wording (for example 影片 not 视频, 計程車 not 出租车).
- Express the WHOLE input, from the first sentence to the last. Keep the meaning; do not add information.
- Each version is one line that starts with "- " followed by the Chinese text only.
- No pinyin, no zhuyin, no explanation, no Japanese, no English, no quotation marks.

Input:
${text}
PROMPT_END
}

build_zh_block() {
    # 「🀄 中国語なら：」のかたまり（繁体字の文＋ピンイン＋注音）を標準出力に返す。失敗なら 1
    #   $1: 部屋名（ログ用）  $2: メッセージ ID（ログ用）  $3: 本人の投稿（コードブロック除去済み）
    # ⚠️ この関数の stdout はコマンド置換で捕捉されるので、ログは stderr へ出す
    local room="$1" msg_id="$2" text="$3" raw chinese_lines chinese reading has_reader index
    if ! raw="$(ollama_generate "$(build_prompt_zh "$text")")"; then
        log "${room}: 中国語の生成に失敗したため中国語なしで投稿 (msg ${msg_id})" >&2
        return 1
    fi
    if ! chinese_lines="$(extract_candidates "$raw" "$ZH_COUNT_NOW")"; then
        log "${room}: 中国語の行を抽出できなかったため中国語なしで投稿 (msg ${msg_id}, 生出力 ${#raw} 字)" >&2
        return 1
    fi
    has_reader=1
    if [ ! -x "$ZH_PYTHON" ] || [ ! -f "$ZH_READING_SCRIPT" ]; then
        log "${room}: 読みを付ける Python が無いので中国語の文だけ出す (msg ${msg_id}, ZH_PYTHON=${ZH_PYTHON})" >&2
        has_reader=0
    fi
    printf '🀄 中国語なら：'
    index=0
    while IFS= read -r chinese; do
        [ -z "$chinese" ] && continue
        index=$((index + 1))
        # 2 文目からは空行で区切る（文ごとに 文→ピンイン→注音 のまとまりにする）
        if [ "$index" -gt 1 ]; then
            printf '\n'
        fi
        printf '\n%s' "$chinese"
        if [ "$has_reader" = "0" ]; then
            continue
        fi
        if ! reading="$(printf '%s' "$chinese" | "$ZH_PYTHON" -I "$ZH_READING_SCRIPT" 2>/dev/null)"; then
            log "${room}: 読みの生成に失敗したので中国語の文だけ出す (msg ${msg_id}, ${index} 文目)" >&2
            continue
        fi
        # 1 行目＝ピンイン・2 行目＝注音。部屋ごとのオンオフで出す行を選ぶ（両方 off なら漢字だけ）
        if [ ! -f "$(room_reading_disabled_file pinyin "$room")" ]; then
            printf '\n%s' "${reading%%$'\n'*}"
        fi
        if [ ! -f "$(room_reading_disabled_file zhuyin "$room")" ]; then
            printf '\n%s' "${reading#*$'\n'}"
        fi
    done <<< "$chinese_lines"
    return 0
}

ollama_generate() {
    # Ollama の /api/generate を叩き、生成テキストを標準出力に返す（失敗なら 1 を返す）
    #   $1: プロンプト全文
    # ⚠️ ollama run（CLI）ではなく HTTP API を使う理由:
    #    (1) launchd 配下では TTY が無く、対話 REPL 前提の CLI は挙動が読みにくい
    #    (2) curl -m でタイムアウトが素直に効く（macOS には GNU timeout が無い）
    #    (3) keep_alive でモデルを載せたままにできる（実測: コールド 12 秒 → ウォーム 0.3 秒）
    # ⚠️ "think": false は必須。gemma4:e4b は思考モードを持ち、無効化しないと
    #    内部の思考でトークンを使い切って候補が途中で切れる（2026-09-24 実測: 300 トークン全消費で候補 1.5 個）
    # ⚠️ この関数の stdout は生成テキストとしてコマンド置換で捕捉されるため、ログは stderr へ出す
    local prompt="$1"
    local body http_code out
    body="$(jq -n \
        --arg model "$MODEL" \
        --arg prompt "$prompt" \
        --arg keep_alive "$KEEP_ALIVE" \
        --argjson num_predict "$NUM_PREDICT" \
        '{model: $model, prompt: $prompt, stream: false, think: false,
          keep_alive: $keep_alive,
          options: {temperature: 0.7, num_predict: $num_predict}}')"
    http_code="$(printf '%s' "$body" | curl -s -o "$OLLAMA_RESP" -w '%{http_code}' \
        -m "$OLLAMA_TIMEOUT" -X POST \
        -H "Content-Type: application/json" \
        -d @- "$OLLAMA_URL/api/generate")"
    if [ "$http_code" != "200" ]; then
        # curl のタイムアウト・接続失敗は HTTP コード 000 になる
        log "Ollama 呼び出し失敗 HTTP ${http_code}（model=${MODEL} timeout=${OLLAMA_TIMEOUT}s）" >&2
        return 1
    fi
    out="$(jq -r '.response // empty' "$OLLAMA_RESP")"
    if [ -z "$out" ]; then
        log "Ollama の応答が空でした（model=${MODEL}）" >&2
        return 1
    fi
    # 生成予算を使い切って途中で切れた場合はログに残す（捨てはしない＝最後の 1 候補が
    # 欠けるだけで前の候補は使えるため）。⚠️ これが無いと「なぜか候補が 2 個しか出ない」が
    # 静かに起き続ける。BRIDGE_PHRASE_NUM_PREDICT を上げる判断材料になる
    if [ "$(jq -r '.done_reason // empty' "$OLLAMA_RESP")" = "length" ]; then
        log "生成が num_predict=${NUM_PREDICT} の上限に達して途中で切れました（候補が減る可能性・BRIDGE_PHRASE_NUM_PREDICT を上げてください）" >&2
    fi
    printf '%s' "$out"
}

trim_spaces() {
    # 行頭・行末の空白（半角・全角・タブ）を除去する。
    # normalize_command() と違い**連続スペースは潰さない**＝提案文の中身を変えないため
    local s="$1"
    s="${s//$'\t'/ }"
    while [ "${s# }" != "$s" ]; do
        s="${s# }"
    done
    while [ "${s% }" != "$s" ]; do
        s="${s% }"
    done
    printf '%s' "$s"
}

extract_candidates() {
    # LLM の生出力から候補行だけを取り出し、1 行 1 候補で標準出力に返す（$1: 生出力）
    # プロンプトでは "- " 始まりを指示しているが、モデルが "* " や "1. " に崩すことがあるので
    # そのぶんは受け入れる。⚠️ それ以外の行（前置き・説明文）は捨てる＝
    # 「説明が混ざるくらいなら候補が減る方がまし」（評価軸に精度は入れず、読みやすさを優先）
    #   $2: 取り出す最大数（省略時 COUNT_NOW）
    local raw="$1" max_count="${2:-$COUNT_NOW}" line body result="" taken=0
    while IFS= read -r line; do
        line="$(trim_spaces "$line")"
        if [ -z "$line" ]; then
            continue
        fi
        body=""
        case "$line" in
            "- "*)  body="${line#- }" ;;
            "* "*)  body="${line#\* }" ;;
            [0-9]". "*) body="${line#?. }" ;;
            [0-9]") "*) body="${line#?) }" ;;
        esac
        if [ -z "$body" ]; then
            continue
        fi
        body="$(trim_spaces "$body")"
        if [ -z "$body" ]; then
            continue
        fi
        if [ -n "$result" ]; then
            result="${result}
${body}"
        else
            result="$body"
        fi
        taken=$((taken + 1))
        if [ "$taken" -ge "$max_count" ]; then
            break
        fi
    done <<< "$raw"
    if [ -z "$result" ]; then
        return 1
    fi
    printf '%s' "$result"
}

post_reply() {
    # 提案を元投稿への返信（reply）として投稿する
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

post_suggestions() {
    # 候補をマーカー付き・2000 字制限内に分割して投稿する（翻訳フォロワー post_translation と同型）
    #   $1: チャンネル ID  $2: 元メッセージ ID  $3: 候補（1 行 1 候補）
    #   $4: 見出し（省略時「英語で言うなら」。英語→英語は「もっと自然な英語なら」）
    #   $5: 最後に付け足すかたまり（中国語。省略可）。入りきらなければ別の投稿にする
    # 候補は num_predict で頭打ちになるので通常 1 投稿で収まるが、分割は保険として残す
    local channel_id="$1" ref_id="$2" text="$3" label="${4:-英語で言うなら}" extra="${5:-}"
    local chunk="" line piece prefix cont_prefix
    prefix="$MARKER ${label}："
    cont_prefix="$MARKER ${label}（続き）："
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
        if [ -n "$chunk" ] && [ $(( ${#chunk} + ${#line} + 3 )) -gt "$CHUNK_MAX" ]; then
            post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}" || return 1
            prefix="$cont_prefix"
            chunk=""
        fi
        if [ -n "$chunk" ]; then
            chunk="${chunk}
・${line}"
        else
            chunk="・${line}"
        fi
    done <<< "$text"
    if [ -n "$chunk" ] && [ -n "$extra" ] \
        && [ $(( ${#prefix} + ${#chunk} + ${#extra} + 4 )) -le "$CHUNK_MAX" ]; then
        # 中国語が入りきるなら、英語の下に並べて 1 投稿にする
        post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}

${extra}" || return 1
        return 0
    fi
    if [ -n "$chunk" ]; then
        post_reply "$channel_id" "$ref_id" "${prefix}
${chunk}" || return 1
    fi
    if [ -n "$extra" ]; then
        post_reply "$channel_id" "$ref_id" "$MARKER ${extra:0:$CHUNK_MAX}" || return 1
    fi
    return 0
}

normalize_command() {
    # コマンド判定用に本文を正規化する（判定にだけ使い、提案に渡す本文には手を付けない）
    #   - 全角スペース（U+3000）→ 半角スペース
    #   - タブ → 半角スペース、連続スペースを 1 個に、前後の空白を除去
    #   - 全角エクスクラメーション（U+FF01 `！`）→ 半角 `!`
    # ⚠️ 全角スペース対応は必須。日本語 IME で `!phrase off` と打つと単語間が全角になりやすく、
    #    完全一致だけだと「打ったのに無反応・ログにも残らない」という最悪の壊れ方をする
    #    （翻訳フォロワーが 2026-09-18 の実使用 1 回目で踏んだ。docs/buglog.md 参照）
    # ⚠️ 全角 `！` も同じ理由で必須。日本語入力モードのまま打つと `！phrase off` になり、
    #    コマンドにも `!` 始まりのスキップにも当たらず**コマンドがフレーズ提案にかけられる**。
    #    （translate_follower.sh 側にも同じ穴が残っている＝別途対応）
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
    # その部屋の「フレーズ提案 OFF」フラグのパス（!phrase off で作られ、on で消える）
    # ⚠️ フラグが「無効の印」なのは既定 ON を保つため（BRIDGE_PHRASE_ROOMS に書いた時点で
    #    明示的な opt-in なので、フラグ未作成＝ON が自然）。翻訳フォロワーと同じ流儀
    printf '%s' "$SECRETS_DIR/discord_phrase_disabled_$1"
}

room_en_disabled_file() {
    # その部屋の「英語→英語 OFF」フラグのパス（!phrase en off で作られ、on で消える）
    # 日本語→英語の room_disabled_file() と同じく「無効の印」＝フラグ未作成なら ON（既定 ON）
    printf '%s' "$SECRETS_DIR/discord_phrase_en_disabled_$1"
}

room_reading_disabled_file() {
    # 中国語の読みの行の「OFF」フラグのパス（$1: pinyin か zhuyin・$2: 部屋名）＝既定 ON
    printf '%s' "$SECRETS_DIR/discord_phrase_$1_disabled_$2"
}

room_count_file() {
    # その部屋の数の設定ファイルのパス（$1: en か zh・$2: 部屋名）。中身は数字 1 つ
    printf '%s' "$SECRETS_DIR/discord_phrase_$1_count_$2"
}

read_room_count() {
    # その部屋の数を標準出力に返す（$1: en か zh・$2: 部屋名・$3: 既定値・$4: 上限）
    # ファイルが無い・壊れている・範囲外なら既定値（書き間違いで止まらないように）
    local kind="$1" room="$2" default_value="$3" max_value="$4" value
    value="$(cat "$(room_count_file "$kind" "$room")" 2>/dev/null || true)"
    case "$value" in
        *[!0-9]*|"") printf '%s' "$default_value"; return ;;
    esac
    if [ "$value" -lt 1 ] || [ "$value" -gt "$max_value" ]; then
        printf '%s' "$default_value"
        return
    fi
    printf '%s' "$value"
}

room_zh_disabled_file() {
    # その部屋の「中国語 OFF」フラグのパス（!phrase zh off で作られ、on で消える）＝既定 ON
    printf '%s' "$SECRETS_DIR/discord_phrase_zh_disabled_$1"
}

handle_command() {
    # 許可ユーザーの !phrase コマンドを処理する（下の形と一致するものだけ。数の指定は範囲を確かめる）
    #   $1: チャンネル ID  $2: 部屋名  $3: メッセージ ID  $4: 正規化済み本文
    # ⚠️ 未知の ! コマンドには何も返さない（!translate 等が同じ部屋で使われるため、
    #    フォロワーが「不明なコマンド」と言い出すと部屋が騒がしくなる）
    local channel_id="$1" room="$2" msg_id="$3" cmd="$4"
    local flag pair other_name other_flag lines st en_st zh_st py_st zy_st reading_kind
    local count_kind count_value count_max count_name en_n zh_n
    flag="$(room_disabled_file "$room")"
    case "$cmd" in
        "!phrase on")
            rm -f "$flag"
            log "${room}: !phrase on（フレーズ提案を有効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: フレーズ提案 ON（あなたの日本語投稿に英語の言い換えを付けます）"
            ;;
        "!phrase off")
            : > "$flag"
            log "${room}: !phrase off（フレーズ提案を無効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: フレーズ提案 OFF（この部屋だけ提案しません。常駐は継続）"
            ;;
        "!phrase en on")
            rm -f "$(room_en_disabled_file "$room")"
            log "${room}: !phrase en on（英語→英語を有効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 英語→英語 ON（英語で書いた投稿に、もっと自然な英語を付けます）"
            ;;
        "!phrase en off")
            : > "$(room_en_disabled_file "$room")"
            log "${room}: !phrase en off（英語→英語を無効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 英語→英語 OFF（日本語→英語はそのまま）"
            ;;
        "!phrase zh on")
            rm -f "$(room_zh_disabled_file "$room")"
            log "${room}: !phrase zh on（中国語を有効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 中国語 ON（提案の下に繁体字＋ピンイン＋注音を付けます）"
            ;;
        "!phrase zh off")
            : > "$(room_zh_disabled_file "$room")"
            log "${room}: !phrase zh off（中国語を無効化）"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: 中国語 OFF（英語の提案はそのまま）"
            ;;
        "!phrase count "*|"!phrase zh count "*)
            if [ "${cmd#!phrase zh count }" != "$cmd" ]; then
                count_kind="zh"; count_value="${cmd#!phrase zh count }"; count_max="$ZH_COUNT_MAX"; count_name="中国語の文"
            else
                count_kind="en"; count_value="${cmd#!phrase count }"; count_max="$EN_COUNT_MAX"; count_name="英語の提案"
            fi
            case "$count_value" in
                *[!0-9]*|"") count_value=0 ;;
            esac
            if [ "$count_value" -lt 1 ] || [ "$count_value" -gt "$count_max" ]; then
                post_reply "$channel_id" "$msg_id" "$MARKER ${room}: ${count_name}の数は 1〜${count_max} で指定してください"
                return
            fi
            printf '%s' "$count_value" > "$(room_count_file "$count_kind" "$room")"
            log "${room}: ${count_kind} の数を ${count_value} に変更"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: ${count_name}の数を ${count_value} にしました"
            ;;
        "!phrase pinyin on"|"!phrase zhuyin on")
            reading_kind="${cmd#!phrase }"
            reading_kind="${reading_kind% on}"
            rm -f "$(room_reading_disabled_file "$reading_kind" "$room")"
            log "${room}: !phrase ${reading_kind} on"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: ${reading_kind} ON（中国語の下に出します）"
            ;;
        "!phrase pinyin off"|"!phrase zhuyin off")
            reading_kind="${cmd#!phrase }"
            reading_kind="${reading_kind% off}"
            : > "$(room_reading_disabled_file "$reading_kind" "$room")"
            log "${room}: !phrase ${reading_kind} off"
            post_reply "$channel_id" "$msg_id" "$MARKER ${room}: ${reading_kind} OFF（中国語の下に出しません）"
            ;;
        "!phrase")
            # 「今どの部屋が対象か」を 1 回で見たいので、打った部屋だけでなく全部屋を並べる
            log "${room}: !phrase（状態表示）"
            lines=""
            for pair in $ROOMS; do
                other_name="${pair%%=*}"
                other_flag="$(room_disabled_file "$other_name")"
                if [ -f "$other_flag" ]; then st="OFF"; else st="ON"; fi
                if [ -f "$(room_en_disabled_file "$other_name")" ]; then en_st="OFF"; else en_st="ON"; fi
                if [ -f "$(room_zh_disabled_file "$other_name")" ]; then zh_st="OFF"; else zh_st="ON"; fi
                if [ -f "$(room_reading_disabled_file pinyin "$other_name")" ]; then py_st="OFF"; else py_st="ON"; fi
                if [ -f "$(room_reading_disabled_file zhuyin "$other_name")" ]; then zy_st="OFF"; else zy_st="ON"; fi
                en_n="$(read_room_count en "$other_name" "$SUGGEST_COUNT" "$EN_COUNT_MAX")"
                zh_n="$(read_room_count zh "$other_name" "$ZH_COUNT_DEFAULT" "$ZH_COUNT_MAX")"
                lines="${lines}・${other_name}: ${st}（英語→英語 ${en_st}・中国語 ${zh_st}・ピンイン ${py_st}・注音 ${zy_st}・英語 ${en_n} 案・中国語 ${zh_n} 文）
"
            done
            post_reply "$channel_id" "$msg_id" "$MARKER フレーズ提案フォロワーの状態
${lines}設定: model=${MODEL} / poll=${POLL}s / 英語は ${EN_MIN_WORDS} 語以上で英語→英語・それ以外はどの言語でも英語に
切替: !phrase on／off ・ !phrase en on／off ・ !phrase zh on／off ・ !phrase pinyin on／off ・ !phrase zhuyin on／off ・ !phrase count 1〜${EN_COUNT_MAX} ・ !phrase zh count 1〜${ZH_COUNT_MAX}（打った部屋だけに効きます）"
            ;;
    esac
}

process_message() {
    # 本人の投稿 1 通を判定 → 生成 → 投稿する
    #   $1: チャンネル ID  $2: 部屋名（ログ用）  $3: メッセージ ID  $4: 本文
    local channel_id="$1" room="$2" msg_id="$3" content="$4"
    local stripped prompt raw candidates mode label zh_block

    # !phrase off 中の部屋は提案しない（常駐は続けたまま、この部屋だけ黙る）
    # ⚠️ 状態フラグは秘密ディレクトリ配下にあり AI からは読めないので、
    #    「OFF だから静か」なのか「壊れて静か」なのかをログだけで切り分けられるようにする
    if [ -f "$(room_disabled_file "$room")" ]; then
        log "${room}: !phrase off のためスキップ (msg ${msg_id})"
        return
    fi

    # 自己再入ガード（本人の投稿だけを対象にしている時点で bot の reply は入らないが、二重に見る）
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

    # コードブロックを落としてから日本語比率を見る（コードだけの投稿を弾くため）
    stripped="$(strip_code_blocks "$content")"
    if [ -z "$stripped" ]; then
        log "${room}: コードブロックのみの投稿をスキップ (msg ${msg_id})"
        return
    fi
    # この部屋の数の設定（!phrase count／!phrase zh count）を読む
    COUNT_NOW="$(read_room_count en "$room" "$SUGGEST_COUNT" "$EN_COUNT_MAX")"
    ZH_COUNT_NOW="$(read_room_count zh "$room" "$ZH_COUNT_DEFAULT" "$ZH_COUNT_MAX")"

    # 英語→英語か、（どの言語でも）→英語か、何もしないかを決める
    mode="$(classify_text "$stripped")"
    case "$mode" in
        none)
            log "${room}: 文字の無い投稿をスキップ (msg ${msg_id})"
            return ;;
        short_en)
            log "${room}: 短い英語（${EN_MIN_WORDS} 語未満）なのでスキップ (msg ${msg_id})"
            return ;;
        en)
            if [ -f "$(room_en_disabled_file "$room")" ]; then
                log "${room}: 英語の投稿だが英語→英語は OFF のためスキップ (msg ${msg_id})"
                return
            fi ;;
    esac

    if [ "$mode" = "en" ]; then
        prompt="$(build_prompt_en "$stripped")"
        label="もっと自然な英語なら"
    else
        prompt="$(build_prompt "$stripped")"
        label="英語で言うなら"
    fi
    if ! raw="$(ollama_generate "$prompt")"; then
        # 生成失敗 → 提案は「あれば嬉しい追記」なのでスキップするだけ（本線を止めない）
        log "${room}: Ollama 生成に失敗したためスキップ (msg ${msg_id}, ${#content} 字)"
        return
    fi
    if ! candidates="$(extract_candidates "$raw")"; then
        # 前置きや説明だけが返って候補行が 1 つも取れなかった場合。
        # 部屋には何も返さずログだけ残す（失敗通知は無意識の評価軸に反する）
        log "${room}: 候補行を抽出できなかったためスキップ (msg ${msg_id}, 生出力 ${#raw} 字)"
        return
    fi
    zh_block=""
    # 中国語で書いた投稿には中国語の欄を付けない（ユーザーの要望）
    if [ "$mode" != "zh" ] && [ ! -f "$(room_zh_disabled_file "$room")" ]; then
        # 中国語は「あれば嬉しい追記」。失敗しても英語の提案は出す（失敗はログに残る）
        zh_block="$(build_zh_block "$room" "$msg_id" "$stripped")" || zh_block=""
    fi
    if post_suggestions "$channel_id" "$msg_id" "$candidates" "$label" "$zh_block"; then
        log "${room}: フレーズ提案を投稿 (msg ${msg_id}, ${mode}, 原文 ${#content} 字 → 提案 ${#candidates} 字・中国語 ${#zh_block} 字)"
    fi
}

handle_user_message() {
    # 許可ユーザー本人の投稿 1 通を「コマンド／提案対象／対象外」に振り分ける
    #   $1: チャンネル ID  $2: 部屋名  $3: メッセージ ID  $4: 本文
    # ⚠️ 翻訳フォロワーと構造が決定的に違う点: あちらは「コマンド＝人間・翻訳対象＝AI」で
    #    分岐が排他だったが、こちらは**コマンドも提案対象も同じ人間**。
    #    先にコマンド判定して抜けないと、!phrase off に対してフレーズ提案が付く
    local channel_id="$1" room="$2" msg_id="$3" content="$4" cmd
    cmd="$(normalize_command "$content")"
    case "$cmd" in
        "!phrase"|"!phrase on"|"!phrase off"|"!phrase en on"|"!phrase en off"|"!phrase zh on"|"!phrase zh off"\
        |"!phrase pinyin on"|"!phrase pinyin off"|"!phrase zhuyin on"|"!phrase zhuyin off"\
        |"!phrase count "*|"!phrase zh count "*)
            handle_command "$channel_id" "$room" "$msg_id" "$cmd"
            return ;;
    esac
    # ⚠️ 自分のコマンド以外でも `!` 始まりは丸ごとスキップする。
    #    対象部屋は翻訳フォロワーの対象でもあり得るので、そこで打った `!translate off` に
    #    英語の言い換え提案が付く、という間抜けな事故を防ぐ
    case "$cmd" in
        "!"*)
            log "${room}: 他のコマンド投稿をスキップ (msg ${msg_id})"
            return ;;
    esac
    process_message "$channel_id" "$room" "$msg_id" "$content"
}

poll_channel() {
    # 1 つの部屋を 1 回ポーリングして本人の新着投稿を処理する（$1: チャンネル ID、$2: 部屋名）
    local channel_id="$1" room="$2"
    local state_file="$SECRETS_DIR/discord_phrase_last_id_${room}"
    local last_id code msgs line msg_id author_id is_bot is_webhook content wait_s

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
                # 対象＝許可ユーザー本人の投稿だけ。bot / webhook 由来は一切見ない。
                # ⚠️ ここが無限ループ防止の要: 自分の reply も翻訳フォロワーの reply も
                #    bot 投稿なのでこの条件で構造的に除外される
                if [ "$author_id" = "$ALLOWED_USER_ID" ] \
                    && [ "$is_bot" != "true" ] && [ "$is_webhook" != "true" ]; then
                    handle_user_message "$channel_id" "$room" "$msg_id" "$content"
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
    # dry-run: 部屋の直近 N 通を対象判定 → 生成して stdout に表示する（投稿・状態更新なし）
    # ⚠️ 翻訳フォロワーの dry_run_channel をそのまま写すと「AI の投稿でない＝対象外」と
    #    表示して終わる＝**見たい投稿（本人の投稿）が 1 通も検証されないのに緑に見える**。
    #    条件は必ず本人判定に反転させること（HANDOFF に記録された空振り検証の同型）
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
        if [ "$author_id" = "$ALLOWED_USER_ID" ] \
            && [ "$is_bot" != "true" ] && [ "$is_webhook" != "true" ]; then
            handle_user_message "$channel_id" "$room" "$msg_id" "$content"
        else
            echo "（対象外: 本人の投稿ではない）"
        fi
    done <<< "$msgs"
}

# ---- 起動 ----
enabled=""
for pair in $ROOMS; do
    enabled="$enabled ${pair%%=*}(${pair#*=})"
done

if [ "$DRY_RUN" = "1" ]; then
    log "フレーズ提案フォロワー dry-run（部屋:${enabled} / 各 ${DRY_COUNT} 通 / model=${MODEL}）"
    for pair in $ROOMS; do
        dry_run_channel "${pair#*=}" "${pair%%=*}"
    done
    exit 0
fi

log "フレーズ提案フォロワー起動（部屋:${enabled} / poll=${POLL}s / model=${MODEL} / 提案数=${SUGGEST_COUNT} / ON/OFF は !phrase で確認）"

# ---- メインループ ----
while true; do
    for pair in $ROOMS; do
        poll_channel "${pair#*=}" "${pair%%=*}"
    done
    sleep "$POLL"
done
