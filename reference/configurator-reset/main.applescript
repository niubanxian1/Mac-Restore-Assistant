-- 牛半仙一键重置助手 - 海峰专用
display notification "正在重置 Configurator..." with title "牛半仙维修店"

-- 1. 杀进程
do shell script "killall 'Apple Configurator' 2>/dev/null || true"

-- 2. 清理缓存
delay 1
do shell script "rm -rf ~/Library/Caches/com.apple.AppleConfigurator* 2>/dev/null || true"
do shell script "rm -rf ~/Library/Application\\ Support/Apple/Apple\\ Configurator* 2>/dev/null || true"

-- 3. USB 重置
do shell script "sudo killall -STOP -c usbd 2>/dev/null || true" with administrator privileges

delay 2

-- 4. 重新打开并置顶
tell application "Apple Configurator" to activate
delay 0.5
tell application "Apple Configurator" to activate

display notification "✅ 已完成：清理缓存 + USB重置 + 重启置顶" with title "牛半仙" sound name "Glass"
