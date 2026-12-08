import AppKit
import Foundation

/// R11.32A3（P1-6 UI）：非阻塞系统选择面板的统一入口。
///
/// 禁止在按钮回调里 `runModal()` 卡死主线程；优先以 sheet 绑定发起窗口，
/// 无可见窗口时回退 `begin`。所有 URL 读取都在 completion 中完成。
@MainActor
enum NonBlockingPanel {
    static func present(
        _ panel: NSOpenPanel,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let window, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    completion(response)
                }
            }
        } else {
            panel.begin { response in
                MainActor.assumeIsolated {
                    completion(response)
                }
            }
        }
    }
}
