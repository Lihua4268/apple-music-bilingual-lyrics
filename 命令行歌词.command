#!/bin/bash
# 双击这个文件：在终端里显示中日双语歌词
# （第一次运行会让 macOS 弹一个「允许控制音乐」的授权框，点「允许」即可）

cd "$(dirname "$0")" || exit 1

if ! command -v ruby >/dev/null 2>&1; then
  echo "这台 Mac 上没有找到 ruby，没法运行。"
  echo "按 Enter 关闭。"
  read -r _
  exit 1
fi

clear
echo "──────────────────────────────────────────────"
echo "  am-lyrics · 中日双语歌词"
echo
echo "  请先在「音乐」App 里放一首日语歌。"
echo "  停止看歌词：按 Control + C，然后关掉这个窗口。"
echo "──────────────────────────────────────────────"
echo

./bin/am-lyrics sync
status=$?

echo
if [ "$status" -ne 0 ]; then
  echo "歌词程序退出了（错误码 $status）。"
  echo "如果想检查哪里有问题，关掉窗口后双击「检查环境.command」。"
fi
echo "按 Enter 关闭这个窗口。"
read -r _
