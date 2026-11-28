#!/bin/bash
# gdrive_restart_watch.sh — Google Drive の再起動／2 重起動を「痕跡から」検知する（検知専用・kill しない）
#
# 背景（2026-09-25 の実測で設計が変わった）:
#   Drive.app の重複起動は **間欠的に起きて自然解消する**。本体プロセスを数える方式では、
#   その瞬間を見ていないと取り逃がす（同日の朝に居残りが居て、夕方には消えていた）。
#   一方 `crashpad_handler`（Drive のクラッシュ報告係）は **親が死んでも残り、数日分溜まる**。
#   起動時刻がそのまま「Drive が再起動した履歴」になり、
#   **2 本が 1〜2 秒差で並んでいる回＝1 回の再起動で 2 本立ち上がった＝2 重起動の指紋**。
#   だから「本体を数える」のではなく「孤児 crashpad を読む」。
#
# 1 日 1 回で十分な理由: 痕跡が数日残るので取りこぼさない。頻繁に見ても同じ孤児を数え直すだけ。
# ただし孤児が将来 OS 側に回収されると履歴が消えるので、**毎回ログに 1 行残して履歴を自前で持つ**。
#
# 使い方:
#   gdrive_restart_watch.sh              … 人が読む要約を表示（＋ログ追記）
#   gdrive_restart_watch.sh --notable    … 通知に値するときだけ 1 行出力（何も無ければ無出力）
#                                          nightly_restart.sh から呼ぶのはこちら
#
# ⚠️ このスクリプトは macOS 専用（意図的・移植対象外）。「Google Drive.app」というデスクトップアプリ
# の crashpad プロセスを見る仕組みで、Linux 側（Pi 等）は rclone マウントを使っており対応するアプリが
# 存在しない。date/stat の BSD 引数を GNU 用に直しても対象プロセス自体が無いので意味がない。
# nightly_restart.sh 側は既に `[ "$OS_KIND" = "Darwin" ]` で明示的に分岐しており、
# Linux では本スクリプトを呼ばずに素通りする（同ファイル 788 行目）。
set -u

LOG_FILE="${GDRIVE_WATCH_LOG:-$HOME/Library/Logs/gdrive_restart_watch.log}"
STATE_FILE="${GDRIVE_WATCH_STATE:-$HOME/.claude/gdrive-watch-state}"
DRIVE_APP="Google Drive.app/Contents/MacOS"
NEAR_SECONDS=2          # これ以内に 2 本立ち上がっていたら「2 重起動」とみなす
PAIR_MATCH_SECONDS=5    # 本体と同時に立った crashpad を「相方」と判定する幅

MODE="human"
[ "${1:-}" = "--notable" ] && MODE="notable"

# ---- 起動時刻を epoch で取る（macOS の lstart 形式を変換）-------------
start_epoch_of() {
    local pid raw
    pid="$1"
    raw="$(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//')"
    [ -n "$raw" ] || { echo 0; return; }
    date -j -f "%a %b %e %T %Y" "$raw" +%s 2>/dev/null || echo 0
}

# ---- 収集 -------------------------------------------------------------
main_pids="$(pgrep -x "Google Drive" 2>/dev/null || true)"
cp_pids="$(pgrep -f "${DRIVE_APP}/crashpad_handler" 2>/dev/null || true)"

main_count=0
main_starts=""
for pid in $main_pids; do
    main_count=$((main_count + 1))
    main_starts="${main_starts} $(start_epoch_of "$pid")"
done

# 「本体」は argv[0] が同じ "Google Drive" でも、ランチャー親プロセスが
# `--single_process` ワーカーを子として持つ構成だと pgrep -x が親子セットで 2 本と数える
# （2026-10-03 実例：PPID が main_pids 内の別 PID を指すワーカーが同名で見えた）。
# 他の本体の子であるものを除いた「独立起動」数こそが本当の多重起動候補
independent_count=0
for pid in $main_pids; do
    ppid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    is_child_of_main="no"
    for other in $main_pids; do
        [ "$other" = "$pid" ] && continue
        [ "$ppid" = "$other" ] && is_child_of_main="yes"
    done
    [ "$is_child_of_main" = "no" ] && independent_count=$((independent_count + 1))
done

# crashpad の起動 epoch を集める
cp_starts=""
for pid in $cp_pids; do
    e="$(start_epoch_of "$pid")"
    [ "$e" -gt 0 ] && cp_starts="${cp_starts}${e}
"
done
cp_starts="$(printf '%s' "$cp_starts" | grep -v '^$' | sort -n || true)"

cp_total=0
[ -n "$cp_starts" ] && cp_total="$(printf '%s\n' "$cp_starts" | wc -l | tr -d ' ')"

# 生きている本体の「相方」を除いた残り＝孤児
orphans=0
orphan_starts=""
for e in $cp_starts; do
    matched="no"
    for m in $main_starts; do
        diff=$((e - m)); [ "$diff" -lt 0 ] && diff=$((-diff))
        [ "$diff" -le "$PAIR_MATCH_SECONDS" ] && matched="yes"
    done
    if [ "$matched" = "no" ]; then
        orphans=$((orphans + 1))
        orphan_starts="${orphan_starts} ${e}"
    fi
