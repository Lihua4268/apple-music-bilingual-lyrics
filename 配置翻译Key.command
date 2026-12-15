#!/bin/bash
# 双击这个文件：把翻译用的 API Key 存起来（只需要做一次）
# Key 可以在 https://platform.deepseek.com 注册后创建

cd "$(dirname "$0")" || exit 1

clear
echo "──────────────────────────────────────────────"
echo "  配置翻译 Key"
echo
echo "  1. 浏览器打开 https://platform.deepseek.com"
echo "  2. 注册 / 登录 → 左边「API keys」→ 创建"
echo "  3. 复制那串 sk- 开头的字符，粘贴到下面"
echo
echo "  （粘贴时屏幕上不会显示，这是正常的）"
echo "──────────────────────────────────────────────"
echo

printf "  请粘贴 API Key 后按 Enter："
read -r -s key
echo
echo

if [ -z "$key" ]; then
  echo "  没有输入，已取消。"
elif [ "${key#sk-}" = "$key" ]; then
  echo "  这看起来不像 sk- 开头的 Key，还是先存下来了。"
  ./bin/am-lyrics config set api_key "$key"
else
  ./bin/am-lyrics config set api_key "$key"
  echo
  echo "  ✓ 已保存。之后歌词会用 DeepSeek 翻译，质量比免费机翻好很多。"
fi

echo
echo "按 Enter 关闭这个窗口。"
read -r _
