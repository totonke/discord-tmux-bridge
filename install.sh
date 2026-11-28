#!/bin/bash
# install.sh — Discord ⇄ tmux ブリッジのセットアップ一本道
#
# 使い方:
#   1 回目: ./install.sh   → 前提チェック＋設定ファイル雛形の設置（記入待ちでいったん終了）
#   設定ファイル記入後にもう一度: ./install.sh → 常駐サービスの登録まで完走
#
# 何度実行しても安全（冪等）: 既存の設定ファイルは絶対に上書きしない。
# 対話プロンプトは出さない（AI アシスタント経由や自動実行でも固まらない設計）。
set -u
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
PLIST_LABEL="com.user.discord_bridge"
PLIST_DEST="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
LOG_DIR="$HOME/Library/Logs"
BRIDGE_SCRIPT="$SCRIPT_DIR/scripts/discord_bridge.sh"

say() { echo ""; echo "== $1"; }
run() {
    # 実行するコマンドを見せてから実行する（何をしたか後から追える）
    echo "   \$ $*"
    "$@"
}

register_service() {
    # launchd ジョブを確実に登録し直す（$1: ラベル、$2: plist のパス）
    # 成功したら 0、最後まで登録できなければ 1 を返す。
    #
    # ⚠️ 単純な「bootout → bootstrap」では駄目（2026-09-24 に実際に踏んだ。docs/buglog.md 参照）:
    #    launchctl bootout は**非同期**で、コマンドが戻った時点ではまだ後始末が終わっていないことがある。
    #    そこへ即座に bootstrap すると "Bootstrap failed: 5: Input/output error" で失敗し、
    #    **bootout だけ効いた＝サービスが落ちたまま**になる。
    #    さらに旧実装は bootstrap の戻り値を見ずに「✅ 常駐を開始しました」を無条件に出していたため、
    #    **利用者から見ると「✅ と出たのに止まっている」**という最悪の壊れ方をした。
    # 対策＝(1) bootout 後にジョブが本当に消えるまで待つ (2) bootstrap を数回まで再試行
    #        (3) 最後に launchctl print で実在を確認してから成否を返す（表示は呼び出し側）
    local label="$1" plist="$2" i
    if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
        run launchctl bootout "gui/$(id -u)/$label"
        # 非同期なので「本当に消えたか」を最大 10 秒待つ
        i=0
        while launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; do
            i=$((i + 1))
            if [ "$i" -ge 10 ]; then
                echo "   ⚠️ bootout 後も $label が残っています（このまま bootstrap を試します）"
                break
            fi
            sleep 1
        done
    fi
    i=0
    while [ "$i" -lt 5 ]; do
        i=$((i + 1))
        if [ "$i" -eq 1 ]; then
            run launchctl bootstrap "gui/$(id -u)" "$plist"
        else
            echo "   ↻ bootstrap 再試行 ($i/5)"
            launchctl bootstrap "gui/$(id -u)" "$plist"
        fi
        # bootstrap の戻り値だけを信じない。実際に登録されたかを print で裏取りする
        if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# ---- 1/8 前提コマンドの確認 ----
say "1/8 前提コマンドの確認（tmux / jq / curl）"
missing=""
for cmd in tmux jq curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing="$missing $cmd"
    fi
done
if [ -n "$missing" ]; then
    echo "   ❌ 見つからないコマンド:$missing"
    echo "   → 先にインストールしてください: brew install$missing"
    exit 1
fi
echo "   ✅ すべて揃っています"

# ---- 2/8 秘密ディレクトリと設定ファイル ----
say "2/8 設定ファイルの用意"
if [ ! -d "$SECRETS_DIR" ]; then
    run mkdir -p "$SECRETS_DIR"
fi
# 権限を毎回矯正: ディレクトリは所有者のみ（700）、conf はトークン入りなので 600
run chmod 700 "$SECRETS_DIR"
if [ -f "$CONF" ]; then
    echo "   ✅ 既にあります（上書きしません）: $CONF"
else
    run cp "$SCRIPT_DIR/discord_bridge.conf.example" "$CONF"
fi
run chmod 600 "$CONF"

# 雛形のまま（プレースホルダが残っている）なら、ここでいったん終了して記入を促す。
# 未記入のまま常駐させると「起動失敗 → KeepAlive が再起動」の空回りループになるため。
if grep -q '="ここに' "$CONF"; then
    echo ""
    echo "⚠️ 設定ファイルが未記入です。エディタで開いて記入してください:"
    echo "   nano $CONF"
    echo ""
    echo "記入したらもう一度 ./install.sh を実行すると、常駐サービスの登録まで進みます。"
    exit 0
fi
echo "   ✅ 記入済みの設定ファイルを確認しました"

# ---- 3/8 launchd 設定ファイル（plist）の生成 ----
say "3/8 launchd 設定ファイル（plist）の生成"
mkdir -p "$HOME/Library/LaunchAgents"
# テンプレートのプレースホルダを実際のパスに置換して設置する
# （sed の区切りを / でなく | にしているのは、パス中の / と衝突させないため）
sed -e "s|{{BRIDGE_SCRIPT}}|$BRIDGE_SCRIPT|g" \
    -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
    "$SCRIPT_DIR/launchd/$PLIST_LABEL.plist.template" > "$PLIST_DEST"
echo "   ✅ 生成しました: $PLIST_DEST"

# ---- 4/8 常駐サービスの（再）登録 ----
say "4/8 常駐サービスの登録（launchd）"
# 既に登録済みなら一度外してから入れ直す（plist の内容変更を確実に反映するため）
if register_service "$PLIST_LABEL" "$PLIST_DEST"; then
    echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_bridge.log）"
else
    echo "   ❌ 登録に失敗しました（$PLIST_LABEL は停止したままです）"
    echo "      手動で: launchctl bootstrap gui/\$(id -u) $PLIST_DEST"
    echo "      状態確認: launchctl list | grep $PLIST_LABEL"
fi

# ---- 5/8 翻訳フォロワー（conf に BRIDGE_TRANSLATE_ROOMS があれば登録）----
say "5/8 翻訳フォロワー（AI 投稿への日本語直訳 reply）"
# conf に対象部屋が書かれていること自体をオプトインとみなす（追加の環境変数は不要）
if grep -q '^BRIDGE_TRANSLATE_ROOMS=' "$CONF"; then
    if ! command -v trans >/dev/null 2>&1; then
        echo "   ❌ trans コマンドがありません → brew install translate-shell"
        echo "      導入後にもう一度 ./install.sh を実行してください（フォロワーの登録をスキップします）"
    else
        TRANSLATE_LABEL="com.user.discord_translate"
        TRANSLATE_DEST="$HOME/Library/LaunchAgents/$TRANSLATE_LABEL.plist"
        TRANSLATE_SCRIPT="$SCRIPT_DIR/scripts/translate_follower.sh"
        sed -e "s|{{TRANSLATE_SCRIPT}}|$TRANSLATE_SCRIPT|g" \
            -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
            "$SCRIPT_DIR/launchd/$TRANSLATE_LABEL.plist.template" > "$TRANSLATE_DEST"
        if register_service "$TRANSLATE_LABEL" "$TRANSLATE_DEST"; then
            echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_translate.log）"
            echo "      投稿前の確認: $TRANSLATE_SCRIPT --dry-run 3"
        else
            echo "   ❌ 登録に失敗しました（$TRANSLATE_LABEL は停止したままです）"
            echo "      手動で: launchctl bootstrap gui/\$(id -u) $TRANSLATE_DEST"
        fi
    fi
else
    echo "   ⏭  スキップ（入れる場合: conf に BRIDGE_TRANSLATE_ROOMS を書いて再実行）"
    echo "      対象部屋の AI 投稿（英語）に「📝 直訳：」reply を自動で付けます。"
fi

# ---- 6/8 フレーズ提案フォロワー（conf に BRIDGE_PHRASE_ROOMS があれば登録）----
say "6/8 フレーズ提案フォロワー（本人の日本語投稿への英語言い換え reply）"
# 翻訳フォロワーと同じく、conf に対象部屋が書かれていること自体をオプトインとみなす。
# ⚠️ 別ジョブにしてあるのは意図的（ローカル LLM の推論が詰まっても翻訳フォロワーを巻き込まない）
if grep -q '^BRIDGE_PHRASE_ROOMS=' "$CONF"; then
    if ! command -v ollama >/dev/null 2>&1; then
        echo "   ❌ ollama コマンドがありません → brew install ollama"
        echo "      導入後にもう一度 ./install.sh を実行してください（フォロワーの登録をスキップします）"
    else
        PHRASE_LABEL="com.user.discord_phrase"
        PHRASE_DEST="$HOME/Library/LaunchAgents/$PHRASE_LABEL.plist"
        PHRASE_SCRIPT="$SCRIPT_DIR/scripts/phrase_follower.sh"
        # モデルが未取得でも登録自体は進める（フォロワー側は生成失敗をログに残してスキップする設計）。
        # ただし気づけないと「静かに何も出ない」になるので、ここで警告だけ出す
        PHRASE_MODEL="$(grep '^BRIDGE_PHRASE_MODEL=' "$CONF" | head -1 | cut -d'"' -f2)"
        if [ -z "$PHRASE_MODEL" ]; then
            PHRASE_MODEL="gemma4:e4b"
        fi
        if ! ollama list 2>/dev/null | grep -q "^${PHRASE_MODEL%%:*}"; then
            echo "   ⚠️ モデル '$PHRASE_MODEL' が見つかりません → ollama pull $PHRASE_MODEL"
            echo "      （登録は続行します。モデルが無い間は提案が出ずログにエラーが残ります）"
        fi
        sed -e "s|{{PHRASE_SCRIPT}}|$PHRASE_SCRIPT|g" \
            -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
            "$SCRIPT_DIR/launchd/$PHRASE_LABEL.plist.template" > "$PHRASE_DEST"
        if register_service "$PHRASE_LABEL" "$PHRASE_DEST"; then
            echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_phrase.log）"
            echo "      投稿前の確認: $PHRASE_SCRIPT --dry-run 3"
        else
            echo "   ❌ 登録に失敗しました（$PHRASE_LABEL は停止したままです）"
            echo "      手動で: launchctl bootstrap gui/\$(id -u) $PHRASE_DEST"
        fi
    fi
else
    echo "   ⏭  スキップ（入れる場合: conf に BRIDGE_PHRASE_ROOMS を書いて再実行）"
    echo "      対象部屋のあなたの日本語投稿に「💬 英語で言うなら：」reply を自動で付けます。"
fi

# ---- 7/8 夜間リスタート（任意・既定では登録しない）----
say "7/8 夜間リスタート（launchd 2 本）"
# 「毎晩セッションを作り直してコンテキスト肥大を洗い流す」仕組み。
# 挙動が大きい（会話が毎朝消える）ので、明示的に希望した人だけが入れる形にする。
# 有効化: INSTALL_NIGHTLY=1 ./install.sh
if [ "${INSTALL_NIGHTLY:-0}" = "1" ]; then
    NIGHTLY_SCRIPT="$SCRIPT_DIR/scripts/nightly_restart.sh"
    for stage in prenotice execute; do
        label="com.user.nightly_restart_$stage"
        dest="$HOME/Library/LaunchAgents/$label.plist"
        sed -e "s|{{NIGHTLY_SCRIPT}}|$NIGHTLY_SCRIPT|g" \
            -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
            "$SCRIPT_DIR/launchd/$label.plist.template" > "$dest"
        if ! register_service "$label" "$dest"; then
            echo "   ❌ $label の登録に失敗しました"
            nightly_failed=1
        fi
    done
    if [ "${nightly_failed:-0}" = "1" ]; then
        echo "   ⚠️ 夜間リスタートは一部しか登録できていません（上の ❌ を確認してください）"
    else
        echo "   ✅ 3:30 予告 / 4:00 実行 を登録しました"
    fi
    echo "   状態確認: $NIGHTLY_SCRIPT status"
else
    echo "   ⏭  スキップ（入れる場合: INSTALL_NIGHTLY=1 ./install.sh）"
    echo "      毎晩 4:00 に常駐 Claude のセッションを作り直します。"
    echo "      引き継ぎが済んでいない夜は自動でスキップされます。"
fi

# ---- 8/8 仕上げの案内 ----
say "8/8 仕上げ（任意）"
cat <<EOF
ターミナルから AI セッションを直接触りたい場合は ~/.zshrc に追記すると便利です（自動追記はしません）:

  # --- discord-tmux-bridge ---
  # AI 名（agy / codex の部分）は自分の BRIDGE_ROOMS に合わせて変更
  alias ag='"$SCRIPT_DIR/scripts/ai_session.sh" agy start; tmux attach -t agy'
  alias cx='"$SCRIPT_DIR/scripts/ai_session.sh" codex start; tmux attach -t codex'
  alias bridge-log='tail -f "$LOG_DIR/discord_bridge.log"'

動作確認: Discord の AI 部屋に「!status」と書き込む → ✅ リアクションと状態の返信が来れば成功。
セッションが「停止中」なら「!restart」で起動できます（日常運用は Discord だけで完結します）。
conf を後から変更した場合の反映: launchctl kickstart -k gui/\$(id -u)/$PLIST_LABEL
EOF
