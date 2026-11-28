#!/bin/bash
# install_nightly_linux.sh — 夜間リスタートの Linux / Raspberry Pi 用セットアップ（N4）
#
# macOS 版（install.sh の 6/7 段・launchd 2 本）に相当するものを、Linux では
# systemd の「ユーザーユニット」（sudo 不要・自分の権限だけで動く常駐/タイマー機構）
# で登録する。
#
# 使い方:
#   ./install_nightly_linux.sh            → タイマー 2 本（3:30 予告 / 4:00 実行）を登録
#   ./install_nightly_linux.sh uninstall  → 登録を外す（設定 conf とログは残す）
#
# 何度実行しても安全（冪等）。対話プロンプトは出さない。
set -u
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NIGHTLY_SCRIPT="$SCRIPT_DIR/scripts/nightly_restart.sh"
UNIT_DIR="$HOME/.config/systemd/user"
UNITS="nightly-restart-prenotice nightly-restart-execute"

say() { echo ""; echo "== $1"; }
run() {
    # 実行するコマンドを見せてから実行する（何をしたか後から追える。install.sh と同じ流儀）
    echo "   \$ $*"
    "$@"
}

# ---- 0/4 前提チェック --------------------------------------------------
say "0/4 前提チェック"
if [ "$(uname -s)" != "Linux" ]; then
    echo "   ❌ ここは Linux 用です（macOS は INSTALL_NIGHTLY=1 ./install.sh を使ってください）"
    exit 1
fi
missing=""
for cmd in systemctl tmux; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing="$missing $cmd"
    fi
done
if [ -n "$missing" ]; then
    echo "   ❌ 見つからないコマンド:$missing"
    echo "   → 先にインストールしてください: sudo apt install$missing"
    exit 1
fi
echo "   ✅ systemctl / tmux が揃っています"

# ---- uninstall（引数で明示されたときだけ）------------------------------
if [ "${1:-}" = "uninstall" ]; then
    say "アンインストール（タイマー停止 → ユニット削除）"
    for unit in $UNITS; do
        run systemctl --user disable --now "$unit.timer" || true
        run rm -f "$UNIT_DIR/$unit.timer" "$UNIT_DIR/$unit.service"
    done
    run systemctl --user daemon-reload
    echo "   ✅ 外しました（~/.claude/nightly_restart.conf とログは残しています）"
    exit 0
fi

# ---- 1/4 ユニットファイルの生成 -----------------------------------------
say "1/4 systemd ユーザーユニットの生成"
mkdir -p "$UNIT_DIR"
for unit in $UNITS; do
    for kind in service timer; do
        template="$SCRIPT_DIR/systemd/$unit.$kind.template"
        dest="$UNIT_DIR/$unit.$kind"
        # テンプレートのプレースホルダを実際のパスに置換して設置する
        # （sed の区切りを / でなく | にしているのは、パス中の / と衝突させないため）
        sed -e "s|{{NIGHTLY_SCRIPT}}|$NIGHTLY_SCRIPT|g" "$template" > "$dest"
        echo "   ✅ 生成しました: $dest"
    done
done

# ---- 2/4 タイマーの（再）登録 -------------------------------------------
say "2/4 タイマーの登録（3:30 予告 / 4:00 実行）"
run systemctl --user daemon-reload
for unit in $UNITS; do
    # enable --now = 「次回起動時も有効」＋「今すぐタイマー開始」の両方（冪等）
    run systemctl --user enable --now "$unit.timer"
done
echo "   ✅ 登録しました。次回発火の確認: systemctl --user list-timers 'nightly-*'"

# ---- 3/4 linger（ログアウト中もユーザーユニットを動かす設定）の確認 ------
say "3/4 linger の確認（ヘッドレス運用の必須設定）"
# linger が無効だと「そのユーザーがログインしている間」しかユーザーユニットが動かない。
# SSH を切ると tmux も タイマーも止まる＝Pi の 24h 常駐では必ず有効にする
linger="$(loginctl show-user "$USER" --property=Linger 2>/dev/null || echo 'Linger=unknown')"
if [ "$linger" = "Linger=yes" ]; then
    echo "   ✅ linger は有効です（ログアウト中もタイマーが動きます）"
else
    echo "   ⚠️ linger が有効になっていません（現在: $linger）"
    echo "   → ログアウト中もタイマーを動かすために、次を 1 回だけ実行してください:"
    echo "      sudo loginctl enable-linger $USER"
fi

# ---- 4/4 仕上げの案内 ---------------------------------------------------
say "4/4 仕上げ（設定と動作確認）"
cat <<EOF
1. 設定ファイル（無ければ既定値で動きますが、Pi では最低 2 点の確認を推奨）:
     cp $SCRIPT_DIR/nightly_restart.conf.example ~/.claude/nightly_restart.conf
   - NIGHTLY_SESSION … Pi 上の Claude 常駐 tmux セッション名に合わせる（既定 claude-discord）
   - Claude の再起動経路 … 既定は systemctl --user restart claude-discord-resident.service。
     常駐のさせ方が違う場合は NIGHTLY_CLAUDE_RESTART_CMD に実コマンドを書く

2. 動作確認（実際には再起動しない安全な確認）:
     $NIGHTLY_SCRIPT status
     $NIGHTLY_SCRIPT execute --dry-run

3. ログ: ~/.local/state/nightly_restart.log（スキップした夜も理由が残る）
EOF
