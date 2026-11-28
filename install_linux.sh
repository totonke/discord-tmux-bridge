#!/bin/bash
# install_linux.sh — Discord ⇄ tmux ブリッジの Linux / Raspberry Pi 用セットアップ一本道
#
# macOS 版（install.sh・launchd）に相当するものを、Linux では systemd の「ユーザーユニット」
# （sudo 不要・自分の権限だけで動く常駐機構）で登録する。夜間リスタート（N4）は対象外＝
# 既存の install_nightly_linux.sh を使うこと（本スクリプトはそちらを兼ねない）。
#
# 使い方:
#   1 回目: ./install_linux.sh   → 前提チェック＋設定ファイル雛形の設置（記入待ちでいったん終了）
#   設定ファイル記入後にもう一度: ./install_linux.sh → 常駐サービスの登録まで完走
#   ./install_linux.sh uninstall → 登録した systemd ユーザーユニットを外す（conf とログは残す）
#
# 何度実行しても安全（冪等）: 既存の設定ファイルは絶対に上書きしない。
# 対話プロンプトは出さない（AI アシスタント経由や自動実行でも固まらない設計。install.sh と同じ流儀）。
set -u
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SECRETS_DIR="${BRIDGE_SECRETS_DIR:-$HOME/.llm-secrets}"
CONF="$SECRETS_DIR/discord_bridge.conf"
UNIT_DIR="$HOME/.config/systemd/user"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
BRIDGE_SCRIPT="$SCRIPT_DIR/scripts/discord_bridge.sh"

say() { echo ""; echo "== $1"; }
run() {
    # 実行するコマンドを見せてから実行する（install.sh / install_nightly_linux.sh と同じ流儀）
    echo "   \$ $*"
    "$@"
}

# ---- 0/8 前提チェック（OS） --------------------------------------------
say "0/8 前提チェック（OS）"
if [ "$(uname -s)" != "Linux" ]; then
    echo "   ❌ ここは Linux 用です（macOS は ./install.sh を使ってください）"
    exit 1
fi
echo "   ✅ Linux を確認しました"

register_service() {
    # systemd ユーザーユニットを確実に反映し直す（$1: ユニット名 [.service 抜き]）
    # 成功したら 0、失敗したら 1 を返す。
    #
    # launchd の bootout/bootstrap と違い、systemd は enable --now がそのまま冪等なので
    # install.sh の register_service() のような「消えるまで待つ」処理は不要。
    # ただしユニットファイルの中身を変えた場合は daemon-reload が必須（conf は変えても
    # 中身は変わらないため、conf だけの変更なら restart のみで反映される＝install.sh の
    # 「conf を後から変更した場合の反映」と同じ位置づけ）。
    local unit="$1"
    run systemctl --user enable --now "$unit.service"
    if systemctl --user is-active --quiet "$unit.service"; then
        return 0
    fi
    return 1
}

# ---- 1/8 uninstall（引数で明示されたときだけ）---------------------------
if [ "${1:-}" = "uninstall" ]; then
    say "アンインストール（サービス停止 → ユニット削除）"
    for unit in discord-bridge discord-translate discord-phrase; do
        if [ -f "$UNIT_DIR/$unit.service" ]; then
            run systemctl --user disable --now "$unit.service" || true
            run rm -f "$UNIT_DIR/$unit.service"
        fi
    done
    run systemctl --user daemon-reload
    echo "   ✅ 外しました（$CONF とログは残しています）"
    exit 0
fi

# ---- 2/8 前提コマンドの確認（tmux / jq / curl）--------------------------
say "2/8 前提コマンドの確認（tmux / jq / curl / systemctl）"
missing=""
for cmd in tmux jq curl systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing="$missing $cmd"
    fi
done
if [ -n "$missing" ]; then
    echo "   ❌ 見つからないコマンド:$missing"
    echo "      → 先にインストールしてください: sudo apt install$missing"
    exit 1