done

# 近接ペア（＝1 回の再起動で 2 本立った回）の数
pairs=0
prev=0
for e in $cp_starts; do
    if [ "$prev" -gt 0 ]; then
        diff=$((e - prev)); [ "$diff" -lt 0 ] && diff=$((-diff))
        [ "$diff" -le "$NEAR_SECONDS" ] && pairs=$((pairs + 1))
    fi
    prev="$e"
done

newest=0
for e in $cp_starts; do [ "$e" -gt "$newest" ] && newest="$e"; done
newest_h="-"
[ "$newest" -gt 0 ] && newest_h="$(date -r "$newest" '+%Y-%m-%d %H:%M:%S')"

# ---- 前回との比較（新しい再起動があったか）---------------------------
prev_orphans=-1
prev_pairs=-1
if [ -f "$STATE_FILE" ]; then
    prev_orphans="$(awk -F'\t' 'NR==1{print $1}' "$STATE_FILE" 2>/dev/null || echo -1)"
    prev_pairs="$(awk -F'\t' 'NR==1{print $2}' "$STATE_FILE" 2>/dev/null || echo -1)"
fi
case "$prev_orphans" in ''|*[!0-9-]*) prev_orphans=-1 ;; esac
case "$prev_pairs"   in ''|*[!0-9-]*) prev_pairs=-1 ;; esac

notable=""
[ "$independent_count" -ge 2 ] && notable="${notable}本体が独立起動で ${independent_count} 本（いま重複している）／"
[ "$prev_orphans" -ge 0 ] && [ "$orphans" -gt "$prev_orphans" ] && \
    notable="${notable}再起動の痕跡が増えた（孤児 ${prev_orphans}→${orphans}）／"
[ "$prev_pairs" -ge 0 ] && [ "$pairs" -gt "$prev_pairs" ] && \
    notable="${notable}2 重起動の指紋が増えた（近接ペア ${prev_pairs}→${pairs}）／"
notable="${notable%／}"

# ---- ログ追記（毎回。孤児が OS に回収されても履歴が残るように）-------
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
printf '%s\tmain=%s\tindependent=%s\tcrashpad=%s\torphans=%s\tpairs=%s\tnewest=%s\tnotable=%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$main_count" "$independent_count" "$cp_total" "$orphans" "$pairs" \
    "$newest_h" "${notable:--}" >> "$LOG_FILE"

# 孤児が増えた夜（または 2 重起動の指紋が増えた夜）だけ、残っている孤児全部の起動時刻も 1 行足す。
# 孤児は Mac／Drive の再起動で消えるので、内訳（いつ・何回・ペアがあったか）が後から追えるように残す。
# 毎晩は書かない（増えた夜だけ）＝ログが膨らまない。
detail_needed="no"
[ "$prev_orphans" -ge 0 ] && [ "$orphans" -gt "$prev_orphans" ] && detail_needed="yes"
[ "$prev_pairs" -ge 0 ] && [ "$pairs" -gt "$prev_pairs" ] && detail_needed="yes"
if [ "$detail_needed" = "yes" ]; then
    orphan_times=""
    for e in $orphan_starts; do
        orphan_times="${orphan_times}$(date -r "$e" '+%Y-%m-%d %H:%M:%S'), "
    done
    orphan_times="${orphan_times%, }"
    printf '%s\tdetail\torphan_starts=%s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "${orphan_times:--}" >> "$LOG_FILE"
fi

mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || true
printf '%s\t%s\t%s\n' "$orphans" "$pairs" "$(date '+%Y-%m-%d %H:%M:%S')" > "$STATE_FILE"

# ---- 出力 -------------------------------------------------------------
if [ "$MODE" = "notable" ]; then
    [ -n "$notable" ] && echo "Drive: ${notable}（孤児 ${orphans}・近接ペア ${pairs}・最新 ${newest_h}）"
    exit 0
fi

echo "Google Drive 再起動ウォッチ（$(date '+%Y-%m-%d %H:%M:%S')）"
if [ "$main_count" -gt "$independent_count" ]; then
    echo "  本体プロセス      : ${main_count} 本（独立起動 ${independent_count} 本・残り $((main_count - independent_count)) 本は他の本体の子ワーカー＝--single_process）$([ "$independent_count" -ge 2 ] && echo '  ← 重複中')"
else
    echo "  本体プロセス      : ${main_count} 本$([ "$independent_count" -ge 2 ] && echo '  ← 重複中')"
fi
echo "  crashpad_handler  : ${cp_total} 本（うち孤児 ${orphans} 本＝過去の再起動の痕跡）"
echo "  2 重起動の指紋    : ${pairs} 組（${NEAR_SECONDS} 秒以内に 2 本立った回）"
echo "  最新の痕跡        : ${newest_h}"
if [ -n "$orphan_starts" ]; then
    echo "  孤児の起動時刻（古い順）:"
    for e in $orphan_starts; do echo "    $(date -r "$e" '+%Y-%m-%d %H:%M:%S')"; done
fi
if [ -n "$notable" ]; then
    echo "  注目            : ${notable}"
else
    echo "  注目            : なし（前回から変化なし）"
fi
echo "  ログ            : ${LOG_FILE}"
