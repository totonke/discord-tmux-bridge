#!/usr/bin/env python3
# zh_reading.py
# 中国語（繁体字）の文を標準入力で受け取り、ピンイン行と注音行の 2 行を標準出力に返す。
# phrase_follower.sh が「中国語なら」の下に読みを付けるために呼ぶ（2026-11-19 追加）。
#
#   echo "我昨天去銀行了。" | zh-venv/bin/python -I zh_reading.py
#   → wǒ zuótiān qù yínháng le.
#   → ㄨㄛˇ ㄗㄨㄛˊ ㄊㄧㄢ ㄑㄩˋ ㄧㄣˊ ㄏㄤˊ ˙ㄌㄜ。
#
# ⚠️ 読みは LLM（gemma）に作らせない。小さいモデルは注音や多音字を間違えやすいため、
#    熟語単位で読みを決める pypinyin で機械的に付ける。
# ⚠️ pypinyin の熟語辞書は簡体字なので、繁体字のまま通すと多音字が外れる
#    （銀行→yín xíng・睡覺→shuì jué）。いったん簡体字に変換してから読みを取る
#    （表示する本文は繁体字のまま。変換するのは読みを取るための内部だけ）。
# ⚠️ 軽声の印（˙）は、台湾の教科書の書き方に合わせて音節の前に置く（pypinyin は後ろに付ける）。
#
# 必要な部品（venv に入れる。phrase_follower.sh の BRIDGE_PHRASE_ZH_PYTHON で場所を指定）:
#   pypinyin==0.55.0 / opencc-python-reimplemented==0.1.7

import sys

from opencc import OpenCC
from pypinyin import Style, pinyin

NEUTRAL_TONE_MARK = "˙"
# 前の音節にくっつける句読点（前に空白を入れない）
PUNCTUATION = set("，。！？、；：「」『』（）,.!?;:()…—")


def move_neutral_tone_mark(zhuyin_syllable):
    # pypinyin は軽声を「ㄌㄜ˙」と後ろに付けるので、台湾式の「˙ㄌㄜ」に並べ替える
    if zhuyin_syllable.endswith(NEUTRAL_TONE_MARK):
        return NEUTRAL_TONE_MARK + zhuyin_syllable[:-1]
    return zhuyin_syllable


def join_syllables(syllables):
    # 音節を空白でつなぐ。ただし句読点は前の音節にくっつける
    result = ""
    for syllable in syllables:
        if syllable in PUNCTUATION or (len(syllable) > 0 and syllable[0] in PUNCTUATION):
            result = result + syllable
        elif result == "":
            result = syllable
        else:
            result = result + " " + syllable
    return result


def main():
    traditional_text = sys.stdin.read().strip()
    if traditional_text == "":
        return 1
    converter = OpenCC("t2s")
    simplified_text = converter.convert(traditional_text)

    pinyin_syllables = []
    for item in pinyin(simplified_text, style=Style.TONE):
        pinyin_syllables.append(item[0])

    zhuyin_syllables = []
    for item in pinyin(simplified_text, style=Style.BOPOMOFO):
        zhuyin_syllables.append(move_neutral_tone_mark(item[0]))

    print(join_syllables(pinyin_syllables))
    print(join_syllables(zhuyin_syllables))
    return 0


if __name__ == "__main__":
    sys.exit(main())
