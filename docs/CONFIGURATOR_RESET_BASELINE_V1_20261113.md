# Apple Configurator 重置基线

日期：2026-11-13  
主机：macOS 27.3 build `26C5035r`，arm64

## 历史脚本

`reference/configurator-reset/main.applescript` 是旧 `重置刷机软件.app` 的只读反编译结果。

脚本 SHA-256：

```text
540801d15a8ecf0d95b204c961b0b4570fc9fb3149dd27ebe8b6fbd18eb54e2c
```

行为顺序：

1. `killall 'Apple Configurator'`
2. 等待 1 秒
3. 删除 `~/Library/Caches/com.apple.AppleConfigurator*`
4. 删除 `~/Library/Application Support/Apple/Apple Configurator*`
5. 以管理员权限执行 `killall -STOP -c usbd`
6. 等待 2 秒
7. 两次激活 Apple Configurator
8. 通知“清理缓存 + USB重置 + 重启置顶”已完成

## 当前主机只读盘点

存在：

- `~/Library/Containers/com.apple.configurator.ui`
- `~/Library/Containers/com.apple.configurator.ui/Data/Library/Caches`（当前为空）
- `~/Library/Containers/com.apple.configurator.ui/Data/Library/Application Support`（当前为空）

不存在：

- `~/Library/Caches/com.apple.configurator.ui`
- `~/Library/Application Support/Apple/Apple Configurator`
- `~/Library/Application Support/Apple/Apple Configurator 2`
- `~/Library/Caches/com.apple.AppleConfigurator*`
- `~/Library/Application Support/Apple/Apple Configurator*`

本轮没有读取文件内容，没有复制或删除用户数据。

## 1.0.4 实现差异

1. `ConfiguratorQuickReset` 把历史脚本逐字实现为旧通配删除和 Helper `resetUsbd`。
2. `ConfiguratorResetModel` 另有精确容器路径模型，但与默认主按钮行为分离。
3. 两个模型都会退出并重新打开 Configurator，但成功判定、无匹配报告和置前验证不一致。
4. 历史脚本的 `|| true` 会掩盖退出、删除和 USB 步骤失败。
5. 历史脚本冻结 `usbd` 后没有恢复步骤，不能照搬。

## 1.0.5 决策

- 历史脚本只作为顺序和用户意图参照。
- 不执行通配 `rm -rf`。
- 不调用 `SIGSTOP usbd`。
- 不调用 Helper `resetUsbd`。
- Caches 可按精确路径清理。
- Application Support 默认保留；只有用户明确勾选时才处理，且必须先复制到带时间戳的备份目录。
- 每步分别记录成功、失败、无匹配、跳过。
- 退出后等待进程实际消失；打开后确认运行并显式置前。
- 本轮只运行 fake executor 和只读界面检查。

## 未验证

- 没有执行真实退出、删除、备份或重新打开。
- 没有在真实 Configurator 刷机时验证中断风险。
- 没有在 macOS 26 上验证路径。