fi
echo "   ✅ すべて揃っています"

# ---- 3/8 秘密ディレクトリと設定ファイル ---------------------------------
say "3/8 設定ファイルの用意"
if [ ! -d "$SECRETS_DIR" ]; then
    run mkdir -p "$SECRETS_DIR"
fi
run chmod 700 "$SECRETS_DIR"
if [ -f "$CONF" ]; then
    echo "   ✅ 既にあります（上書きしません）: $CONF"
else
    run cp "$SCRIPT_DIR/discord_bridge.conf.example" "$CONF"
fi
run chmod 600 "$CONF"

if grep -q '="ここに' "$CONF"; then
    echo ""
    echo "⚠️ 設定ファイルが未記入です。エディタで開いて記入してください:"
    echo "   nano $CONF"
    echo ""
    echo "記入したらもう一度 ./install_linux.sh を実行すると、常駐サービスの登録まで進みます。"
    exit 0
fi
echo "   ✅ 記入済みの設定ファイルを確認しました"

# ---- 4/8 discord-bridge.service の生成・登録 ----------------------------
say "4/8 常駐サービスの登録（systemd ユーザーユニット・discord-bridge）"
mkdir -p "$UNIT_DIR" "$LOG_DIR"
sed -e "s|{{BRIDGE_SCRIPT}}|$BRIDGE_SCRIPT|g" \
    -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
    "$SCRIPT_DIR/systemd/discord-bridge.service.template" > "$UNIT_DIR/discord-bridge.service"
echo "   ✅ 生成しました: $UNIT_DIR/discord-bridge.service"
run systemctl --user daemon-reload
if register_service discord-bridge; then
    echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_bridge.log）"
else
    echo "   ❌ 登録に失敗しました（discord-bridge は停止したままです）"
    echo "      状態確認: systemctl --user status discord-bridge.service"
    echo "      ログ確認: journalctl --user -u discord-bridge.service -n 50"
fi

# ---- 5/8 翻訳フォロワー（conf に BRIDGE_TRANSLATE_ROOMS があれば登録）----
say "5/8 翻訳フォロワー（AI 投稿への日本語直訳 reply）"
if grep -q '^BRIDGE_TRANSLATE_ROOMS=' "$CONF"; then
    if ! command -v trans >/dev/null 2>&1; then
        echo "   ❌ trans コマンドがありません → sudo apt install translate-shell"
        echo "      導入後にもう一度 ./install_linux.sh を実行してください（フォロワーの登録をスキップします）"
    else
        TRANSLATE_SCRIPT="$SCRIPT_DIR/scripts/translate_follower.sh"
        sed -e "s|{{TRANSLATE_SCRIPT}}|$TRANSLATE_SCRIPT|g" \
            -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
            "$SCRIPT_DIR/systemd/discord-translate.service.template" > "$UNIT_DIR/discord-translate.service"
        run systemctl --user daemon-reload
        if register_service discord-translate; then
            echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_translate.log）"
            echo "      投稿前の確認: $TRANSLATE_SCRIPT --dry-run 3"
        else
            echo "   ❌ 登録に失敗しました（discord-translate は停止したままです）"
        fi
    fi
else
    echo "   ⏭  スキップ（入れる場合: conf に BRIDGE_TRANSLATE_ROOMS を書いて再実行）"
    echo "      対象部屋の AI 投稿（英語）に「📝 直訳：」reply を自動で付けます。"
fi

