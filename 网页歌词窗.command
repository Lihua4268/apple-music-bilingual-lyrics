#!/bin/bash
# 双击这个文件：打开网页版歌词窗（可点「置顶浮窗」变成悬浮条）
# 第一次运行会让 macOS 弹一个「允许控制音乐」的授权框，点「允许」即可

cd "$(dirname "$0")" || exit 1

clear
echo "──────────────────────────────────────────────"
echo "  am-lyrics · 网页歌词窗"
echo
echo "  稍后会自动打开浏览器窗口。"
echo "  想让它一直浮在别的窗口上面：点页面下方的「置顶浮窗」"
echo "  （需要用 Edge 或 Chrome 打开，Safari 不行）"
echo
echo "  要关掉：回到这个窗口按 Control + C"
echo "──────────────────────────────────────────────"
echo

./bin/am-lyrics serve
status=$?

echo
if [ "$status" -ne 0 ]; then
  echo "程序退出了（错误码 $status）。"
fi
echo "按 Enter 关闭这个窗口。"
read -r _
