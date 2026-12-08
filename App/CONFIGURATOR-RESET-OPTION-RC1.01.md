# Mac Restore Assistant RC 1.01 — Apple Configurator 重置方案

Build: `20261112.2046`

## 本次变更

- 在「设置 → Apple Configurator → 主界面按钮行为」新增三个由用户选择的方案：
  1. 「旧版完整重置 Configurator（最高级别）」：默认选项。
  2. 「清理并重启 Configurator」。
  3. 「仅重新打开 Configurator」。
- 最高级别方案完全复用 Owner 原「重置刷机软件」的命令与顺序：
  - 退出 Apple Configurator。
  - 等待 1 秒。
  - 删除 `~/Library/Caches/com.apple.AppleConfigurator*`。
  - 删除 `~/Library/Application Support/Apple/Apple Configurator*`。
  - 通过 Helper 执行 `killall -STOP -c usbd`。
  - 等待 2 秒。
  - 重新打开并激活 Apple Configurator 两次。
- 用户改选其他方案后，主界面按钮按所选方案执行；修改设置本身不会执行操作。
- 不新增全容器清理、备份流程或额外删除路径。

## 离线验证

- `swift test`：222 项执行，221 通过，1 项既有跳过，0 失败。
- `swift build -c release`：通过。
- 未执行真实 Apple Configurator 清理、USB 重置或设备命令；macOS 26 实机验收由用户执行。