# ---- 6/8 フレーズ提案フォロワー（conf に BRIDGE_PHRASE_ROOMS があれば登録）----
say "6/8 フレーズ提案フォロワー（本人の日本語投稿への英語言い換え reply）"
if grep -q '^BRIDGE_PHRASE_ROOMS=' "$CONF"; then
    if ! command -v ollama >/dev/null 2>&1; then
        echo "   ❌ ollama コマンドがありません → curl -fsSL https://ollama.com/install.sh | sh"
        echo "      導入後にもう一度 ./install_linux.sh を実行してください（フォロワーの登録をスキップします）"
    else
        PHRASE_SCRIPT="$SCRIPT_DIR/scripts/phrase_follower.sh"
        PHRASE_MODEL="$(grep '^BRIDGE_PHRASE_MODEL=' "$CONF" | head -1 | cut -d'"' -f2)"
        if [ -z "$PHRASE_MODEL" ]; then
            PHRASE_MODEL="gemma4:e4b"
        fi
        if ! ollama list 2>/dev/null | grep -q "^${PHRASE_MODEL%%:*}"; then
            echo "   ⚠️ モデル '$PHRASE_MODEL' が見つかりません → ollama pull $PHRASE_MODEL"
            echo "      （登録は続行します。モデルが無い間は提案が出ずログにエラーが残ります）"
            echo "      ⚠️ Pi 4B クラスの実機で $PHRASE_MODEL が実用速度で動くかは未検証（先に手元で試すこと）"
        fi
        sed -e "s|{{PHRASE_SCRIPT}}|$PHRASE_SCRIPT|g" \
            -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
            "$SCRIPT_DIR/systemd/discord-phrase.service.template" > "$UNIT_DIR/discord-phrase.service"
        run systemctl --user daemon-reload
        if register_service discord-phrase; then
            echo "   ✅ 常駐を開始しました（ログ: $LOG_DIR/discord_phrase.log）"
            echo "      投稿前の確認: $PHRASE_SCRIPT --dry-run 3"
        else
            echo "   ❌ 登録に失敗しました（discord-phrase は停止したままです）"
        fi
    fi
else
    echo "   ⏭  スキップ（入れる場合: conf に BRIDGE_PHRASE_ROOMS を書いて再実行）"
    echo "      対象部屋のあなたの日本語投稿に「💬 英語で言うなら：」reply を自動で付けます。"
fi

# ---- 7/8 linger の確認（ヘッドレス運用の必須設定・install_nightly_linux.sh と同じ）----
say "7/8 linger の確認（ヘッドレス運用の必須設定）"
linger="$(loginctl show-user "$USER" --property=Linger 2>/dev/null || echo 'Linger=unknown')"
if [ "$linger" = "Linger=yes" ]; then
    echo "   ✅ linger は有効です（ログアウト中もサービスが動きます）"
else
    echo "   ⚠️ linger が有効になっていません（現在: $linger）"
    echo "      SSH を切ると discord-bridge 等も一緒に止まります。次を 1 回だけ実行してください:"
    echo "      sudo loginctl enable-linger $USER"
fi

# ---- 8/8 仕上げの案内 ----------------------------------------------------
say "8/8 仕上げ（任意）"
cat <<EOF
夜間リスタート（N4・Claude 常駐の毎晩作り直し）を入れる場合は別スクリプトです:
  ./install_nightly_linux.sh

ターミナルから AI セッションを直接触りたい場合は ~/.bashrc に追記すると便利です（自動追記はしません）:

  # --- discord-tmux-bridge ---
  # AI 名（agy / codex の部分）は自分の BRIDGE_ROOMS に合わせて変更
  alias ag='"$SCRIPT_DIR/scripts/ai_session.sh" agy start; tmux attach -t agy'
  alias cx='"$SCRIPT_DIR/scripts/ai_session.sh" codex start; tmux attach -t codex'
  alias bridge-log='tail -f "$LOG_DIR/discord_bridge.log"'

動作確認: Discord の AI 部屋に「!status」と書き込む → ✅ リアクションと状態の返信が来れば成功。
セッションが「停止中」なら「!restart」で起動できます（日常運用は Discord だけで完結します）。
conf を後から変更した場合の反映: systemctl --user restart discord-bridge.service
（翻訳/フレーズフォロワーも同様に discord-translate.service / discord-phrase.service を restart）
EOF
