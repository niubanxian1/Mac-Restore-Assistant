import Foundation

/// Small presentation-only translator for dynamic strings that are not
/// SwiftUI LocalizedStringKey literals. Static literals use Localizable.strings.
enum L10n {
    static func code() -> String {
        let saved = UserDefaults.standard.string(forKey: "ui.languageMode") ?? "zh-Hans"
        return ["zh-Hans", "zh-Hant", "en", "ja", "ko"].contains(saved) ? saved : "zh-Hans"
    }

    static func t(_ source: String) -> String {
        let code = code()
        if code == "zh-Hans" { return source }
        // UI-1：左栏遥测与状态药丸新增的少量文案（四语齐备）。
        let ui1Copy: [String: [String: String]] = [
            "未获取": [
                "zh-Hant": "未取得",
                "en": "Not available",
                "ja": "未取得",
                "ko": "가져오지 못함",
            ],
            "正常": [
                "zh-Hant": "狀態正常",
                "en": "Normal",
                "ja": "正常稼働",
                "ko": "정상",
            ],
            "端口遥测": [
                "zh-Hant": "連接埠遙測",
                "en": "Port telemetry",
                "ja": "ポートテレメトリ",
                "ko": "포트 텔레메트리",
            ],
            "只读": [
                "zh-Hant": "唯讀",
                "en": "Read-only",
                "ja": "読み取り専用",
                "ko": "읽기 전용",
            ],
        ]
        if let localized = ui1Copy[source]?[code] { return localized }

        // R11/v2.0.0: About, external prewarm, update/signing and state UI.
        let r11Copy: [String: [String: String]] = [
            "检查更新": ["zh-Hant": "檢查更新", "en": "Check for updates", "ja": "アップデートを確認", "ko": "업데이트 확인"],
            "不定时更新 · 前往迅维网查看": ["zh-Hant": "不定期更新 · 前往迅維網查看", "en": "Updates · ChinaFix", "ja": "不定期更新 · ChinaFix", "ko": "비정기 업데이트 · ChinaFix"],
            "百度网盘下载": ["zh-Hant": "百度網盤下載", "en": "Baidu Pan download", "ja": "Baidu Pan ダウンロード", "ko": "바이두 클라우드 다운로드"],
            "复制关键词：牛半仙Mac维修辅助工具": ["zh-Hant": "複製關鍵詞：牛半仙Mac維修輔助工具", "en": "Copy keyword: Mac Restore Assistant", "ja": "キーワードをコピー：Mac Restore Assistant", "ko": "키워드 복사: Mac Restore Assistant"],
            "已复制关键词": ["zh-Hant": "已複製關鍵詞", "en": "Keyword copied", "ja": "キーワードをコピーしました", "ko": "키워드가 복사되었습니다"],
            "外部预热盘": ["zh-Hant": "外部預熱碟", "en": "External prewarm disk", "ja": "外部プリウォームディスク", "ko": "외부 예열 디스크"],
            "启用外部预热盘": ["zh-Hant": "啟用外部預熱碟", "en": "Enable external prewarm disk", "ja": "外部プリウォームディスクを有効化", "ko": "외부 예열 디스크 사용"],
            "选择外置 Thunderbolt SSD 目录（仅 APFS / HFS+）": ["zh-Hant": "選擇外接 Thunderbolt SSD 目錄（僅 APFS / HFS+）", "en": "Choose an external Thunderbolt SSD folder (APFS / HFS+ only)", "ja": "外付け Thunderbolt SSD フォルダを選択（APFS / HFS+ のみ）", "ko": "외장 Thunderbolt SSD 폴더 선택(APFS / HFS+만)"],
            "选择目录": ["zh-Hant": "選擇目錄", "en": "Choose folder", "ja": "フォルダを選択", "ko": "폴더 선택"],
            "文件系统受限：仅允许 APFS / HFS+，已拦截 exFAT / FAT32。": ["zh-Hant": "檔案系統受限：僅允許 APFS / HFS+，已攔截 exFAT / FAT32。", "en": "Filesystem restricted: APFS / HFS+ only; exFAT / FAT32 rejected.", "ja": "ファイルシステム制限：APFS / HFS+ のみ。exFAT / FAT32 は拒否します。", "ko": "파일 시스템 제한: APFS / HFS+만 허용, exFAT / FAT32 차단."],
            "强制纯 cfgutil 应急模式": ["zh-Hant": "強制純 cfgutil 應急模式", "en": "Force official cfgutil emergency mode", "ja": "公式 cfgutil 強制モード", "ko": "공식 cfgutil 강제 모드"],
            "开启后禁用私有 MobileDevice 预热通道；Revive/T2 始终走官方 cfgutil。": ["zh-Hant": "開啟後停用私有 MobileDevice 預熱通道；Revive/T2 永遠走官方 cfgutil。", "en": "Disables the private MobileDevice prewarm channel; Revive/T2 always use official cfgutil.", "ja": "プライベート MobileDevice プリウォームを無効化。Revive/T2 は常に公式 cfgutil です。", "ko": "비공개 MobileDevice 예열 채널을 비활성화합니다. Revive/T2는 항상 공식 cfgutil을 사용합니다."],
            "使用": ["zh-Hant": "使用", "en": "Use", "ja": "使用", "ko": "사용"],
            "关闭": ["zh-Hant": "關閉", "en": "Close", "ja": "閉じる", "ko": "닫기"],
            "取消": ["zh-Hant": "取消", "en": "Cancel", "ja": "キャンセル", "ko": "취소"],
            "只做离线检查：不自动刷机、不自动删除文件。": ["zh-Hant": "只做離線檢查：不自動刷機、不自動刪除檔案。", "en": "Offline inspection only: no automatic restore or file deletion.", "ja": "オフライン確認のみ：自動復元やファイル削除は行いません。", "ko": "오프라인 검사만 수행: 자동 복원이나 파일 삭제는 없습니다."],
            "将损坏的固件包移到废纸篓？": ["zh-Hant": "將損壞的韌體包移到垃圾桶？", "en": "Move the damaged firmware package to Trash?", "ja": "破損したファームウェアをゴミ箱へ移動しますか？", "ko": "손상된 펌웨어 패키지를 휴지통으로 이동할까요?"],
            "移到废纸篓": ["zh-Hant": "移到垃圾桶", "en": "Move to Trash", "ja": "ゴミ箱へ移動", "ko": "휴지통으로 이동"],
            "拖入 .ipsw 固件包": ["zh-Hant": "拖入 .ipsw 韌體包", "en": "Drop an .ipsw firmware package", "ja": ".ipsw ファームウェアをドロップ", "ko": ".ipsw 펌웨어를 드롭하세요"],
            "该操作使用系统废纸篓，可恢复；不会直接永久删除。": ["zh-Hant": "此操作使用系統垃圾桶，可復原；不會直接永久刪除。", "en": "Uses the system Trash and is recoverable; no permanent deletion.", "ja": "システムのゴミ箱を使用し復元可能です。完全削除はしません。", "ko": "시스템 휴지통을 사용하며 복구할 수 있습니다. 영구 삭제하지 않습니다."],
            "端口级 DFU 入口": ["zh-Hant": "連接埠級 DFU 入口", "en": "Port-level DFU entry", "ja": "ポート単位の DFU 入口", "ko": "포트별 DFU 진입"],
            "发现新版本：": ["zh-Hant": "發現新版本：", "en": "New version: ", "ja": "新しいバージョン：", "ko": "새 버전: "],
            "检查更新失败（离线时静默）": ["zh-Hant": "檢查更新失敗（離線時靜默）", "en": "Update check unavailable (silent offline)", "ja": "更新確認に失敗（オフライン時は静默）", "ko": "업데이트 확인 실패(오프라인 시 조용히)"],
            "主板排查规则": ["zh-Hant": "主機板排查規則", "en": "Board diagnostic rules", "ja": "ボード診断ルール", "ko": "보드 진단 규칙"],
            "条规则": ["zh-Hant": "條規則", "en": "rules", "ja": "件のルール", "ko": "개 규칙"],
            "暂无命中规则；完整诊断结束后可查看排查建议。": ["zh-Hant": "暫無命中規則；完整診斷結束後可查看排查建議。", "en": "No rule hit yet; recommendations appear after diagnosis.", "ja": "一致するルールはありません。診断後に提案を表示します。", "ko": "일치하는 규칙이 없습니다. 진단 후 권장 사항을 표시합니다."],
            "未选择": ["zh-Hant": "未選擇", "en": "Not selected", "ja": "未選択", "ko": "선택 안 됨"],
            "已回退官方 cfgutil：": ["zh-Hant": "已回退官方 cfgutil：", "en": "Fell back to official cfgutil: ", "ja": "公式 cfgutil にフォールバック：", "ko": "공식 cfgutil로 폴백: "],
            "抹盘 Restore 时自动预热所选固件": ["zh-Hant": "抹盤 Restore 時自動預熱所選韌體", "en": "Auto-prewarm selected firmware before erase Restore", "ja": "消去 Restore 前に選択ファームウェアを自動プリウォーム", "ko": "지우기 Restore 전 선택 펌웨어 자동 예열"],
            "默认关闭；仅对 M 系列抹盘 Restore 生效，Revive 与 T2 绝不触发。": ["zh-Hant": "預設關閉；僅對 M 系列抹盤 Restore 生效，Revive 與 T2 絕不觸發。", "en": "Off by default; M-series erase Restore only, never Revive/T2.", "ja": "既定はオフ。M シリーズ消去 Restore のみで Revive/T2 は対象外です。", "ko": "기본 꺼짐; M 시리즈 지우기 Restore에만 적용되며 Revive/T2는 제외됩니다."],
            "预热此固件": ["zh-Hant": "預熱此韌體", "en": "Prewarm this firmware", "ja": "このファームウェアをプリウォーム", "ko": "이 펌웨어 예열"],
            "释放预热缓存": ["zh-Hant": "釋放預熱快取", "en": "Release prewarm cache", "ja": "プリウォームを解放", "ko": "예열 캐시 해제"],
            "前往系统设置授权（完全磁盘访问）": ["zh-Hant": "前往系統設定授權（完全磁碟存取）", "en": "Open Full Disk Access settings", "ja": "フルディスクアクセス設定を開く", "ko": "전체 디스크 접근 설정 열기"],
            "重启 MRA 以生效": ["zh-Hant": "重新啟動 MRA 以生效", "en": "Relaunch MRA to apply", "ja": "MRA を再起動して反映", "ko": "MRA 재시작 후 적용"],
            "权限受限：请在系统设置中授予完全磁盘访问权限。": ["zh-Hant": "權限受限：請在系統設定中授予完全磁碟存取權限。", "en": "Permission limited: grant Full Disk Access in System Settings.", "ja": "権限不足：システム設定でフルディスクアクセスを許可してください。", "ko": "권한 제한: 시스템 설정에서 전체 디스크 접근을 허용하세요."],
            "一键清理残留": ["zh-Hant": "一鍵清理殘留", "en": "Clean residue", "ja": "残留を一括削除", "ko": "잔여물 일괄 정리"],
            "请先授予完全磁盘访问权限；当前没有可删除的临时残留。": ["zh-Hant": "請先授予完全磁碟存取權限；目前沒有可刪除的暫存殘留。", "en": "Grant Full Disk Access first; no removable residue now.", "ja": "先にフルディスクアクセスを許可してください。削除可能な残留はありません。", "ko": "먼저 전체 디스크 접근을 허용하세요. 삭제 가능한 잔여물이 없습니다."],
            "当前没有可删除的 Configurator 临时残留。": ["zh-Hant": "目前沒有可刪除的 Configurator 暫存殘留。", "en": "No removable Configurator residue.", "ja": "削除可能な Configurator 残留はありません。", "ko": "삭제 가능한 Configurator 잔여물이 없습니다."],
            "请先退出 Apple Configurator / 相关进程：": ["zh-Hant": "請先結束 Apple Configurator / 相關程序：", "en": "Quit Apple Configurator / related processes: ", "ja": "Apple Configurator / 関連プロセスを終了してください：", "ko": "Apple Configurator / 관련 프로세스를 종료하세요: "],
            "请先结束当前刷机/诊断操作：": ["zh-Hant": "請先結束目前刷機/診斷操作：", "en": "Finish the current restore/diagnostic operation: ", "ja": "現在の復元/診断操作を終了してください：", "ko": "현재 복원/진단 작업을 먼저 종료하세요: "],
        ]
        if let localized = r11Copy[source]?[code] { return localized }
        let r9bCopy: [String: [String: String]] = [
            "刷机缓存与安全清理": [
                "zh-Hant": "重新整理暫存與安全清理",
                "en": "Restore cache & safe cleanup",
                "ja": "復元キャッシュと安全なクリーンアップ",
                "ko": "복원 캐시 및 안전 정리",
            ],
            "重新扫描": [
                "zh-Hant": "重新掃描",
                "en": "Rescan",
                "ja": "再スキャン",
                "ko": "다시 스캔",
            ],
            "候选：": [
                "zh-Hant": "候選：",
                "en": "Candidates: ",
                "ja": "候補：",
                "ko": "후보: ",
            ],
            " 项 · 大小：": [
                "zh-Hant": " 項 · 大小：",
                "en": " items · Size: ",
                "ja": " 件 · サイズ：",
                "ko": " 항목 · 크기: ",
            ],
            "已拒绝：": [
                "zh-Hant": "已拒絕：",
                "en": "Rejected: ",
                "ja": "拒否: ",
                "ko": "거부됨: ",
            ],
            " 项（非白名单/符号链接/异属主/冷却中/状态未知）": [
                "zh-Hant": " 項（非白名單/符號連結/異屬主/冷卻中/狀態未知）",
                "en": " items (not whitelisted / symlink / foreign owner / cooling / unknown)",
                "ja": " 件（非ホワイトリスト/シンボリックリンク/別所有者/クールダウン中/不明）",
                "ko": " 항목(비화이트리스트/심볼릭 링크/타인 소유/쿨다운/알 수 없음)",
            ],
            "部分候选无法确认冷却状态（遍历上限/预算/读取失败），已按不可删除处理。": [
                "zh-Hant": "部分候選無法確認冷卻狀態（遍歷上限/預算/讀取失敗），已按不可刪除處理。",
                "en": "Some candidates have unknown cooling state (traversal limit/budget/read failure); deletion refused.",
                "ja": "一部候補はクールダウン状態を確認できません（走査上限/予算/読み取り失敗）。削除しません。",
                "ko": "일부 후보의 쿨다운 상태를 확인할 수 없습니다(순회 한도/예산/읽기 실패). 삭제하지 않습니다.",
            ],
            "永久删除候选缓存…": [
                "zh-Hant": "永久刪除候選快取…",
                "en": "Permanently delete candidate caches…",
                "ja": "候補キャッシュを完全削除…",
                "ko": "후보 캐시 영구 삭제…",
            ],
            "永久删除": [
                "zh-Hant": "永久刪除",
                "en": "Permanently delete",
                "ja": "完全に削除",
                "ko": "영구 삭제",
            ],
            "确认永久删除这些刷机缓存？": [
                "zh-Hant": "確認永久刪除這些刷機快取？",
                "en": "Permanently delete these restore caches?",
                "ja": "これらの復元キャッシュを完全削除しますか？",
                "ko": "이 복원 캐시를 영구 삭제할까요?",
            ],
            "没有候选。": [
                "zh-Hant": "沒有候選。",
                "en": "No candidates.",
                "ja": "候補はありません。",
                "ko": "후보가 없습니다.",
            ],
            "等待扫描…": [
                "zh-Hant": "等待掃描…",
                "en": "Waiting to scan…",
                "ja": "スキャン待機中…",
                "ko": "스캔 대기 중…",
            ],
            "已扫描": [
                "zh-Hant": "已掃描",
                "en": "Scanned",
                "ja": "スキャン済み",
                "ko": "스캔됨",
            ],
            "无残留（目录不存在）": [
                "zh-Hant": "無殘留（目錄不存在）",
                "en": "No leftovers (directory missing)",
                "ja": "残留なし（ディレクトリなし）",
                "ko": "잔여 없음(디렉터리 없음)",
            ],
            "权限受限": [
                "zh-Hant": "權限受限",
                "en": "Permission limited",
                "ja": "権限制限",
                "ko": "권한 제한",
            ],
            "父目录是符号链接（拒绝）": [
                "zh-Hant": "父目錄是符號連結（拒絕）",
                "en": "Parent is a symlink (refused)",
                "ja": "親ディレクトリはシンボリックリンク（拒否）",
                "ko": "상위 디렉터리가 심볼릭 링크(거부)",
            ],
            "不是目录（拒绝）": [
                "zh-Hant": "不是目錄（拒絕）",
                "en": "Not a directory (refused)",
                "ja": "ディレクトリではありません（拒否）",
                "ko": "디렉터리 아님(거부)",
            ],
            "扫描失败": [
                "zh-Hant": "掃描失敗",
                "en": "Scan failed",
                "ja": "スキャン失敗",
                "ko": "스캔 실패",
            ],
            "进程门禁：无 Configurator/cfgutil/MobileDeviceUpdater/XPC DeviceService/AMRestore 活跃进程。": [
                "zh-Hant": "程序閘門：無 Configurator/cfgutil/MobileDeviceUpdater/XPC DeviceService/AMRestore 活躍程序。",
                "en": "Process gate: no Configurator/cfgutil/MobileDeviceUpdater/XPC DeviceService/AMRestore running.",
                "ja": "プロセスゲート：Configurator/cfgutil/MobileDeviceUpdater/XPC DeviceService/AMRestore は動作していません。",
                "ko": "프로세스 게이트: Configurator/cfgutil/MobileDeviceUpdater/XPC DeviceService/AMRestore 실행 없음.",
            ],
            "进程门禁：锁定，活跃进程：": [
                "zh-Hant": "程序閘門：鎖定，活躍程序：",
                "en": "Process gate: locked; active: ",
                "ja": "プロセスゲート：ロック中、稼働中：",
                "ko": "프로세스 게이트: 잠김, 실행 중: ",
            ],
            "进程门禁：无法确认；已按保守策略禁用删除。": [
                "zh-Hant": "程序閘門：無法確認；已按保守策略停用刪除。",
                "en": "Process gate: unknown; deletion disabled conservatively.",
                "ja": "プロセスゲート：確認不能。安全側で削除を無効化。",
                "ko": "프로세스 게이트: 확인 불가, 보수적으로 삭제 비활성화.",
            ],
            "操作门禁：App 当前空闲。": [
                "zh-Hant": "操作閘門：App 目前閒置。",
                "en": "Operation gate: App idle.",
                "ja": "操作ゲート：App はアイドル。",
                "ko": "작업 게이트: App 유휴.",
            ],
            "操作门禁：锁定（": [
                "zh-Hant": "操作閘門：鎖定（",
                "en": "Operation gate: locked (",
                "ja": "操作ゲート：ロック中（",
                "ko": "작업 게이트: 잠김(",
            ],
            "）。": [
                "zh-Hant": "）。",
                "en": ").",
                "ja": "）。",
                "ko": ").",
            ],
            "打开完全磁盘访问权限设置": [
                "zh-Hant": "開啟完全磁碟存取權限設定",
                "en": "Open Full Disk Access settings",
                "ja": "フルディスクアクセス設定を開く",
                "ko": "전체 디스크 접근 설정 열기",
            ],
            "已授权但需重启 MRA 才能生效。": [
                "zh-Hant": "已授權但需重新啟動 MRA 才生效。",
                "en": "Access granted, but restart MRA to apply.",
                "ja": "許可済みですが、MRA の再起動が必要です。",
                "ko": "권한 부여됨, MRA 재시작 필요.",
            ],
            "重启 MRA": [
                "zh-Hant": "重新啟動 MRA",
                "en": "Restart MRA",
                "ja": "MRA を再起動",
                "ko": "MRA 재시작",
            ],
            "已删除": [
                "zh-Hant": "已刪除", "en": "Deleted", "ja": "削除済み", "ko": "삭제됨",
            ],
            "已跳过": [
                "zh-Hant": "已跳過", "en": "Skipped", "ja": "スキップ", "ko": "건너뜀",
            ],
            "条": [
                "zh-Hant": "筆", "en": "record(s)", "ja": "件", "ko": "건",
            ],
            "条运行中记录": [
                "zh-Hant": "筆執行中記錄", "en": "running record(s)",
                "ja": "実行中の記録", "ko": "실행 중 기록",
            ],
            "失败": [
                "zh-Hant": "失敗", "en": "Failed", "ja": "失敗", "ko": "실패",
            ],
            "没有可删除的会话记录。": [
                "zh-Hant": "沒有可刪除的會話記錄。", "en": "No deletable session records.",
                "ja": "削除できるセッション記録はありません。", "ko": "삭제할 세션 기록이 없습니다.",
            ],
            "无法枚举深度诊断记录；未删除任何记录。": [
                "zh-Hant": "無法列舉深度診斷記錄；未刪除任何記錄。",
                "en": "Cannot enumerate deep-diagnosis records; nothing deleted.",
                "ja": "詳細診断記録を列挙できません。何も削除していません。",
                "ko": "심층 진단 기록을 열거할 수 없어 삭제하지 않았습니다.",
            ],
            "当前存在活跃进程或恢复操作，已拒绝清理。": [
                "zh-Hant": "目前有活躍程序或回復操作，已拒絕清理。",
                "en": "An active process or restore operation exists; cleanup refused.",
                "ja": "稼働中プロセスまたは復元操作があるため拒否しました。",
                "ko": "활성 프로세스 또는 복원 작업이 있어 정리를 거부했습니다.",
            ],
            "等待偏久": [
                "zh-Hant": "等待偏久",
                "en": "Waiting longer than usual",
                "ja": "待機が長めです",
                "ko": "대기 시간이 깁니다",
            ],
            "，最终以结束报错为准": [
                "zh-Hant": "，最終以結束報錯為準",
                "en": "; rely on the final error at completion",
                "ja": "。最終的な終了エラーを優先",
                "ko": "; 최종 종료 오류를 기준으로 판단",
            ],
            "正在写入系统镜像": [
                "zh-Hant": "正在寫入系統映像",
                "en": "Writing system image",
                "ja": "システムイメージを書き込み中",
                "ko": "시스템 이미지 쓰는 중",
            ],
            "正在更新固件": [
                "zh-Hant": "正在更新韌體",
                "en": "Updating firmware",
                "ja": "ファームウェアを更新中",
                "ko": "펌웨어 업데이트 중",
            ],
            "已耗时": [
                "zh-Hant": "已耗時",
                "en": "Elapsed",
                "ja": "経過",
                "ko": "경과",
            ],
            "正在解包恢复镜像": [
                "zh-Hant": "正在解包恢復映像",
                "en": "Unpacking restore image",
                "ja": "復元イメージを展開中",
                "ko": "복원 이미지 푸는 중",
            ],
            "正在请求 TSS": [
                "zh-Hant": "正在請求 TSS",
                "en": "Requesting TSS",
                "ja": "TSS を要求中",
                "ko": "TSS 요청 중",
            ],
            "正在收尾恢复": [
                "zh-Hant": "正在收尾恢復",
                "en": "Finalizing restore",
                "ja": "復元を終了処理中",
                "ko": "복원 마무리 중",
            ],
            "恢复完成": [
                "zh-Hant": "恢復完成",
                "en": "Restore completed",
                "ja": "復元完了",
                "ko": "복원 완료",
            ],
            "日志显示完成（待终态确认）": [
                "zh-Hant": "日誌顯示完成（待終態確認）",
                "en": "Log says completed (pending terminal confirmation)",
                "ja": "ログ上は完了（最終状態の確認待ち）",
                "ko": "로그상 완료(최종 상태 확인 대기)",
            ],
            "恢复失败": [
                "zh-Hant": "恢復失敗",
                "en": "Restore failed",
                "ja": "復元失敗",
                "ko": "복원 실패",
            ],
            "恢复已取消": [
                "zh-Hant": "恢復已取消",
                "en": "Restore canceled",
                "ja": "復元キャンセル",
                "ko": "복원 취소됨",
            ],
            "全选": [
                "zh-Hant": "全選",
                "en": "Select all",
                "ja": "すべて選択",
                "ko": "전체 선택",
            ],
            "取消全选": [
                "zh-Hant": "取消全選",
                "en": "Clear selection",
                "ja": "選択解除",
                "ko": "선택 해제",
            ],
            "删除选中": [
                "zh-Hant": "刪除選中",
                "en": "Delete selected",
                "ja": "選択を削除",
                "ko": "선택 삭제",
            ],
            "选择": [
                "zh-Hant": "選擇",
                "en": "Select",
                "ja": "選択",
                "ko": "선택",
            ],
            "备注": [
                "zh-Hant": "備註",
                "en": "Note",
                "ja": "メモ",
                "ko": "메모",
            ],
            "记录备注": [
                "zh-Hant": "記錄備註",
                "en": "Record note",
                "ja": "記録メモ",
                "ko": "기록 메모",
            ],
            "保存备注": [
                "zh-Hant": "儲存備註",
                "en": "Save note",
                "ja": "メモを保存",
                "ko": "메모 저장",
            ],
            "备注已保存；原始证据未修改。": [
                "zh-Hant": "備註已儲存；原始證據未修改。",
                "en": "Note saved; original evidence untouched.",
                "ja": "メモを保存しました。元の証拠は未変更です。",
                "ko": "메모 저장됨; 원본 증거는 변경되지 않았습니다.",
            ],
            "备注保存失败：": [
                "zh-Hant": "備註儲存失敗：",
                "en": "Failed to save note: ",
                "ja": "メモ保存失敗：",
                "ko": "메모 저장 실패: ",
            ],
            "备注仅作为独立 sidecar 保存，不写入原始证据/分享摘要；上限 4 KB。": [
                "zh-Hant": "備註僅作為獨立 sidecar 儲存，不寫入原始證據/分享摘要；上限 4 KB。",
                "en": "The note is a separate sidecar, never written into original evidence/share summaries (max 4 KB).",
                "ja": "メモは独立 sidecar として保存され、元の証拠/共有要約には入りません（最大 4 KB）。",
                "ko": "메모는 별도 sidecar로 저장되며 원본 증거/공유 요약에 들어가지 않습니다(최대 4 KB).",
            ],
            "确认删除选中的深度诊断记录？": [
                "zh-Hant": "確認刪除選中的深度診斷記錄？",
                "en": "Delete the selected deep-diagnosis records?",
                "ja": "選択した詳細診断記録を削除しますか？",
                "ko": "선택한 심층 진단 기록을 삭제할까요?",
            ],
            "移入废纸篓": [
                "zh-Hant": "移入垃圾桶",
                "en": "Move to Trash",
                "ja": "ゴミ箱へ移動",
                "ko": "휴지통으로 이동",
            ],
            "目标路径不可用；不会删除。": [
                "zh-Hant": "目標路徑不可用；不會刪除。",
                "en": "Target path unavailable; nothing deleted.",
                "ja": "対象パスが使用できません。削除しません。",
                "ko": "대상 경로를 사용할 수 없어 삭제하지 않습니다.",
            ],
            "取消": [
                "zh-Hant": "取消",
                "en": "Cancel",
                "ja": "キャンセル",
                "ko": "취소",
            ],
            "删除": [
                "zh-Hant": "刪除",
                "en": "Delete",
                "ja": "削除",
                "ko": "삭제",
            ],
        ]
        if let localized = r9bCopy[source]?[code] { return localized }
        // R8：未归属 DFU、端口启用/折叠与最短状态摘要（四语齐备）。
        let r8Copy: [String: [String: String]] = [
            "隐藏端口有 DFU": [
                "zh-Hant": "隱藏連接埠有 DFU", "en": "Hidden port has DFU",
                "ja": "非表示ポートに DFU", "ko": "숨겨진 포트에 DFU",
            ],
            "启用": [
                "zh-Hant": "啟用", "en": "Enable", "ja": "有効化", "ko": "활성화",
            ],
            "口": [
                "zh-Hant": "埠", "en": "ports", "ja": "ポート", "ko": "포트",
            ],
            "全部启用端口": [
                "zh-Hant": "全部啟用連接埠", "en": "All enabled ports",
                "ja": "有効なポート", "ko": "활성화된 포트",
            ],
            "检测到未归属 DFU / Recovery 设备": [
                "zh-Hant": "偵測到未歸屬 DFU / Recovery 裝置",
                "en": "Unassigned DFU / Recovery device detected",
                "ja": "未割り当ての DFU / Recovery デバイスを検出",
                "ko": "할당되지 않은 DFU / Recovery 기기 감지",
            ],
            "台未自动绑定": [
                "zh-Hant": "台未自動綁定", "en": "not auto-bound",
                "ja": "台は自動バインドされません", "ko": "대는 자동 바인딩되지 않음",
            ],
            "设备观察失败": [
                "zh-Hant": "裝置觀察失敗", "en": "Device observation failed",
                "ja": "デバイス観測に失敗", "ko": "기기 관찰 실패",
            ],
            "打开端口校准": [
                "zh-Hant": "開啟連接埠校正", "en": "Open port calibration",
                "ja": "ポート校正を開く", "ko": "포트 보정 열기",
            ],
            "复制 location": [
                "zh-Hant": "複製 location", "en": "Copy location",
                "ja": "location をコピー", "ko": "location 복사",
            ],
            "前往固件与恢复": [
                "zh-Hant": "前往韌體與回復", "en": "Go to Firmware & Restore",
                "ja": "ファームウェアと復元へ", "ko": "펌웨어 및 복원으로 이동",
            ],
            "端口与设备详情": [
                "zh-Hant": "連接埠與裝置詳情", "en": "Port & device details",
                "ja": "ポートとデバイスの詳細", "ko": "포트 및 기기 세부정보",
            ],
            "查看端口不可用": [
                "zh-Hant": "檢視連接埠不可用", "en": "Viewed port unavailable",
                "ja": "表示中のポートは利用不可", "ko": "보기 포트 사용 불가",
            ],
            "端口未归属（未校准）": [
                "zh-Hant": "連接埠未歸屬（未校正）", "en": "Port not assigned (uncalibrated)",
                "ja": "ポート未割り当て（未校正）", "ko": "포트 미할당(미보정)",
            ],
            "请选择目标": [
                "zh-Hant": "請選擇目標", "en": "Select a target",
                "ja": "ターゲットを選択", "ko": "대상 선택",
            ],
            "未归属": [
                "zh-Hant": "未歸屬", "en": "Unassigned",
                "ja": "未割り当て", "ko": "미할당",
            ],
            "设置 → 端口校准": [
                "zh-Hant": "設定 → 連接埠校正", "en": "Settings → Port calibration",
                "ja": "設定 → ポート校正", "ko": "설정 → 포트 보정",
            ],
            "ECID/CPID/BDID 绑定仍有效；请先确认物理连接，端口映射仅用于工作台关联。": [
                "zh-Hant": "ECID/CPID/BDID 綁定仍有效；請先確認實體連接，連接埠對應僅用於工作台關聯。",
                "en": "ECID/CPID/BDID binding remains valid; verify the physical connection first. Port mapping is only for workbench association.",
                "ja": "ECID/CPID/BDID の紐付けは有効です。先に物理接続を確認してください。ポート対応はワークベンチの関連付け専用です。",
                "ko": "ECID/CPID/BDID 바인딩은 유효합니다. 먼저 물리 연결을 확인하세요. 포트 매핑은 워크벤치 연결에만 사용됩니다.",
            ],
            "从 live 端口填入": [
                "zh-Hant": "從 live 連接埠填入", "en": "Fill from live port",
                "ja": "live ポートから入力", "ko": "live 포트에서 채우기",
            ],
            "预填草稿": [
                "zh-Hant": "預填草稿", "en": "Prefill draft",
                "ja": "下書きに事前入力", "ko": "초안 미리 채우기",
            ],
            "未归属 DFU location 预填": [
                "zh-Hant": "未歸屬 DFU location 預填", "en": "Prefill unassigned DFU location",
                "ja": "未割り当て DFU location を事前入力", "ko": "미할당 DFU location 미리 채우기",
            ],
            "设备观察失败，无法判断未归属 DFU。": [
                "zh-Hant": "裝置觀察失敗，無法判斷未歸屬 DFU。",
                "en": "Device observation failed; cannot determine unassigned DFU.",
                "ja": "デバイス観測に失敗したため、未割り当て DFU を判定できません。",
                "ko": "기기 관찰 실패로 미할당 DFU를 판단할 수 없습니다.",
            ],
            "主机端口读取失败，不能判定校准状态。": [
                "zh-Hant": "主機連接埠讀取失敗，無法判定校正狀態。",
                "en": "Host-port read failed; calibration state cannot be determined.",
                "ja": "ホストポートの読み取りに失敗したため、校正状態を判定できません。",
                "ko": "호스트 포트 읽기 실패로 보정 상태를 판단할 수 없습니다.",
            ],
            "主机端口数据已过期，不能判定校准状态。": [
                "zh-Hant": "主機連接埠資料已過期，無法判定校正狀態。",
                "en": "Host-port data is stale; calibration state cannot be determined.",
                "ja": "ホストポートのデータが古いため、校正状態を判定できません。",
                "ko": "호스트 포트 데이터가 오래되어 보정 상태를 판단할 수 없습니다.",
            ],
            "未识别到主机 AppleHPM 端口。": [
                "zh-Hant": "未識別到主機 AppleHPM 連接埠。",
                "en": "No host AppleHPM ports identified.",
                "ja": "ホスト AppleHPM ポートを認識できません。",
                "ko": "호스트 AppleHPM 포트를 식별하지 못했습니다.",
            ],
            "DFU 设备没有可用的 USB location。": [
                "zh-Hant": "DFU 裝置沒有可用的 USB location。",
                "en": "The DFU device has no usable USB location.",
                "ja": "DFU デバイスに使用可能な USB location がありません。",
                "ko": "DFU 기기에 사용 가능한 USB location이 없습니다.",
            ],
            "校准记录缺少 USB location，无法关联。": [
                "zh-Hant": "校正記錄缺少 USB location，無法關聯。",
                "en": "Calibration record lacks a USB location; association is impossible.",
                "ja": "校正記録に USB location がなく、関連付けできません。",
                "ko": "보정 기록에 USB location이 없어 연결할 수 없습니다.",
            ],
            "当前 USB location 没有端口校准记录。": [
                "zh-Hant": "目前 USB location 沒有連接埠校正記錄。",
                "en": "No port calibration record exists for this USB location.",
                "ja": "この USB location にポート校正記録がありません。",
                "ko": "현재 USB location에 포트 보정 기록이 없습니다.",
            ],
            "校准记录的 RID/控制器/端口号与当前端口不匹配。": [
                "zh-Hant": "校正記錄的 RID/控制器/連接埠號與目前連接埠不符。",
                "en": "The calibration RID/controller/port number does not match the current port.",
                "ja": "校正記録の RID/コントローラ/ポート番号が現在のポートと一致しません。",
                "ko": "보정 기록의 RID/컨트롤러/포트 번호가 현재 포트와 일치하지 않습니다.",
            ],
            "同一 location 命中多个主机端口，归属不唯一。": [
                "zh-Hant": "同一 location 命中多個主機連接埠，歸屬不唯一。",
                "en": "Multiple host ports match the same location; ownership is not unique.",
                "ja": "同じ location に複数のホストポートが一致し、所属を特定できません。",
                "ko": "같은 location에 여러 호스트 포트가 일치해 소유권이 고유하지 않습니다.",
            ],
        ]
        if let localized = r8Copy[source]?[code] { return localized }
        // R9A：模式、T2 联网与页内深度诊断（四语齐备）。
        let r9Copy: [String: [String: String]] = [
            "标准恢复": ["zh-Hant": "標準回復", "en": "Standard restore", "ja": "標準復元", "ko": "표준 복원"],
            "深度诊断": ["zh-Hant": "深度診斷", "en": "Deep diagnosis", "ja": "詳細診断", "ko": "심층 진단"],
            "保资料诊断（Revive）": ["zh-Hant": "保留資料診斷（Revive）", "en": "Keep data (Revive)", "ja": "データ保持 (Revive)", "ko": "데이터 유지 (Revive)"],
            "抹盘诊断（Restore）": ["zh-Hant": "抹除診斷（Restore）", "en": "Erase (Restore)", "ja": "消去 (Restore)", "ko": "지우기 (Restore)"],
            "当前有恢复或诊断会话正在运行": ["zh-Hant": "目前有回復或診斷工作階段正在執行", "en": "A restore or diagnosis session is active", "ja": "復元または診断セッションが実行中です", "ko": "복원 또는 진단 세션이 실행 중입니다"],
            "会话进行中退出会中断操作。请等待会话结束，或先在页内请求停止后再退出。": ["zh-Hant": "工作階段進行中退出會中斷操作。請等待結束，或先在頁內要求停止後再退出。", "en": "Quitting during a session interrupts the operation. Wait for it to finish, or request stop in the page first.", "ja": "セッション中に終了すると操作が中断されます。完了を待つか、ページ内で停止を要求してから終了してください。", "ko": "세션 중 종료하면 작업이 중단됩니다. 완료를 기다리거나 페이지에서 중지를 요청한 뒤 종료하세요."],
            "T2 不支持深度诊断": ["zh-Hant": "T2 不支援深度診斷", "en": "T2 does not support deep diagnosis", "ja": "T2 は詳細診断に対応していません", "ko": "T2는 심층 진단을 지원하지 않습니다"],
            "深度诊断仅适用于 Apple Silicon 机型；T2 请使用标准恢复的联网 Revive/Restore，或手动指定本地 BridgeOS IPSW。": ["zh-Hant": "深度診斷僅適用於 Apple Silicon 機型；T2 請使用標準回復的聯網 Revive/Restore，或手動指定本機 BridgeOS IPSW。", "en": "Deep diagnosis applies only to Apple Silicon. For T2, use standard online Revive/Restore or select a local BridgeOS IPSW manually.", "ja": "詳細診断は Apple Silicon のみ対象です。T2 は標準復元のオンライン Revive/Restore、またはローカル BridgeOS IPSW を指定してください。", "ko": "심층 진단은 Apple Silicon에만 적용됩니다. T2는 표준 복원의 온라인 Revive/Restore 또는 로컬 BridgeOS IPSW를 사용하세요."],
            "联网自动恢复 BridgeOS": ["zh-Hant": "聯網自動回復 BridgeOS", "en": "Online BridgeOS recovery", "ja": "オンライン BridgeOS 復元", "ko": "온라인 BridgeOS 복구"],
            "使用 Apple Configurator 联网恢复 BridgeOS；不会向本工具传入本地 IPSW。": ["zh-Hant": "使用 Apple Configurator 聯網回復 BridgeOS；不會向本工具傳入本機 IPSW。", "en": "Use Apple Configurator to recover BridgeOS online; no local IPSW is passed to this tool.", "ja": "Apple Configurator でオンライン BridgeOS 復元を行います。ローカル IPSW は本ツールに渡しません。", "ko": "Apple Configurator로 온라인 BridgeOS 복구를 수행합니다. 로컬 IPSW는 이 도구에 전달되지 않습니다."],
            "Revive 尝试保留数据；Restore 会抹除内部 SSD 与加密密钥，完成后需联网重装 macOS。": ["zh-Hant": "Revive 嘗試保留資料；Restore 會抹除內部 SSD 與加密金鑰，完成後需聯網重裝 macOS。", "en": "Revive tries to preserve data; Restore erases the internal SSD and encryption keys, and macOS must be reinstalled online afterward.", "ja": "Revive はデータ保持を試みます。Restore は内部 SSD と暗号化キーを消去し、完了後にオンラインで macOS を再インストールする必要があります。", "ko": "Revive는 데이터 보존을 시도합니다. Restore는 내부 SSD와 암호화 키를 지우며 완료 후 온라인으로 macOS를 다시 설치해야 합니다."],
            "联网唤醒 Revive（保留数据）": ["zh-Hant": "聯網喚醒 Revive（保留資料）", "en": "Online Revive (preserve data)", "ja": "オンライン Revive（データ保持）", "ko": "온라인 Revive(데이터 보존)"],
            "联网恢复 Restore（抹除整机）": ["zh-Hant": "聯網回復 Restore（抹除整機）", "en": "Online Restore (erase Mac)", "ja": "オンライン Restore（本体を消去）", "ko": "온라인 Restore(기기 지우기)"],
            "手动指定本地 BridgeOS IPSW…": ["zh-Hant": "手動指定本機 BridgeOS IPSW…", "en": "Choose local BridgeOS IPSW…", "ja": "ローカル BridgeOS IPSW を指定…", "ko": "로컬 BridgeOS IPSW 지정…"],
            "返回联网 BridgeOS": ["zh-Hant": "返回聯網 BridgeOS", "en": "Back to online BridgeOS", "ja": "オンライン BridgeOS に戻る", "ko": "온라인 BridgeOS로 돌아가기"],
            "其他不兼容固件": ["zh-Hant": "其他不相容韌體", "en": "Other incompatible firmware", "ja": "その他の非対応ファームウェア", "ko": "기타 호환되지 않는 펌웨어"],
            "固件详情": ["zh-Hant": "韌體詳情", "en": "Firmware details", "ja": "ファームウェア詳細", "ko": "펌웨어 세부정보"],
            "尚未选择固件": ["zh-Hant": "尚未選擇韌體", "en": "No firmware selected", "ja": "ファームウェア未選択", "ko": "펌웨어가 선택되지 않음"],
            "确认联网唤醒 Revive？": ["zh-Hant": "確認聯網喚醒 Revive？", "en": "Confirm online Revive?", "ja": "オンライン Revive を確認しますか？", "ko": "온라인 Revive를 확인하시겠습니까?"],
            "确认联网恢复 Restore？": ["zh-Hant": "確認聯網回復 Restore？", "en": "Confirm online Restore?", "ja": "オンライン Restore を確認しますか？", "ko": "온라인 Restore를 확인하시겠습니까?"],
            "联网唤醒会尝试保留用户数据，但仍可能因服务器或 BridgeOS 状态失败；本机不执行真机操作。": ["zh-Hant": "聯網喚醒會嘗試保留使用者資料，但仍可能因伺服器或 BridgeOS 狀態失敗；本機不執行實機操作。", "en": "Online Revive attempts to preserve user data but can fail because of server or BridgeOS state; this host does not run a real device operation.", "ja": "オンライン Revive はユーザーデータの保持を試みますが、サーバーや BridgeOS の状態で失敗する場合があります。本機では実機操作を実行しません。", "ko": "온라인 Revive는 사용자 데이터 보존을 시도하지만 서버 또는 BridgeOS 상태로 실패할 수 있습니다. 이 호스트는 실제 기기 작업을 실행하지 않습니다."],
            "联网恢复会抹除目标 Mac 内部 SSD 全部数据并销毁加密密钥，完成后需要联网重装 macOS。此操作不可撤销。": ["zh-Hant": "聯網回復會抹除目標 Mac 內部 SSD 全部資料並銷毀加密金鑰，完成後需要聯網重裝 macOS。此操作不可撤銷。", "en": "Online Restore erases all internal SSD data and destroys encryption keys; macOS must be reinstalled online afterward. This cannot be undone.", "ja": "オンライン Restore は対象 Mac の内部 SSD 全データを消去し暗号化キーを破棄します。完了後にオンラインで macOS を再インストールする必要があり、元に戻せません。", "ko": "온라인 Restore는 대상 Mac의 내부 SSD 전체 데이터를 지우고 암호화 키를 파기합니다. 완료 후 온라인으로 macOS를 다시 설치해야 하며 되돌릴 수 없습니다."],
            "当前有恢复或诊断会话正在运行，已拒绝启动。": ["zh-Hant": "目前有回復或診斷工作階段正在執行，已拒絕啟動。", "en": "A restore or diagnosis session is active; start refused.", "ja": "復元または診断セッションが実行中のため開始を拒否しました。", "ko": "복원 또는 진단 세션이 실행 중이라 시작을 거부했습니다."],
        ]
        if let localized = r9Copy[source]?[code] { return localized }
        // UI-2：统一 A/B Restore 准备态的少量新增文案（四语齐备）。
        let ui2Copy: [String: [String: String]] = [
            "当前生效固件": [
                "zh-Hant": "目前生效韌體",
                "en": "Effective firmware",
                "ja": "現在有効なファームウェア",
                "ko": "현재 적용 펌웨어",
            ],
            "手动选择 IPSW…": [
                "zh-Hant": "手動選擇 IPSW…",
                "en": "Choose IPSW…",
                "ja": "IPSW を選択…",
                "ko": "IPSW 선택…",
            ],
            "搜索 IPSW…": [
                "zh-Hant": "搜尋 IPSW…",
                "en": "Search IPSW…",
                "ja": "IPSW を検索…",
                "ko": "IPSW 검색…",
            ],
            "IPSW 文件": [
                "zh-Hant": "IPSW 檔案",
                "en": "IPSW file",
                "ja": "IPSW ファイル",
                "ko": "IPSW 파일",
            ],
            "版本 / Build": [
                "zh-Hant": "版本／Build",
                "en": "Version / Build",
                "ja": "バージョン / Build",
                "ko": "버전 / Build",
            ],
            "兼容性": [
                "zh-Hant": "相容性",
                "en": "Compatibility",
                "ja": "互換性",
                "ko": "호환성",
            ],
            "来源": [
                "zh-Hant": "來源",
                "en": "Source",
                "ja": "ソース",
                "ko": "출처",
            ],
            "手动选择": [
                "zh-Hant": "手動選擇",
                "en": "Manual",
                "ja": "手動選択",
                "ko": "수동 선택",
            ],
            "机型默认": [
                "zh-Hant": "機型預設",
                "en": "Model default",
                "ja": "機種の既定",
                "ko": "모델 기본값",
            ],
            "全局默认": [
                "zh-Hant": "全域預設",
                "en": "Global default",
                "ja": "グローバル既定",
                "ko": "전역 기본값",
            ],
            "上次选择": [
                "zh-Hant": "上次選擇",
                "en": "Last selected",
                "ja": "前回の選択",
                "ko": "마지막 선택",
            ],
            "开始 Restore…": [
                "zh-Hant": "開始 Restore…",
                "en": "Start Restore…",
                "ja": "Restore を開始…",
                "ko": "Restore 시작…",
            ],
            "当前无法开始 Restore": [
                "zh-Hant": "目前無法開始 Restore",
                "en": "Cannot start Restore now",
                "ja": "現在 Restore を開始できません",
                "ko": "현재 Restore를 시작할 수 없음",
            ],
            "默认固件不可用": [
                "zh-Hant": "預設韌體無法使用",
                "en": "Default firmware unavailable",
                "ja": "既定のファームウェアを利用できません",
                "ko": "기본 펌웨어를 사용할 수 없음",
            ],
            "请重新选择 IPSW，或恢复自动推荐。": [
                "zh-Hant": "請重新選擇 IPSW，或恢復自動推薦。",
                "en": "Choose another IPSW or restore the automatic recommendation.",
                "ja": "別の IPSW を選択するか、自動推奨に戻してください。",
                "ko": "다른 IPSW를 선택하거나 자동 추천으로 복원하세요.",
            ],
            "已有两个 Restore 任务在执行。": [
                "zh-Hant": "已有兩個 Restore 任務在執行。",
                "en": "Two Restore tasks are already running.",
                "ja": "2 つの Restore タスクが実行中です。",
                "ko": "두 Restore 작업이 이미 실행 중입니다.",
            ],
            "兼容": [
                "zh-Hant": "相容",
                "en": "Compatible",
                "ja": "互換",
                "ko": "호환",
            ],
            "不兼容": [
                "zh-Hant": "不相容",
                "en": "Incompatible",
                "ja": "非互換",
                "ko": "비호환",
            ],
            "未验证": [
                "zh-Hant": "未驗證",
                "en": "Unverified",
                "ja": "未検証",
                "ko": "미검증",
            ],
            "有效": [
                "zh-Hant": "有效狀態",
                "en": "Valid",
                "ja": "有効",
                "ko": "유효",
            ],
            "无效": [
                "zh-Hant": "無效",
                "en": "Invalid",
                "ja": "無効",
                "ko": "무효",
            ],
            "固件库为空。": [
                "zh-Hant": "韌體庫為空。",
                "en": "The firmware library is empty.",
                "ja": "ファームウェアライブラリは空です。",
                "ko": "펌웨어 라이브러리가 비어 있습니다.",
            ],
            "Restore 会抹除目标 Mac 上的数据。本工具不会自动开始，也不会检测到设备后自动刷机。": [
                "zh-Hant": "Restore 會抹除目標 Mac 上的資料。本工具不會自動開始，也不會偵測到裝置後自動刷機。",
                "en": "Restore erases data on the target Mac. This tool never starts automatically and never flashes a device when one is detected.",
                "ja": "Restore は対象 Mac のデータを消去します。本ツールは自動開始せず、デバイス検出時に自動で書き込みません。",
                "ko": "Restore는 대상 Mac의 데이터를 지웁니다. 이 도구는 자동으로 시작하지 않으며 기기를 감지해도 자동으로 플래시하지 않습니다.",
            ],
            "没有匹配的 IPSW。": [
                "zh-Hant": "沒有符合的 IPSW。",
                "en": "No matching IPSW.",
                "ja": "一致する IPSW はありません。",
                "ko": "일치하는 IPSW가 없습니다.",
            ],
        ]
        if let localized = ui2Copy[source]?[code] { return localized }

        let ui3Copy: [String: [String: String]] = [
            "实时日志预览": [
                "zh-Hant": "即時日誌預覽",
                "en": "Live log preview",
                "ja": "リアルタイムログプレビュー",
                "ko": "실시간 로그 미리보기",
            ],
            "cfgutil 内存尾部 · 非完整原始日志": [
                "zh-Hant": "cfgutil 記憶體尾部 · 非完整原始日誌",
                "en": "cfgutil memory tail · not the full raw log",
                "ja": "cfgutil メモリ末尾 · 完全な生ログではありません",
                "ko": "cfgutil 메모리 꼬리 · 전체 원본 로그 아님",
            ],
            "回到底部": [
                "zh-Hant": "捲回底部",
                "en": "Back to bottom",
                "ja": "最下部へ",
                "ko": "맨 아래로",
            ],
            "复制当前预览": [
                "zh-Hant": "複製目前預覽",
                "en": "Copy current preview",
                "ja": "現在のプレビューをコピー",
                "ko": "현재 미리보기 복사",
            ],
            "已复制当前预览": [
                "zh-Hant": "已複製目前預覽",
                "en": "Copied current preview",
                "ja": "現在のプレビューをコピーしました",
                "ko": "현재 미리보기 복사됨",
            ],
            "仅展示有界内存尾部；完整原始日志请使用 Raw 保存/归档导出。": [
                "zh-Hant": "僅顯示有界記憶體尾部；完整原始日誌請使用 Raw 儲存/歸檔匯出。",
                "en": "Only a bounded memory tail is shown; use Raw save/archive export for the full raw log.",
                "ja": "表示するのは有界メモリ末尾のみです。完全な生ログは Raw 保存/アーカイブ書き出しを使用してください。",
                "ko": "제한된 메모리 꼬리만 표시합니다. 전체 원본 로그는 Raw 저장/아카이브 내보내기를 사용하세요.",
            ],
            "任务详情": [
                "zh-Hant": "任務詳情",
                "en": "Task details",
                "ja": "タスクの詳細",
                "ko": "작업 세부정보",
            ],
            "复制完整 attempt UUID": [
                "zh-Hant": "複製完整 attempt UUID",
                "en": "Copy full attempt UUID",
                "ja": "完全な attempt UUID をコピー",
                "ko": "전체 attempt UUID 복사",
            ],
            "主任务": [
                "zh-Hant": "主任務",
                "en": "Primary task",
                "ja": "メインタスク",
                "ko": "기본 작업",
            ],
            "第二任务": [
                "zh-Hant": "第二任務",
                "en": "Second task",
                "ja": "2 番目のタスク",
                "ko": "두 번째 작업",
            ],
            "正在取消": [
                "zh-Hant": "正在取消中",
                "en": "Canceling",
                "ja": "キャンセル中",
                "ko": "취소 중",
            ],
            "进行中": [
                "zh-Hant": "進行中",
                "en": "In progress",
                "ja": "進行中",
                "ko": "진행 중",
            ],
            "已执行": [
                "zh-Hant": "已執行",
                "en": "Elapsed",
                "ja": "経過",
                "ko": "경과",
            ],
            "强制结束…": [
                "zh-Hant": "強制結束…",
                "en": "Force stop…",
                "ja": "強制終了…",
                "ko": "강제 종료…",
            ],
            "打开原始日志目录": [
                "zh-Hant": "開啟原始日誌目錄",
                "en": "Open raw log folder",
                "ja": "生ログフォルダを開く",
                "ko": "원본 로그 폴더 열기",
            ],
            "正在取消：已发送中断信号，等待进程退出…": [
                "zh-Hant": "正在取消：已送出中斷訊號，等待程序結束…",
                "en": "Canceling: interrupt sent, waiting for the process to exit…",
                "ja": "キャンセル中：割り込みを送信し、プロセスの終了を待っています…",
                "ko": "취소 중: 인터럽트를 보냈으며 프로세스 종료를 기다리는 중…",
            ],
            "Restore 启动准备中；cfgutil 尚未确认运行。": [
                "zh-Hant": "Restore 啟動準備中；cfgutil 尚未確認執行。",
                "en": "Restore is preparing; cfgutil has not been confirmed running.",
                "ja": "Restore 起動準備中。cfgutil の実行はまだ確認されていません。",
                "ko": "Restore 시작 준비 중이며 cfgutil 실행은 아직 확인되지 않았습니다.",
            ],
            "Restore 正在执行；取消入口保持可见。": [
                "zh-Hant": "Restore 正在執行；取消入口保持可見。",
                "en": "Restore is running; the cancel control stays visible.",
                "ja": "Restore 実行中。キャンセル入口は常に表示されます。",
                "ko": "Restore 실행 중이며 취소 버튼은 계속 표시됩니다.",
            ],
            "执行耗时": [
                "zh-Hant": "執行耗時",
                "en": "Elapsed",
                "ja": "実行時間",
                "ko": "소요 시간",
            ],
            "失败阶段：": [
                "zh-Hant": "失敗階段：",
                "en": "Failure stage: ",
                "ja": "失敗段階：",
                "ko": "실패 단계: ",
            ],
            "未提供更多失败原因。": [
                "zh-Hant": "未提供更多失敗原因。",
                "en": "No further failure reason provided.",
                "ja": "追加の失敗理由はありません。",
                "ko": "추가 실패 사유가 없습니다.",
            ],
            "取消已确认；任务已结束。": [
                "zh-Hant": "取消已確認；任務已結束。",
                "en": "Cancellation confirmed; the task has ended.",
                "ja": "キャンセルを確認しました。タスクは終了しました。",
                "ko": "취소가 확인되었으며 작업이 종료되었습니다.",
            ],
            "底层未给出可判定的终态；请以原始日志与归档为准。": [
                "zh-Hant": "底層未提供可判定的終態；請以原始日誌與歸檔為準。",
                "en": "The backend gave no determinable terminal state; use the raw log and archive.",
                "ja": "基層から判定可能な終態が得られません。生ログとアーカイブを参照してください。",
                "ko": "백엔드가 판정 가능한 종료 상태를 제공하지 않았습니다. 원본 로그와 아카이브를 기준으로 하세요.",
            ],
            "任务已完成。": [
                "zh-Hant": "任務已完成。",
                "en": "Task completed.",
                "ja": "タスクは完了しました。",
                "ko": "작업이 완료되었습니다.",
            ],
            "本次未保存完整原始日志。": [
                "zh-Hant": "本次未儲存完整原始日誌。",
                "en": "The full raw log was not saved this run.",
                "ja": "今回、完全な生ログは保存されていません。",
                "ko": "이번 실행에서 전체 원본 로그를 저장하지 않았습니다.",
            ],
            "正在写入原始证据与历史记录，导出暂不可用。": [
                "zh-Hant": "正在寫入原始證據與歷史記錄，匯出暫不可用。",
                "en": "Writing raw evidence and history; export is not available yet.",
                "ja": "生エビデンスと履歴を書き込み中です。書き出しはまだ利用できません。",
                "ko": "원본 증거와 기록을 쓰는 중이며 내보내기는 아직 사용할 수 없습니다.",
            ],
            "返回准备": [
                "zh-Hant": "返回準備",
                "en": "Back to preparation",
                "ja": "準備に戻る",
                "ko": "준비로 돌아가기",
            ],
            "当前没有可展示的 Restore 任务。": [
                "zh-Hant": "目前沒有可顯示的 Restore 任務。",
                "en": "No Restore task is available to display.",
                "ja": "表示できる Restore タスクはありません。",
                "ko": "표시할 Restore 작업이 없습니다.",
            ],
            "取消 Restore…": [
                "zh-Hant": "中止 Restore…",
                "en": "Cancel Restore…",
                "ja": "Restore をキャンセル…",
                "ko": "Restore 취소…",
            ],
            "尚未启动": [
                "zh-Hant": "尚未啟動",
                "en": "Not started",
                "ja": "未開始",
                "ko": "시작되지 않음",
            ],
        ]
        if let localized = ui3Copy[source]?[code] { return localized }

        let ui31Copy: [String: [String: String]] = [
            "原始日志说明": [
                "zh-Hant": "原始日誌說明",
                "en": "Raw log help",
                "ja": "生ログの説明",
                "ko": "원본 로그 설명",
            ],
            "正在整理原始日志，稍后可导出。": [
                "zh-Hant": "正在整理原始日誌，稍後可匯出。",
                "en": "Preparing the raw log; export will be available shortly.",
                "ja": "生ログを整理中です。まもなく書き出せます。",
                "ko": "원본 로그를 정리 중이며 곧 내보낼 수 있습니다.",
            ],
            "任务已结束，请返回准备态确认后重新开始。": [
                "zh-Hant": "任務已結束，請返回準備態確認後重新開始。",
                "en": "The task has ended; return to preparation and confirm before restarting.",
                "ja": "タスクは終了しました。準備状態に戻って確認してから再開してください。",
                "ko": "작업이 종료되었습니다. 준비 상태로 돌아가 확인 후 다시 시작하세요.",
            ],
            "兼容性未验证，缺少：": [
                "zh-Hant": "相容性未驗證，缺少：",
                "en": "Compatibility unverified; missing: ",
                "ja": "互換性が未検証です。不足：",
                "ko": "호환성을 확인할 수 없습니다. 누락: ",
            ],
            "；不能开始 Restore。": [
                "zh-Hant": "；無法開始 Restore。",
                "en": "; cannot start Restore.",
                "ja": "。Restore を開始できません。",
                "ko": "; Restore를 시작할 수 없습니다.",
            ],
            "Restore 未能启动，请检查目标设备与固件兼容性。": [
                "zh-Hant": "Restore 無法啟動，請檢查目標裝置與韌體相容性。",
                "en": "Restore did not start. Check the target device and firmware compatibility.",
                "ja": "Restore を開始できませんでした。対象デバイスとファームウェアの互換性を確認してください。",
                "ko": "Restore가 시작되지 않았습니다. 대상 기기와 펌웨어 호환성을 확인하세요.",
            ],
            "目标已变化，未启动 Restore。": [
                "zh-Hant": "目標已變更，未啟動 Restore。",
                "en": "The target changed; Restore did not start.",
                "ja": "対象が変わったため Restore を開始しませんでした。",
                "ko": "대상이 변경되어 Restore를 시작하지 않았습니다.",
            ],
            "正在扫描本地 IPSW…": [
                "zh-Hant": "正在掃描本機 IPSW…",
                "en": "Scanning local IPSWs…",
                "ja": "ローカル IPSW をスキャン中…",
                "ko": "로컬 IPSW 스캔 중…",
            ],
            "清除失效默认": [
                "zh-Hant": "清除失效預設",
                "en": "Clear Invalid Default",
                "ja": "無効な既定を消去",
                "ko": "유효하지 않은 기본값 지우기",
            ],
            "尚未选择固件；请从下方固件库选择。": [
                "zh-Hant": "尚未選擇韌體；請從下方韌體庫選擇。",
                "en": "No firmware selected; choose from the firmware library below.",
                "ja": "ファームウェアが未選択です。下のファームウェアライブラリから選択してください。",
                "ko": "펌웨어가 선택되지 않았습니다. 아래 펌웨어 라이브러리에서 선택하세요.",
            ],
            "参考上次成功": ["zh-Hant": "參考上次成功", "en": "Last success", "ja": "前回の成功", "ko": "이전 성공"],
            "同 ECID 同固件": ["zh-Hant": "同 ECID 同韌體", "en": "Same ECID and firmware", "ja": "同じ ECID と同じファームウェア", "ko": "동일 ECID 및 펌웨어"],
            "同机型同固件": ["zh-Hant": "同機型同韌體", "en": "Same model and firmware", "ja": "同じモデルと同じファームウェア", "ko": "동일 모델 및 펌웨어"],
            "同机型最近成功": ["zh-Hant": "同機型最近成功", "en": "Same model, most recent success", "ja": "同じモデルの直近成功", "ko": "동일 모델 최근 성공"],
            "正在解压/校验固件，首次进度更新可能需要数分钟…": ["zh-Hant": "正在解壓縮/校驗韌體，首次進度更新可能需要數分鐘…", "en": "Extracting/verifying firmware; the first progress update may take several minutes…", "ja": "ファームウェアを展開/検証中です。最初の進捗更新まで数分かかる場合があります…", "ko": "펌웨어 압축 해제/검증 중입니다. 첫 진행 업데이트까지 몇 분 걸릴 수 있습니다…"],
            "全部": ["zh-Hant": "全部", "en": "All", "ja": "すべて", "ko": "전체"],
            "仅看报错": ["zh-Hant": "僅看錯誤", "en": "Errors Only", "ja": "エラーのみ", "ko": "오류만"],
            "查看全部": ["zh-Hant": "顯示全部", "en": "View All", "ja": "すべて表示", "ko": "전체 보기"],
            "命中报错": ["zh-Hant": "命中錯誤", "en": "error hits", "ja": "エラー一致", "ko": "오류 일치"],
            "内存预览 · 非完整原始日志": ["zh-Hant": "記憶體預覽 · 非完整原始日誌", "en": "Memory preview · not the complete raw log", "ja": "メモリプレビュー · 完全な生ログではありません", "ko": "메모리 미리보기 · 전체 원본 로그 아님"],
            "终端预览": ["zh-Hant": "終端預覽", "en": "Terminal Preview", "ja": "ターミナルプレビュー", "ko": "터미널 미리보기"],
            "线索：": ["zh-Hant": "線索：", "en": "Clues: ", "ja": "手がかり：", "ko": "단서: "],
            "仅基于日志原文关键词归类，不替代实测诊断": ["zh-Hant": "僅依日誌原文關鍵字歸類，不替代實測診斷", "en": "Keyword grouping from raw log text only; not a substitute for hardware diagnosis", "ja": "ログ原文のキーワード分類のみ。実機診断の代替ではありません", "ko": "로그 원문 키워드 분류만 수행하며 실제 진단을 대체하지 않습니다"],
            "在 Finder 中打开原始目录": ["zh-Hant": "在 Finder 中開啟原始目錄", "en": "Open Raw Folder in Finder", "ja": "Finder で生ログフォルダを開く", "ko": "Finder에서 원본 폴더 열기"],
            "采集说明": ["zh-Hant": "擷取說明", "en": "Capture help", "ja": "キャプチャの説明", "ko": "캡처 설명"],
            "原始日志目录不存在": ["zh-Hant": "原始日誌目錄不存在", "en": "Raw log folder does not exist", "ja": "生ログフォルダが存在しません", "ko": "원본 로그 폴더가 없습니다"],
            "设为本机型默认": ["zh-Hant": "設為本機型預設", "en": "Set as Model Default", "ja": "このモデルの既定に設定", "ko": "이 모델 기본값으로 설정"],
            "设为全局默认": ["zh-Hant": "設為全域預設", "en": "Set as Global Default", "ja": "グローバル既定に設定", "ko": "전역 기본값으로 설정"],
            "在 Finder 中显示": ["zh-Hant": "在 Finder 中顯示", "en": "Show in Finder", "ja": "Finder に表示", "ko": "Finder에서 보기"],
            "复制": ["zh-Hant": "複製", "en": "Copy", "ja": "コピー", "ko": "복사"],
            "复制十六进制": ["zh-Hant": "複製十六進位", "en": "Copy Hexadecimal", "ja": "16 進数をコピー", "ko": "16진수 복사"],
            "复制十进制": ["zh-Hant": "複製十進位", "en": "Copy Decimal", "ja": "10 進数をコピー", "ko": "10진수 복사"],
            "已复制": ["zh-Hant": "已複製", "en": "Copied", "ja": "コピーしました", "ko": "복사됨"],
            "复制失败摘要": ["zh-Hant": "複製失敗摘要", "en": "Copy Failure Summary", "ja": "失敗概要をコピー", "ko": "실패 요약 복사"],
            "Restore 完成提示音": ["zh-Hant": "Restore 完成音效", "en": "Restore completion sound", "ja": "Restore 完了サウンド", "ko": "Restore 완료 소리"],
            "近 1 分钟变化": ["zh-Hant": "近 1 分鐘變化", "en": "Changes in last minute", "ja": "直近 1 分の変化", "ko": "최근 1분 변화"],
            "近 1 分钟重连/掉线次数；≥3 次提示反复重启/掉盘可能": ["zh-Hant": "近 1 分鐘重新連線/斷線次數；≥3 次提示反覆重啟/掉盤可能", "en": "Reconnect/disconnect events in the last minute; ≥3 suggests repeated reboot/drop risk", "ja": "直近 1 分の再接続/切断回数。3 回以上は再起動/切断の可能性を示します", "ko": "최근 1분 재연결/연결 끊김 횟수. 3회 이상이면 반복 재부팅/드롭 가능성을 나타냅니다"],
            "归属冲突": ["zh-Hant": "歸屬衝突", "en": "Attribution conflict", "ja": "帰属の競合", "ko": "귀속 충돌"],
            "非 USB-C": ["zh-Hant": "非 USB-C", "en": "Not USB-C", "ja": "USB-C 以外", "ko": "USB-C 아님"],
            "异常 · 过流": ["zh-Hant": "異常 · 過流", "en": "Fault · overcurrent", "ja": "異常 · 過電流", "ko": "이상 · 과전류"],
            "扫描完成。": [
                "zh-Hant": "掃描完成。",
                "en": "Scan complete.",
                "ja": "スキャン完了。",
                "ko": "스캔 완료.",
            ],
            "添加目录…": [
                "zh-Hant": "加入目錄…",
                "en": "Add Folder…",
                "ja": "フォルダを追加…",
                "ko": "폴더 추가…",
            ],
            "重新扫描": [
                "zh-Hant": "重新掃描",
                "en": "Rescan",
                "ja": "再スキャン",
                "ko": "다시 스캔",
            ],
            "启动时自动扫描本机 IPSW": [
                "zh-Hant": "啟動時自動掃描本機 IPSW",
                "en": "Scan local IPSWs on launch",
                "ja": "起動時にローカル IPSW をスキャン",
                "ko": "실행 시 로컬 IPSW 스캔",
            ],
            "已添加的固件目录": [
                "zh-Hant": "已加入的韌體目錄",
                "en": "Added firmware folders",
                "ja": "追加済みファームウェアフォルダ",
                "ko": "추가된 펌웨어 폴더",
            ],
            "添加固件文件夹…": [
                "zh-Hant": "加入韌體檔案夾…",
                "en": "Add Firmware Folder…",
                "ja": "ファームウェアフォルダを追加…",
                "ko": "펌웨어 폴더 추가…",
            ],
            "固件扫描已取消。": [
                "zh-Hant": "韌體掃描已取消。",
                "en": "Firmware scan cancelled.",
                "ja": "ファームウェアのスキャンを中止しました。",
                "ko": "펌웨어 스캔을 취소했습니다.",
            ],
            "Restore 进行中，自动固件扫描已延后。": [
                "zh-Hant": "Restore 進行中，自動韌體掃描已延後。",
                "en": "Restore is running; automatic firmware scan is deferred.",
                "ja": "Restore 実行中のため、自動ファームウェアスキャンを延期しました。",
                "ko": "Restore 실행 중이라 자동 펌웨어 스캔을 연기했습니다.",
            ],
            "扫描完成（部分目录受权限或上限限制）。": [
                "zh-Hant": "掃描完成（部分目錄受權限或上限限制）。",
                "en": "Scan complete (some folders were limited by permissions or caps).",
                "ja": "スキャン完了（一部のフォルダは権限または上限で制限されました）。",
                "ko": "스캔 완료(일부 폴더는 권한 또는 상한으로 제한됨).",
            ],
            "已移除固件目录；文件本身未删除。": [
                "zh-Hant": "已移除韌體目錄；檔案本身未刪除。",
                "en": "Firmware folder removed; files were not deleted.",
                "ja": "ファームウェアフォルダを削除しました。ファイルは削除していません。",
                "ko": "펌웨어 폴더를 제거했습니다. 파일은 삭제하지 않았습니다.",
            ],
            "兼容性未验证，不能开始 Restore；请检查固件与设备身份。": [
                "zh-Hant": "相容性未驗證，無法開始 Restore；請檢查韌體與裝置身分。",
                "en": "Compatibility unverified; cannot start Restore. Check the firmware and device identity.",
                "ja": "互換性が未検証のため Restore を開始できません。ファームウェアとデバイス ID を確認してください。",
                "ko": "호환성을 확인할 수 없어 Restore를 시작할 수 없습니다. 펌웨어와 기기 ID를 확인하세요.",
            ],
        ]
        if let localized = ui31Copy[source]?[code] { return localized }

        let uxFixCopy: [String: [String: String]] = [
            "固件准备完成，可启动 B；A 继续运行。": [
                "zh-Hant": "韌體準備完成，可啟動 B；A 繼續執行。",
                "en": "Firmware ready; B can start while A keeps running.",
                "ja": "ファームウェア準備完了。A の実行中に B を開始できます。",
                "ko": "펌웨어 준비 완료. A 실행 중 B를 시작할 수 있습니다.",
            ],
            "固件草稿已保存；可在 A 运行时手动启动 B。": [
                "zh-Hant": "韌體草稿已儲存；可在 A 執行時手動啟動 B。",
                "en": "Firmware draft saved; start B manually while A runs.",
                "ja": "ファームウェア下書きを保存しました。A の実行中に B を手動で開始できます。",
                "ko": "펌웨어 초안 저장됨. A 실행 중 B를 수동으로 시작할 수 있습니다.",
            ],
            "已自动选择": [
                "zh-Hant": "已自動選擇", "en": "Auto-selected",
                "ja": "自動選択", "ko": "자동 선택",
            ],
            "当前机型默认固件": [
                "zh-Hant": "目前機型預設韌體", "en": "current model default",
                "ja": "現在のモデルの既定", "ko": "현재 모델 기본",
            ],
            "全局默认固件": [
                "zh-Hant": "全域預設韌體", "en": "global default",
                "ja": "グローバル既定", "ko": "전역 기본",
            ],
            "最近使用固件": [
                "zh-Hant": "最近使用的韌體", "en": "recently used",
                "ja": "最近使用したファームウェア", "ko": "최근 사용",
            ],
            "上次选择固件": [
                "zh-Hant": "上次選擇的韌體", "en": "last selected",
                "ja": "前回選択したファームウェア", "ko": "마지막 선택",
            ],
            "兼容固件库推荐": [
                "zh-Hant": "相容韌體庫推薦", "en": "compatible library recommendation",
                "ja": "互換ライブラリの推奨", "ko": "호환 라이브러리 추천",
            ],
            "固件库": [
                "zh-Hant": "韌體庫", "en": "Firmware library",
                "ja": "ファームウェアライブラリ", "ko": "펌웨어 라이브러리",
            ],
            "使用此固件": [
                "zh-Hant": "使用此韌體", "en": "Use this firmware",
                "ja": "このファームウェアを使用", "ko": "이 펌웨어 사용",
            ],
            "固件库中没有与 B 兼容且可读的 IPSW；请手动选择。": [
                "zh-Hant": "韌體庫中沒有與 B 相容且可讀的 IPSW；請手動選擇。",
                "en": "No compatible, readable IPSW for B in the library; choose one manually.",
                "ja": "B に互換で読み取り可能な IPSW がライブラリにありません。手動で選択してください。",
                "ko": "B에 호환되고 읽을 수 있는 IPSW가 라이브러리에 없습니다. 직접 선택하세요.",
            ],
            "B 的日志策略": [
                "zh-Hant": "B 的日誌策略", "en": "B log policy",
                "ja": "B のログポリシー", "ko": "B 로그 정책",
            ],
            "原始日志按当前保存设置写入 B 自己的任务目录；B 不启动独立 RLM 采集。": [
                "zh-Hant": "原始日誌按目前儲存設定寫入 B 自己的任務目錄；B 不啟動獨立 RLM 擷取。",
                "en": "Raw logs follow the current save setting into B's own task directory; B does not start its own RLM capture.",
                "ja": "生ログは現在の保存設定に従って B 専用のタスクディレクトリへ書き込まれます。B は独立した RLM キャプチャを開始しません。",
                "ko": "원시 로그는 현재 저장 설정에 따라 B 전용 작업 디렉터리에 기록되며, B는 별도 RLM 캡처를 시작하지 않습니다.",
            ],
            "A 正在使用独立 RLM 日志，B 将被拒绝启动。": [
                "zh-Hant": "A 正在使用獨立 RLM 日誌，B 將被拒絕啟動。",
                "en": "A owns an independent RLM log; B will be refused.",
                "ja": "A が独立した RLM ログを使用中のため、B は拒否されます。",
                "ko": "A가 독립 RLM 로그를 사용 중이므로 B는 거부됩니다.",
            ],
            "该物理端口当前没有已连接的设备。": [
                "zh-Hant": "此實體連接埠目前沒有已連接的裝置。",
                "en": "No device is currently connected to this physical port.",
                "ja": "この物理ポートに接続されているデバイスはありません。",
                "ko": "이 물리 포트에 연결된 기기가 없습니다.",
            ],
            "左侧选中端口与右侧身份严格对应；不会回落到其他接口的设备。": [
                "zh-Hant": "左側選取的連接埠與右側身分嚴格對應；不會回退到其他介面的裝置。",
                "en": "The selected left port and the right-side identity are strictly paired; no fallback to another port's device.",
                "ja": "左側で選択したポートと右側の識別情報は厳密に対応し、他のポートのデバイスへフォールバックしません。",
                "ko": "왼쪽에서 선택한 포트와 오른쪽 신원은 엄격히 대응하며 다른 포트 기기로 대체되지 않습니다.",
            ],
            "当前已有首任务正在运行，请先完成当前任务。": [
                "zh-Hant": "目前已有首任務正在執行，請先完成。", "en": "A primary restore is already running; finish it first.",
                "ja": "先頭タスクが実行中です。完了してください。", "ko": "첫 작업이 실행 중입니다. 먼저 완료하세요.",
            ],
            "当前已有两个 Restore 任务，无法再启动第三个。": [
                "zh-Hant": "目前已有兩個 Restore 任務，無法再啟動第三個。", "en": "Two restores are active; a third cannot start.",
                "ja": "Restore が 2 件実行中です。3 件目は開始できません。", "ko": "Restore 두 개가 실행 중입니다. 세 번째는 시작할 수 없습니다.",
            ],
            "目标已不在可用列表中，无法确认。": [
                "zh-Hant": "目標已不在可用清單中，無法確認。", "en": "The target is no longer available; cannot confirm.",
                "ja": "対象が利用可能一覧にありません。確認できません。", "ko": "대상이 더 이상 목록에 없습니다. 확인할 수 없습니다.",
            ],
            "尚无已校验的 IPSW，无法确认。": [
                "zh-Hant": "尚無已驗證的 IPSW，無法確認。", "en": "No verified IPSW; cannot confirm.",
                "ja": "検証済み IPSW がないため確認できません。", "ko": "검증된 IPSW가 없어 확인할 수 없습니다.",
            ],
            "固件尚未通过本机 BuildIdentity 精确验证，已拒绝启动。": [
                "zh-Hant": "韌體尚未通過本機 BuildIdentity 精確驗證，已拒絕啟動。", "en": "Firmware is not exactly BuildIdentity-verified for this device; start refused.",
                "ja": "この機体の BuildIdentity 精确一致が未確認のため、起動を拒否しました。", "ko": "이 기기의 BuildIdentity가 정확히 검증되지 않아 시작을 거부했습니다.",
            ],
            "确认对象已变化，请重新确认。": [
                "zh-Hant": "確認對象已變更，請重新確認。", "en": "The confirmation object changed; confirm again.",
                "ja": "確認対象が変更されました。再確認してください。", "ko": "확인 대상이 변경되었습니다. 다시 확인하세요.",
            ],
            "IPSW 或文件身份已变化，请重新确认。": [
                "zh-Hant": "IPSW 或檔案身分已變更，請重新確認。", "en": "The IPSW or file identity changed; confirm again.",
                "ja": "IPSW またはファイル識別情報が変更されました。再確認してください。", "ko": "IPSW 또는 파일 신원이 변경되었습니다. 다시 확인하세요.",
            ],
            "IPSW 文件身份在确认期间已变化，请重新确认。": [
                "zh-Hant": "IPSW 檔案身分在確認期間已變更，請重新確認。", "en": "The IPSW file identity changed during confirmation; confirm again.",
                "ja": "確認中に IPSW ファイル識別情報が変更されました。再確認してください。", "ko": "확인 중 IPSW 파일 신원이 변경되었습니다. 다시 확인하세요.",
            ],
            "确认已失效，请重新确认。": [
                "zh-Hant": "確認已失效，請重新確認。", "en": "The confirmation expired; confirm again.",
                "ja": "確認は失効しました。再確認してください。", "ko": "확인이 만료되었습니다. 다시 확인하세요.",
            ],
            "目标身份缺少必需字段：": [
                "zh-Hant": "目標身分缺少必要欄位：", "en": "Target identity is missing required fields: ",
                "ja": "対象の識別情報に必須項目がありません: ", "ko": "대상 신원에 필수 필드가 없습니다: ",
            ],
            "；已保留 IPSW，修正前禁止启动。": [
                "zh-Hant": "；已保留 IPSW，修正前禁止啟動。", "en": "; the IPSW is retained and start is blocked until corrected.",
                "ja": "。IPSW は保持され、修正まで起動できません。", "ko": "; IPSW는 유지되며 수정 전에는 시작할 수 없습니다.",
            ],
            "第二台的 IPSW 文件身份或 BuildManifest 已变化，已拒绝启动。": [
                "zh-Hant": "第二台的 IPSW 檔案身分或 BuildManifest 已變更，已拒絕啟動。",
                "en": "The second device's IPSW identity or BuildManifest changed; start was refused.",
                "ja": "2 台目の IPSW 識別情報または BuildManifest が変更されたため、起動を拒否しました。",
                "ko": "두 번째 기기의 IPSW 신원 또는 BuildManifest가 변경되어 시작을 거부했습니다.",
            ],
            "任务注册失败，已拒绝启动。": [
                "zh-Hant": "任務註冊失敗，已拒絕啟動。", "en": "Task registration failed; start was refused.",
                "ja": "タスク登録に失敗したため、起動を拒否しました。", "ko": "작업 등록에 실패하여 시작을 거부했습니다.",
            ],
            "版本未知": [
                "zh-Hant": "版本未知", "en": "version unknown",
                "ja": "バージョン不明", "ko": "버전 알 수 없음",
            ],
            "Build 未知": [
                "zh-Hant": "Build 未知", "en": "build unknown",
                "ja": "Build 不明", "ko": "Build 알 수 없음",
            ],
            "没有找到当前设备可用且兼容的固件；请手动选择 IPSW。": [
                "zh-Hant": "找不到目前裝置可用且相容的韌體；請手動選擇 IPSW。",
                "en": "No compatible firmware is available for this device; choose an IPSW manually.",
                "ja": "このデバイスで利用可能な互換ファームウェアがありません。IPSW を手動で選択してください。",
                "ko": "이 기기에 사용 가능한 호환 펌웨어가 없습니다. IPSW를 직접 선택하세요.",
            ],
        ]
        let g3g4Copy: [String: [String: String]] = [
            "设备最近结果": ["en": "Recent device result", "zh-Hant": "裝置最近結果", "ja": "デバイスの最新結果", "ko": "기기 최근 결과"],
            "导出原始日志…": ["en": "Export raw logs…", "zh-Hant": "匯出原始日誌…", "ja": "生ログを書き出す…", "ko": "원시 로그 내보내기…"],
            "保存本次 Restore 原始日志": ["en": "Save raw logs for this Restore", "zh-Hant": "儲存本次 Restore 原始日誌", "ja": "今回の Restore の生ログを保存", "ko": "이번 Restore 원시 로그 저장"],
            "只作用于下一次 Restore；关闭时不创建 raw/Staging 副本。": ["en": "Applies to the next Restore only; no raw/Staging copy is created when off.", "zh-Hant": "僅作用於下一次 Restore；關閉時不建立 raw/Staging 副本。", "ja": "次の Restore にのみ適用。オフ時は raw/Staging コピーを作成しません。", "ko": "다음 Restore에만 적용되며 끄면 raw/Staging 복사본을 만들지 않습니다."],
            "固件准备完成，可启动此设备。": ["en": "Firmware is ready; this device can start.", "zh-Hant": "韌體準備完成，可啟動此裝置。", "ja": "ファームウェアの準備が完了し、このデバイスを開始できます。", "ko": "펌웨어 준비 완료, 이 기기를 시작할 수 있습니다."],
            "固件准备完成，可启动此设备；另一台继续运行。": ["en": "Firmware is ready; this device can start while the other keeps running.", "zh-Hant": "韌體準備完成，可啟動此裝置；另一台繼續執行。", "ja": "ファームウェア準備完了。他のデバイスの実行中に開始できます。", "ko": "펌웨어 준비 완료, 다른 기기가 실행 중에도 시작할 수 있습니다."],
            "当前无法启动此设备的 Restore": ["en": "This device cannot start Restore now", "zh-Hant": "目前無法啟動此裝置的 Restore", "ja": "現在このデバイスの Restore を開始できません", "ko": "현재 이 기기의 Restore를 시작할 수 없습니다"],
            "设备 · 固件准备": ["en": "Device · Firmware preparation", "zh-Hant": "裝置 · 韌體準備", "ja": "デバイス · ファームウェア準備", "ko": "기기 · 펌웨어 준비"],
            "设备身份": ["en": "Device identity", "zh-Hant": "裝置身分", "ja": "デバイス識別情報", "ko": "기기 ID"],
            "设备的固件草稿": ["en": "Device firmware draft", "zh-Hant": "裝置的韌體草稿", "ja": "デバイスのファームウェア下書き", "ko": "기기 펌웨어 초안"],
            "为此设备选择 IPSW…": ["en": "Choose IPSW for this device…", "zh-Hant": "為此裝置選擇 IPSW…", "ja": "このデバイスの IPSW を選択…", "ko": "이 기기의 IPSW 선택…"],
            "设备的日志策略": ["en": "Device log policy", "zh-Hant": "裝置的日誌策略", "ja": "デバイスのログ方針", "ko": "기기 로그 정책"],
            "原始日志按当前保存设置写入此任务自己的目录；本任务不启动独立 RLM 采集。": ["en": "Raw logs follow the current policy and stay in this task's directory; no separate RLM capture starts for this task.", "zh-Hant": "原始日誌依目前儲存設定寫入此任務自己的目錄；本任務不啟動獨立 RLM 擷取。", "ja": "生ログは現在の保存設定でこのタスクのディレクトリに書き込まれ、このタスク専用の RLM 取得は開始しません。", "ko": "원시 로그는 현재 저장 설정에 따라 이 작업의 디렉터리에 기록되며 이 작업용 RLM 수집은 시작하지 않습니다."],
            "开始此设备的 Restore…": ["en": "Start Restore for this device…", "zh-Hant": "開始此裝置的 Restore…", "ja": "このデバイスの Restore を開始…", "ko": "이 기기의 Restore 시작…"],
            "此设备拥有独立 ECID、端口、固件、进程、取消与结果；请确认后启动。": ["en": "This device has its own ECID, port, firmware, process, cancel, and result; confirm to start.", "zh-Hant": "此裝置擁有獨立 ECID、連接埠、韌體、程序、取消與結果；請確認後啟動。", "ja": "このデバイスは独自の ECID、ポート、ファームウェア、プロセス、キャンセル、結果を持ちます。確認して開始してください。", "ko": "이 기기는 독립적인 ECID, 포트, 펌웨어, 프로세스, 취소, 결과를 가집니다. 확인 후 시작하세요."],
            "另一台正在使用独立 RLM 日志，此设备将被拒绝启动。": ["en": "The other device is using a separate RLM log; this device will be refused.", "zh-Hant": "另一台正在使用獨立 RLM 日誌，此裝置將被拒絕啟動。", "ja": "他のデバイスが独立した RLM ログを使用中のため、このデバイスの起動は拒否されます。", "ko": "다른 기기가 독립 RLM 로그를 사용 중이라 이 기기의 시작이 거부됩니다."],
            "设备 · Restore 进行中": ["en": "Device · Restore in progress", "zh-Hant": "裝置 · Restore 進行中", "ja": "デバイス · Restore 実行中", "ko": "기기 · Restore 진행 중"],
            "设备与固件": ["en": "Device and firmware", "zh-Hant": "裝置與韌體", "ja": "デバイスとファームウェア", "ko": "기기 및 펌웨어"],
            "执行状态": ["en": "Execution status", "zh-Hant": "執行狀態", "ja": "実行状態", "ko": "실행 상태"],
            "取消此设备的 Restore…": ["en": "Cancel Restore for this device…", "zh-Hant": "取消此裝置的 Restore…", "ja": "このデバイスの Restore をキャンセル…", "ko": "이 기기의 Restore 취소…"],
            "为这台设备选择的固件只保存为独立草稿；另一台运行时也可手动启动，两台独立执行，不自动排队或重试。": ["en": "Firmware chosen for this device is kept as a separate draft; it can be started while the other runs, independently and without automatic queueing or retry.", "zh-Hant": "為這台裝置選擇的韌體只儲存為獨立草稿；另一台執行時也可手動啟動，兩台獨立執行，不自動排隊或重試。", "ja": "このデバイス用のファームウェアは独立した下書きとして保存され、他の実行中でも手動で開始できます。自動キューや再試行は行いません。", "ko": "이 기기의 펌웨어는 별도 초안으로 저장되며 다른 기기가 실행 중에도 수동으로 시작할 수 있습니다. 자동 대기열이나 재시도는 없습니다."],
        ]
        let g3g4CancelCopy: [String: [String: String]] = [
            "取消对象已变化，取消未执行。": ["en": "Cancel target changed; cancel not performed.", "zh-Hant": "取消對象已變更，取消未執行。", "ja": "キャンセル対象が変わったため実行しませんでした。", "ko": "취소 대상이 변경되어 실행하지 않았습니다."],
            "次任务引擎句柄已释放，取消未送达；请等待终态或使用强杀。": ["en": "Second-task engine handle was released; cancel not delivered. Wait for terminal state or force kill.", "zh-Hant": "次任務引擎控制代碼已釋放，取消未送達；請等待終態或使用強制結束。", "ja": "2 番目タスクのエンジン参照は解放済みで、キャンセルを送信できません。終了状態を待つか強制終了してください。", "ko": "두 번째 작업 엔진 핸들이 해제되어 취소를 전달하지 못했습니다. 종료 상태를 기다리거나 강제 종료하십시오."],
            "正在取消次任务：已发送中断信号，等待进程退出…": ["en": "Canceling second task: interrupt sent, waiting for process exit…", "zh-Hant": "正在取消次任務：已送出中斷訊號，等待程序結束…", "ja": "2 番目タスクをキャンセル中: 中断信号を送信し、プロセス終了を待機しています…", "ko": "두 번째 작업 취소 중: 인터럽트를 보냈고 프로세스 종료를 기다리는 중…"],
            "强杀对象已变化或尚未请求取消，强杀未执行。": ["en": "Force-kill target changed or cancel was not requested; not performed.", "zh-Hant": "強制結束對象已變更或尚未請求取消，未執行。", "ja": "強制終了対象が変わったかキャンセル未要求のため実行しませんでした。", "ko": "강제 종료 대상이 변경되었거나 취소 요청이 없어 실행하지 않았습니다."],
            "已对次任务发送强制结束信号。": ["en": "Force-kill signal sent to second task.", "zh-Hant": "已對次任務送出強制結束訊號。", "ja": "2 番目タスクに強制終了信号を送信しました。", "ko": "두 번째 작업에 강제 종료 신호를 보냈습니다."],
            "当前任务已结束或不可取消，取消未执行。": ["en": "Task already ended or cannot be canceled; cancel not performed.", "zh-Hant": "目前任務已結束或不可取消，取消未執行。", "ja": "タスクは終了済みかキャンセルできません。", "ko": "작업이 이미 종료되었거나 취소할 수 없습니다."],
            "取消已请求，正在等待进程退出…": ["en": "Cancel requested; waiting for process exit…", "zh-Hant": "已請求取消，正在等待程序結束…", "ja": "キャンセル要求済み。プロセス終了を待機しています…", "ko": "취소를 요청했으며 프로세스 종료를 기다리는 중…"],
            "强杀不可用：任务已结束、未请求取消或进程已退出。": ["en": "Force kill unavailable: task ended, cancel not requested, or process exited.", "zh-Hant": "無法強制結束：任務已結束、未請求取消或程序已退出。", "ja": "強制終了できません: タスク終了、キャンセル未要求、またはプロセス終了済みです。", "ko": "강제 종료 불가: 작업 종료, 취소 요청 없음 또는 프로세스 종료."],
            "次任务仍未退出，可使用强制结束。": ["en": "Second task still running; force kill is available.", "zh-Hant": "次任務仍未結束，可使用強制結束。", "ja": "2 番目タスクはまだ実行中です。強制終了できます。", "ko": "두 번째 작업이 아직 실행 중입니다. 강제 종료를 사용할 수 있습니다."],
            "正在取消：已发送中断信号，等待进程退出…": ["en": "Canceling: interrupt sent, waiting for process exit…", "zh-Hant": "正在取消：已送出中斷訊號，等待程序結束…", "ja": "キャンセル中: 中断信号を送信し、プロセス終了を待機しています…", "ko": "취소 중: 인터럽트를 보냈고 프로세스 종료를 기다리는 중…"],
            "强制结束次任务…": ["en": "Force kill second task…", "zh-Hant": "強制結束次任務…", "ja": "2 番目タスクを強制終了…", "ko": "두 번째 작업 강제 종료…"],
        ]
        if let localized = g3g4CancelCopy[source]?[code] { return localized }
        let g3g4CopyExtra: [String: [String: String]] = [
            "开始此设备的 Restore": ["en": "Start Restore for this device", "zh-Hant": "開始此裝置的 Restore", "ja": "このデバイスの Restore を開始", "ko": "이 기기의 Restore 시작"],
            "开始此设备的 Restore？若另一台正在运行，两台将同时刷机，并各自拥有独立进程、取消与结果。": ["en": "Start Restore for this device? If the other is running, both restore at once with independent processes, cancel, and results.", "zh-Hant": "開始此裝置的 Restore？若另一台正在執行，兩台將同時刷機，並各自擁有獨立程序、取消與結果。", "ja": "このデバイスの Restore を開始しますか？他のデバイスが実行中の場合は同時に復元し、プロセス、キャンセル、結果は独立します。", "ko": "이 기기의 Restore를 시작할까요? 다른 기기가 실행 중이면 동시에 복원하며 프로세스, 취소, 결과는 독립적입니다."],
        ]
        if let localized = g3g4CopyExtra[source]?[code] { return localized }
        if let localized = g3g4Copy[source]?[code] { return localized }
        if let localized = uxFixCopy[source]?[code] { return localized }
        // 深度诊断 Restore：入口、面板与会话新增文案（四语齐备）。
        let deepRestoreCopy: [String: [String: String]] = [
            "确认对当前这一个目标抹盘执行？": [
                "zh-Hant": "確認對目前這一個目標抹除執行？",
                "en": "Confirm erase for this single target?",
                "ja": "現在のこの 1 台の対象を消去しますか？",
                "ko": "현재 이 단일 대상을 지우시겠습니까?",
            ],
            "抹盘并开始诊断": [
                "zh-Hant": "抹除並開始診斷",
                "en": "Erase and start diagnostics",
                "ja": "消去して診断を開始",
                "ko": "지우기 및 진단 시작",
            ],
            "目标已变化，确认失效，请重新核对后再试。": [
                "zh-Hant": "目標已變更，確認已失效，請重新核對後再試。",
                "en": "The target changed; the confirmation expired. Review it again and retry.",
                "ja": "対象が変わったため確認は無効です。再確認してからやり直してください。",
                "ko": "대상이 변경되어 확인이 만료되었습니다. 다시 확인한 후 재시도하세요.",
            ],
            "当前没有可确认的唯一目标。": [
                "zh-Hant": "目前沒有可確認的唯一目標。",
                "en": "There is no single target to confirm.",
                "ja": "確認できる唯一の対象がありません。",
                "ko": "확인할 단일 대상이 없습니다.",
            ],
            "该操作会抹除该设备上的全部数据，且本机无法中止底层恢复。": [
                "zh-Hant": "此操作會抹除該裝置上的全部資料，且本機無法中止底層恢復。",
                "en": "This operation erases all data on the device, and the host cannot abort the low-level restore.",
                "ja": "この操作はデバイス上のすべてのデータを消去し、本機から低レベルの復元を中止できません。",
                "ko": "이 작업은 해당 기기의 모든 데이터를 지우며 이 Mac에서는 저수준 복원을 중단할 수 없습니다.",
            ],
            "深度诊断 Restore（仅抹盘）": [
                "zh-Hant": "深度診斷 Restore（僅抹除）",
                "en": "Deep Diagnostic Restore (Erase Only)",
                "ja": "詳細診断 Restore（消去のみ）",
                "ko": "심층 진단 Restore(지우기 전용)",
            ],
            "用于故障板深度诊断：通过独立签名子进程开启设备端文件日志，捕获完整 restore output。本版只开放抹盘 Restore，不提供 Revive。": [
                "zh-Hant": "用於故障板深度診斷：透過獨立簽章子程序開啟裝置端檔案日誌，擷取完整 restore output。本版僅開放抹除 Restore，不提供 Revive。",
                "en": "For in-depth diagnostics of faulty boards: an independently signed subprocess enables on-device file logging and captures the complete restore output. This version offers only erase Restore; Revive is not available.",
                "ja": "故障ボードの詳細診断用です。独立署名された子プロセスでデバイス側のファイルログを有効にし、restore output を完全に取得します。本バージョンでは消去 Restore のみを提供し、Revive は提供しません。",
                "ko": "고장 보드 심층 진단용입니다. 독립 서명된 하위 프로세스에서 기기 측 파일 로그를 활성화하고 전체 restore output을 캡처합니다. 이 버전에서는 지우기 Restore만 제공하며 Revive는 제공하지 않습니다.",
            ],
            "唯一目标设备": [
                "zh-Hant": "唯一目標裝置",
                "en": "Single target device",
                "ja": "対象デバイスは 1 台のみ",
                "ko": "단일 대상 기기",
            ],
            "未发现处于 DFU/恢复模式的设备。": [
                "zh-Hant": "未發現處於 DFU/恢復模式的裝置。",
                "en": "No device found in DFU or recovery mode.",
                "ja": "DFU／リカバリモードのデバイスが見つかりません。",
                "ko": "DFU/복구 모드에 있는 기기를 찾지 못했습니다.",
            ],
            "选择 IPSW…": [
                "zh-Hant": "選擇 IPSW…",
                "en": "Choose IPSW…",
                "ja": "IPSW を選択…",
                "ko": "IPSW 선택…",
            ],
            "抹盘风险：该操作会擦除设备上的全部数据，无法撤销，且本机无法中止底层恢复。请先确认已备份并得到用户授权。": [
                "zh-Hant": "抹除風險：此操作會擦除裝置上的全部資料，無法復原，且本機無法中止底層恢復。請先確認已備份並取得使用者授權。",
                "en": "Erase risk: this operation erases all data on the device and cannot be undone. The host cannot abort the low-level restore. Confirm the backup and user authorization first.",
                "ja": "消去のリスク：この操作はデバイス上のすべてのデータを消去し、元に戻せません。また、本機から低レベルの復元を中止できません。事前にバックアップとユーザーの許可を確認してください。",
                "ko": "지우기 위험: 이 작업은 기기의 모든 데이터를 지우며 되돌릴 수 없습니다. 또한 이 Mac에서는 저수준 복원을 중단할 수 없습니다. 먼저 백업과 사용자 승인을 확인하세요.",
            ],
            "我确认对该设备执行抹盘 Restore，并已知悉数据将被清除": [
                "zh-Hant": "我確認對該裝置執行抹除 Restore，並已知悉資料將被清除",
                "en": "I confirm the erase Restore for this device and understand that all data will be erased",
                "ja": "このデバイスで消去 Restore を実行し、データが消去されることを理解しました",
                "ko": "이 기기에서 지우기 Restore를 실행하며 모든 데이터가 삭제됨을 확인합니다",
            ],
            "开始深度诊断 Restore…": [
                "zh-Hant": "開始深度診斷 Restore…",
                "en": "Start deep diagnostic Restore…",
                "ja": "詳細診断 Restore を開始…",
                "ko": "심층 진단 Restore 시작…",
            ],
            "设备结果": [
                "zh-Hant": "裝置結果",
                "en": "Device result",
                "ja": "デバイス結果",
                "ko": "기기 결과",
            ],
            "回调数": [
                "zh-Hant": "回呼數",
                "en": "Callbacks",
                "ja": "コールバック数",
                "ko": "콜백 수",
            ],
            "打开证据目录": [
                "zh-Hant": "開啟證據目錄",
                "en": "Open evidence folder",
                "ja": "証跡フォルダを開く",
                "ko": "증거 폴더 열기",
            ],
            "导出证据副本": [
                "zh-Hant": "匯出證據副本",
                "en": "Export evidence copy",
                "ja": "証跡のコピーを書き出す",
                "ko": "증거 사본 내보내기",
            ],
            "导出失败，可重试；原始证据未被改动。": [
                "zh-Hant": "匯出失敗，可重試；原始證據未被變更。",
                "en": "Export failed. Try again; the original evidence is unchanged.",
                "ja": "書き出しに失敗しました。再試行できます。元の証跡は変更されていません。",
                "ko": "내보내기에 실패했습니다. 다시 시도할 수 있으며 원본 증거는 변경되지 않았습니다.",
            ],
            "已导出证据副本。": [
                "zh-Hant": "已匯出證據副本。",
                "en": "Evidence copy exported.",
                "ja": "証跡のコピーを書き出しました。",
                "ko": "증거 사본을 내보냈습니다.",
            ],
            "成功（设备终态 Successful）": [
                "zh-Hant": "成功（裝置終態 Successful）",
                "en": "Success (device terminal state: Successful)",
                "ja": "成功（デバイス終端状態：Successful）",
                "ko": "성공(기기 최종 상태 Successful)",
            ],
            "失败（设备终态 Failed）": [
                "zh-Hant": "失敗（裝置終態 Failed）",
                "en": "Failure (device terminal state: Failed)",
                "ja": "失敗（デバイス終端状態：Failed）",
                "ko": "실패(기기 최종 상태 Failed)",
            ],
            "未知（无设备终态）": [
                "zh-Hant": "未知（無裝置終態）",
                "en": "Unknown (no device terminal state)",
                "ja": "不明（デバイス終端状態なし）",
                "ko": "알 수 없음(기기 최종 상태 없음)",
            ],
            "设备拓扑已变化，抹盘确认已失效，请重新核对。": [
                "zh-Hant": "裝置拓撲已變更，抹除確認已失效，請重新核對。",
                "en": "Device topology changed; the erase confirmation is no longer valid. Review the device again.",
                "ja": "デバイスの構成が変わり、消去の確認は無効になりました。もう一度確認してください。",
                "ko": "기기 토폴로지가 변경되어 지우기 확인이 만료되었습니다. 다시 확인하세요.",
            ],
            "诊断进程正在运行。": [
                "zh-Hant": "診斷程序正在執行。",
                "en": "A diagnostic process is running.",
                "ja": "診断プロセスが実行中です。",
                "ko": "진단 프로세스가 실행 중입니다.",
            ],
            "检出多台 DFU/恢复设备；深度模式只允许唯一目标。": [
                "zh-Hant": "偵測到多台 DFU/恢復裝置；深度模式只允許唯一目標。",
                "en": "Multiple DFU or recovery devices detected; deep mode allows only one target.",
                "ja": "DFU／リカバリデバイスが複数検出されました。詳細モードでは 1 台のみ対象にできます。",
                "ko": "DFU/복구 모드 기기가 여러 대 감지되었습니다. 심층 모드에서는 하나의 대상만 허용됩니다.",
            ],
            "设备指纹不可用，已禁用开始。": [
                "zh-Hant": "裝置指紋不可用，開始已停用。",
                "en": "Device fingerprint unavailable; Start is disabled.",
                "ja": "デバイス指紋を利用できないため、開始を無効にしました。",
                "ko": "기기 지문을 사용할 수 없어 시작을 비활성화했습니다.",
            ],
            "无法可靠取得设备 ECID，已禁用开始。": [
                "zh-Hant": "無法可靠取得裝置 ECID，開始已停用。",
                "en": "Device ECID could not be obtained reliably; Start is disabled.",
                "ja": "デバイスの ECID を確実に取得できないため、開始を無効にしました。",
                "ko": "기기 ECID를 안정적으로 가져올 수 없어 시작을 비활성화했습니다.",
            ],
            "请选择本地 IPSW 文件。": [
                "zh-Hant": "請選擇本機 IPSW 檔案。",
                "en": "Choose a local IPSW file.",
                "ja": "ローカルの IPSW ファイルを選択してください。",
                "ko": "로컬 IPSW 파일을 선택하세요.",
            ],
            "所选 IPSW 不可用或不是有效的本地固件。": [
                "zh-Hant": "所選 IPSW 不可用，或不是有效的本機韌體。",
                "en": "The selected IPSW is unavailable or is not valid local firmware.",
                "ja": "選択した IPSW は利用できないか、有効なローカルファームウェアではありません。",
                "ko": "선택한 IPSW를 사용할 수 없거나 유효한 로컬 펌웨어가 아닙니다.",
            ],
            "需要勾选抹盘确认后才能开始。": [
                "zh-Hant": "需要勾選抹除確認後才能開始。",
                "en": "Select the erase confirmation to start.",
                "ja": "開始するには消去の確認にチェックを入れてください。",
                "ko": "시작하려면 지우기 확인을 선택해야 합니다.",
            ],
            "当前无法开始。": [
                "zh-Hant": "目前無法開始。",
                "en": "Cannot start now.",
                "ja": "現在は開始できません。",
                "ko": "현재 시작할 수 없습니다.",
            ],
            "需要再次确认对当前这一个目标抹盘执行。": [
                "zh-Hant": "需要再次確認對目前這一個目標抹除執行。",
                "en": "Confirm the erase again for this single target.",
                "ja": "現在の 1 台の対象に対して消去を再確認してください。",
                "ko": "현재 이 단일 대상에 대한 지우기를 다시 확인해야 합니다.",
            ],
            "确认绑定的目标已变化，请重新确认。": [
                "zh-Hant": "確認綁定的目標已變更，請重新確認。",
                "en": "The bound target changed; confirm again.",
                "ja": "紐付けられた対象が変わったため、再確認してください。",
                "ko": "바인딩된 대상이 변경되었습니다. 다시 확인하세요.",
            ],
            "正在取得互斥并复核设备…": [
                "zh-Hant": "正在取得互斥並重新核驗裝置…",
                "en": "Acquiring the restore lock and revalidating the device…",
                "ja": "排他ロックを取得し、デバイスを再確認しています…",
                "ko": "상호 배제 잠금을 획득하고 기기를 다시 확인하는 중…",
            ],
            "检测到上一次诊断子进程仍在运行（PID ": [
                "zh-Hant": "偵測到上一次診斷子程序仍在執行（PID ",
                "en": "A previous diagnostic subprocess is still running (PID ",
                "ja": "前回の診断プロセスがまだ実行中です（PID ",
                "ko": "이전 진단 하위 프로세스가 아직 실행 중입니다(PID ",
            ],
            "）；已拒绝开始。": [
                "zh-Hant": "）；已拒絕開始。",
                "en": "); start was refused.",
                "ja": "）。開始を拒否しました。",
                "ko": "). 시작을 거부했습니다.",
            ],
            "诊断所有者记录不可读；已拒接开始以防并发抹盘。": [
                "zh-Hant": "無法讀取診斷所有者記錄；為避免並行抹除，已拒絕開始。",
                "en": "The diagnostic owner record is unreadable; start was refused to prevent concurrent erases.",
                "ja": "診断所有者の記録を読み取れないため、同時消去を防ぐため開始を拒否しました。",
                "ko": "진단 소유자 기록을 읽을 수 없어 동시 지우기를 방지하기 위해 시작을 거부했습니다.",
            ],
            "已有刷机或诊断任务在进行中。": [
                "zh-Hant": "已有刷機或診斷任務正在進行中。",
                "en": "A restore or diagnostic task is already running.",
                "ja": "復元または診断タスクがすでに実行中です。",
                "ko": "이미 복원 또는 진단 작업이 진행 중입니다.",
            ],
            "无法取得刷机互斥：": [
                "zh-Hant": "無法取得刷機互斥：",
                "en": "Unable to acquire the restore lock: ",
                "ja": "復元の排他ロックを取得できません: ",
                "ko": "복원 잠금을 획득할 수 없습니다: ",
            ],
            "无法写入在制标记，已拒绝开始。": [
                "zh-Hant": "無法寫入進行中標記，已拒絕開始。",
                "en": "Could not write the in-progress marker; start was refused.",
                "ja": "処理中マーカーを書き込めないため、開始を拒否しました。",
                "ko": "진행 중 마커를 기록할 수 없어 시작을 거부했습니다.",
            ],
            "检测到 Apple Configurator / cfgutil 恢复任务占用，已拒绝。": [
                "zh-Hant": "偵測到 Apple Configurator / cfgutil 恢復任務佔用，已拒絕。",
                "en": "An Apple Configurator / cfgutil restore task is active; refused.",
                "ja": "Apple Configurator / cfgutil の復元タスクが使用中のため、拒否しました。",
                "ko": "Apple Configurator / cfgutil 복원 작업이 사용 중이라 거부했습니다.",
            ],
            "复核失败：设备身份或数量已变化，确认已失效。": [
                "zh-Hant": "重新核驗失敗：裝置身分或數量已變更，確認已失效。",
                "en": "Revalidation failed: device identity or count changed; the confirmation expired.",
                "ja": "再確認に失敗しました。デバイスの識別情報または台数が変わったため、確認は無効です。",
                "ko": "재확인 실패: 기기 신원 또는 수량이 변경되어 확인이 만료되었습니다.",
            ],
            "前置条件不再成立。": [
                "zh-Hant": "前置條件不再成立。",
                "en": "Preconditions are no longer met.",
                "ja": "前提条件を満たさなくなりました。",
                "ko": "사전 조건이 더 이상 충족되지 않습니다.",
            ],
            "无法创建会话证据目录：": [
                "zh-Hant": "無法建立工作階段證據目錄：",
                "en": "Unable to create the session evidence folder: ",
                "ja": "セッション証跡フォルダを作成できません: ",
                "ko": "세션 증거 폴더를 만들 수 없습니다: ",
            ],
            "诊断进程已启动；设备可能仍在恢复。": [
                "zh-Hant": "診斷程序已啟動；裝置可能仍在恢復。",
                "en": "The diagnostic process has started; the device may still be restoring.",
                "ja": "診断プロセスを開始しました。デバイスはまだ復元中の可能性があります。",
                "ko": "진단 프로세스가 시작되었습니다. 기기는 아직 복원 중일 수 있습니다.",
            ],
            "子进程拒绝执行：": [
                "zh-Hant": "子程序拒絕執行：",
                "en": "The subprocess refused: ",
                "ja": "子プロセスが実行を拒否しました: ",
                "ko": "하위 프로세스가 실행을 거부했습니다: ",
            ],
            "停止诊断进程": [
                "zh-Hant": "停止診斷程序",
                "en": "Stop diagnostic process",
                "ja": "診断プロセスを停止",
                "ko": "진단 프로세스 중지",
            ],
            "停止只会结束本机诊断进程；设备可能仍在恢复，请以子进程最终退出的设备结果为准。": [
                "zh-Hant": "停止只會結束本機診斷程序；裝置可能仍在恢復，請以子程序最終退出時的裝置結果為準。",
                "en": "Stop only ends the diagnostic process on this Mac. The device may still be restoring; rely on the device result reported when the subprocess exits.",
                "ja": "停止は本機の診断プロセスのみを終了します。デバイスはまだ復元中の可能性があるため、子プロセス終了時のデバイス結果を確認してください。",
                "ko": "중지는 이 Mac의 진단 프로세스만 종료합니다. 기기는 아직 복원 중일 수 있으므로 하위 프로세스가 종료될 때의 기기 결과를 기준으로 하세요.",
            ],
            "已请求停止诊断进程；等待进程退出，设备可能仍在恢复。": [
                "zh-Hant": "已請求停止診斷程序；正在等待程序結束，裝置可能仍在恢復。",
                "en": "Stop requested for the diagnostic process; waiting for it to exit. The device may still be restoring.",
                "ja": "診断プロセスの停止を要求しました。プロセスの終了を待機しています。デバイスはまだ復元中の可能性があります。",
                "ko": "진단 프로세스 중지를 요청했습니다. 프로세스 종료를 기다리는 중이며 기기는 아직 복원 중일 수 있습니다.",
            ],
            "设备已报告 Successful；诊断进程随后被停止，设备成功结果仍保留。": [
                "zh-Hant": "裝置已回報 Successful；診斷程序隨後被停止，裝置成功結果仍保留。",
                "en": "The device reported Successful. The diagnostic process was stopped afterward; the device success result is retained.",
                "ja": "デバイスは Successful を報告しました。その後診断プロセスを停止しましたが、デバイスの成功結果は保持されます。",
                "ko": "기기가 Successful을 보고했습니다. 이후 진단 프로세스가 중지되었지만 기기 성공 결과는 유지됩니다.",
            ],
            "设备已报告 Successful。": [
                "zh-Hant": "裝置已回報 Successful。",
                "en": "The device reported Successful.",
                "ja": "デバイスは Successful を報告しました。",
                "ko": "기기가 Successful을 보고했습니다.",
            ],
            "设备已报告 Failed；诊断进程随后被停止，设备失败结果仍保留。": [
                "zh-Hant": "裝置已回報 Failed；診斷程序隨後被停止，裝置失敗結果仍保留。",
                "en": "The device reported Failed. The diagnostic process was stopped afterward; the device failure result is retained.",
                "ja": "デバイスは Failed を報告しました。その後診断プロセスを停止しましたが、デバイスの失敗結果は保持されます。",
                "ko": "기기가 Failed를 보고했습니다. 이후 진단 프로세스가 중지되었지만 기기 실패 결과는 유지됩니다.",
            ],
            "设备已报告 Failed。": [
                "zh-Hant": "裝置已回報 Failed。",
                "en": "The device reported Failed.",
                "ja": "デバイスは Failed を報告しました。",
                "ko": "기기가 Failed를 보고했습니다.",
            ],
            "已中断，设备结果未知。": [
                "zh-Hant": "已中斷，裝置結果未知。",
                "en": "Interrupted; the device result is unknown.",
                "ja": "中断されました。デバイスの結果は不明です。",
                "ko": "중단되었습니다. 기기 결과를 알 수 없습니다.",
            ],
            "以独立签名子进程开启设备端文件日志，仅用于故障板定位；只开放抹盘 Restore。": [
                "zh-Hant": "以獨立簽章子程序開啟裝置端檔案日誌，僅用於故障板定位；只開放抹除 Restore。",
                "en": "Enables on-device file logging through an independently signed subprocess for faulty-board diagnosis only; only erase Restore is available.",
                "ja": "故障ボードの特定にのみ使用します。独立署名された子プロセスでデバイス側のファイルログを有効にし、消去 Restore のみを提供します。",
                "ko": "고장 보드 진단 전용입니다. 독립 서명된 하위 프로세스에서 기기 측 파일 로그를 활성화하고 지우기 Restore만 제공합니다.",
            ],
            "被动监听模式仍是默认入口；深度模式不会自动触发。": [
                "zh-Hant": "被動監聽模式仍是預設入口；深度模式不會自動觸發。",
                "en": "Passive monitoring remains the default entry; deep mode is never triggered automatically.",
                "ja": "パッシブ監視モードが引き続き既定の入口です。詳細モードは自動では起動しません。",
                "ko": "패시브 모니터링 모드가 여전히 기본 진입점이며 심층 모드는 자동으로 시작되지 않습니다.",
            ],
        ]
        if let localized = deepRestoreCopy[source]?[code] { return localized }
        // Helper 授权失败诊断：headline/guidance 与「打开系统设置」按钮（四语齐备）。
        let helperAuthorizationCopy: [String: [String: String]] = [
            "App 正从只读的临时位置运行（App Translocation），系统不会弹出授权对话框。": [
                "zh-Hant": "App 正從唯讀的暫時位置執行（App Translocation），系統不會彈出授權對話框。",
                "en": "The App is running from a read-only temporary location（App Translocation）, so the system will not show the authorization dialog.",
                "ja": "App は読み取り専用の一時的な場所（App Translocation）から実行されているため、システムは認証ダイアログを表示しません。",
                "ko": "App이 읽기 전용 임시 위치（App Translocation）에서 실행 중이라 시스템에서 승인 대화상자가 표시되지 않습니다.",
            ],
            "请把 App 拖到「应用程序」文件夹后再打开，然后重试安装 Helper。": [
                "zh-Hant": "請將 App 拖到「應用程式」資料夾後再開啟，然後重試安裝 Helper。",
                "en": "Drag the App to the 「Applications」 folder, open it again, then retry installing the Helper.",
                "ja": "App を「アプリケーション」フォルダにドラッグして開き直してから、Helper のインストールを再試行してください。",
                "ko": "App을 「응용 프로그램」 폴더로 드래그한 뒤 다시 열고, Helper 설치를 다시 시도하세요.",
            ],
            "App 不在「应用程序」文件夹，部分 macOS 版本会拒绝安装特权 Helper。": [
                "zh-Hant": "App 不在「應用程式」資料夾，部分 macOS 版本會拒絕安裝特權 Helper。",
                "en": "The App is not in the 「Applications」 folder; some macOS versions refuse to install a privileged Helper.",
                "ja": "App が「アプリケーション」フォルダにないため、一部の macOS バージョンでは特権 Helper のインストールが拒否されます。",
                "ko": "App이 「응용 프로그램」 폴더에 없어 일부 macOS 버전에서는 권한 있는 Helper 설치를 거부합니다.",
            ],
            "请把 App 移动到 /Applications 后重新打开，再执行安装。": [
                "zh-Hant": "請將 App 移到 /Applications 後重新開啟，再執行安裝。",
                "en": "Move the App to /Applications, reopen it, then install again.",
                "ja": "App を /Applications に移動して開き直してから、インストールを実行してください。",
                "ko": "App을 /Applications로 옮긴 뒤 다시 열고 설치를 실행하세요.",
            ],
            "App 内缺少 Helper 管理脚本，安装命令无法执行。": [
                "zh-Hant": "App 內缺少 Helper 管理腳本，安裝命令無法執行。",
                "en": "The App is missing the Helper management script, so the install command cannot run.",
                "ja": "App 内に Helper 管理スクリプトがないため、インストールコマンドを実行できません。",
                "ko": "App에 Helper 관리 스크립트가 없어 설치 명령을 실행할 수 없습니다.",
            ],
            "App 可能被裁剪或复制不完整；请使用完整的候选包重新安装。": [
                "zh-Hant": "App 可能被裁剪或複製不完整；請使用完整的候選套件重新安裝。",
                "en": "The App may have been trimmed or copied incompletely; reinstall from the complete candidate package.",
                "ja": "App が削減されているか、不完全にコピーされた可能性があります。完全な候補パッケージを使って再インストールしてください。",
                "ko": "App이 일부 삭제되었거나 불완전하게 복사되었을 수 있습니다. 완전한 후보 패키지로 다시 설치하세요.",
            ],
            "已取消管理员授权，管理命令未完成。": [
                "zh-Hant": "已取消管理員授權，管理指令未完成。",
                "en": "Administrator authorization was cancelled; no changes were made.",
                "ja": "管理者の認証がキャンセルされました。変更は行われていません。",
                "ko": "관리자 승인이 취소되었으며 아무 변경도 이루어지지 않았습니다.",
            ],
            "需要安装或修复 Helper 时，请重新点击并在系统对话框中输入管理员密码。": [
                "zh-Hant": "需要安裝或修復 Helper 時，請重新點擊並在系統對話框中輸入管理員密碼。",
                "en": "To install or repair the Helper, click again and enter the administrator password in the system dialog.",
                "ja": "Helper のインストールや修復が必要な場合は、もう一度クリックし、システムのダイアログで管理者パスワードを入力してください。",
                "ko": "Helper를 설치하거나 복구해야 할 때는 다시 클릭하고 시스템 대화상자에서 관리자 암호를 입력하세요.",
            ],
            "系统拒绝了本 App 的自动化（Apple Events）授权，因此不会出现密码框。": [
                "zh-Hant": "系統拒絕了本 App 的自動化（Apple Events）授權，因此不會出現密碼輸入框。",
                "en": "The system denied this App's Automation（Apple Events）authorization, so no password prompt will appear.",
                "ja": "システムが本 App の自動化（Apple Events）の認証を拒否したため、パスワード入力欄は表示されません。",
                "ko": "시스템이 이 App의 자동화（Apple Events）승인을 거부하여 암호 입력란이 표시되지 않습니다.",
            ],
            "请到「系统设置 → 隐私与安全性 → 自动化」允许本 App 控制「系统事件」，然后重试。": [
                "zh-Hant": "請到「系統設定 → 隱私權與安全性 → 自動化」允許本 App 控制「系統事件」，然後重試。",
                "en": "Open 「System Settings → Privacy & Security → Automation」, allow this App to control 「System Events」, then retry.",
                "ja": "「システム設定 → プライバシーとセキュリティ → オートメーション」で本 App に「システムイベント」の制御を許可してから、再試行してください。",
                "ko": "「시스템 설정 → 개인정보 보호 및 보안 → 자동화」에서 이 App이 「시스템 이벤트」를 제어하도록 허용한 뒤 다시 시도하세요.",
            ],
            "系统安全策略拒绝了本次授权请求。": [
                "zh-Hant": "系統安全策略拒絕了本次授權要求。",
                "en": "The system security policy denied this authorization request.",
                "ja": "システムのセキュリティポリシーが今回の認証リクエストを拒否しました。",
                "ko": "시스템 보안 정책이 이번 승인 요청을 거부했습니다.",
            ],
            "请到「系统设置 → 隐私与安全性」检查自动化/App 管理授权，或在「登录项与扩展」中批准后重试。": [
                "zh-Hant": "請到「系統設定 → 隱私權與安全性」檢查自動化/App 管理授權，或在「登入項目與擴充功能」中批准後重試。",
                "en": "Open 「System Settings → Privacy & Security」 and check Automation/App Management authorization, or approve it in 「Login Items & Extensions」, then retry.",
                "ja": "「システム設定 → プライバシーとセキュリティ」でオートメーション/App 管理の認証を確認するか、「ログイン項目と機能拡張」で承認してから再試行してください。",
                "ko": "「시스템 설정 → 개인정보 보호 및 보안」에서 자동화/App 관리 승인을 확인하거나, 「로그인 항목 및 확장 프로그램」에서 승인한 뒤 다시 시도하세요.",
            ],
            "Helper 已登记，但仍需你在系统设置中批准。": [
                "zh-Hant": "Helper 已登記，但仍需你在系統設定中批准。",
                "en": "The Helper is registered but still needs your approval in System Settings.",
                "ja": "Helper は登録済みですが、システム設定での承認がまだ必要です。",
                "ko": "Helper가 등록되었지만 시스템 설정에서 아직 승인이 필요합니다.",
            ],
            "请到「系统设置 → 通用 → 登录项与扩展」批准本 App 的后台项，然后回到这里点「重新检测」。": [
                "zh-Hant": "請到「系統設定 → 一般 → 登入項目與擴充功能」批准本 App 的背景項目，然後回到這裡點「重新檢測」。",
                "en": "Open 「System Settings → General → Login Items & Extensions」, approve this App's background item, then come back here and click 「Check Again」.",
                "ja": "「システム設定 → 一般 → ログイン項目と機能拡張」で本 App のバックグラウンド項目を承認し、ここに戻って「再確認」をクリックしてください。",
                "ko": "「시스템 설정 → 일반 → 로그인 항목 및 확장 프로그램」에서 이 App의 배경 항목을 승인한 뒤 여기로 돌아와 「다시 확인」을 클릭하세요.",
            ],
            "管理命令失败，未自动重试。": [
                "zh-Hant": "管理命令失敗，未自動重試。",
                "en": "The management command failed; no automatic retry was attempted.",
                "ja": "管理コマンドが失敗しました。自動再試行は行っていません。",
                "ko": "관리 명령이 실패했으며 자동으로 다시 시도하지 않았습니다.",
            ],
            "请查看下方输出尾部；如为权限相关，请检查「系统设置 → 隐私与安全性」与「登录项与扩展」。": [
                "zh-Hant": "請查看下方的輸出結尾；如與權限相關，請檢查「系統設定 → 隱私權與安全性」與「登入項目與擴充功能」。",
                "en": "Check the output tail below; if it relates to permissions, review 「System Settings → Privacy & Security」 and 「Login Items & Extensions」.",
                "ja": "下の出力の末尾を確認してください。権限に関係する場合は「システム設定 → プライバシーとセキュリティ」と「ログイン項目と機能拡張」を確認してください。",
                "ko": "아래 출력의 끝부분을 확인하세요. 권한과 관련된 경우 「시스템 설정 → 개인정보 보호 및 보안」과 「로그인 항목 및 확장 프로그램」을 확인하세요.",
            ],
            "等待系统授权超时，已停止等待。": [
                "zh-Hant": "等待系統授權逾時，已停止等待。",
                "en": "Timed out waiting for system authorization; waiting has stopped.",
                "ja": "システムの認証待ちがタイムアウトしたため、待機を停止しました。",
                "ko": "시스템 승인 대기가 시간 초과되어 대기를 중단했습니다.",
            ],
            "授权对话框可能被其它窗口遮挡或未出现。请先把 App 置于前台，并确认「系统设置 → 隐私与安全性」允许后重试。注意：本页只是停止等待，系统里已发出的授权请求可能仍在等待你的确认。": [
                "zh-Hant": "授權對話框可能被其他視窗遮擋或未出現。請先將 App 切換到前景，確認「系統設定 → 隱私權與安全性」允許後重試；本機不會在背景繼續執行管理命令。",
                "en": "The authorization dialog may be hidden behind another window or may not have appeared. Bring the App to the front, confirm that 「System Settings → Privacy & Security」 allows it, then retry; this Mac will not keep running the management command in the background.",
                "ja": "認証ダイアログが他のウインドウに隠れているか、表示されていない可能性があります。App を前面に移動し、「システム設定 → プライバシーとセキュリティ」で許可されていることを確認してから再試行してください。本機がバックグラウンドで管理コマンドを実行し続けることはありません。",
                "ko": "승인 대화상자가 다른 창에 가려졌거나 표시되지 않았을 수 있습니다. App을 앞으로 가져와 「시스템 설정 → 개인정보 보호 및 보안」에서 허용되었는지 확인한 뒤 다시 시도하세요. 이 Mac은 백그라운드에서 관리 명령을 계속 실행하지 않습니다.",
            ],
            "已有管理操作进行中。": [
                "zh-Hant": "已有管理操作進行中。",
                "en": "A management operation is already running.",
                "ja": "別の管理操作を実行中です。",
                "ko": "이미 관리 작업이 진행 중입니다.",
            ],
            "请等待当前操作结束；若长时间无响应，请回到本页重新检测。": [
                "zh-Hant": "請等待目前操作結束；若長時間無回應，請回到本頁重新檢測。",
                "en": "Wait for the current operation to finish; if it stays unresponsive for a long time, return to this page and check again.",
                "ja": "現在の操作が終了するまでお待ちください。長時間応答がない場合は、このページに戻って再確認してください。",
                "ko": "현재 작업이 끝날 때까지 기다리세요. 오랫동안 응답이 없으면 이 페이지로 돌아와 다시 확인하세요.",
            ],
            "当前 Helper 状态不提供该管理动作。": [
                "zh-Hant": "目前的 Helper 狀態不提供該管理動作。",
                "en": "The current Helper state does not offer this management action.",
                "ja": "現在の Helper の状態では、この管理操作を提供していません。",
                "ko": "현재 Helper 상태에서는 이 관리 작업을 제공하지 않습니다.",
            ],
            "请先点「重新检测」让状态刷新，再选择可用动作。": [
                "zh-Hant": "請先點「重新檢測」讓狀態重新整理，再選擇可用的動作。",
                "en": "Click 「Check Again」 to refresh the state first, then choose an available action.",
                "ja": "まず「再確認」をクリックして状態を更新してから、使用可能な操作を選択してください。",
                "ko": "먼저 「다시 확인」을 클릭해 상태를 새로 고친 뒤 사용 가능한 작업을 선택하세요.",
            ],
            "未配置命令执行器，无法执行管理命令。": [
                "zh-Hant": "未設定命令執行器，無法執行管理命令。",
                "en": "No command executor is configured, so the management command cannot run.",
                "ja": "コマンド実行プログラムが設定されていないため、管理コマンドを実行できません。",
                "ko": "명령 실행기가 구성되지 않아 관리 명령을 실행할 수 없습니다.",
            ],
            "这是包装/测试构建的限制；请使用正式候选包。": [
                "zh-Hant": "這是封裝/測試建置的限制；請使用正式候選套件。",
                "en": "This is a limitation of the wrapper/test build; use the official candidate package.",
                "ja": "これはラッパー／テストビルドの制限です。正式な候補パッケージを使用してください。",
                "ko": "이것은 래퍼/테스트 빌드의 제한입니다. 정식 후보 패키지를 사용하세요.",
            ],
            "打开系统设置": [
                "zh-Hant": "開啟系統設定",
                "en": "Open System Settings",
                "ja": "システム設定を開く",
                "ko": "시스템 설정 열기",
            ],
            "无法启动管理命令。": [
                "zh-Hant": "無法啟動管理指令。",
                "en": "Could not start the management command.",
                "ja": "管理コマンドを開始できませんでした。",
                "ko": "관리 명령을 시작할 수 없습니다.",
            ],
            "请确认 App 完整、未被子进程限制拦截，然后重试；仍失败请重新安装候选包。": [
                "zh-Hant": "請確認 App 完整、未被子行程限制攔截，然後重試；仍失敗請重新安裝候選包。",
                "en": "Make sure the App is complete and not blocked by child-process restrictions, then retry; if it still fails, reinstall the candidate package.",
                "ja": "App が完全で、子プロセスの制限でブロックされていないことを確認して再試行してください。それでも失敗する場合は候補パッケージを再インストールしてください。",
                "ko": "App이 온전하고 하위 프로세스 제한에 막히지 않았는지 확인한 후 다시 시도하세요. 계속 실패하면 후보 패키지를 다시 설치하세요.",
            ],
            "正在请求系统授权，请在弹出的系统对话框中确认。": [
                "zh-Hant": "正在請求系統授權，請在彈出的系統對話框中確認。",
                "en": "Requesting system authorization. Confirm it in the dialog that appears.",
                "ja": "システム認可を要求しています。表示されたダイアログで確認してください。",
                "ko": "시스템 승인을 요청하는 중입니다. 표시되는 대화상자에서 확인하세요.",
            ],
            "Helper 授权失败": [
                "zh-Hant": "Helper 授權失敗",
                "en": "Helper authorization failed",
                "ja": "Helper の認可に失敗しました",
                "ko": "Helper 승인 실패",
            ],
            "好": [
                "zh-Hant": "確定",
                "en": "OK",
                "ja": "OK",
                "ko": "확인",
            ],
            "失败摘要：": [
                "zh-Hant": "失敗摘要：",
                "en": "Failure summary: ",
                "ja": "失敗の概要：",
                "ko": "실패 요약: ",
            ],
            "阶段：": [
                "zh-Hant": "階段：",
                "en": "Stage: ",
                "ja": "段階：",
                "ko": "단계: ",
            ],
            "错误码：": [
                "zh-Hant": "錯誤碼：",
                "en": "Error code: ",
                "ja": "エラーコード：",
                "ko": "오류 코드: ",
            ],
        ]
        if let localized = helperAuthorizationCopy[source]?[code] { return localized }
        // Deep-R3：历史记录区、「RLM 日志」简报、固件库选择与异常退出说明新增文案（四语齐备）。
        let deepR3Copy: [String: [String: String]] = [
            "固件库暂无可用的本地 IPSW；请用下方按钮手动选择。": [
                "zh-Hant": "韌體庫暫無可用的本機 IPSW；請用下方按鈕手動選擇。",
                "en": "No usable local IPSW in the firmware library; choose one with the button below.",
                "ja": "ファームウェアライブラリに使用可能なローカル IPSW がありません。下のボタンから選択してください。",
                "ko": "펌웨어 라이브러리에 사용 가능한 로컬 IPSW가 없습니다. 아래 버튼으로 직접 선택하세요.",
            ],
            "请选择固件库中的 IPSW": [
                "zh-Hant": "請選擇韌體庫中的 IPSW",
                "en": "Choose an IPSW from the firmware library",
                "ja": "ファームウェアライブラリの IPSW を選択",
                "ko": "펌웨어 라이브러리에서 IPSW 선택",
            ],
            "已自动继承「固件与恢复」界面当前选中的固件。": [
                "zh-Hant": "已自動繼承「韌體與恢復」介面目前選取的韌體。",
                "en": "Automatically inherited the firmware currently selected in Firmware & Recovery.",
                "ja": "「ファームウェアと復元」画面で現在選択中のファームウェアを自動的に引き継ぎました。",
                "ko": "「펌웨어 및 복원」 화면에서 현재 선택된 펌웨어를 자동으로 가져왔습니다.",
            ],
            "深度诊断记录": [
                "zh-Hant": "深度診斷記錄",
                "en": "Deep diagnostic records",
                "ja": "詳細診断の記録",
                "ko": "심층 진단 기록",
            ],
            "暂无深度诊断会话。深度诊断结束后会自动出现在这里。": [
                "zh-Hant": "尚無深度診斷工作階段。深度診斷結束後會自動顯示在這裡。",
                "en": "No deep diagnostic sessions yet. They appear here automatically after a deep diagnostic finishes.",
                "ja": "詳細診断セッションはまだありません。詳細診断の終了後、ここに自動的に表示されます。",
                "ko": "아직 심층 진단 세션이 없습니다. 심층 진단이 끝나면 여기에 자동으로 표시됩니다.",
            ],
            "查看简报": [
                "zh-Hant": "檢視簡報",
                "en": "View brief",
                "ja": "ブリーフを表示",
                "ko": "브리프 보기",
            ],
            "导出副本": [
                "zh-Hant": "匯出副本",
                "en": "Export copy",
                "ja": "コピーを書き出す",
                "ko": "사본 내보내기",
            ],
            "导出失败；原始证据未改动。": [
                "zh-Hant": "匯出失敗；原始證據未被更動。",
                "en": "Export failed; the original evidence was not modified.",
                "ja": "書き出しに失敗しました。元の証拠は変更されていません。",
                "ko": "내보내기에 실패했습니다. 원본 증거는 변경되지 않았습니다.",
            ],
            "已导出副本。": [
                "zh-Hant": "已匯出副本。",
                "en": "Copy exported.",
                "ja": "コピーを書き出しました。",
                "ko": "사본을 내보냈습니다.",
            ],
            "诊断简报": [
                "zh-Hant": "診斷簡報",
                "en": "Diagnostic brief",
                "ja": "診断ブリーフ",
                "ko": "진단 브리프",
            ],
            "上一次诊断子进程可能尚在启动；已拒绝开始以防并发抹盘。": [
                "zh-Hant": "上一次診斷子程序可能仍在啟動中；已拒絕開始以防同時抹除。",
                "en": "The previous diagnostic subprocess may still be starting; start was refused to prevent concurrent erasing.",
                "ja": "前回の診断サブプロセスがまだ起動中である可能性があります。同時消去を防ぐため開始を拒否しました。",
                "ko": "이전 진단 하위 프로세스가 아직 시작 중일 수 있습니다. 동시 지우기를 막기 위해 시작을 거부했습니다.",
            ],
            "已启动，正在等待设备终态（最长 ": [
                "zh-Hant": "已啟動，正在等待裝置終態（最長 ",
                "en": "Started; waiting for the device terminal state（up to ",
                "ja": "起動しました。デバイスの最終状態を待機中（最大 ",
                "ko": "시작되었습니다. 기기 최종 상태 대기 중(최대 ",
            ],
            " 秒）…": [
                "zh-Hant": " 秒）…",
                "en": " s）…",
                "ja": " 秒）…",
                "ko": "초)…",
            ],
            "原因：等待设备终态超时（未收到 Successful/Failed）。": [
                "zh-Hant": "原因：等待裝置終態逾時（未收到 Successful/Failed）。",
                "en": "Reason: timed out waiting for the device terminal state（no Successful/Failed received）.",
                "ja": "理由：デバイスの最終状態の待機がタイムアウトしました（Successful/Failed を受信していません）。",
                "ko": "이유: 기기 최종 상태 대기 시간 초과(Successful/Failed 미수신).",
            ],
            "原因：诊断进程被停止（SIGTERM）。": [
                "zh-Hant": "原因：診斷程序被停止（SIGTERM）。",
                "en": "Reason: the diagnostic process was stopped（SIGTERM）.",
                "ja": "理由：診断プロセスが停止されました（SIGTERM）。",
                "ko": "이유: 진단 프로세스가 중지되었습니다(SIGTERM).",
            ],
            "原因：前置校验拒绝，未发起 Restore。": [
                "zh-Hant": "原因：前置校驗拒絕，未發起 Restore。",
                "en": "Reason: preflight checks refused; Restore was not started.",
                "ja": "理由：事前チェックで拒否され、Restore は開始されていません。",
                "ko": "이유: 사전 검사에서 거부되어 Restore가 시작되지 않았습니다.",
            ],
            "原因：框架或符号不可用。": [
                "zh-Hant": "原因：框架或符號不可用。",
                "en": "Reason: framework or symbols unavailable.",
                "ja": "理由：フレームワークまたはシンボルを利用できません。",
                "ko": "이유: 프레임워크 또는 심볼을 사용할 수 없습니다.",
            ],
            "原因：子进程异常退出（可能有崩溃）。": [
                "zh-Hant": "原因：子程序異常結束（可能有崩潰）。",
                "en": "Reason: the subprocess exited abnormally（possible crash）.",
                "ja": "理由：サブプロセスが異常終了しました（クラッシュの可能性）。",
                "ko": "이유: 하위 프로세스가 비정상 종료되었습니다(충돌 가능성).",
            ],
            "退出码：": [
                "zh-Hant": "退出碼：",
                "en": "Exit code: ",
                "ja": "終了コード：",
                "ko": "종료 코드: ",
            ],
            "终态原因：": [
                "zh-Hant": "終態原因：",
                "en": "Terminal reason: ",
                "ja": "最終状態の理由：",
                "ko": "최종 상태 이유: ",
            ],
            "最后回调：": [
                "zh-Hant": "最後回調：",
                "en": "Last callback: ",
                "ja": "最後のコールバック：",
                "ko": "마지막 콜백: ",
            ],
            "提示：真实抹盘 Restore 可能仍在设备上继续；请以设备实际状态为准，勿立即重试。": [
                "zh-Hant": "提示：真實抹除 Restore 可能仍在裝置上繼續；請以裝置實際狀態為準，勿立即重試。",
                "en": "Note: the actual erase Restore may still be running on the device; use the device's actual state as the source of truth and do not retry immediately.",
                "ja": "ヒント：実際の消去 Restore はデバイス上でまだ続いている可能性があります。デバイスの実際の状態を確認し、すぐに再試行しないでください。",
                "ko": "안내: 실제 지우기 Restore가 기기에서 계속 실행 중일 수 있습니다. 기기의 실제 상태를 기준으로 하며 즉시 재시도하지 마세요.",
            ],
            "设备恢复中，无法中止": [
                "zh-Hant": "裝置恢復中，無法中止",
                "en": "Device restore in progress — cannot abort",
                "ja": "デバイス復元中のため中止できません",
                "ko": "기기 복원 중이라 중단할 수 없습니다",
            ],
            "诊断所有者记录写入失败，已中止本次会话（未发起 Restore）。": [
                "zh-Hant": "診斷所有者記錄寫入失敗，已中止本次工作階段（未發起 Restore）。",
                "en": "Failed to write the diagnostic owner record; this session was aborted before any Restore was started.",
                "ja": "診断所有者レコードの書き込みに失敗したため、Restore を発起せずにこのセッションを中止しました。",
                "ko": "진단 소유자 기록을 쓰지 못해 Restore를 시작하지 않고 이 세션을 중단했습니다.",
            ],
            "证据写入不完整：": [
                "zh-Hant": "證據寫入不完整：",
                "en": "Evidence write incomplete: ",
                "ja": "証拠の書き込みが不完全です：",
                "ko": "증거 쓰기가 불완전합니다: ",
            ],
        ]
        if let localized = deepR3Copy[source]?[code] { return localized }
        // Deep-R4：导出面板反馈、进度/遥测与阶段文案、导出面板与错误说明（四语齐备）。
        let deepR4Copy: [String: [String: String]] = [
            "已导出：": [
                "zh-Hant": "已匯出：",
                "en": "Exported: ",
                "ja": "書き出しました：",
                "ko": "내보냈습니다: ",
            ],
            "导出位置：": [
                "zh-Hant": "匯出位置：",
                "en": "Export location: ",
                "ja": "書き出し先：",
                "ko": "내보내기 위치: ",
            ],
            "已运行 ": [
                "zh-Hant": "已執行 ",
                "en": "Running for ",
                "ja": "実行時間 ",
                "ko": "실행 시간 ",
            ],
            "枚举设备与前置校验": [
                "zh-Hant": "列舉裝置與前置檢查",
                "en": "Enumerating devices and running preflight checks",
                "ja": "デバイスの列挙と事前チェック",
                "ko": "기기 열거 및 사전 검사",
            ],
            "已发起 Restore，等待框架解包与设备终态": [
                "zh-Hant": "已發起 Restore，等待框架解包與裝置終態",
                "en": "Restore started; waiting for framework unpacking and the device terminal state",
                "ja": "Restore を開始しました。フレームワークの展開とデバイスの最終状態を待機しています",
                "ko": "Restore를 시작했습니다. 프레임워크 압축 해제와 기기 최종 상태를 기다리는 중입니다",
            ],
            "等待设备终态（框架解包/刷写中）": [
                "zh-Hant": "等待裝置終態（框架解包／刷寫中）",
                "en": "Waiting for the device terminal state（framework unpacking/flashing）",
                "ja": "デバイスの最終状態を待機中（フレームワーク展開／書き込み中）",
                "ko": "기기 최종 상태 대기 중（프레임워크 압축 해제/플래싱 중）",
            ],
            "正在停止诊断进程": [
                "zh-Hant": "正在停止診斷程序",
                "en": "Stopping the diagnostic process",
                "ja": "診断プロセスを停止しています",
                "ko": "진단 프로세스를 중지하는 중",
            ],
            "收尾并归档证据": [
                "zh-Hant": "收尾並歸檔證據",
                "en": "Finalizing and archiving evidence",
                "ja": "終了処理と証跡のアーカイブ",
                "ko": "마무리 및 증거 보관",
            ],
            "选择导出形式：独立文件夹，或单个 ZIP。默认位置为桌面，且不会覆盖原始会话目录。": [
                "zh-Hant": "選擇匯出形式：獨立資料夾，或單一 ZIP。預設位置為桌面，且不會覆寫原始工作階段目錄。",
                "en": "Choose the export format: a standalone folder or a single ZIP. The default location is the Desktop, and the original session folder is never overwritten.",
                "ja": "書き出し形式を選択してください：独立したフォルダー、または 1 つの ZIP。既定の場所はデスクトップで、元のセッションフォルダーは上書きしません。",
                "ko": "내보내기 형식을 선택하세요: 별도 폴더 또는 단일 ZIP. 기본 위치는 데스크톱이며 원본 세션 폴더는 덮어쓰지 않습니다.",
            ],
            "导出为文件夹…": [
                "zh-Hant": "匯出為資料夾…",
                "en": "Export as Folder…",
                "ja": "フォルダーとして書き出す…",
                "ko": "폴더로 내보내기…",
            ],
            "导出为 ZIP…": [
                "zh-Hant": "匯出為 ZIP…",
                "en": "Export as ZIP…",
                "ja": "ZIP として書き出す…",
                "ko": "ZIP으로 내보내기…",
            ],
            "导出到此文件夹": [
                "zh-Hant": "匯出到此資料夾",
                "en": "Export to This Folder",
                "ja": "このフォルダーに書き出す",
                "ko": "이 폴더로 내보내기",
            ],
            "选择导出位置（默认桌面）。会在其中新建一个独立文件夹。": [
                "zh-Hant": "選擇匯出位置（預設桌面）。會在其中新建一個獨立資料夾。",
                "en": "Choose where to export（Desktop by default）. A separate folder will be created inside it.",
                "ja": "書き出し先を選択してください（既定はデスクトップ）。その中に独立したフォルダーを新規作成します。",
                "ko": "내보낼 위치를 선택하세요（기본값: 데스크톱）. 해당 위치에 별도 폴더를 새로 만듭니다.",
            ],
            "导出证据 ZIP": [
                "zh-Hant": "匯出證據 ZIP",
                "en": "Export Evidence ZIP",
                "ja": "証跡 ZIP を書き出す",
                "ko": "증거 ZIP 내보내기",
            ],
            "导出未完成": [
                "zh-Hant": "匯出未完成",
                "en": "Export Incomplete",
                "ja": "書き出し未完了",
                "ko": "내보내기 미완료",
            ],
            "导出目标不能位于原始会话目录内；请选择桌面或其它位置。": [
                "zh-Hant": "匯出目標不能位於原始工作階段目錄內；請選擇桌面或其他位置。",
                "en": "The export destination cannot be inside the original session folder; choose the Desktop or another location.",
                "ja": "書き出し先を元のセッションフォルダー内に指定できません。デスクトップなどの別の場所を選択してください。",
                "ko": "내보낼 위치는 원본 세션 폴더 안일 수 없습니다. 데스크톱 또는 다른 위치를 선택하세요.",
            ],
            "找不到会话目录，可能已被移动或删除。": [
                "zh-Hant": "找不到工作階段目錄，可能已被移動或刪除。",
                "en": "The session folder was not found; it may have been moved or deleted.",
                "ja": "セッションフォルダーが見つかりません。移動または削除された可能性があります。",
                "ko": "세션 폴더를 찾을 수 없습니다. 이동되었거나 삭제되었을 수 있습니다.",
            ],
            "ZIP 打包失败（exit ": [
                "zh-Hant": "ZIP 打包失敗（exit ",
                "en": "ZIP packaging failed（exit ",
                "ja": "ZIP の作成に失敗しました（exit ",
                "ko": "ZIP 생성 실패（exit ",
            ],
            "）。": [
                "zh-Hant": "）。",
                "en": "）.",
                "ja": "）。",
                "ko": "）.",
            ],
            "复制失败：": [
                "zh-Hant": "複製失敗：",
                "en": "Copy failed: ",
                "ja": "コピーに失敗しました：",
                "ko": "복사 실패: ",
            ],
            "首次使用：安装并授权": [
                "zh-Hant": "首次使用：安裝並授權",
                "en": "First use: install and authorize",
                "ja": "初回利用：インストールと承認",
                "ko": "처음 사용: 설치 및 승인",
            ],
            "安装并授权": [
                "zh-Hant": "安裝並授權",
                "en": "Install and authorize",
                "ja": "インストールと承認",
                "ko": "설치 및 승인",
            ],
            "安装完成，开始使用": [
                "zh-Hant": "安裝完成，開始使用",
                "en": "Installation complete — start using",
                "ja": "インストール完了、使用を開始",
                "ko": "설치 완료 — 사용 시작",
            ],
            "正在检查组件与授权状态…": [
                "zh-Hant": "正在檢查元件與授權狀態…",
                "en": "Checking components and authorization…",
                "ja": "コンポーネントと承認状態を確認中…",
                "ko": "구성 요소와 승인 상태를 확인하는 중…",
            ],
            "需要安装组件并授权后才能使用完整功能。": [
                "zh-Hant": "需要安裝元件並授權後才能使用完整功能。",
                "en": "Install and authorize the components to unlock all features.",
                "ja": "コンポーネントをインストールして承認すると全機能を使用できます。",
                "ko": "구성 요소를 설치하고 승인해야 모든 기능을 사용할 수 있습니다.",
            ],
            "正在安装组件，请在系统对话框中确认…": [
                "zh-Hant": "正在安裝元件，請在系統對話框中確認…",
                "en": "Installing components — confirm in the system dialog…",
                "ja": "コンポーネントをインストール中。システムダイアログで確認してください…",
                "ko": "구성 요소를 설치하는 중입니다. 시스템 대화상자에서 확인하십시오…",
            ],
            "正在更新组件，请在系统对话框中确认…": [
                "zh-Hant": "正在更新元件，請在系統對話框中確認…",
                "en": "Updating components — confirm in the system dialog…",
                "ja": "コンポーネントを更新中。システムダイアログで確認してください…",
                "ko": "구성 요소를 업데이트하는 중입니다. 시스템 대화상자에서 확인하십시오…",
            ],
            "正在修复组件，请在系统对话框中确认…": [
                "zh-Hant": "正在修復元件，請在系統對話框中確認…",
                "en": "Repairing components — confirm in the system dialog…",
                "ja": "コンポーネントを修復中。システムダイアログで確認してください…",
                "ko": "구성 요소를 복구하는 중입니다. 시스템 대화상자에서 확인하십시오…",
            ],
            "正在检查组件…": [
                "zh-Hant": "正在檢查元件…",
                "en": "Checking components…",
                "ja": "コンポーネントを確認中…",
                "ko": "구성 요소를 확인하는 중…",
            ],
            "正在验证连通性与版本…": [
                "zh-Hant": "正在驗證連通性與版本…",
                "en": "Verifying connectivity and version…",
                "ja": "接続性とバージョンを検証中…",
                "ko": "연결과 버전을 검증하는 중…",
            ],
            "需要在系统设置中批准一次。": [
                "zh-Hant": "需要在系統設定中批准一次。",
                "en": "Approve once in System Settings.",
                "ja": "システム設定で一度承認してください。",
                "ko": "시스템 설정에서 한 번 승인하십시오.",
            ],
            "组件已就绪，授权验证通过。": [
                "zh-Hant": "元件已就緒，授權驗證通過。",
                "en": "Components ready; authorization verified.",
                "ja": "コンポーネント準備完了、承認検証済み。",
                "ko": "구성 요소 준비 완료, 승인 검증 통과.",
            ],
            "安装未完成。": [
                "zh-Hant": "安裝未完成。",
                "en": "Installation did not complete.",
                "ja": "インストールが完了していません。",
                "ko": "설치가 완료되지 않았습니다.",
            ],
            "已为你打开对应的系统设置页面。完成批准后切回本 App，会自动继续。": [
                "zh-Hant": "已為你開啟對應的系統設定頁面。完成批准後切回本 App，會自動繼續。",
                "en": "The matching System Settings page is open. Approve there, then switch back — setup continues automatically.",
                "ja": "該当するシステム設定を開きました。承認後に本アプリへ戻ると自動で続行します。",
                "ko": "해당 시스템 설정을 열었습니다. 승인 후 이 앱으로 돌아오면 자동으로 계속됩니다.",
            ],
            "组件已安装，但系统服务尚未就绪。": [
                "zh-Hant": "元件已安裝，但系統服務尚未就緒。",
                "en": "Components are installed, but the system service is not ready yet.",
                "ja": "コンポーネントはインストール済みですが、システムサービスが未準備です。",
                "ko": "구성 요소는 설치되었지만 시스템 서비스가 아직 준비되지 않았습니다.",
            ],
            "深度诊断组件校验失败，请重新打开 App 后再试。": [
                "zh-Hant": "深度診斷元件校驗失敗，請重新開啟 App 後再試。",
                "en": "Deep-diagnostic component verification failed; reopen the app and retry.",
                "ja": "深度診断コンポーネントの検証に失敗しました。アプリを開き直して再試行してください。",
                "ko": "심층 진단 구성 요소 검증에 실패했습니다. 앱을 다시 연 뒤 재시도하십시오.",
            ],
            "Helper 连通性验证未通过，请重试。": [
                "zh-Hant": "Helper 連通性驗證未通過，請重試。",
                "en": "Helper connectivity check failed; please retry.",
                "ja": "Helper の接続検証に失敗しました。再試行してください。",
                "ko": "Helper 연결 검증에 실패했습니다. 다시 시도하십시오.",
            ],
            "组件已就绪，但校验仍未通过。": [
                "zh-Hant": "元件已就緒，但校驗仍未通過。",
                "en": "Components are ready, but verification still fails.",
                "ja": "コンポーネントは準備済みですが、検証がまだ通っていません。",
                "ko": "구성 요소는 준비되었지만 검증이 아직 통과하지 못했습니다.",
            ],
            "升级并授权": [
                "zh-Hant": "升級並授權",
                "en": "Upgrade and authorize",
                "ja": "アップグレードと承認",
                "ko": "업그레이드 및 승인",
            ],
            "修复并授权": [
                "zh-Hant": "修復並授權",
                "en": "Repair and authorize",
                "ja": "修復と承認",
                "ko": "복구 및 승인",
            ],
            "重新检测": [
                "zh-Hant": "重新檢測",
                "en": "Re-check",
                "ja": "再検出",
                "ko": "다시 검사",
            ],
            "检测到旧版组件，将原地升级。": [
                "zh-Hant": "偵測到舊版元件，將原地升級。",
                "en": "Older components detected — they will be upgraded in place.",
                "ja": "旧版コンポーネントを検出しました。その場でアップグレードします。",
                "ko": "이전 구성 요소를 감지했습니다. 그 자리에서 업그레이드합니다.",
            ],
            "检测到组件异常或残留，将修复后授权。": [
                "zh-Hant": "偵測到元件異常或殘留，將修復後授權。",
                "en": "Abnormal or leftover components detected — they will be repaired, then authorized.",
                "ja": "コンポーネントの異常または残存を検出しました。修復してから承認します。",
                "ko": "구성 요소 이상 또는 잔여물을 감지했습니다. 복구 후 승인합니다.",
            ],
            "需要升级组件并授权后才能使用完整功能。": [
                "zh-Hant": "需要升級元件並授權後才能使用完整功能。",
                "en": "Upgrade and authorize the components to unlock all features.",
                "ja": "コンポーネントをアップグレードして承認すると全機能を使用できます。",
                "ko": "구성 요소를 업그레이드하고 승인해야 모든 기능을 사용할 수 있습니다.",
            ],
            "组件异常或残留，需要修复并授权后才能使用完整功能。": [
                "zh-Hant": "元件異常或殘留，需要修復並授權後才能使用完整功能。",
                "en": "Components are abnormal or leftover; repair and authorize to unlock all features.",
                "ja": "コンポーネントの異常または残存があります。修復して承認すると全機能を使用できます。",
                "ko": "구성 요소가 비정상이거나 잔여물이 있습니다. 복구 후 승인해야 모든 기능을 사용할 수 있습니다.",
            ],
        ]
        if let localized = deepR4Copy[source]?[code] { return localized }
        // Deep-R3：历史记录区动态计数「共 N 次」；调用点已把数字展开进 source，这里只译模板。
        if source.hasPrefix("共 "), source.hasSuffix(" 次"), source.count > 4 {
            let count = source.dropFirst(2).dropLast(2)
            switch code {
            case "zh-Hant": return "總計 \(count) 次"
            case "en": return count == "1" ? "1 session" : "\(count) sessions"
            case "ja": return "\(count) 件"
            case "ko": return "\(count)개"
            default: break
            }
        }
        let feedbackTitles: [String: [String: String]] = [
            "双发序列进行中": ["zh-Hant":"雙發序列進行中", "en":"DFU sequence in progress", "ja":"DFU シーケンス実行中", "ko":"DFU 전송 진행 중"],
            "恢复模式进行中": ["zh-Hant":"恢復模式進行中", "en":"Recovery in progress", "ja":"リカバリ実行中", "ko":"복구 모드 진행 중"],
            "测试组运行中": ["zh-Hant":"測試組執行中", "en":"Request sequence in progress", "ja":"リクエスト実行中", "ko":"요청 진행 중"],
            "已停止：主机侧无法唯一定位原端口": ["zh-Hant":"已停止：主機端無法唯一定位原連接埠", "en":"Stopped: original host port cannot be uniquely identified", "ja":"停止：元のホストポートを一意に特定できません", "ko":"중지됨: 원래 호스트 포트를 식별할 수 없음"],
            "恢复模式请求已完成": ["zh-Hant":"恢復模式要求已完成", "en":"Recovery requests complete.", "ja":"リカバリのリクエストが完了しました。", "ko":"복구 요청이 완료되었습니다."],
            "已停止尚未发起的请求": ["zh-Hant":"已停止尚未發起的要求", "en":"Pending requests stopped", "ja":"未送信のリクエストを停止しました", "ko":"대기 중인 요청을 중지했습니다"],
            "请求超时，结果未确认": ["zh-Hant":"要求逾時，結果未確認", "en":"Request timed out · result unconfirmed", "ja":"リクエストがタイムアウト・結果未確認", "ko":"요청 시간 초과 · 결과 미확인"],
            "未发送": ["zh-Hant":"未傳送", "en":"Not sent", "ja":"未送信", "ko":"전송되지 않음"],
            "观察到 DFU": ["zh-Hant":"已觀察到 DFU", "en":"DFU observed", "ja":"DFU を検出", "ko":"DFU 감지됨"],
            "设备已进入 DFU": ["zh-Hant":"裝置已進入 DFU", "en":"Device entered DFU", "ja":"デバイスが DFU に入りました", "ko":"기기가 DFU에 진입했습니다"],
            "设备当前在 DFU": ["zh-Hant":"裝置目前處於 DFU", "en":"Device is in DFU", "ja":"デバイスは DFU 状態です", "ko":"기기가 DFU 상태입니다"],
            "被动 USB 观察已看到 DFU；这不等于恢复/刷机成功。": ["zh-Hant":"被動 USB 觀察已看到 DFU；這不代表還原成功。", "en":"DFU was observed over USB; this does not mean a restore succeeded.", "ja":"USB で DFU を検出しました。復元の成功を意味するものではありません。", "ko":"USB에서 DFU가 감지되었습니다. 복원 성공을 의미하지는 않습니다."],
            "本次点击不会另开一组；等待五次尝试结束或停止尚未发起的请求。": ["zh-Hant":"本次點擊不會另開一組；等待五次嘗試結束或停止尚未發起的要求。", "en":"No new sequence was started. Wait for five attempts or stop pending requests.", "ja":"新しいシーケンスは開始されません。5 回の試行が終わるまで待つか、未送信のリクエストを停止してください。", "ko":"새 시퀀스는 시작되지 않습니다. 5회 시도를 기다리거나 대기 중인 요청을 중지하세요."],
            "主机侧无法唯一定位所选物理端口；未换口、未广播。": ["zh-Hant":"主機端無法唯一定位所選實體連接埠；未換連接埠、未廣播。", "en":"The selected host port could not be uniquely identified; no other port was used and no broadcast was sent.", "ja":"選択したホストポートを一意に特定できません。ポート変更やブロードキャストは行っていません。", "ko":"선택한 호스트 포트를 식별할 수 없습니다. 다른 포트를 사용하거나 브로드캐스트하지 않았습니다."],
            "端口身份不完整或不唯一，已拒绝发送。": ["zh-Hant":"連接埠身分不完整或不唯一，已拒絕傳送。", "en":"Port identity is incomplete or ambiguous; the request was not sent.", "ja":"ポートの識別情報が不完全または一意でないため、送信しませんでした。", "ko":"포트 식별 정보가 불완전하거나 모호하여 전송하지 않았습니다."],
            "固定同一端口，0/3/6/9/12 秒各一次普通重启；15 秒窗口结束；不调用 reboot serial/DVEn，不自动宣告恢复。": ["zh-Hant":"固定同一連接埠，在 0/3/6/9/12 秒各傳送一次一般重新啟動；不呼叫 reboot serial/DVEn，也不自動宣告恢復成功。", "en":"Five normal restarts target the same port at 0/3/6/9/12 seconds. No reboot serial/DVEn is used; Recovery is not automatically confirmed.", "ja":"同じポートに 0/3/6/9/12 秒で通常の再起動を送信します。reboot serial/DVEn は使用せず、リカバリを自動的に確定しません。", "ko":"동일한 포트에 0/3/6/9/12초에 일반 재시작을 전송합니다. reboot serial/DVEn을 사용하지 않으며 복구 성공을 자동으로 확정하지 않습니다."],
            "Helper 未在时限内返回；未认定设备成功。界面已解锁，可再次操作。迟到的响应将被忽略。尚未发出的后续发送已取消。": ["zh-Hant":"Helper 未在時限內回應；未確認裝置成功。介面已解鎖，可再次操作。遲到的回應將被忽略，尚未發送的後續要求已取消。", "en":"The Helper did not respond in time. Device success is unconfirmed. The interface is unlocked; late responses are ignored and pending sends are cancelled.", "ja":"Helper が制限時間内に応答しませんでした。デバイスの成功は未確認です。操作は再開できます。遅れた応答は無視され、未送信の要求はキャンセルされます。", "ko":"Helper가 제한 시간 내에 응답하지 않았습니다. 기기 성공 여부는 확인되지 않았습니다. 화면이 잠금 해제되며 늦은 응답은 무시되고 대기 중인 전송은 취소됩니다."],
            "后端确认提交 · 结果未确认": ["zh-Hant":"後端確認提交 · 結果未確認", "en":"Backend submitted · result unconfirmed", "ja":"バックエンドが送信を確認・結果未確認", "ko":"백엔드 전송 확인 · 결과 미확인"],
            "DFU 命令返回失败 · 设备结果未确认": ["zh-Hant":"DFU 命令回報失敗 · 裝置結果未確認", "en":"DFU command failed · device result unconfirmed", "ja":"DFU コマンドが失敗・デバイスの状態は未確認", "ko":"DFU 명령 실패 · 기기 결과 미확인"],
            "已尝试 · 后端未确认提交": ["zh-Hant":"已嘗試 · 後端未確認提交", "en":"Attempted · backend submission unconfirmed", "ja":"試行済み・バックエンド送信は未確認", "ko":"시도함 · 백엔드 전송 미확인"],
            "已尝试 · 结果未知": ["zh-Hant":"已嘗試 · 結果未知", "en":"Attempted · result unknown", "ja":"試行済み・結果不明", "ko":"시도함 · 결과 알 수 없음"],
            "未尝试": ["zh-Hant":"未嘗試", "en":"Not attempted", "ja":"未試行", "ko":"시도하지 않음"]
        ]
        if let title = feedbackTitles[source]?[code] { return title }
        let dfuPattern = #"^已尝试 ([0-9]+)/2；后端调用 ([0-9]+)/2；后端确认提交 ([0-9]+)/2；不认定设备成功。(.*)$"#
        if let regex = try? NSRegularExpression(pattern: dfuPattern),
           let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
           let a = Range(match.range(at: 1), in: source),
           let b = Range(match.range(at: 2), in: source),
           let c = Range(match.range(at: 3), in: source),
           let r = Range(match.range(at: 4), in: source) {
            let templates = [
                "zh-Hant": "已嘗試 %@/2；後端呼叫 %@/2；後端確認提交 %@/2；不代表裝置成功。%@",
                "en": "Attempted %@/2; backend calls %@/2; confirmed submissions %@/2; device success is not confirmed. %@",
                "ja": "試行 %@/2、バックエンド呼び出し %@/2、送信確認 %@/2。デバイスの成功は未確認です。%@",
                "ko": "시도 %@/2, 백엔드 호출 %@/2, 전송 확인 %@/2. 기기 성공 여부는 확인되지 않았습니다. %@"
            ]
            if let template = templates[code] {
                return String(format: template, String(source[a]), String(source[b]), String(source[c]), String(source[r]))
            }
        }
        let recoveryPatterns: [(String, [String: String])] = [
            (#"^已尝试 ([0-9]+)/([0-9]+)；未换口、未广播。$"#, ["zh-Hant":"已嘗試 %@/%@；未換連接埠、未廣播。", "en":"Attempted %@/%@; no port change or broadcast.", "ja":"試行 %@/%@。ポート変更・ブロードキャストなし。", "ko":"시도 %@/%@. 포트 변경 및 브로드캐스트 없음."]),
            (#"^已尝试 ([0-9]+)/([0-9]+)；15 秒窗口结束；固定原端口；不自动宣告已进入恢复模式。$"#, ["zh-Hant":"已嘗試 %@/%@；15 秒視窗結束；使用原連接埠；不自動確認恢復模式。", "en":"Attempted %@/%@; the 15-second window ended. The original port was used; Recovery is not automatically confirmed.", "ja":"試行 %@/%@。15 秒間が終了しました。元のポートを使用し、リカバリへの移行は自動判定しません。", "ko":"시도 %@/%@. 15초가 지났습니다. 원래 포트를 사용했으며 복구 모드 진입을 자동으로 확정하지 않습니다."]),
            (#"^已尝试 ([0-9]+)/([0-9]+)；未发起的请求已取消，未换口、未广播。$"#, ["zh-Hant":"已嘗試 %@/%@；未發起的要求已取消，未換連接埠、未廣播。", "en":"Attempted %@/%@; pending requests were cancelled, with no port change or broadcast.", "ja":"試行 %@/%@。未送信の要求はキャンセルされ、ポート変更やブロードキャストはありません。", "ko":"시도 %@/%@. 대기 중인 요청은 취소되었으며 포트 변경이나 브로드캐스트는 없었습니다."])
        ]
        for (pattern, templates) in recoveryPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
               let first = Range(match.range(at: 1), in: source),
               let second = Range(match.range(at: 2), in: source),
               let template = templates[code] {
                return String(format: template, String(source[first]), String(source[second]))
            }
        }
        let sentPrefix = "Helper 已提交请求；设备是否进入目标模式未确认。"
        if source.hasPrefix(sentPrefix) {
            let suffix = String(source.dropFirst(sentPrefix.count))
            let templates = [
                "zh-Hant": "Helper 已提交要求；尚未確認裝置是否進入目標模式。",
                "en": "The Helper submitted the request; the device's target mode is unconfirmed. ",
                "ja": "Helper はリクエストを送信しました。デバイスが対象モードに入ったかは未確認です。",
                "ko": "Helper가 요청을 제출했습니다. 기기가 대상 모드에 진입했는지는 확인되지 않았습니다. "
            ]
            let unknown = ["zh-Hant": "未知結果", "en": "Unknown result", "ja": "結果不明", "ko": "결과 알 수 없음"]
            if let prefix = templates[code] {
                return prefix + (suffix == "未知结果" ? (unknown[code] ?? suffix) : t(suffix))
            }
        }
        let switchPrefix = "操作目标已切换："
        if source.hasPrefix(switchPrefix) {
            let port = String(source.dropFirst(switchPrefix.count))
            let templates = [
                "zh-Hant": "操作目標已切換：%@",
                "en": "Operation target changed: %@",
                "ja": "操作対象を変更：%@",
                "ko": "작업 대상 변경: %@"
            ]
            if let template = templates[code] {
                return String(format: template, t(port))
            }
        }
        // Exact full-sentence lookup must precede token replacement. Otherwise
        // short boolean/token rules can corrupt natural-language paragraphs.
        if let exact = exact[code]?[source] { return exact }
        for map in [exact, r1132a8Copy, r1132a7Copy, r1132a6Copy, mainFix, techFix, helperFix, settingsFix, configFix, batch1, batch2, batch3, batch4, batch5, batch6, batch7, batch8, batch9, batch10, batch11, batch12, batch13, restoreFix, workbenchFix, firmwarePreferencesFix, prewarmR10] {
            if let exact = map[code]?[source] { return exact }
        }
        let currentViewPrefix = "当前查看 · "
        if source.hasPrefix(currentViewPrefix) {
            let target = String(source.dropFirst(currentViewPrefix.count))
            let templates = [
                "zh-Hant": "目前檢視 · %@",
                "en": "Viewing · %@",
                "ja": "表示対象 · %@",
                "ko": "보기 · %@"
            ]
            if let template = templates[code] {
                return String(format: template, t(target))
            }
        }
        let pinnedViewPrefix = "固定查看："
        if source.hasPrefix(pinnedViewPrefix) {
            let target = String(source.dropFirst(pinnedViewPrefix.count))
            let templates = [
                "zh-Hant": "固定檢視：%@",
                "en": "Pin View: %@",
                "ja": "表示を固定：%@",
                "ko": "보기 고정: %@"
            ]
            if let template = templates[code] {
                return String(format: template, t(target))
            }
        }
        let helperPrefix = "Helper："
        if source.hasPrefix(helperPrefix) {
            let state = String(source.dropFirst(helperPrefix.count))
            let templates = [
                "zh-Hant": "Helper：%@",
                "en": "Helper: %@",
                "ja": "Helper: %@",
                "ko": "Helper: %@"
            ]
            if let template = templates[code] {
                return String(format: template, t(state))
            }
        }
        // R11.24：DFU 第一阶段实验通道（默认关闭的 opt-in 功能）新增文案，四语齐备。
        if let localized = dfuExperimentCopy[code]?[source] { return localized }

        // R11.25：固件库批量管理 + 未归属 DFU 绑定新增文案（静态串四语齐备）。
        if let localized = r1125Copy[code]?[source] { return localized }

        // R11.26：DFU 时序策略（智能早停 2.3s / 经典双发 1.5s / 慢链路 3.5s）四语齐备。
        if let localized = r1126Copy[code]?[source] { return localized }

        // R11.27：重启引导档 + 全 DFU 身份标签与提示，四语齐备。
        if let localized = r1127Copy[code]?[source] { return localized }
        // R11.28：一键「重置刷机环境」按钮与提示，四语齐备。
        if let localized = r1128Copy[code]?[source] { return localized }
        // R11.29：当前时序 chip 文案，四语齐备。
        if let localized = r1129Copy[code]?[source] { return localized }
        // R11.31.20 第二步：T2 固件拦截 / 自动重启 / RLM 双来源 / 体验升级，四语齐备。
        if let localized = r113120Copy[code]?[source] { return localized }

        var result = source
        for (zh, translated) in mainFix[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in techFix[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in helperFix[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in exact[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in tokens[code] ?? [:] where zh.count > 1 {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in moduleA[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in moduleB[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in moduleC[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch1[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in restoreFix[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch2[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch3[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch4[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch5[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch6[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch7[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch8[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch9[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch10[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch11[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch12[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        for (zh, translated) in batch13[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        // R11.32A6（Wave 2）：通道单行 / Hub 子行 / 就绪灯 / 设备日志等
        // 带动态后缀的模板前缀（精确表命中不到时才走替换）。
        for (zh, translated) in r1132a6Tokens[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        // R11.32A8（Wave 2）：硬件卡点动态拼接串片段替换。
        for (zh, translated) in r1132a8Tokens[code] ?? [:] {
            result = result.replacingOccurrences(of: zh, with: translated)
        }
        return result
    }

    /// R11.25：固件库批量管理 / 未归属 DFU 绑定 UI 的静态文案。
    private static let r1125Copy: [String: [String: String]] = [
        "en": [
            "固件库管理": "Firmware library management",
            "固件库为空；拖入或选择 .ipsw 后即可在此管理。": "The firmware library is empty; drag in or choose an .ipsw to manage it here.",
            "全选": "Select all", "取消全选": "Deselect all", "清空": "Clear",
            "批量预热": "Batch prewarm", "释放预热缓存": "Release prewarm cache",
            "移至废纸篓…": "Move to Trash…",
            "确认将所选固件移至废纸篓？": "Move the selected firmware to the Trash?",
            "在 Finder 中显示": "Show in Finder", "重新扫描": "Rescan", "添加目录…": "Add folder…",
            "检测到未归属 DFU / Recovery 设备": "Unassigned DFU / Recovery device detected",
            "绑定到指定物理端口": "Bind to a configured port", "解除归属": "Remove binding",
            "推测接口": "Inferred port",
            "刷机任务进行中：批量预热、释放与废纸篓已禁用（只读展示不受影响）。":
                "A restore is running: batch prewarm, release and Trash are disabled (read-only display is unaffected).",
            "只删除 MRA 预热缓存，绝不会删除原始 IPSW。":
                "Only the MRA prewarm cache is removed; the original IPSW is never deleted.",
        ],
        "zh-Hant": [
            "固件库管理": "韌體庫管理",
            "固件库为空；拖入或选择 .ipsw 后即可在此管理。": "韌體庫為空；拖入或選擇 .ipsw 後即可在此管理。",
            "全选": "全選", "取消全选": "取消全選", "清空": "清除",
            "批量预热": "批次預熱", "释放预热缓存": "釋放預熱快取",
            "移至废纸篓…": "移至垃圾桶…",
            "确认将所选固件移至废纸篓？": "確認將所選韌體移至垃圾桶？",
            "在 Finder 中显示": "在 Finder 中顯示", "重新扫描": "重新掃描", "添加目录…": "加入資料夾…",
            "检测到未归属 DFU / Recovery 设备": "偵測到未歸屬 DFU / Recovery 裝置",
            "绑定到指定物理端口": "綁定到指定實體埠", "解除归属": "解除歸屬",
            "推测接口": "推測介面",
            "刷机任务进行中：批量预热、释放与废纸篓已禁用（只读展示不受影响）。":
                "刷機任務進行中：批次預熱、釋放與垃圾桶已停用（唯讀展示不受影響）。",
            "只删除 MRA 预热缓存，绝不会删除原始 IPSW。":
                "只刪除 MRA 預熱快取，絕不會刪除原始 IPSW。",
        ],
        "ja": [
            "固件库管理": "ファームウェアライブラリ管理",
            "固件库为空；拖入或选择 .ipsw 后即可在此管理。": "ファームウェアライブラリは空です。.ipsw をドラッグするか選択するとここで管理できます。",
            "全选": "すべて選択", "取消全选": "選択を解除", "清空": "クリア",
            "批量预热": "一括ウォームアップ", "释放预热缓存": "ウォームアップキャッシュを解放",
            "移至废纸篓…": "ゴミ箱へ移動…",
            "确认将所选固件移至废纸篓？": "選択したファームウェアをゴミ箱へ移動しますか？",
            "在 Finder 中显示": "Finder で表示", "重新扫描": "再スキャン", "添加目录…": "フォルダを追加…",
            "检测到未归属 DFU / Recovery 设备": "未紐付けの DFU / Recovery デバイスを検出",
            "绑定到指定物理端口": "指定の物理ポートに紐付ける", "解除归属": "紐付けを解除",
            "推测接口": "推定ポート",
            "刷机任务进行中：批量预热、释放与废纸篓已禁用（只读展示不受影响）。":
                "復元実行中：一括ウォームアップ・解放・ゴミ箱は無効です（読み取り専用表示は影響を受けません）。",
            "只删除 MRA 预热缓存，绝不会删除原始 IPSW。":
                "MRA のウォームアップキャッシュのみ削除し、元の IPSW は削除しません。",
        ],
        "ko": [
            "固件库管理": "펌웨어 라이브러리 관리",
            "固件库为空；拖入或选择 .ipsw 后即可在此管理。": "펌웨어 라이브러리가 비어 있습니다. .ipsw를 끌어오거나 선택하면 여기에서 관리할 수 있습니다.",
            "全选": "전체 선택", "取消全选": "선택 해제", "清空": "지우기",
            "批量预热": "일괄 예열", "释放预热缓存": "예열 캐시 해제",
            "移至废纸篓…": "휴지통으로 이동…",
            "确认将所选固件移至废纸篓？": "선택한 펌웨어를 휴지통으로 이동할까요?",
            "在 Finder 中显示": "Finder에서 보기", "重新扫描": "다시 스캔", "添加目录…": "폴더 추가…",
            "检测到未归属 DFU / Recovery 设备": "연결되지 않은 DFU / Recovery 기기 감지",
            "绑定到指定物理端口": "지정한 실제 포트에 연결", "解除归属": "연결 해제",
            "推测接口": "추정 포트",
            "刷机任务进行中：批量预热、释放与废纸篓已禁用（只读展示不受影响）。":
                "복원 작업 중: 일괄 예열·해제·휴지통이 비활성화됩니다(읽기 전용 표시는 영향 없음).",
            "只删除 MRA 预热缓存，绝不会删除原始 IPSW。":
                "MRA 예열 캐시만 삭제하며 원본 IPSW는 삭제하지 않습니다.",
        ],
    ]

    /// R11.24：DFU 第一阶段实验通道（默认关闭）新增文案。
    /// 键为中文源串，值为语言代码 → 译文；只覆盖静态界面文案，
    /// 动态拼接串（如“等待 S3 重连”）在非中文界面下仍回退中文。
    private static let dfuExperimentCopy: [String: [String: String]] = [
        "en": [
            "Arm 0（基线 1.5s）": "Arm 0 (baseline 1.5s)",
            "Arm 1（纯时序 2.3s）": "Arm 1 (timing only 2.3s)",
            "Arm 2（重启并进入 DFU · 实验）": "Arm 2 (reboot, then DFU · experiment)",
            "DFU 实验通道": "DFU experiment channel",
            "启用 DFU 第一阶段实验通道（Arm 0 / Arm 1 / Arm 2）":
                "Enable the DFU phase-1 experiment channel (Arm 0 / Arm 1 / Arm 2)",
            "实验通道已开启：左栏显示 Arm 0 / Arm 1 / Arm 2 菜单，普通「进入 DFU」保持不变。":
                "Experiment channel is on: the Arm 0 / Arm 1 / Arm 2 menu appears in the left rail; the normal Enter DFU button is unchanged.",
            "执行 Arm 2 实验？": "Run the Arm 2 experiment?",
            "将先对当前选定端口执行 1 次真实重启（0x105）":
                "A real reboot (0x105) will first be sent once to the selected port",
            "确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。":
                "After confirmation: reboot that port once → wait for the same port to reconnect → send at most two 0x106 → observe passively for up to 15.0 s. It never switches ports and never adds a third send.",
            "继续": "Continue",
            "复制日志": "Copy log",
            "已复制": "Copied",
            "已重连 · 即将发送 0x106": "Reconnected · sending 0x106 now",
            "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。":
                "Arm 2 sends one reboot (0x105) only after explicit authorization; no request was sent this time.",
            "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。":
                "This channel sends at most two 0x106; the target port stays fixed — no port switching, no broadcast, no extra send.",
            "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。":
                "Reboot request (0x105) sent; waiting for the same port to disconnect and re-enumerate. No port switching, no repeated reboot, no broadcast.",
            "确认成功": "Confirmed",
            "失败": "Failed",
            "无法判定": "Undetermined",
        ],
        "zh-Hant": [
            "Arm 0（基线 1.5s）": "Arm 0（基線 1.5s）",
            "Arm 1（纯时序 2.3s）": "Arm 1（純時序 2.3s）",
            "Arm 2（重启并进入 DFU · 实验）": "Arm 2（重新啟動並進入 DFU · 實驗）",
            "DFU 实验通道": "DFU 實驗通道",
            "启用 DFU 第一阶段实验通道（Arm 0 / Arm 1 / Arm 2）":
                "啟用 DFU 第一階段實驗通道（Arm 0 / Arm 1 / Arm 2）",
            "实验通道已开启：左栏显示 Arm 0 / Arm 1 / Arm 2 菜单，普通「进入 DFU」保持不变。":
                "實驗通道已開啟：左欄顯示 Arm 0 / Arm 1 / Arm 2 選單，一般「進入 DFU」保持不變。",
            "执行 Arm 2 实验？": "執行 Arm 2 實驗？",
            "将先对当前选定端口执行 1 次真实重启（0x105）":
                "將先對目前選定連接埠執行 1 次真實重新啟動（0x105）",
            "确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。":
                "確認後：重新啟動該連接埠 1 次 → 等待同埠重新連線 → 最多傳送 2 次 0x106 → 被動觀察至多 15.0 秒。不會切換連接埠，也不會補第 3 槍。",
            "继续": "繼續",
            "复制日志": "複製日誌",
            "已复制": "已複製",
            "已重连 · 即将发送 0x106": "已重新連線 · 即將傳送 0x106",
            "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。":
                "Arm 2 需要明確授權後才會先傳送 1 次重新啟動（0x105）；本次未傳送任何請求。",
            "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。":
                "本通道最多傳送 2 次 0x106；固定目標連接埠，不換埠、不廣播、不補槍。",
            "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。":
                "重新啟動請求（0x105）已傳送；等待同一連接埠斷線後重新列舉。不會換埠、不會重複重新啟動、不會廣播。",
            "确认成功": "確認成功",
            "失败": "失敗",
            "无法判定": "無法判定",
        ],
        "ja": [
            "Arm 0（基线 1.5s）": "Arm 0（ベースライン 1.5s）",
            "Arm 1（纯时序 2.3s）": "Arm 1（タイミングのみ 2.3s）",
            "Arm 2（重启并进入 DFU · 实验）": "Arm 2（再起動後に DFU · 実験）",
            "DFU 实验通道": "DFU 実験チャネル",
            "启用 DFU 第一阶段实验通道（Arm 0 / Arm 1 / Arm 2）":
                "DFU 第 1 段階の実験チャネルを有効にする（Arm 0 / Arm 1 / Arm 2）",
            "实验通道已开启：左栏显示 Arm 0 / Arm 1 / Arm 2 菜单，普通「进入 DFU」保持不变。":
                "実験チャネルが有効です。左レールに Arm 0 / Arm 1 / Arm 2 メニューが表示され、通常の「DFU に入る」は変わりません。",
            "执行 Arm 2 实验？": "Arm 2 実験を実行しますか？",
            "将先对当前选定端口执行 1 次真实重启（0x105）":
                "選択中のポートに実際の再起動（0x105）を 1 回送信します",
            "确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。":
                "確認後：そのポートを 1 回再起動 → 同じポートの再接続を待機 → 最大 2 回の 0x106 → 最大 15.0 秒の受動観察。ポート切替も 3 回目の送信も行いません。",
            "继续": "続行",
            "复制日志": "ログをコピー",
            "已复制": "コピーしました",
            "已重连 · 即将发送 0x106": "再接続済み · まもなく 0x106 を送信",
            "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。":
                "Arm 2 は明示的な許可がある場合のみ再起動（0x105）を 1 回送信します。今回は何も送信していません。",
            "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。":
                "このチャネルは 0x106 を最大 2 回送信します。対象ポートは固定で、切替・ブロードキャスト・追加送信は行いません。",
            "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。":
                "再起動要求（0x105）を送信しました。同じポートの切断と再列挙を待機します。ポート切替・再起動の重複・ブロードキャストは行いません。",
            "确认成功": "確認済み",
            "失败": "失敗",
            "无法判定": "判定不能",
        ],
        "ko": [
            "Arm 0（基线 1.5s）": "Arm 0(베이스라인 1.5s)",
            "Arm 1（纯时序 2.3s）": "Arm 1(타이밍 전용 2.3s)",
            "Arm 2（重启并进入 DFU · 实验）": "Arm 2(재부팅 후 DFU · 실험)",
            "DFU 实验通道": "DFU 실험 채널",
            "启用 DFU 第一阶段实验通道（Arm 0 / Arm 1 / Arm 2）":
                "DFU 1단계 실험 채널 사용(Arm 0 / Arm 1 / Arm 2)",
            "实验通道已开启：左栏显示 Arm 0 / Arm 1 / Arm 2 菜单，普通「进入 DFU」保持不变。":
                "실험 채널이 켜졌습니다. 왼쪽 레일에 Arm 0 / Arm 1 / Arm 2 메뉴가 표시되며 일반 'DFU 진입'은 그대로입니다.",
            "执行 Arm 2 实验？": "Arm 2 실험을 실행할까요?",
            "将先对当前选定端口执行 1 次真实重启（0x105）":
                "선택한 포트에 실제 재부팅(0x105)을 1회 먼저 보냅니다",
            "确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。":
                "확인 후: 해당 포트를 1회 재부팅 → 같은 포트 재연결 대기 → 최대 2회 0x106 전송 → 최대 15.0초 수동 관찰. 포트를 바꾸지 않고 3번째 전송도 하지 않습니다.",
            "继续": "계속",
            "复制日志": "로그 복사",
            "已复制": "복사됨",
            "已重连 · 即将发送 0x106": "재연결됨 · 곧 0x106 전송",
            "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。":
                "Arm 2는 명시적 승인이 있어야 재부팅(0x105)을 1회 보냅니다. 이번에는 아무 요청도 보내지 않았습니다.",
            "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。":
                "이 채널은 0x106을 최대 2회 전송합니다. 대상 포트는 고정이며 포트 전환·브로드캐스트·추가 전송이 없습니다.",
            "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。":
                "재부팅 요청(0x105)을 보냈습니다. 같은 포트의 연결 해제 후 재열거를 기다립니다. 포트 전환·중복 재부팅·브로드캐스트는 없습니다.",
            "确认成功": "확인됨",
            "失败": "실패",
            "无法判定": "판정 불가",
        ],
    ]

    /// R11.27：重启引导档与 DFU 身份标签/提示（静态串四语齐备）。
    private static let r1127Copy: [String: [String: String]] = [
        "en": [
            "重启引导（0x105→4.0s→0x106）": "Reboot-guided (0x105→4.0s→0x106)",
            "推荐 · 默认 · 先重启再进 DFU": "Recommended · default · reboot first, then DFU",
            "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。":
                "Recommended · default: one click on Enter DFU first sends one 0x105 to reboot the target, waits 4.0 s for the reboot and PD re-handshake, then sends one 0x106 to the same frozen port; at most two commands per round.",
            "若仅停在 Port DFU，请确认线缆插在 M4 靠近掌托的 DFU 专属口。":
                "If it stops at Port DFU only, check that the cable is in the M4 DFU port near the palm rest.",
            "Debug USB 只有在本次点击后新出现时才算进入 DFU。":
                "Debug USB counts as DFU only when it appears after this click.",
            "已观察到 SoC DFU 枚举。": "SoC DFU enumeration observed.",
            "SoC DFU（0x1227）": "SoC DFU (0x1227)",
            "Port DFU（0xF014）": "Port DFU (0xF014)",
            "M4 Debug/DFU（0x1881）": "M4 Debug/DFU (0x1881)",
            "无": "None",
        ],
        "zh-Hant": [
            "重启引导（0x105→4.0s→0x106）": "重新啟動引導（0x105→4.0s→0x106）",
            "推荐 · 默认 · 先重启再进 DFU": "推薦 · 預設 · 先重新啟動再進 DFU",
            "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。":
                "推薦 · 預設：點一次「進入 DFU」會先傳送 1 次 0x105 讓目標重新啟動，等待 4.0 秒完成重新啟動與 PD 重新握手，再向同一凍結連接埠傳送 1 次 0x106；整輪最多 2 條指令。",
            "若仅停在 Port DFU，请确认线缆插在 M4 靠近掌托的 DFU 专属口。":
                "若僅停在 Port DFU，請確認線材插在 M4 靠近掌托的 DFU 專屬埠。",
            "Debug USB 只有在本次点击后新出现时才算进入 DFU。":
                "Debug USB 只有在本次點擊後新出現時才算進入 DFU。",
            "已观察到 SoC DFU 枚举。": "已觀察到 SoC DFU 列舉。",
            "SoC DFU（0x1227）": "SoC DFU（0x1227）",
            "Port DFU（0xF014）": "Port DFU（0xF014）",
            "M4 Debug/DFU（0x1881）": "M4 Debug/DFU（0x1881）",
            "无": "無",
        ],
        "ja": [
            "重启引导（0x105→4.0s→0x106）": "再起動ガイド（0x105→4.0s→0x106）",
            "推荐 · 默认 · 先重启再进 DFU": "推奨 · 既定 · 先に再起動して DFU へ",
            "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。":
                "推奨 · 既定：「DFU に入る」を 1 回押すと、まず 0x105 を 1 回送って対象を再起動し、4.0 秒待って再起動と PD 再ハンドシェイクを待ち、同じ固定ポートに 0x106 を 1 回送信します。1 ラウンドのコマンドは最大 2 回です。",
            "若仅停在 Port DFU，请确认线缆插在 M4 靠近掌托的 DFU 专属口。":
                "Port DFU のまま止まる場合は、ケーブルが M4 のパームレスト側 DFU 専用ポートに挿さっているか確認してください。",
            "Debug USB 只有在本次点击后新出现时才算进入 DFU。":
                "Debug USB は今回のクリック後に新しく現れた場合のみ DFU とみなします。",
            "已观察到 SoC DFU 枚举。": "SoC DFU の列挙を確認しました。",
            "SoC DFU（0x1227）": "SoC DFU（0x1227）",
            "Port DFU（0xF014）": "Port DFU（0xF014）",
            "M4 Debug/DFU（0x1881）": "M4 Debug/DFU（0x1881）",
            "无": "なし",
        ],
        "ko": [
            "重启引导（0x105→4.0s→0x106）": "재부팅 유도(0x105→4.0s→0x106)",
            "推荐 · 默认 · 先重启再进 DFU": "권장 · 기본 · 재부팅 후 DFU",
            "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。":
                "권장 · 기본: 'DFU 진입'을 한 번 누르면 먼저 0x105를 1회 보내 대상이 재부팅되고, 4.0초 동안 재부팅과 PD 재핸드셰이크를 기다린 뒤 같은 고정 포트로 0x106을 1회 보냅니다. 한 라운드 명령은 최대 2회입니다.",
            "若仅停在 Port DFU，请确认线缆插在 M4 靠近掌托的 DFU 专属口。":
                "Port DFU에만 머문다면 케이블이 M4의 팜레스트 쪽 DFU 전용 포트에 꽂혀 있는지 확인하세요.",
            "Debug USB 只有在本次点击后新出现时才算进入 DFU。":
                "Debug USB는 이번 클릭 이후 새로 나타난 경우에만 DFU로 간주합니다.",
            "已观察到 SoC DFU 枚举。": "SoC DFU 열거를 확인했습니다.",
            "SoC DFU（0x1227）": "SoC DFU(0x1227)",
            "Port DFU（0xF014）": "Port DFU(0xF014)",
            "M4 Debug/DFU（0x1881）": "M4 Debug/DFU(0x1881)",
            "无": "없음",
        ],
    ]

    /// R11.29：主按钮下方的「当前时序」chip 与打开设置提示。四语齐备。
    private static let r1129Copy: [String: [String: String]] = [
        "en": [
            "当前时序：": "Current timing: ",
            "打开设置并定位到「DFU 时序策略」":
                "Open Settings at the DFU timing profile section",
        ],
        "zh-Hant": [
            "当前时序：": "目前時序：",
            "打开设置并定位到「DFU 时序策略」":
                "開啟設定並定位到「DFU 時序策略」",
        ],
        "ja": [
            "当前时序：": "現在のタイミング：",
            "打开设置并定位到「DFU 时序策略」":
                "設定を開いて「DFU タイミングプロファイル」へ移動",
        ],
        "ko": [
            "当前时序：": "현재 타이밍: ",
            "打开设置并定位到「DFU 时序策略」":
                "설정을 열고 'DFU 타이밍 프로필'로 이동",
        ],
    ]

    /// R11.31.20 第二步（Task A15 / §3.4）：T2 固件拦截、自动重启回执、
    /// RLM 双来源 / C 组体验升级文案。21 条中文源串 × zh-Hant / en / ja / ko。
    private static let r113120Copy: [String: [String: String]] = [
        "zh-Hant": [
            "仅作连通指示，非刷机成功保证": "僅作連通指示，非刷機成功保證",
            "可能已断开": "可能已中斷連線",
            "观察超时 ≠ 设备断开": "觀察逾時 ≠ 裝置中斷連線",
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS":
                "目前為 Intel + T2 · 預設使用 Configurator 線上/快取 bridgeOS",
            "T2 完成后自动发送重启请求": "T2 完成後自動傳送重新啟動請求",
            "本次完成后将自动发送重启请求": "本次完成後將自動傳送重新啟動請求",
            "已发送重启请求（回执，请观察目标机是否开机）":
                "已傳送重新啟動請求（回執，請觀察目標機是否開機）",
            "立即发送重启请求": "立即傳送重新啟動請求",
            "系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…":
                "系統與韌體已寫入並封印，目標 Mac 正在開機走進度條，等待啟動回報…",
            "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机":
                "寫入與封印已完成（未等開機回報）· 請確認目標 Mac 正常開機",
            "子进程回收未确认，请检查目标机连接":
                "子程序回收未確認，請檢查目標機連線",
            "环境与资产就绪": "環境與資產就緒",
            "Apple 签名连通": "Apple 簽名連通",
            "已预热固件": "已預熱韌體",
            "黄金基准": "黃金基準",
            "本机自采": "本機自採",
            "推算": "推算",
            "手动停止": "手動停止",
            "阶段": "階段",
            "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。":
                "T2 Intel 裝置不能使用 Apple Silicon（UniversalMac）韌體。",
            "Apple Silicon 设备不能使用 T2（iBridge）固件。":
                "Apple Silicon 裝置不能使用 T2（iBridge）韌體。",
        ],
        "en": [
            "仅作连通指示，非刷机成功保证":
                "Connectivity indicator only; not a restore-success guarantee",
            "可能已断开": "Possibly disconnected",
            "观察超时 ≠ 设备断开": "Observation timeout ≠ device disconnected",
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS":
                "Intel + T2 · uses Configurator online/cached bridgeOS by default",
            "T2 完成后自动发送重启请求":
                "Send a reboot request automatically after T2 completion",
            "本次完成后将自动发送重启请求":
                "A reboot request will be sent automatically after this run",
            "已发送重启请求（回执，请观察目标机是否开机）":
                "Reboot request sent (receipt only; watch whether the target boots)",
            "立即发送重启请求": "Send reboot request now",
            "系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…":
                "System and firmware are written and sealed; the target Mac is booting with a progress bar. Waiting for the boot report…",
            "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机":
                "Write and seal completed (boot report not received) · verify the target Mac boots normally",
            "子进程回收未确认，请检查目标机连接":
                "Child-process reclamation unconfirmed; check the target machine connection",
            "环境与资产就绪": "Environment and assets ready",
            "Apple 签名连通": "Apple signing reachable",
            "已预热固件": "Firmware prewarmed",
            "黄金基准": "Golden baseline",
            "本机自采": "Captured on this Mac",
            "推算": "Inferred",
            "手动停止": "Manual stop",
            "阶段": "Stage",
            "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。":
                "A T2 Intel device cannot use Apple Silicon (UniversalMac) firmware.",
            "Apple Silicon 设备不能使用 T2（iBridge）固件。":
                "An Apple Silicon device cannot use T2 (iBridge) firmware.",
        ],
        "ja": [
            "仅作连通指示，非刷机成功保证":
                "接続状態の目安であり、復元成功を保証するものではありません",
            "可能已断开": "切断された可能性があります",
            "观察超时 ≠ 设备断开": "観察タイムアウト ≠ デバイス切断",
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS":
                "現在は Intel + T2 · Configurator のオンライン/キャッシュ bridgeOS を既定で使用",
            "T2 完成后自动发送重启请求": "T2 完了後に再起動要求を自動送信",
            "本次完成后将自动发送重启请求":
                "今回の完了後に再起動要求を自動送信します",
            "已发送重启请求（回执，请观察目标机是否开机）":
                "再起動要求を送信しました（受領記録のみ。対象機の起動をご確認ください）",
            "立即发送重启请求": "今すぐ再起動要求を送信",
            "系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…":
                "システムとファームウェアの書き込み・封印が完了しました。対象 Mac は起動中（プログレスバー）です。起動報告を待っています…",
            "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机":
                "書き込みと封印が完了しました（起動報告は未受信）· 対象 Mac が正常起動するか確認してください",
            "子进程回收未确认，请检查目标机连接":
                "子プロセスの回収が未確認です。対象機の接続を確認してください",
            "环境与资产就绪": "環境とアセットの準備完了",
            "Apple 签名连通": "Apple 署名に到達可能",
            "已预热固件": "ファームウェアをプリウォーム済み",
            "黄金基准": "ゴールデンベースライン",
            "本机自采": "本機で採取",
            "推算": "推定",
            "手动停止": "手動停止",
            "阶段": "段階",
            "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。":
                "T2 Intel デバイスは Apple Silicon（UniversalMac）ファームウェアを使用できません。",
            "Apple Silicon 设备不能使用 T2（iBridge）固件。":
                "Apple Silicon デバイスは T2（iBridge）ファームウェアを使用できません。",
        ],
        "ko": [
            "仅作连通指示，非刷机成功保证":
                "연결 상태 표시일 뿐, 복원 성공을 보장하지 않습니다",
            "可能已断开": "연결이 끊겼을 수 있음",
            "观察超时 ≠ 设备断开": "관찰 시간 초과 ≠ 기기 연결 끊김",
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS":
                "현재 Intel + T2 · 기본적으로 Configurator 온라인/캐시 bridgeOS 사용",
            "T2 完成后自动发送重启请求": "T2 완료 후 재시동 요청 자동 전송",
            "本次完成后将自动发送重启请求":
                "이번 작업 완료 후 재시동 요청이 자동 전송됩니다",
            "已发送重启请求（回执，请观察目标机是否开机）":
                "재시동 요청을 보냈습니다(수신 기록일 뿐이며, 대상 기기 부팅을 확인하세요)",
            "立即发送重启请求": "지금 재시동 요청 보내기",
            "系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…":
                "시스템과 펌웨어가 기록·봉인되었습니다. 대상 Mac이 부팅 중(진행 표시줄)이며 시동 보고를 기다리는 중입니다…",
            "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机":
                "기록과 봉인이 완료되었습니다(시동 보고 미수신) · 대상 Mac이 정상 부팅되는지 확인하세요",
            "子进程回收未确认，请检查目标机连接":
                "하위 프로세스 회수가 확인되지 않았습니다. 대상 기기 연결을 확인하세요",
            "环境与资产就绪": "환경 및 자산 준비 완료",
            "Apple 签名连通": "Apple 서명 연결 가능",
            "已预热固件": "펌웨어 예열 완료",
            "黄金基准": "골든 베이스라인",
            "本机自采": "이 Mac에서 수집",
            "推算": "추산",
            "手动停止": "수동 중지",
            "阶段": "단계",
            "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。":
                "T2 Intel 기기는 Apple Silicon(UniversalMac) 펌웨어를 사용할 수 없습니다.",
            "Apple Silicon 设备不能使用 T2（iBridge）固件。":
                "Apple Silicon 기기는 T2(iBridge) 펌웨어를 사용할 수 없습니다.",
        ],
    ]

    /// R11.28：一键「重置刷机环境」按钮与提示（纯用户态、免管理员密码）。四语齐备。
    private static let r1128Copy: [String: [String: String]] = [
        "en": [
            "重置刷机环境": "Reset flashing environment",
            "重置中…": "Resetting…",
            "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。":
                "No admin password: quit and reopen Apple Configurator, gently restart the Apple device discovery agents, and clear only the Configurator cache.",
            "已刷新苹果设备识别并重启 Configurator":
                "Apple device discovery refreshed and Configurator restarted",
            "重置刷机环境失败：请重试或手动重启 Apple Configurator":
                "Environment reset failed: retry or restart Apple Configurator manually",
        ],
        "zh-Hant": [
            "重置刷机环境": "重置刷機環境",
            "重置中…": "重置中…",
            "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。":
                "免管理員密碼：正常結束並重新開啟 Apple Configurator，溫和重新啟動蘋果裝置辨識代理，只清理 Configurator 快取。",
            "已刷新苹果设备识别并重启 Configurator":
                "已重新整理蘋果裝置辨識並重新啟動 Configurator",
            "重置刷机环境失败：请重试或手动重启 Apple Configurator":
                "重置刷機環境失敗：請重試或手動重新啟動 Apple Configurator",
        ],
        "ja": [
            "重置刷机环境": "書き込み環境をリセット",
            "重置中…": "リセット中…",
            "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。":
                "管理者パスワード不要：Apple Configurator を正常終了して再起動し、Apple デバイス検出エージェントを穏やかに再起動し、Configurator のキャッシュだけを削除します。",
            "已刷新苹果设备识别并重启 Configurator":
                "Apple デバイス検出を更新し Configurator を再起動しました",
            "重置刷机环境失败：请重试或手动重启 Apple Configurator":
                "環境リセットに失敗しました：再試行するか Apple Configurator を手動で再起動してください",
        ],
        "ko": [
            "重置刷机环境": "플래싱 환경 초기화",
            "重置中…": "초기화 중…",
            "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。":
                "관리자 암호 불필요: Apple Configurator를 정상 종료 후 다시 열고, Apple 기기 인식 에이전트를 부드럽게 재시작하며, Configurator 캐시만 정리합니다.",
            "已刷新苹果设备识别并重启 Configurator":
                "Apple 기기 인식을 새로 고치고 Configurator를 재시작했습니다",
            "重置刷机环境失败：请重试或手动重启 Apple Configurator":
                "환경 초기화 실패: 다시 시도하거나 Apple Configurator를 직접 재시작하세요",
        ],
    ]

    /// R11.26：可选「DFU 时序策略」三档设置页文案（静态串四语齐备）。
    private static let r1126Copy: [String: [String: String]] = [
        "en": [
            "DFU 时序策略": "DFU timing profile",
            "智能早停（2.3s）": "Smart early stop (2.3s)",
            "经典双发（1.5s）": "Classic dual shot (1.5s)",
            "慢链路 / 长线（3.5s）": "Slow link / long cable (3.5s)",
            "第一枪后 2.3 秒窗口内持续只读监测目标端口；确认进入 DFU 立即早停，不再发第二枪。":
                "Keep monitoring the target port passively for 2.3s after the first shot; a confirmed DFU stops at once without a second shot.",
            "第一枪后 1.5 秒固定窗口；到点仍未确认则补发第二枪，与旧版双发节奏一致。":
                "Fixed 1.5s window after the first shot; if still unconfirmed, the second shot is sent, matching the legacy dual-shot rhythm.",
            "第一枪后 3.5 秒窗口，适合长线或慢链路；到点仍未确认则补发第二枪。":
                "3.5s window after the first shot for long cables or slow links; if still unconfirmed, the second shot is sent.",
            "窗内确认立即早停": "Stops as soon as it is confirmed",
            "旧版双发节奏": "Legacy dual-shot rhythm",
            "长线 / 慢链路": "Long cable / slow link",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。":
                "All four profiles send at most two VDM commands, keep the target port frozen, and share the 15.0s passive observation ceiling.",
            "当前档位": "Current profile",
            "默认档点一次「进入 DFU」会先发 1 次 0x105 重启，再发 0x106；四档都最多 2 条命令，主界面按钮保持唯一，不新增主按钮。":
                "With the default profile, one click on Enter DFU sends one 0x105 reboot first, then the 0x106. All four profiles send at most two commands, and the main window keeps a single button.",
        ],
        "zh-Hant": [
            "DFU 时序策略": "DFU 時序策略",
            "智能早停（2.3s）": "智能早停（2.3s）",
            "经典双发（1.5s）": "經典雙發（1.5s）",
            "慢链路 / 长线（3.5s）": "慢鏈路 / 長線（3.5s）",
            "第一枪后 2.3 秒窗口内持续只读监测目标端口；确认进入 DFU 立即早停，不再发第二枪。":
                "第一槍後 2.3 秒視窗內持續唯讀監測目標連接埠；確認進入 DFU 立即早停，不再發第二槍。",
            "第一枪后 1.5 秒固定窗口；到点仍未确认则补发第二枪，与旧版双发节奏一致。":
                "第一槍後 1.5 秒固定視窗；到點仍未確認則補發第二槍，與舊版雙發節奏一致。",
            "第一枪后 3.5 秒窗口，适合长线或慢链路；到点仍未确认则补发第二枪。":
                "第一槍後 3.5 秒視窗，適合長線或慢鏈路；到點仍未確認則補發第二槍。",
            "窗内确认立即早停": "視窗內確認立即早停",
            "旧版双发节奏": "舊版雙發節奏",
            "长线 / 慢链路": "長線 / 慢鏈路",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。":
                "四檔均最多傳送 2 次 VDM 指令，目標連接埠凍結，共用 15.0 秒被動觀察上限。",
            "当前档位": "目前檔位",
            "默认档点一次「进入 DFU」会先发 1 次 0x105 重启，再发 0x106；四档都最多 2 条命令，主界面按钮保持唯一，不新增主按钮。":
                "預設檔點一次「進入 DFU」會先傳送 1 次 0x105 重新啟動，再傳送 0x106；四檔都最多 2 條指令，主介面按鈕保持唯一，不新增主按鈕。",
        ],
        "ja": [
            "DFU 时序策略": "DFU タイミングプロファイル",
            "智能早停（2.3s）": "スマート早期停止（2.3s）",
            "经典双发（1.5s）": "クラシック 2 連送（1.5s）",
            "慢链路 / 长线（3.5s）": "低速リンク / 長ケーブル（3.5s）",
            "第一枪后 2.3 秒窗口内持续只读监测目标端口；确认进入 DFU 立即早停，不再发第二枪。":
                "1 回目の送信後 2.3 秒間、対象ポートを継続的に読み取り専用で監視し、DFU 進入を確認した時点で 2 回目を送らずに停止します。",
            "第一枪后 1.5 秒固定窗口；到点仍未确认则补发第二枪，与旧版双发节奏一致。":
                "1 回目の送信後 1.5 秒の固定ウィンドウ。未確認なら 2 回目を送信し、従来の 2 連送リズムを維持します。",
            "第一枪后 3.5 秒窗口，适合长线或慢链路；到点仍未确认则补发第二枪。":
                "1 回目の送信後 3.5 秒のウィンドウ。長いケーブルや低速リンク向けで、未確認なら 2 回目を送信します。",
            "窗内确认立即早停": "ウィンドウ内の確認で即停止",
            "旧版双发节奏": "従来の 2 連送リズム",
            "长线 / 慢链路": "長ケーブル / 低速リンク",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。":
                "4 つのプロファイルはいずれも VDM コマンドを最大 2 回送信し、対象ポートは固定で、15.0 秒の受動観察上限を共有します。",
            "当前档位": "現在のプロファイル",
            "默认档点一次「进入 DFU」会先发 1 次 0x105 重启，再发 0x106；四档都最多 2 条命令，主界面按钮保持唯一，不新增主按钮。":
                "既定のプロファイルでは「DFU に入る」を 1 回押すと先に 0x105 を 1 回送って再起動し、その後に 0x106 を送ります。4 つとも最大 2 コマンドで、メイン画面のボタンは 1 つのままです。",
        ],
        "ko": [
            "DFU 时序策略": "DFU 타이밍 프로필",
            "智能早停（2.3s）": "스마트 조기 중지(2.3초)",
            "经典双发（1.5s）": "클래식 2회 전송(1.5초)",
            "慢链路 / 长线（3.5s）": "느린 링크 / 긴 케이블(3.5초)",
            "第一枪后 2.3 秒窗口内持续只读监测目标端口；确认进入 DFU 立即早停，不再发第二枪。":
                "첫 전송 후 2.3초 동안 대상 포트를 지속적으로 읽기 전용 관찰하고, DFU 진입이 확인되면 두 번째 전송 없이 즉시 중지합니다.",
            "第一枪后 1.5 秒固定窗口；到点仍未确认则补发第二枪，与旧版双发节奏一致。":
                "첫 전송 후 1.5초 고정 창. 확인되지 않으면 두 번째를 전송하며 기존 2회 리듬을 유지합니다.",
            "第一枪后 3.5 秒窗口，适合长线或慢链路；到点仍未确认则补发第二枪。":
                "첫 전송 후 3.5초 창으로 긴 케이블이나 느린 링크에 적합하며, 확인되지 않으면 두 번째를 전송합니다.",
            "窗内确认立即早停": "창 내 확인 시 즉시 중지",
            "旧版双发节奏": "기존 2회 리듬",
            "长线 / 慢链路": "긴 케이블 / 느린 링크",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。":
                "네 프로필 모두 VDM 명령을 최대 2회 전송하고 대상 포트를 고정하며 15.0초 수동 관찰 상한을 공유합니다.",
            "当前档位": "현재 프로필",
            "默认档点一次「进入 DFU」会先发 1 次 0x105 重启，再发 0x106；四档都最多 2 条命令，主界面按钮保持唯一，不新增主按钮。":
                "기본 프로필에서는 'DFU 진입'을 한 번 누르면 먼저 0x105를 1회 보내 재부팅하고, 그다음 0x106을 보냅니다. 네 프로필 모두 최대 2회 명령이며 메인 화면 버튼은 하나로 유지됩니다.",
        ],
    ]

    private static let batch12: [String: [String: String]] = [
        "en": [
            "日志存储与清理": "Log Storage and Cleanup",
            "Restore 原始日志存储": "Restore Raw Log Storage",
            "默认不长期保存完整原始日志。自动监控 Restore、自动保存原始日志和保存本次日志是三个独立选择。": "Complete raw logs are not retained by default. Auto-monitor, auto-save raw logs, and save-this-run are independent choices.",
            "保存设置": "Saving Settings",
            "自动保存 Restore 原始日志": "Automatically save Restore raw logs",
            "新安装默认关闭。关闭时 Restore 照常执行，但结束后可能无法补导出本次完整原始日志。": "Off by default for a new installation. Restore still runs normally, but the complete raw log may not be recoverable afterward.",
            "此选择只作用于下一次 Restore，不改变全局默认。关闭时不会创建 Restore raw、Staging 或隐藏副本。": "This choice applies only to the next Restore and does not change the global default. When off, no Restore raw, staging, or hidden copy is created.",
            "cfgutil 原始日志保存位置": "cfgutil raw log location",
            "证据包保存位置": "Evidence package location",
            "更改…": "Change…",
            "RLM 系统原始日志（固定本机目录）": "RLM system raw logs (fixed local directory)",
            "空间提醒": "Space warning",
            "字节": "bytes",
            "异常原始日志保留天数": "Failure raw-log retention days",
            "日志总预算": "Total log budget",
            "空间统计与清理预览": "Storage Usage and Cleanup Preview",
            "扫描日志占用": "Scan log usage",
            "预览并确认清理…": "Preview and confirm cleanup…",
            "尚未扫描。清理前必须查看分类预览并再次确认。": "Not scanned yet. Review the categorized preview and confirm before cleanup.",
            "确认清理日志": "Confirm log cleanup",
            "删除已列出的可清理候选": "Delete listed cleanup candidates",
            "只处理当前预览中的可清理候选；锁定项、成功基准、证据包、未知来源、活动或状态已变化的文件会被跳过。不会删除 Configurator、IPSW 或客户数据。": "Only current cleanup candidates are processed. Locked items, trusted baselines, evidence packages, unknown files, active files, and files whose state changed are skipped. Configurator, IPSW, and customer data are not deleted.",
            "扫描完成；未执行任何删除。": "Scan completed; nothing was deleted.",
            "有 Restore 正在准备或运行；结束当前任务前不会清理日志。": "A Restore is being prepared or is running. Logs will not be cleaned until the current task ends.",
            "证据包已导出，关联日志保护已持久登记。": "The evidence package was exported and its linked log protection was persisted.",
            "证据包已生成，但保护登记写入失败；已保存待重试标记，日志清理保持关闭。": "The evidence package was created, but its protection record could not be persisted. A retry marker was saved and log cleanup remains closed.",
            "证据包已生成，但保护登记和待重试标记均写入失败；本次运行已禁用日志清理。": "The evidence package was created, but both its protection record and retry marker failed to persist. Log cleanup is disabled for this run."
        ],
        "zh-Hant": [
            "日志存储与清理": "日誌儲存與清理",
            "Restore 原始日志存储": "Restore 原始日誌儲存",
            "默认不长期保存完整原始日志。自动监控 Restore、自动保存原始日志和保存本次日志是三个独立选择。": "預設不長期保存完整原始日誌。自動監控 Restore、自動保存原始日誌與保存本次日誌是三個獨立選項。",
            "保存设置": "儲存設定",
            "自动保存 Restore 原始日志": "自動保存 Restore 原始日誌",
            "新安装默认关闭。关闭时 Restore 照常执行，但结束后可能无法补导出本次完整原始日志。": "全新安裝預設關閉。關閉時 Restore 仍正常執行，但結束後可能無法補匯出本次完整原始日誌。",
            "此选择只作用于下一次 Restore，不改变全局默认。关闭时不会创建 Restore raw、Staging 或隐藏副本。": "此選擇只作用於下一次 Restore，不變更全域預設。關閉時不會建立 Restore 原始日誌、Staging 或隱藏副本。",
            "cfgutil 原始日志保存位置": "cfgutil 原始日誌儲存位置",
            "证据包保存位置": "證據包儲存位置",
            "更改…": "變更…",
            "RLM 系统原始日志（固定本机目录）": "RLM 系統原始日誌（固定本機目錄）",
            "空间提醒": "空間提醒",
            "字节": "位元組",
            "异常原始日志保留天数": "異常原始日誌保留天數",
            "日志总预算": "日誌總預算",
            "空间统计与清理预览": "空間統計與清理預覽",
            "扫描日志占用": "掃描日誌使用量",
            "预览并确认清理…": "預覽並確認清理…",
            "尚未扫描。清理前必须查看分类预览并再次确认。": "尚未掃描。清理前必須查看分類預覽並再次確認。",
            "确认清理日志": "確認清理日誌",
            "删除已列出的可清理候选": "刪除已列出的可清理候選",
            "只处理当前预览中的可清理候选；锁定项、成功基准、证据包、未知来源、活动或状态已变化的文件会被跳过。不会删除 Configurator、IPSW 或客户数据。": "只處理目前預覽中的可清理候選；鎖定項目、成功基準、證據包、未知來源、使用中或狀態已變更的檔案會跳過。不會刪除 Configurator、IPSW 或客戶資料。",
            "扫描完成；未执行任何删除。": "掃描完成；未執行任何刪除。",
            "有 Restore 正在准备或运行；结束当前任务前不会清理日志。": "有 Restore 正在準備或執行；目前工作結束前不會清理日誌。",
            "证据包已导出，关联日志保护已持久登记。": "證據包已匯出，關聯日誌保護已持久登錄。",
            "证据包已生成，但保护登记写入失败；已保存待重试标记，日志清理保持关闭。": "證據包已建立，但保護登錄寫入失敗。已儲存待重試標記，日誌清理保持關閉。",
            "证据包已生成，但保护登记和待重试标记均写入失败；本次运行已禁用日志清理。": "證據包已建立，但保護登錄與待重試標記均寫入失敗。本次執行已停用日誌清理。"
        ],
        "ja": [
            "日志存储与清理": "ログ保存とクリーンアップ",
            "Restore 原始日志存储": "Restore 生ログの保存",
            "默认不长期保存完整原始日志。自动监控 Restore、自动保存原始日志和保存本次日志是三个独立选择。": "完全な生ログは既定では長期保存されません。Restore の自動監視、生ログの自動保存、今回のみ保存は独立した選択です。",
            "保存设置": "保存設定",
            "自动保存 Restore 原始日志": "Restore 生ログを自動保存",
            "新安装默认关闭。关闭时 Restore 照常执行，但结束后可能无法补导出本次完整原始日志。": "新規インストールでは既定でオフです。オフでも Restore は正常に実行されますが、終了後に完全な生ログを復元できない場合があります。",
            "此选择只作用于下一次 Restore，不改变全局默认。关闭时不会创建 Restore raw、Staging 或隐藏副本。": "この選択は次回の Restore にのみ適用され、グローバル既定値は変わりません。オフの場合、Restore の生ログ、ステージング、隠しコピーは作成されません。",
            "cfgutil 原始日志保存位置": "cfgutil 生ログの保存先",
            "证据包保存位置": "証拠パッケージの保存先",
            "更改…": "変更…",
            "RLM 系统原始日志（固定本机目录）": "RLM システム生ログ（固定ローカルディレクトリ）",
            "空间提醒": "容量警告",
            "字节": "バイト",
            "异常原始日志保留天数": "異常生ログの保存日数",
            "日志总预算": "ログ総容量予算",
            "空间统计与清理预览": "容量集計とクリーンアップのプレビュー",
            "扫描日志占用": "ログ使用量をスキャン",
            "预览并确认清理…": "確認してクリーンアップ…",
            "尚未扫描。清理前必须查看分类预览并再次确认。": "未スキャンです。クリーンアップ前に分類プレビューを確認してください。",
            "确认清理日志": "ログのクリーンアップを確認",
            "删除已列出的可清理候选": "一覧の候補を削除",
            "只处理当前预览中的可清理候选；锁定项、成功基准、证据包、未知来源、活动或状态已变化的文件会被跳过。不会删除 Configurator、IPSW 或客户数据。": "現在の候補だけを処理します。ロック項目、信頼済み基準、証拠パッケージ、出所不明、使用中、状態が変わったファイルはスキップします。Configurator、IPSW、顧客データは削除しません。",
            "扫描完成；未执行任何删除。": "スキャン完了。削除は実行されていません。",
            "有 Restore 正在准备或运行；结束当前任务前不会清理日志。": "Restore の準備または実行中です。現在のタスクが終了するまでログを削除しません。",
            "证据包已导出，关联日志保护已持久登记。": "証拠パッケージを書き出し、関連ログの保護を永続登録しました。",
            "证据包已生成，但保护登记写入失败；已保存待重试标记，日志清理保持关闭。": "証拠パッケージは作成されましたが、保護登録を永続化できませんでした。再試行マーカーを保存し、ログ削除は無効のままです。",
            "证据包已生成，但保护登记和待重试标记均写入失败；本次运行已禁用日志清理。": "証拠パッケージは作成されましたが、保護登録と再試行マーカーの両方を永続化できませんでした。今回の実行ではログ削除を無効にしました。"
        ],
        "ko": [
            "日志存储与清理": "로그 저장 및 정리",
            "Restore 原始日志存储": "Restore 원본 로그 저장",
            "默认不长期保存完整原始日志。自动监控 Restore、自动保存原始日志和保存本次日志是三个独立选择。": "전체 원본 로그는 기본적으로 장기 저장되지 않습니다. Restore 자동 모니터링, 원본 로그 자동 저장, 이번 실행 저장은 서로 독립적인 선택입니다.",
            "保存设置": "저장 설정",
            "自动保存 Restore 原始日志": "Restore 원본 로그 자동 저장",
            "新安装默认关闭。关闭时 Restore 照常执行，但结束后可能无法补导出本次完整原始日志。": "새 설치에서는 기본적으로 꺼져 있습니다. 꺼져 있어도 Restore는 정상 실행되지만 종료 후 전체 원본 로그를 다시 내보내지 못할 수 있습니다.",
            "此选择只作用于下一次 Restore，不改变全局默认。关闭时不会创建 Restore raw、Staging 或隐藏副本。": "이 선택은 다음 Restore에만 적용되며 전역 기본값을 변경하지 않습니다. 꺼져 있으면 Restore 원본 로그, Staging 또는 숨은 복사본을 만들지 않습니다.",
            "cfgutil 原始日志保存位置": "cfgutil 원본 로그 저장 위치",
            "证据包保存位置": "증거 패키지 저장 위치",
            "更改…": "변경…",
            "RLM 系统原始日志（固定本机目录）": "RLM 시스템 원본 로그(고정 로컬 폴더)",
            "空间提醒": "공간 경고",
            "字节": "바이트",
            "异常原始日志保留天数": "오류 원본 로그 보존 일수",
            "日志总预算": "로그 전체 예산",
            "空间统计与清理预览": "공간 사용량 및 정리 미리보기",
            "扫描日志占用": "로그 사용량 스캔",
            "预览并确认清理…": "미리보기 후 정리 확인…",
            "尚未扫描。清理前必须查看分类预览并再次确认。": "아직 스캔하지 않았습니다. 정리 전에 분류 미리보기를 확인하고 다시 승인해야 합니다.",
            "确认清理日志": "로그 정리 확인",
            "删除已列出的可清理候选": "표시된 정리 후보 삭제",
            "只处理当前预览中的可清理候选；锁定项、成功基准、证据包、未知来源、活动或状态已变化的文件会被跳过。不会删除 Configurator、IPSW 或客户数据。": "현재 미리보기의 정리 후보만 처리합니다. 잠긴 항목, 신뢰 기준, 증거 패키지, 출처가 불명확한 파일, 사용 중이거나 상태가 바뀐 파일은 건너뜁니다. Configurator, IPSW 또는 고객 데이터는 삭제하지 않습니다.",
            "扫描完成；未执行任何删除。": "스캔 완료. 삭제는 수행하지 않았습니다.",
            "有 Restore 正在准备或运行；结束当前任务前不会清理日志。": "Restore가 준비 또는 실행 중입니다. 현재 작업이 끝날 때까지 로그를 정리하지 않습니다.",
            "证据包已导出，关联日志保护已持久登记。": "증거 패키지를 내보냈고 연결된 로그 보호를 영구 등록했습니다.",
            "证据包已生成，但保护登记写入失败；已保存待重试标记，日志清理保持关闭。": "증거 패키지는 생성되었지만 보호 등록을 저장하지 못했습니다. 재시도 표시를 저장했으며 로그 정리는 계속 차단됩니다.",
            "证据包已生成，但保护登记和待重试标记均写入失败；本次运行已禁用日志清理。": "증거 패키지는 생성되었지만 보호 등록과 재시도 표시를 모두 저장하지 못했습니다. 이번 실행에서는 로그 정리를 비활성화했습니다."
        ]
    ]

    private static let exact: [String: [String: String]] = [
        "en": [
            "当前版本不会启动第二个任务":"This version will not start a second task.",
            "状态已变化，需重新核验后才能使用。":"State changed; re-verify before use.",
            "兼容性未确认，需人工核验后才能使用。":"Compatibility unverified; manual verification is required before use.",
            "取消 A 的 Restore…":"Cancel A's Restore…",
            "目标设备已变化，未载入草稿。":"The target device changed; the draft was not loaded.",
            "草稿已保存；需重新核验后再启动。":"Draft saved; re-verify before starting.",
            "第二台设备 · 固件准备":"Second device · Firmware preparation",
            "A 正在 Restore":"A is restoring",
            "为 B 选择的固件只保存为草稿；当前版本仅支持一个活动任务，不会启动、排队或自动开始。":"Firmware chosen for B is saved as a draft only; this version supports one active task and will not start, queue, or auto-start.",
            "B 的设备身份":"B's device identity",
            "B 的固件草稿":"B's firmware draft",
            "为 B 选择 IPSW…":"Choose IPSW for B…",
            "清除草稿":"Clear draft",
            "启动状态":"Start status",
            "开始 Restore（当前仅支持一个活动任务）":"Start Restore (one active task only)",
            "A 结束后，请重新核验 B 的设备与固件，再使用原有确认流程手动启动。":"After A finishes, re-verify B's device and firmware, then start manually through the existing confirmation flow.",
            "固件准备完成，等待当前 Restore 结束。":"Firmware ready; waiting for the current Restore to finish.",            "设备连接已变化，需重新核验后才能使用。":"The device connection changed; re-verify before use.",
            "当前未检测到可靠设备身份，不能确认固件归属。":"No reliable device identity detected; firmware ownership cannot be confirmed.",
            "该草稿属于另一台设备，不可用于当前设备。":"This draft belongs to another device and cannot be used here.",
            "设备连接代际已变化，需重新核验。":"The device connection generation changed; re-verify.",
            "固件文件已被替换或移动，需重新选择。":"The firmware file was replaced or moved; choose it again.",
            "固件未通过验证，不能用于启动。":"Firmware did not pass verification and cannot be used to start.",
            "端口归属不唯一，不能自动绑定该草稿。":"Port ownership is ambiguous; the draft cannot be bound automatically.",
            "还没有为这台设备准备固件。":"No firmware prepared for this device yet.",
            "已保存的 B 固件草稿":"Saved B firmware draft",
            "重新核验并载入":"Re-verify and load",
            "固件草稿已保存，等待当前 Restore 结束后再核验启动。":"Firmware draft saved; re-verify and start after the current Restore finishes.",            "无法读取该 IPSW 的固件信息；草稿未保存。":"Cannot read this IPSW's firmware info; draft not saved.",
            "固件未通过验证；草稿已保留，但不能直接用于启动。":"Firmware did not pass verification; the draft is kept but cannot be used to start.",
            "固件与当前设备不兼容；草稿已保留，但不能直接用于启动。":"Firmware is incompatible with this device; the draft is kept but cannot be used to start.",
            "未知端口":"Unknown port",
            "查看端口当前不可用":"Viewed port is unavailable",
            "该端口已不在当前设备列表中；此处不显示该端口的设备详情。":"This port is no longer in the device list; its device details are not shown here.",
            "未记录":"Not recorded",
            "Restore 任务总览":"Task overview",
            "项活动":"task(s)",
            "单任务模式":"Single-task mode",
            "正在查看":"Viewing",
            "查看任务":"View task",
            "当前没有活动 Restore":"No active Restore",
            "本阶段":"Stage",
            "整体未知":"overall unknown",
            "完成":"Done",
            "失败":"Failed",
            "Restore 成功":"Restore succeeded",
            "Restore 失败":"Restore failed",
            "Restore 已取消":"Restore canceled",
            "已取消":"Canceled",
            "结果未知":"Result unknown",
            "取消处理中":"Canceling",
            "准备中":"Preparing",
            "执行中":"Running",
            "结束处理中":"Finalizing",
            "上一项任务":"Previous task",
            "端口历史":"Port history",
            "本口最近任务":"Latest task on this port",
            "查看历史":"View history",
            "收起历史":"Hide history",
            "固件":"Firmware",
            "结果":"Result",
            "退出":"Exit code",
            "原始日志":"Raw log",
            "完成时间":"Completed",
            "尝试":"Attempt",
            "历史任务不可取消、不可擦除；仅用于核对。":"Historical tasks cannot be canceled or erased; for reference only.",
            "端口归属待确认，未显示历史":"Port ownership unconfirmed; history hidden.",
            "物理控制":"Control",
            "返回控制端口":"Back to control port",
            "任务已变化，取消未执行":"Task changed; cancel not executed.",
            "任务已结束，强杀未执行":"Task ended; force kill not executed.",
            "当前没有可取消的任务":"No cancellable task.",
            "关闭":"Close",
            "无法取得 Restore 独占锁，已阻止启动以避免并发冲突。":"Could not take the Restore lease; launch blocked to avoid a concurrent conflict.","当前已有 Restore 任务正在运行，请先完成当前任务。":"Another Restore task is already running. Finish it first.",
            "请求发送中":"Sending request","请求已发送 · 结果未确认":"Request sent · result unconfirmed","未发送/失败":"Not sent / failed",
            "读取的 USB 产品名":"USB product name read","自定义校准":"Custom calibration",
            "实际采用：自定义校准（controller + PortNumber）":"In use: Custom calibration (controller + PortNumber)",
            "进入 DFU": "Enter DFU", "重启设备": "Restart Device", "恢复模式": "Recovery", "Helper 不可用": "Helper unavailable",
            "设备控制调用不可用":"Device control call unavailable",
            "USB location + controller/PortNumber/RID 精确校准一致":"USB location + controller/PortNumber/RID exactly calibrated and matched",
            "未检测到目标 Mac":"No target Mac detected",
            "当前未检测到目标设备":"No target device currently detected",
            "当前没有目标设备":"No target device currently",
            "当前观察未知":"Current observation unknown",
            "上次观测 · 待确认":"Last observation · pending confirmation",
            "USB 设备已连接 · 身份待识别":"USB device connected · identity pending",
            "USB 外设，不冒充目标 Mac":"USB peripheral; not presented as the target Mac",
            "当前 Mac 身份证据不足":"Current Mac identity evidence is insufficient",
            "端口链路有连接；未枚举到目标设备":"Port link is connected; no target device enumerated",
            "不可用 · 调用者签名未获许可": "Unavailable · caller signature not authorized",
            "执行设置中选择的 Apple Configurator 操作": "Run the Apple Configurator action selected in Settings",
            "已连接 Mac · 具体机型未知": "Connected Mac · Model unknown",
            "设备身份暂未读取": "Device identity not read yet",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "Port controller connected; USB/Configurator target identity not read",
            "本次打开后暂无连接变化": "No connection changes since launch",
            "当前没有额外的连接路径信息": "No additional connection path details",
            "当前未识别到设备，没有可展示的连接路径": "No device identified; no connection path to show",
            "无设备": "No device",
            "等待操作": "Waiting",
            "选择物理端口后可执行设备控制。": "Select a physical port to enable device control.",
            "空闲": "Idle",
            "停止采集后可导出": "Stop capture to export",
            "导出后可复制": "Export the ZIP first, then copy it.",
            "序列号": "Serial",
            "已连接": "Connected",
            "未识别设备": "Unidentified device",
            "左侧上方": "Upper Left", "左侧下方": "Lower Left", "右侧": "Right",
            "控制器": "Controller", "端口": "Port", "主机校准": "Host calibration",
            "内置校准": "Built-in calibration", "实际采用": "In use", "模型": "Model",
            "模型库": "Model Library", "导出所选模型包…": "Export Selected Model Pack…",
            "没有可导出的模型布局。": "No model layout is available to export."
        ],
        "zh-Hant": [
            "当前版本不会启动第二个任务":"目前版本不會啟動第二個任務",
            "状态已变化，需重新核验后才能使用。":"狀態已變更，需重新核驗後才能使用。",
            "兼容性未确认，需人工核验后才能使用。":"相容性未確認，需人工核驗後才能使用。",
            "取消 A 的 Restore…":"取消 A 的 Restore…",
            "目标设备已变化，未载入草稿。":"目標裝置已變更，未載入草稿。",
            "草稿已保存；需重新核验后再启动。":"草稿已儲存；需重新核驗後再啟動。",
            "第二台设备 · 固件准备":"第二台裝置 · 韌體準備",
            "A 正在 Restore":"A 正在 Restore",
            "为 B 选择的固件只保存为草稿；当前版本仅支持一个活动任务，不会启动、排队或自动开始。":"為 B 選擇的韌體只儲存為草稿；目前版本僅支援一個活動任務，不會啟動、排隊或自動開始。",
            "B 的设备身份":"B 的裝置身分",
            "B 的固件草稿":"B 的韌體草稿",
            "为 B 选择 IPSW…":"為 B 選擇 IPSW…",
            "清除草稿":"清除草稿",
            "启动状态":"啟動狀態",
            "开始 Restore（当前仅支持一个活动任务）":"開始 Restore（目前僅支援一個活動任務）",
            "A 结束后，请重新核验 B 的设备与固件，再使用原有确认流程手动启动。":"A 結束後，請重新核驗 B 的裝置與韌體，再使用原有確認流程手動啟動。",
            "固件准备完成，等待当前 Restore 结束。":"韌體準備完成，等待目前 Restore 結束。",
            "设备连接已变化，需重新核验后才能使用。":"裝置連線已變更，需重新核驗後才能使用。",
            "当前未检测到可靠设备身份，不能确认固件归属。":"目前未偵測到可靠裝置身分，無法確認韌體歸屬。",
            "该草稿属于另一台设备，不可用于当前设备。":"該草稿屬於另一台裝置，不可用於目前裝置。",
            "设备连接代际已变化，需重新核验。":"裝置連線世代已變更，需重新核驗。",
            "固件文件已被替换或移动，需重新选择。":"韌體檔案已被替換或移動，需重新選擇。",
            "固件未通过验证，不能用于启动。":"韌體未通過驗證，不能用於啟動。",
            "端口归属不唯一，不能自动绑定该草稿。":"埠歸屬不唯一，不能自動綁定該草稿。",
            "还没有为这台设备准备固件。":"還沒有為這台裝置準備韌體。",
            "已保存的 B 固件草稿":"已儲存的 B 韌體草稿",
            "重新核验并载入":"重新核驗並載入",
            "固件草稿已保存，等待当前 Restore 结束后再核验启动。":"韌體草稿已儲存，等待目前 Restore 結束後再核驗啟動。",
            "无法读取该 IPSW 的固件信息；草稿未保存。":"無法讀取該 IPSW 的韌體資訊；草稿未儲存。",
            "固件未通过验证；草稿已保留，但不能直接用于启动。":"韌體未通過驗證；草稿已保留，但不能直接用於啟動。",
            "固件与当前设备不兼容；草稿已保留，但不能直接用于启动。":"韌體與目前裝置不相容；草稿已保留，但不能直接用於啟動。",
            "未知端口":"未知埠",
            "查看端口当前不可用":"檢視埠目前不可用",
            "该端口已不在当前设备列表中；此处不显示该端口的设备详情。":"該埠已不在目前裝置清單中；此處不顯示該埠的裝置資訊。",
            "未记录":"未記錄",
            "Restore 任务总览":"Restore 任務總覽",
            "项活动":"項活動",
            "单任务模式":"單任務模式",
            "正在查看":"正在檢視",
            "查看任务":"檢視任務",
            "当前没有活动 Restore":"目前沒有活動 Restore",
            "本阶段":"本階段",
            "整体未知":"整體未知",
            "完成":"完成",
            "失败":"失敗",
            "Restore 成功":"Restore 成功",
            "Restore 失败":"Restore 失敗",
            "Restore 已取消":"Restore 已取消",
            "已取消":"已取消",
            "结果未知":"結果未知",
            "取消处理中":"取消處理中",
            "准备中":"準備中",
            "执行中":"執行中",
            "结束处理中":"結束處理中",
            "上一项任务":"上一項任務",
            "端口历史":"埠歷史",
            "本口最近任务":"本埠最近任務",
            "查看历史":"檢視歷史",
            "收起历史":"收合歷史",
            "固件":"韌體",
            "结果":"結果",
            "退出":"結束代碼",
            "原始日志":"原始日誌",
            "完成时间":"完成時間",
            "尝试":"嘗試",
            "历史任务不可取消、不可擦除；仅用于核对。":"歷史任務不可取消、不可抹除；僅供核對。",
            "端口归属待确认，未显示历史":"埠歸屬待確認，未顯示歷史",
            "物理控制":"實體控制",
            "返回控制端口":"返回控制埠",
            "任务已变化，取消未执行":"任務已變更，取消未執行",
            "任务已结束，强杀未执行":"任務已結束，強制結束未執行",
            "当前没有可取消的任务":"目前沒有可取消的任務",
            "关闭":"關閉",
            "无法取得 Restore 独占锁，已阻止启动以避免并发冲突。":"無法取得 Restore 獨佔鎖，已阻止啟動以避免並行衝突。","当前已有 Restore 任务正在运行，请先完成当前任务。":"目前已有 Restore 任務正在執行，請先完成目前任務。",
            "请求发送中":"傳送中","请求已发送 · 结果未确认":"要求已傳送 · 結果未確認","未发送/失败":"未傳送／失敗",
            "读取的 USB 产品名":"讀取的 USB 產品名稱","自定义校准":"自訂校準",
            "实际采用：自定义校准（controller + PortNumber）":"實際採用：自訂校準（controller + PortNumber）",
            "进入 DFU": "進入 DFU", "重启设备": "重新啟動裝置", "恢复模式": "恢復模式", "Helper 不可用": "Helper 無法使用",
            "设备控制调用不可用":"裝置控制呼叫不可用",
            "USB location + controller/PortNumber/RID 精确校准一致":"USB location + controller/PortNumber/RID 精確校準一致",
            "未检测到目标 Mac":"未偵測到目標 Mac",
            "当前未检测到目标设备":"目前未偵測到目標裝置",
            "当前没有目标设备":"目前沒有目標裝置",
            "当前观察未知":"目前觀察未知",
            "上次观测 · 待确认":"上次觀測 · 待確認",
            "USB 设备已连接 · 身份待识别":"USB 裝置已連接 · 身分待識別",
            "USB 外设，不冒充目标 Mac":"USB 周邊，不冒充目標 Mac",
            "当前 Mac 身份证据不足":"目前 Mac 身分證據不足",
            "端口链路有连接；未枚举到目标设备":"連接埠鏈路有連線；未列舉到目標裝置",
            "不可用 · 调用者签名未获许可": "無法使用 · 呼叫者簽章未獲授權",
            "执行设置中选择的 Apple Configurator 操作": "執行設定中選擇的 Apple Configurator 操作",
            "已连接 Mac · 具体机型未知": "已連接 Mac · 具體機型未知",
            "设备身份暂未读取": "裝置身分尚未讀取",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "連接埠控制器已確認連接；USB/Configurator 目標身分尚未讀取",
            "本次打开后暂无连接变化": "本次開啟後暫無連接變化",
            "当前没有额外的连接路径信息": "目前沒有額外的連接路徑資訊",
            "当前未识别到设备，没有可展示的连接路径": "目前未識別到裝置，沒有可顯示的連接路徑",
            "无设备": "無裝置", "等待操作": "等待操作",
            "选择物理端口后可执行设备控制。": "選擇實體連接埠後可執行裝置控制。",
            "空闲": "閒置", "停止采集后可导出": "停止擷取後可匯出", "导出后可复制": "匯出後可複製",
            "序列号": "序號", "已连接": "已連接", "未识别设备": "未識別裝置",
            "左侧上方": "左側上方", "左侧下方": "左側下方", "右侧": "右側",
            "控制器": "控制器", "端口": "連接埠", "主机校准": "主機校準",
            "内置校准": "內建校準", "实际采用": "實際採用", "模型": "模型",
            "模型库": "機型資料庫", "导出所选模型包…": "匯出所選機型包…",
            "没有可导出的模型布局。": "沒有可匯出的機型版面。"
        ],
        "ja": [
            "当前版本不会启动第二个任务":"このバージョンは 2 つ目のタスクを開始しません。",
            "状态已变化，需重新核验后才能使用。":"状態が変更されました。使用前に再確認してください。",
            "兼容性未确认，需人工核验后才能使用。":"互換性が未確認です。使用前に手動で確認してください。",
            "取消 A 的 Restore…":"A の Restore をキャンセル…",
            "目标设备已变化，未载入草稿。":"対象デバイスが変更されたため、下書きを読み込みませんでした。",
            "草稿已保存；需重新核验后再启动。":"下書きを保存しました。起動前に再確認してください。",
            "第二台设备 · 固件准备":"2 台目デバイス · ファームウェア準備",
            "A 正在 Restore":"A は Restore 実行中",
            "为 B 选择的固件只保存为草稿；当前版本仅支持一个活动任务，不会启动、排队或自动开始。":"B 用に選んだファームウェアは下書きとして保存されるだけです。このバージョンは 1 つの実行中タスクのみ対応し、起動・待機・自動開始は行いません。",
            "B 的设备身份":"B のデバイス情報",
            "B 的固件草稿":"B のファームウェア下書き",
            "为 B 选择 IPSW…":"B 用 IPSW を選択…",
            "清除草稿":"下書きを消去",
            "启动状态":"起動状態",
            "开始 Restore（当前仅支持一个活动任务）":"Restore を開始（実行中タスクは 1 つのみ）",
            "A 结束后，请重新核验 B 的设备与固件，再使用原有确认流程手动启动。":"A の終了後、B のデバイスとファームウェアを再確認し、既存の確認フローで手動起動してください。",
            "固件准备完成，等待当前 Restore 结束。":"ファームウェア準備完了。現在の Restore の終了を待っています。",
            "设备连接已变化，需重新核验后才能使用。":"デバイス接続が変更されました。使用前に再確認してください。",
            "当前未检测到可靠设备身份，不能确认固件归属。":"信頼できるデバイス情報がありません。ファームウェアの帰属を確認できません。",
            "该草稿属于另一台设备，不可用于当前设备。":"この下書きは別のデバイスのものです。現在のデバイスには使えません。",
            "设备连接代际已变化，需重新核验。":"デバイス接続の世代が変更されました。再確認してください。",
            "固件文件已被替换或移动，需重新选择。":"ファームウェアファイルが置換または移動されました。再選択してください。",
            "固件未通过验证，不能用于启动。":"ファームウェアが検証に合格していないため起動できません。",
            "端口归属不唯一，不能自动绑定该草稿。":"ポートの帰属が一意でないため、下書きを自動で紐付けられません。",
            "还没有为这台设备准备固件。":"このデバイス用のファームウェアはまだ準備されていません.",
            "已保存的 B 固件草稿":"保存済みの B ファームウェア下書き",
            "重新核验并载入":"再確認して読み込む",
            "固件草稿已保存，等待当前 Restore 结束后再核验启动。":"ファームウェア下書きを保存しました。現在の Restore 終了後に再確認して起動してください。",
            "无法读取该 IPSW 的固件信息；草稿未保存。":"この IPSW のファームウェア情報を読み取れません。下書きは保存されていません。",
            "固件未通过验证；草稿已保留，但不能直接用于启动。":"ファームウェアが検証に合格していません。下書きは保持されますが起動には使えません。",
            "固件与当前设备不兼容；草稿已保留，但不能直接用于启动。":"ファームウェアが現在のデバイスと互換性がありません。下書きは保持されますが起動には使えません。",
            "未知端口":"不明なポート",
            "查看端口当前不可用":"表示中のポートは利用できません",
            "该端口已不在当前设备列表中；此处不显示该端口的设备详情。":"このポートは現在のデバイス一覧にありません。ここではこのポートの情報を表示しません。",
            "未记录":"記録なし",
            "Restore 任务总览":"Restore タスク概要",
            "项活动":"件",
            "单任务模式":"単一タスクモード",
            "正在查看":"表示中",
            "查看任务":"タスクを表示",
            "当前没有活动 Restore":"実行中の Restore はありません",
            "本阶段":"この段階",
            "整体未知":"全体は不明",
            "完成":"完了",
            "失败":"失敗",
            "Restore 成功":"Restore 成功",
            "Restore 失败":"Restore 失敗",
            "Restore 已取消":"Restore キャンセル済み",
            "已取消":"キャンセル済み",
            "结果未知":"結果不明",
            "取消处理中":"キャンセル処理中",
            "准备中":"準備中",
            "执行中":"実行中",
            "结束处理中":"終了処理中",
            "上一项任务":"前回のタスク",
            "端口历史":"ポート履歴",
            "本口最近任务":"このポートの最新タスク",
            "查看历史":"履歴を表示",
            "收起历史":"履歴を閉じる",
            "固件":"ファームウェア",
            "结果":"結果",
            "退出":"終了コード",
            "原始日志":"生ログ",
            "完成时间":"完了時刻",
            "尝试":"試行",
            "历史任务不可取消、不可擦除；仅用于核对。":"履歴タスクは取消・消去できません。確認用です。",
            "端口归属待确认，未显示历史":"ポート帰属が未確認のため履歴を表示しません。",
            "物理控制":"物理制御",
            "返回控制端口":"制御ポートに戻る",
            "任务已变化，取消未执行":"タスクが変更されたため取消を実行しませんでした。",
            "任务已结束，强杀未执行":"タスクは終了済みのため強制終了しませんでした。",
            "当前没有可取消的任务":"取消できるタスクがありません。",
            "关闭":"閉じる",
            "无法取得 Restore 独占锁，已阻止启动以避免并发冲突。":"Restore の排他ロックを取得できないため、競合を避けるため起動を中止しました。","当前已有 Restore 任务正在运行，请先完成当前任务。":"別の Restore タスクが実行中です。先に完了してください。",
            "请求发送中":"送信中","请求已发送 · 结果未确认":"送信済み・結果未確認","未发送/失败":"未送信／失敗",
            "读取的 USB 产品名":"読み取った USB 製品名","自定义校准":"カスタム校正",
            "实际采用：自定义校准（controller + PortNumber）":"使用中：カスタム校正（controller + PortNumber）",
            "进入 DFU": "DFU に入る", "重启设备": "デバイスを再起動", "恢复模式": "リカバリ", "Helper 不可用": "Helper を利用できません",
            "设备控制调用不可用":"デバイス制御の呼び出しは利用できません",
            "USB location + controller/PortNumber/RID 精确校准一致":"USB location + controller/PortNumber/RID が正確に校正一致",
            "未检测到目标 Mac":"対象 Mac は未検出",
            "当前未检测到目标设备":"現在、対象デバイスは未検出",
            "当前没有目标设备":"現在対象デバイスはありません",
            "当前观察未知":"現在の観測は不明",
            "上次观测 · 待确认":"前回の観測 · 確認待ち",
            "USB 设备已连接 · 身份待识别":"USB デバイス接続済み · 識別情報待ち",
            "USB 外设，不冒充目标 Mac":"USB 周辺機器であり、対象 Mac として扱いません",
            "当前 Mac 身份证据不足":"現在の Mac 識別証拠が不足しています",
            "端口链路有连接；未枚举到目标设备":"ポートリンクは接続中ですが、対象デバイスは列挙されていません",
            "不可用 · 调用者签名未获许可": "利用不可 · 呼び出し元の署名が許可されていません",
            "执行设置中选择的 Apple Configurator 操作": "設定で選択した Apple Configurator 操作を実行",
            "已连接 Mac · 具体机型未知": "Mac 接続済み · モデル不明",
            "设备身份暂未读取": "デバイス情報は未取得です",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "ポートコントローラは接続済み。USB/Configurator のターゲット情報は未取得です",
            "本次打开后暂无连接变化": "起動後の接続変化はありません",
            "当前没有额外的连接路径信息": "追加の接続経路情報はありません",
            "当前未识别到设备，没有可展示的连接路径": "デバイス未認識のため表示できる接続経路はありません",
            "无设备": "デバイスなし", "等待操作": "待機中",
            "选择物理端口后可执行设备控制。": "物理ポートを選択するとデバイス操作を実行できます。",
            "空闲": "アイドル", "停止采集后可导出": "収集停止後に書き出せます", "导出后可复制": "書き出し後にコピーできます",
            "序列号": "シリアル番号", "已连接": "接続済み", "未识别设备": "未認識デバイス",
            "左侧上方": "左上", "左侧下方": "左下", "右侧": "右側",
            "控制器": "コントローラ", "端口": "ポート", "主机校准": "ホスト校正",
            "内置校准": "内蔵校正", "实际采用": "使用中", "模型": "モデル",
            "模型库": "モデルライブラリ", "导出所选模型包…": "選択したモデルパックを書き出す…",
            "没有可导出的模型布局。": "書き出せるモデルレイアウトがありません。"
        ],
        "ko": [
            "当前版本不会启动第二个任务":"이 버전은 두 번째 작업을 시작하지 않습니다.",
            "状态已变化，需重新核验后才能使用。":"상태가 변경되었습니다. 사용 전에 다시 확인하세요.",
            "兼容性未确认，需人工核验后才能使用。":"호환성이 확인되지 않았습니다. 사용 전에 수동 확인이 필요합니다.",
            "取消 A 的 Restore…":"A의 Restore 취소…",
            "目标设备已变化，未载入草稿。":"대상 장치가 변경되어 초안을 불러오지 않았습니다.",
            "草稿已保存；需重新核验后再启动。":"초안이 저장되었습니다. 시작 전에 다시 확인하세요.",
            "第二台设备 · 固件准备":"두 번째 장치 · 펌웨어 준비",
            "A 正在 Restore":"A Restore 진행 중",
            "为 B 选择的固件只保存为草稿；当前版本仅支持一个活动任务，不会启动、排队或自动开始。":"B용으로 선택한 펌웨어는 초안으로만 저장됩니다. 이 버전은 하나의 활성 작업만 지원하며 시작·대기·자동 시작하지 않습니다.",
            "B 的设备身份":"B 장치 정보",
            "B 的固件草稿":"B 펌웨어 초안",
            "为 B 选择 IPSW…":"B용 IPSW 선택…",
            "清除草稿":"초안 지우기",
            "启动状态":"시작 상태",
            "开始 Restore（当前仅支持一个活动任务）":"Restore 시작 (활성 작업 하나만)",
            "A 结束后，请重新核验 B 的设备与固件，再使用原有确认流程手动启动。":"A 종료 후 B의 장치와 펌웨어를 다시 확인한 뒤 기존 확인 절차로 수동 시작하세요.",
            "固件准备完成，等待当前 Restore 结束。":"펌웨어 준비 완료. 현재 Restore 종료를 기다리는 중입니다.",
            "设备连接已变化，需重新核验后才能使用。":"장치 연결이 변경되었습니다. 사용 전에 다시 확인하세요.",
            "当前未检测到可靠设备身份，不能确认固件归属。":"신뢰할 수 있는 장치 정보가 없습니다. 펌웨어 귀속을 확인할 수 없습니다.",
            "该草稿属于另一台设备，不可用于当前设备。":"이 초안은 다른 장치의 것입니다. 현재 장치에 사용할 수 없습니다.",
            "设备连接代际已变化，需重新核验。":"장치 연결 세대가 변경되었습니다. 다시 확인하세요.",
            "固件文件已被替换或移动，需重新选择。":"펌웨어 파일이 교체되었거나 이동되었습니다. 다시 선택하세요.",
            "固件未通过验证，不能用于启动。":"펌웨어가 검증을 통과하지 못해 시작할 수 없습니다.",
            "端口归属不唯一，不能自动绑定该草稿。":"포트 귀속이 유일하지 않아 초안을 자동으로 연결할 수 없습니다.",
            "还没有为这台设备准备固件。":"이 장치용 펌웨어가 아직 준비되지 않았습니다.",
            "已保存的 B 固件草稿":"저장된 B 펌웨어 초안",
            "重新核验并载入":"다시 확인 후 불러오기",
            "固件草稿已保存，等待当前 Restore 结束后再核验启动。":"펌웨어 초안을 저장했습니다. 현재 Restore 종료 후 다시 확인하고 시작하세요.",
            "无法读取该 IPSW 的固件信息；草稿未保存。":"이 IPSW의 펌웨어 정보를 읽을 수 없습니다. 초안이 저장되지 않았습니다.",
            "固件未通过验证；草稿已保留，但不能直接用于启动。":"펌웨어가 검증을 통과하지 못했습니다. 초안은 보관되지만 시작에 사용할 수 없습니다.",
            "固件与当前设备不兼容；草稿已保留，但不能直接用于启动。":"펌웨어가 현재 장치와 호환되지 않습니다. 초안은 보관되지만 시작에 사용할 수 없습니다.",
            "未知端口":"알 수 없는 포트",
            "查看端口当前不可用":"보는 포트를 사용할 수 없음",
            "该端口已不在当前设备列表中；此处不显示该端口的设备详情。":"이 포트는 현재 장치 목록에 없습니다. 여기서는 이 포트의 정보를 표시하지 않습니다.",
            "未记录":"기록 없음",
            "Restore 任务总览":"Restore 작업 개요",
            "项活动":"개",
            "单任务模式":"단일 작업 모드",
            "正在查看":"보는 중",
            "查看任务":"작업 보기",
            "当前没有活动 Restore":"진행 중인 Restore 없음",
            "本阶段":"이번 단계",
            "整体未知":"전체 알 수 없음",
            "完成":"완료",
            "失败":"실패",
            "Restore 成功":"Restore 성공",
            "Restore 失败":"Restore 실패",
            "Restore 已取消":"Restore 취소됨",
            "已取消":"취소됨",
            "结果未知":"결과 알 수 없음",
            "取消处理中":"취소 처리 중",
            "准备中":"준비 중",
            "执行中":"실행 중",
            "结束处理中":"종료 처리 중",
            "上一项任务":"이전 작업",
            "端口历史":"포트 기록",
            "本口最近任务":"이 포트 최근 작업",
            "查看历史":"기록 보기",
            "收起历史":"기록 접기",
            "固件":"펌웨어",
            "结果":"결과",
            "退出":"종료 코드",
            "原始日志":"원본 로그",
            "完成时间":"완료 시각",
            "尝试":"시도",
            "历史任务不可取消、不可擦除；仅用于核对。":"기록 작업은 취소·삭제할 수 없습니다. 확인용입니다.",
            "端口归属待确认，未显示历史":"포트 귀속이 확인되지 않아 기록을 표시하지 않습니다.",
            "物理控制":"물리 제어",
            "返回控制端口":"제어 포트로 돌아가기",
            "任务已变化，取消未执行":"작업이 변경되어 취소하지 않았습니다.",
            "任务已结束，强杀未执行":"작업이 종료되어 강제 종료하지 않았습니다.",
            "当前没有可取消的任务":"취소할 작업이 없습니다.",
            "关闭":"닫기",
            "无法取得 Restore 独占锁，已阻止启动以避免并发冲突。":"Restore 전용 잠금을 확보할 수 없어 동시 충돌을 피하기 위해 시작을 차단했습니다.","当前已有 Restore 任务正在运行，请先完成当前任务。":"이미 다른 Restore 작업이 실행 중입니다. 먼저 완료하세요.",
            "请求发送中":"전송 중","请求已发送 · 结果未确认":"전송됨 · 결과 미확인","未发送/失败":"전송 안 됨/실패",
            "读取的 USB 产品名":"읽은 USB 제품 이름","自定义校准":"사용자 보정",
            "实际采用：自定义校准（controller + PortNumber）":"사용 중: 사용자 보정(controller + PortNumber)",
            "进入 DFU": "DFU 진입", "重启设备": "기기 재시작", "恢复模式": "복구 모드", "Helper 不可用": "Helper 사용 불가",
            "设备控制调用不可用":"기기 제어 호출 사용 불가",
            "USB location + controller/PortNumber/RID 精确校准一致":"USB location + controller/PortNumber/RID 정확히 보정 일치",
            "未检测到目标 Mac":"대상 Mac가 감지되지 않음",
            "当前未检测到目标设备":"현재 대상 기기가 감지되지 않음",
            "当前没有目标设备":"현재 대상 기기 없음",
            "当前观察未知":"현재 관찰 상태 알 수 없음",
            "上次观测 · 待确认":"마지막 관측 · 확인 대기",
            "USB 设备已连接 · 身份待识别":"USB 기기 연결됨 · ID 확인 대기",
            "USB 外设，不冒充目标 Mac":"USB 주변기기이며 대상 Mac로 표시하지 않음",
            "当前 Mac 身份证据不足":"현재 Mac ID 증거 부족",
            "端口链路有连接；未枚举到目标设备":"포트 링크는 연결되어 있지만 대상 기기가 열거되지 않음",
            "不可用 · 调用者签名未获许可": "사용 불가 · 호출자 서명이 승인되지 않음",
            "执行设置中选择的 Apple Configurator 操作": "설정에서 선택한 Apple Configurator 작업 실행",
            "已连接 Mac · 具体机型未知": "Mac 연결됨 · 모델 알 수 없음",
            "设备身份暂未读取": "기기 정보를 아직 읽지 못했습니다",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "포트 컨트롤러는 연결됨. USB/Configurator 대상 정보는 아직 없음",
            "本次打开后暂无连接变化": "앱 실행 후 연결 변화 없음",
            "当前没有额外的连接路径信息": "추가 연결 경로 정보가 없습니다",
            "当前未识别到设备，没有可展示的连接路径": "기기를 인식하지 못해 표시할 연결 경로가 없습니다",
            "无设备": "기기 없음", "等待操作": "대기 중",
            "选择物理端口后可执行设备控制。": "물리 포트를 선택하면 기기 제어를 실행할 수 있습니다.",
            "空闲": "유휴", "停止采集后可导出": "수집을 중지한 후 내보낼 수 있습니다", "导出后可复制": "내보낸 후 복사할 수 있습니다",
            "序列号": "일련번호", "已连接": "연결됨", "未识别设备": "인식되지 않은 기기",
            "左侧上方": "왼쪽 위", "左侧下方": "왼쪽 아래", "右侧": "오른쪽",
            "控制器": "컨트롤러", "端口": "포트", "主机校准": "호스트 보정",
            "内置校准": "내장 보정", "实际采用": "사용 중", "模型": "모델",
            "模型库": "모델 라이브러리", "导出所选模型包…": "선택한 모델 팩 내보내기…",
            "没有可导出的模型布局。": "내보낼 수 있는 모델 레이아웃이 없습니다."
        ]
    ]

    private static let tokens: [String: [String: String]] = [
        "en": [
            "控制器 ": "Controller ", "主机校准：": "Host calibration: ",
            "内置校准：": "Built-in calibration: ", "实际采用：": "In use: ",
            "操作目标：": "Operation target: ", "模型：": "Model: ",
            "布局核对：": "Layout check: ", "已校准": "Calibrated",
            "未校准": "Not calibrated", "无模型": "No model", "机型未识别": "Model unidentified",
            "后端待更新": "Backend needs update", "已安装": "Installed",
            "最近连接变化": "Recent connection changes", "连接路径": "Connection path",
            "端口控制器": "Port controller", "控制器端口": "Controller port",
            "当前链路": "Current link", "当前协议": "Current protocol",
            "线材与能力": "Cable & capability", "线材标识": "Cable identity",
            "线材/端口能力": "Cable/port capability", "USB 超速活动": "USB SuperSpeed active",
            "主机机型未识别": "Host model unidentified",
            "是":"Yes","否":"No","作废本次日志":"Discard This Log","主机 ":"Host ","内置":"Built-in","英寸":"-inch","秒":"s"
        ],
        "zh-Hant": [
            "控制器 ": "控制器 ", "主机校准：": "主機校準：", "内置校准：": "內建校準：",
            "实际采用：": "實際採用：", "操作目标：": "操作目標：", "模型：": "模型：",
            "已校准": "已校準", "未校准": "未校準", "无模型": "無模型", "机型未识别": "機型未識別",
            "后端待更新": "後端待更新", "已安装": "已安裝"
        ],
        "ja": [
            "控制器 ": "コントローラ ", "主机校准：": "ホスト校正：", "内置校准：": "内蔵校正：",
            "实际采用：": "使用中：", "操作目标：": "操作対象：", "模型：": "モデル：",
            "已校准": "校正済み", "未校准": "未校正", "无模型": "モデルなし", "机型未识别": "機種未認識",
            "后端待更新": "バックエンド更新待ち", "已安装": "インストール済み"
        ],
        "ko": [
            "控制器 ": "컨트롤러 ", "主机校准：": "호스트 보정: ", "内置校准：": "내장 보정: ",
            "实际采用：": "사용 중: ", "操作目标：": "작업 대상: ", "模型：": "모델: ",
            "已校准": "보정됨", "未校准": "미보정", "无模型": "모델 없음", "机型未识别": "기종 미확인",
            "后端待更新": "백엔드 업데이트 필요", "已安装": "설치됨"
        ]
    ]


    private static let helperFix: [String: [String: String]] = [
        "en": ["macOS：版本 27.3（版号 26C5035r）":"macOS Version: 27.3 (Build 26C5035r)","macOS：":"macOS Version: ","架构：":"Architecture: ","App minOS：":"App minOS: ",
               "系统兼容：":"System Compatibility: ","Helper 文件：":"Helper File: ","backend 文件：":"Backend File: ",
               "plist：":"plist: ","服务：":"Service: ","socket：":"Socket: ","已登记/可读取":"Registered / Readable",
               "未监听/不存在":"Not listening / missing","存在":"Present","未运行或未登记":"Not running / not registered",
               "与内嵌 T1306Z 载荷匹配":"Matches embedded T1306Z payload","未安装":"Not installed",
               "内置布局为部分校准；未关联槽位不自动推断。":"Built-in layout is partially calibrated; unmapped slots are not inferred.",
               "签名有效":"Signature Valid",
               
               "检测到旧式 RID-only 自定义行 3 条：Built-in 槽位优先，旧行未删除；如冲突可按 controller/PortNumber 重新校准。":"Detected 3 legacy RID-only custom entries: built-in slots take precedence; old rows are not deleted. Recalibrate by controller/PortNumber if they conflict.",
               "未匹配 Port 只列在详情：RID 5，不默认选中。":"Unmatched ports are listed in details only: RID 5; not selected by default.",
               
               "App 声明 ":"App declares ","检测到旧式 RID-only 自定义行 ":"Detected legacy RID-only custom entries: ",
               " 条；内置槽位优先，旧行未删除；如冲突可按 controller/PortNumber 重新校准。":" built-in slots take precedence; old rows are not deleted. Recalibrate by controller/PortNumber if they conflict.",
               "未匹配端口只列在详情：":"Unmatched ports are listed in details only: ","；不默认选中。":"; not selected by default."],
        "zh-Hant": ["macOS：":"macOS 版本：","架构：":"架構：","App minOS：":"App minOS：","系统兼容：":"系統相容性：",
               "Helper 文件：":"Helper 檔案：","backend 文件：":"backend 檔案：","plist：":"plist：","服务：":"服務：","socket：":"socket：",
               "已登记/可读取":"已登記/可讀取","未监听/不存在":"未監聽/不存在","存在":"存在","未运行或未登记":"未執行或未登記",
               "与内嵌 T1306Z 载荷匹配":"與內嵌 T1306Z 載荷相符","未安装":"未安裝",
               "内置布局为部分校准；未关联槽位不自动推断。":"內建版面為部分校準；未關聯槽位不自動推斷。"],
        "ja": ["macOS：":"macOS バージョン：","架构：":"アーキテクチャ：","App minOS：":"App minOS：","系统兼容：":"システム互換性：",
               "Helper 文件：":"Helper ファイル：","backend 文件：":"backend ファイル：","plist：":"plist：","服务：":"サービス：","socket：":"ソケット：",
               "已登记/可读取":"登録済み/読み取り可能","未监听/不存在":"未待受/存在しません","存在":"存在","未运行或未登记":"未実行/未登録",
               "与内嵌 T1306Z 载荷匹配":"内蔵 T1306Z ペイロードと一致","未安装":"未インストール",
               "内置布局为部分校准；未关联槽位不自动推断。":"内蔵レイアウトは部分校正です。未関連スロットは自動推測しません。"],
        "ko": ["macOS：":"macOS 버전: ","架构：":"아키텍처: ","App minOS：":"App minOS: ","系统兼容：":"시스템 호환성: ",
               "Helper 文件：":"Helper 파일: ","backend 文件：":"backend 파일: ","plist：":"plist: ","服务：":"서비스: ","socket：":"소켓: ",
               "已登记/可读取":"등록됨/읽기 가능","未监听/不存在":"수신 안 함/없음","存在":"있음","未运行或未登记":"실행 안 됨/등록 안 됨","签名有效":"서명 유효",
               "与内嵌 T1306Z 载荷匹配":"내장 T1306Z 페이로드와 일치","未安装":"설치 안 됨",
               "内置布局为部分校准；未关联槽位不自动推断。":"내장 레이아웃은 부분 보정입니다. 연결되지 않은 슬롯은 자동 추론하지 않습니다."]
    ]

    private static let techFix: [String: [String: String]] = [
        "en": ["线材/端口能力":"Cable/port capability","当前链路":"Current link","当前协议":"Current protocol",
               "控制器连接状态":"Controller connection state","连接计数":"Connection count","连接类型（读取值）":"Connection type (read)",
               "线材与能力":"Cable & capability","线材标识":"Cable identity","端口控制器":"Port controller",
               "控制器端口":"Controller port","连接路径":"Connection path","已配置传输，观察":"provisioned (observed)",
               "（已配置传输，观察）":" (provisioned, observed)","目标端口已就绪":"Target port ready",
            "（能力，不代表当前速率）":" (capability, not current speed)","（能力上限，非当前速率）":" (capability limit, not current speed)",
               "当前已选择物理端口，可执行设备控制。":"A physical port is selected and ready for device control."],
        "zh-Hant": ["线材/端口能力":"線材/連接埠能力","当前链路":"目前鏈路","当前协议":"目前協議",
               "控制器连接状态":"控制器連接狀態","连接计数":"連接計數","连接类型（读取值）":"連接類型（讀取值）",
               "线材与能力":"線材與能力","线材标识":"線材標識","端口控制器":"連接埠控制器",
               "控制器端口":"控制器連接埠","连接路径":"連接路徑","已配置传输，观察":"已配置傳輸，觀察",
               "（能力，不代表当前速率）":"（能力，不代表目前速率）","（能力上限，非当前速率）":"（能力上限，非目前速率）",
               "目标端口已就绪":"目標連接埠已就緒","当前已选择物理端口，可执行设备控制。":"目前已選擇實體連接埠，可執行裝置控制。"],
        "ja": ["线材/端口能力":"ケーブル/ポート機能","当前链路":"現在のリンク","当前协议":"現在のプロトコル",
               "控制器连接状态":"コントローラ接続状態","连接计数":"接続回数","连接类型（读取值）":"接続タイプ（読取値）",
               "线材与能力":"ケーブルと機能","线材标识":"ケーブル識別","端口控制器":"ポートコントローラ",
               "控制器端口":"コントローラポート","连接路径":"接続経路","已配置传输，观察":"設定済み（観察）",
               "（能力，不代表当前速率）":"（機能。現在の速度ではありません）","（能力上限，非当前速率）":"（機能上限。現在の速度ではありません）",
               "目标端口已就绪":"対象ポートの準備完了","当前已选择物理端口，可执行设备控制。":"物理ポートが選択され、デバイス操作を実行できます。"],
        "ko": ["线材/端口能力":"케이블/포트 기능","当前链路":"현재 링크","当前协议":"현재 프로토콜",
               "控制器连接状态":"컨트롤러 연결 상태","连接计数":"연결 횟수","连接类型（读取值）":"연결 유형(읽기)",
               "线材与能力":"케이블 및 기능","线材标识":"케이블 식별","端口控制器":"포트 컨트롤러",
               "控制器端口":"컨트롤러 포트","连接路径":"연결 경로","已配置传输，观察":"설정됨(관찰)",
               "（能力，不代表当前速率）":"(기능, 현재 속도 아님)","（能力上限，非当前速率）":"(기능 한계, 현재 속도 아님)",
               "目标端口已就绪":"대상 포트 준비됨","当前已选择物理端口，可执行设备控制。":"물리 포트가 선택되어 기기 제어를 실행할 수 있습니다."]
    ]

    private static let mainFix: [String: [String: String]] = [
        "en": [
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。":"Device control and log capture · Inspect ports and devices first; use Apple Configurator for restore.",
            "模型校准":"Model Calibration","端口校准":"Port Calibration","校准与位置图":"Calibration & Location Map","日志预览过滤":"Log Preview Filter","关于软件":"About Software","语言":"Language",
            "主机 ":"Host ","机型已精确校准":"Model precisely calibrated","内置 ":"Built-in ","英寸":"-inch",
            "部分校准；跳过 ":"partial calibration; skipped ","左侧上方":"Upper Left","左侧下方":"Lower Left","右侧":"Right","左侧":"Left",
            "内置主机校准":"Built-in host calibration", "实际采用：内置主机校准":"In use: Built-in host calibration",
            "本机型直接匹配":"Direct model match", "主机校准：本机型直接匹配":"Host calibration: direct model match",
            "内置校准：":"Built-in calibration: ", "设备详情":"Device details", "端口详情":"Port details",
            "恢复模式：向点击时选定的同一主机端口发送 5 次普通重启（0/3/6/9/12 秒，15 秒窗口）；不调用 reboot serial/DVEn。":"Recovery: send five ordinary restarts to the same selected host port (0/3/6/9/12 s, 15 s window). No reboot serial/DVEn."
        ],
        "zh-Hant": ["本机型直接匹配":"本機型直接匹配","主机校准：本机型直接匹配":"主機校準：本機型直接匹配","内置主机校准":"內建主機校準","设备详情":"裝置詳情","端口详情":"連接埠詳情",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。":"裝置控制與日誌擷取 · 先確認連接埠和裝置，再擷取日誌；刷機仍使用 Apple Configurator。",
            "恢复模式：向点击时选定的同一主机端口发送 5 次普通重启（0/3/6/9/12 秒，15 秒窗口）；不调用 reboot serial/DVEn。":"恢復模式：向點擊時選定的同一主機連接埠發送 5 次一般重新啟動（0/3/6/9/12 秒，15 秒視窗）；不呼叫 reboot serial/DVEn。"],
        "ja": ["本机型直接匹配":"機種直接一致","主机校准：本机型直接匹配":"ホスト校正：機種直接一致","内置主机校准":"内蔵ホスト校正","设备详情":"デバイス詳細","端口详情":"ポート詳細",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。":"デバイス制御とログ収集 · 先にポートとデバイスを確認し、復元は Apple Configurator を使用します。",
            "恢复模式：向点击时选定的同一主机端口发送 5 次普通重启（0/3/6/9/12 秒，15 秒窗口）；不调用 reboot serial/DVEn。":"リカバリ：選択した同じホストポートへ 5 回の通常再起動を送信します（0/3/6/9/12 秒、15 秒間）。reboot serial/DVEn は使用しません。"],
        "ko": ["本机型直接匹配":"기종 직접 일치","主机校准：本机型直接匹配":"호스트 보정: 기종 직접 일치","内置主机校准":"내장 호스트 보정","设备详情":"기기 세부 정보","端口详情":"포트 세부 정보",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。":"기기 제어 및 로그 수집 · 포트와 기기를 먼저 확인하고 복원은 Apple Configurator를 사용하세요.",
            "恢复模式：向点击时选定的同一主机端口发送 5 次普通重启（0/3/6/9/12 秒，15 秒窗口）；不调用 reboot serial/DVEn。":"복구 모드: 선택한 동일 호스트 포트로 일반 재시작을 5회 전송합니다(0/3/6/9/12초, 15초 동안). reboot serial/DVEn은 사용하지 않습니다."]
    ]

    private static let batch7: [String: [String: String]] = [
        "en": ["生效记录：":"Active record: ", "打开独立校准工具 Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）编辑布局并自行校准。本页不再用简化 RID 表代替该工具。导入模型包来自 v2 整合能力，不是 B.1 成品里已有的导入按钮。":"Open the standalone Hardware Preview B.1 (\(CalibrationToolLauncher.expectedVersion)) tool to edit and calibrate the layout. This page no longer substitutes a simplified RID table for that tool. Model-pack import is a v2 capability, not an existing B.1 button."],
        "zh-Hant": ["生效记录：":"生效記錄：", "打开独立校准工具 Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）编辑布局并自行校准。本页不再用简化 RID 表代替该工具。导入模型包来自 v2 整合能力，不是 B.1 成品里已有的导入按钮。":"開啟獨立校準工具 Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）編輯版面並自行校準。本頁不再以簡化 RID 表取代該工具。匯入模型包來自 v2 整合能力，不是 B.1 成品既有的匯入按鈕。"],
        "ja": ["生效记录：":"有効な記録：", "打开独立校准工具 Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）编辑布局并自行校准。本页不再用简化 RID 表代替该工具。导入模型包来自 v2 整合能力，不是 B.1 成品里已有的导入按钮。":"独立校正ツール Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）でレイアウトを編集し校正します。このページでは簡易 RID 表で代用しません。モデルパックの読み込みは v2 の機能で、B.1 既存のボタンではありません。"],
        "ko": ["生效记录：":"적용 기록: ", "打开独立校准工具 Hardware Preview B.1（\(CalibrationToolLauncher.expectedVersion)）编辑布局并自行校准。本页不再用简化 RID 表代替该工具。导入模型包来自 v2 整合能力，不是 B.1 成品里已有的导入按钮。":"독립 보정 도구 Hardware Preview B.1(\(CalibrationToolLauncher.expectedVersion))에서 레이아웃을 편집하고 보정하세요. 이 페이지는 더 이상 단순화된 RID 표로 해당 도구를 대체하지 않습니다. 모델 팩 가져오기는 v2 기능이며 B.1의 기존 버튼이 아닙니다."]
    ]

    private static let batch8: [String: [String: String]] = [
        "en": [
            "日志抓取":"Log Capture", "自动监控 Restore 开始":"Monitor restore start automatically",
            "采集中 · 监听已暂停":"Capturing · monitoring paused",
            "监听中 · 等待 Configurator Restore":"Monitoring · waiting for Configurator restore",
            "监听中 · ":"Monitoring · ",
            "自动监控已开启，但当前未监听":"Automatic monitoring is enabled but not currently listening",
            "未监听 · 手动采集仍可用":"Not monitoring · manual capture remains available",
            "日志是 Apple Configurator / DeviceService 的系统采集范围，可能包含多台设备；当前左侧设备选择不决定日志归属。":"Logs cover Apple Configurator / DeviceService system activity and may include multiple devices. The selected device does not determine log ownership.",
            "停止采集":"Stop Capture", "开始采集":"Start Capture",
            "本次采集时长":"Capture duration", "当前日志大小":"Current log size", "已采集行数":"Captured lines",
            "尚无日志内容":"No log content yet", "搜索没有匹配项":"No matching preview lines",
            "预览已截取末尾；采集和保存始终使用完整原始日志。":"Showing the end of the preview only; capture and saving always use the complete raw log.",
            "实时日志预览":"Live Log Preview", "最多":"Up to", "行 · 完整原始日志不受影响":"lines · complete raw log is unaffected",
            "搜索":"Search", "自动滚动":"Auto-scroll", "继续预览":"Resume Preview", "暂停预览":"Pause Preview", "复制预览":"Copy Preview",
            "历史日志分析":"Historical Log Analysis", "导入历史 .log…":"Import Historical .log…", "打开诊断报告":"Open Diagnostic Report",
            "原始":"Raw", "行数":"Lines", "终态":"Terminal state", "保留":"Kept", "丢弃":"Dropped",
            "文件名":"File Name", "默认文件名":"Default File Name", "取消导出":"Cancel Export",
            "原始日志：":"Raw log: ", "证据包：":"Evidence package: ",
            "保存原始日志":"Save Raw Log", "丢弃本次日志":"Discard This Log",
            "导出 .log…":"Export .log…", "打开日志位置":"Open Log Location",
            "导出本次证据包":"Export This Evidence Package", "证据包另存为…":"Save Evidence Package As…",
            "打开证据包位置":"Open Evidence Package Location",
            "日志与导出设置":"Log & Export Settings", "原始日志默认目录":"Default Raw Log Folder",
            "证据包默认目录":"Default Evidence Package Folder", "预览行数":"Preview lines",
            "证据包包含 timeline.json":"Include timeline.json in the evidence package",
            "证据包包含 diagnostic_summary.md":"Include diagnostic_summary.md in the evidence package",
            "证据包包含实际捕获的 updater output":"Include captured updater output in the evidence package",
            "启用预览过滤（仅预览，不改原始日志）":"Enable preview filtering (preview only; raw log unchanged)",
            "范围":"Scope", "选择…":"Choose…", "显示":"Reveal",
            "选择历史原始日志进行只读分析":"Choose a historical raw log for read-only analysis",
            "选择原始日志默认目录":"Choose the default raw log folder",
            "选择证据包默认目录":"Choose the default evidence package folder", "分析":"Analyze", "选择":"Choose", "导出":"Export",
            "原始日志导出":"Raw Log Export", "证据包导出":"Evidence Package Export",
            "取消":"Cancel", "当前阶段工作量无法可靠计算":"Work remaining in this stage cannot be measured reliably",
            "秒":"s", "复制日志路径":"Copy Log Path", "复制证据包路径":"Copy Evidence Package Path",
            "准备导出":"Preparing export", "校验原始日志":"Validating raw log", "复制原始日志":"Copying raw log",
            "生成诊断附件":"Generating diagnostic attachments", "生成哈希与元数据":"Generating hashes and metadata",
            "封装 ZIP":"Packaging ZIP", "验证 ZIP":"Verifying ZIP", "发布文件":"Publishing file",
            "完成":"Complete", "失败":"Failed", "已取消":"Cancelled",
            "离线模拟采集":"Offline simulated capture", "真实日志采集":"Live log capture",
            "正在启动采集":"Starting capture", "正在停止":"Stopping", "已停止，等待保存":"Stopped · waiting to save",
            "已保存并校验":"Saved and verified", "已保存（部分证据）":"Saved (partial evidence)",
            "采集被中断":"Capture interrupted", "采集失败":"Capture failed",
            "采集已停止。请选择保存原始日志或丢弃；证据包必须另行明确导出。":"Capture stopped. Save the raw log or discard it; the evidence package must be exported separately.",
            "导出已取消；原始日志保留。":"Export cancelled; the raw log was preserved.",
            "证据包已生成并校验。":"Evidence package generated and verified.",
            "磁盘空间不足；原始日志保留，可重试。":"Insufficient disk space; the raw log was preserved and the export can be retried.",
            "监听启动失败：":"Monitoring failed to start: ", "监听失败：":"Monitoring failed: ",
            "手动采集仍可用。":"Manual capture remains available.",
            "检测到 Restore，但当前已有采集会话；未重复启动。":"Restore was detected, but a capture session is already active; no duplicate session was started.",
            "采集中（离线模拟）":"Capturing (offline simulation)", "采集中（真实日志）":"Capturing (live log)",
            "未导入":"Not imported", "分析中":"Analyzing", "分析完成":"Analysis complete", "分析失败":"Analysis failed",
            "选择历史日志进行只读分析；不会修改原文件。":"Choose a historical log for read-only analysis; the original file will not be modified.",
            "正在只读分析 ":"Reading for analysis: ", "分析完成。原始日志未被修改。":"Analysis complete. The raw log was not modified.",
            "分析失败：":"Analysis failed: ", "正在导出…":"Exporting…",
            "尚无采集会话":"No capture session yet", "保存失败；采集会话仍保留，可重试。":"Save failed; the capture session is retained and can be retried.",
            "证据包和原始日志均已保存。":"The evidence package and raw log were both saved.",
            "证据包已保存；原始日志保存失败。":"The evidence package was saved; raw log saving failed.",
            "原始日志已保存；证据包保存失败。":"The raw log was saved; evidence package saving failed."
        ],
        "zh-Hant": [
            "日志抓取":"日誌擷取", "自动监控 Restore 开始":"自動監控 Restore 開始",
            "采集中 · 监听已暂停":"擷取中 · 監聽已暫停",
            "监听中 · 等待 Configurator Restore":"監聽中 · 等待 Configurator Restore",
            "监听中 · ":"監聽中 · ",
            "自动监控已开启，但当前未监听":"已開啟自動監控，但目前未監聽",
            "未监听 · 手动采集仍可用":"未監聽 · 仍可手動擷取",
            "日志是 Apple Configurator / DeviceService 的系统采集范围，可能包含多台设备；当前左侧设备选择不决定日志归属。":"日誌涵蓋 Apple Configurator / DeviceService 的系統活動，可能包含多台裝置；左側目前選取的裝置不代表日誌都屬於該裝置。",
            "停止采集":"停止擷取", "开始采集":"開始擷取",
            "本次采集时长":"本次擷取時間", "当前日志大小":"目前日誌大小", "已采集行数":"已擷取行數",
            "尚无日志内容":"尚無日誌內容", "搜索没有匹配项":"搜尋沒有符合項目",
            "预览已截取末尾；采集和保存始终使用完整原始日志。":"預覽僅顯示末尾；擷取與儲存一律使用完整原始日誌。",
            "实时日志预览":"即時日誌預覽", "最多":"最多", "行 · 完整原始日志不受影响":"行 · 完整原始日誌不受影響",
            "搜索":"搜尋", "自动滚动":"自動捲動", "继续预览":"繼續預覽", "暂停预览":"暫停預覽", "复制预览":"複製預覽",
            "历史日志分析":"歷史日誌分析", "导入历史 .log…":"匯入歷史 .log…", "打开诊断报告":"開啟診斷報告",
            "原始":"原始", "行数":"行數", "终态":"終態", "保留":"保留", "丢弃":"捨棄",
            "文件名":"檔名", "默认文件名":"預設檔名", "取消导出":"取消匯出",
            "原始日志：":"原始日誌：", "证据包：":"證據包：",
            "保存原始日志":"儲存原始日誌", "丢弃本次日志":"捨棄本次日誌",
            "导出 .log…":"匯出 .log…", "打开日志位置":"開啟日誌位置",
            "导出本次证据包":"匯出本次證據包", "证据包另存为…":"證據包另存為…",
            "打开证据包位置":"開啟證據包位置",
            "日志与导出设置":"日誌與匯出設定", "原始日志默认目录":"原始日誌預設目錄",
            "证据包默认目录":"證據包預設目錄", "预览行数":"預覽行數",
            "证据包包含 timeline.json":"證據包包含 timeline.json",
            "证据包包含 diagnostic_summary.md":"證據包包含 diagnostic_summary.md",
            "证据包包含实际捕获的 updater output":"證據包包含實際擷取的 updater output",
            "启用预览过滤（仅预览，不改原始日志）":"啟用預覽篩選（僅影響預覽，不修改原始日誌）",
            "范围":"範圍", "选择…":"選擇…", "显示":"顯示",
            "选择历史原始日志进行只读分析":"選擇歷史原始日誌進行唯讀分析",
            "选择原始日志默认目录":"選擇原始日誌預設目錄",
            "选择证据包默认目录":"選擇證據包預設目錄", "分析":"分析", "选择":"選擇", "导出":"匯出",
            "原始日志导出":"原始日誌匯出", "证据包导出":"證據包匯出",
            "取消":"取消", "当前阶段工作量无法可靠计算":"目前階段的工作量無法可靠計算",
            "秒":"秒", "复制日志路径":"複製日誌路徑", "复制证据包路径":"複製證據包路徑",
            "准备导出":"準備匯出", "校验原始日志":"驗證原始日誌", "复制原始日志":"複製原始日誌",
            "生成诊断附件":"產生診斷附件", "生成哈希与元数据":"產生雜湊與中繼資料",
            "封装 ZIP":"封裝 ZIP", "验证 ZIP":"驗證 ZIP", "发布文件":"發佈檔案",
            "完成":"完成", "失败":"失敗", "已取消":"已取消",
            "离线模拟采集":"離線模擬擷取", "真实日志采集":"真實日誌擷取",
            "正在启动采集":"正在啟動擷取", "正在停止":"正在停止", "已停止，等待保存":"已停止，等待儲存",
            "已保存并校验":"已儲存並驗證", "已保存（部分证据）":"已儲存（部分證據）",
            "采集被中断":"擷取被中斷", "采集失败":"擷取失敗",
            "采集已停止。请选择保存原始日志或丢弃；证据包必须另行明确导出。":"擷取已停止。請選擇儲存原始日誌或捨棄；證據包必須另行明確匯出。",
            "导出已取消；原始日志保留。":"匯出已取消；原始日誌已保留。",
            "证据包已生成并校验。":"證據包已產生並驗證。",
            "磁盘空间不足；原始日志保留，可重试。":"磁碟空間不足；原始日誌已保留，可重試。",
            "监听启动失败：":"監聽啟動失敗：", "监听失败：":"監聽失敗：",
            "手动采集仍可用。":"仍可手動擷取。",
            "检测到 Restore，但当前已有采集会话；未重复启动。":"偵測到 Restore，但目前已有擷取工作階段；未重複啟動。",
            "采集中（离线模拟）":"擷取中（離線模擬）", "采集中（真实日志）":"擷取中（真實日誌）",
            "未导入":"未匯入", "分析中":"分析中", "分析完成":"分析完成", "分析失败":"分析失敗",
            "选择历史日志进行只读分析；不会修改原文件。":"選擇歷史日誌進行唯讀分析；不會修改原始檔案。",
            "正在只读分析 ":"正在唯讀分析 ", "分析完成。原始日志未被修改。":"分析完成。原始日誌未被修改。",
            "分析失败：":"分析失敗：", "正在导出…":"正在匯出…",
            "尚无采集会话":"尚無擷取工作階段", "保存失败；采集会话仍保留，可重试。":"儲存失敗；擷取工作階段仍保留，可重試。",
            "证据包和原始日志均已保存。":"證據包和原始日誌均已儲存。",
            "证据包已保存；原始日志保存失败。":"證據包已儲存；原始日誌儲存失敗。",
            "原始日志已保存；证据包保存失败。":"原始日誌已儲存；證據包儲存失敗。"
        ],
        "ja": [
            "日志抓取":"ログ収集", "自动监控 Restore 开始":"Restore 開始を自動監視",
            "采集中 · 监听已暂停":"収集中 · 監視一時停止",
            "监听中 · 等待 Configurator Restore":"監視中 · Configurator Restore を待機",
            "监听中 · ":"監視中 · ",
            "自动监控已开启，但当前未监听":"自動監視は有効ですが、現在は監視していません",
            "未监听 · 手动采集仍可用":"未監視 · 手動収集は利用可能",
            "日志是 Apple Configurator / DeviceService 的系统采集范围，可能包含多台设备；当前左侧设备选择不决定日志归属。":"ログは Apple Configurator / DeviceService のシステム活動を対象とし、複数のデバイスを含む場合があります。左側の選択デバイスがログの所有先を示すものではありません。",
            "停止采集":"収集を停止", "开始采集":"収集を開始",
            "本次采集时长":"今回の収集時間", "当前日志大小":"現在のログサイズ", "已采集行数":"収集済み行数",
            "尚无日志内容":"ログ内容はまだありません", "搜索没有匹配项":"一致するプレビュー行はありません",
            "预览已截取末尾；采集和保存始终使用完整原始日志。":"プレビューは末尾のみ表示します。収集と保存では常に完全な元ログを使用します。",
            "实时日志预览":"リアルタイムログプレビュー", "最多":"最大", "行 · 完整原始日志不受影响":"行 · 完全な元ログには影響しません",
            "搜索":"検索", "自动滚动":"自動スクロール", "继续预览":"プレビュー再開", "暂停预览":"プレビュー一時停止", "复制预览":"プレビューをコピー",
            "历史日志分析":"履歴ログ分析", "导入历史 .log…":"履歴 .log を読み込む…", "打开诊断报告":"診断レポートを開く",
            "原始":"元ログ", "行数":"行数", "终态":"終了状態", "保留":"保持", "丢弃":"除外",
            "文件名":"ファイル名", "默认文件名":"既定のファイル名", "取消导出":"エクスポートをキャンセル",
            "原始日志：":"元ログ：", "证据包：":"証拠パッケージ：",
            "保存原始日志":"元ログを保存", "丢弃本次日志":"今回のログを破棄",
            "导出 .log…":".log をエクスポート…", "打开日志位置":"ログの場所を開く",
            "导出本次证据包":"今回の証拠パッケージをエクスポート", "证据包另存为…":"証拠パッケージを別名保存…",
            "打开证据包位置":"証拠パッケージの場所を開く",
            "日志与导出设置":"ログとエクスポート設定", "原始日志默认目录":"元ログの既定フォルダ",
            "证据包默认目录":"証拠パッケージの既定フォルダ", "预览行数":"プレビュー行数",
            "证据包包含 timeline.json":"証拠パッケージに timeline.json を含める",
            "证据包包含 diagnostic_summary.md":"証拠パッケージに diagnostic_summary.md を含める",
            "证据包包含实际捕获的 updater output":"証拠パッケージに実際に収集した updater output を含める",
            "启用预览过滤（仅预览，不改原始日志）":"プレビューフィルターを有効化（プレビューのみ、元ログは変更しません）",
            "范围":"範囲", "选择…":"選択…", "显示":"表示",
            "选择历史原始日志进行只读分析":"読み取り専用分析に使用する履歴元ログを選択",
            "选择原始日志默认目录":"元ログの既定フォルダを選択",
            "选择证据包默认目录":"証拠パッケージの既定フォルダを選択", "分析":"分析", "选择":"選択", "导出":"エクスポート",
            "原始日志导出":"元ログのエクスポート", "证据包导出":"証拠パッケージのエクスポート",
            "取消":"キャンセル", "当前阶段工作量无法可靠计算":"この段階の残り作業量は正確に算出できません",
            "秒":"秒", "复制日志路径":"ログパスをコピー", "复制证据包路径":"証拠パッケージのパスをコピー",
            "准备导出":"エクスポートを準備中", "校验原始日志":"元ログを検証中", "复制原始日志":"元ログをコピー中",
            "生成诊断附件":"診断添付ファイルを生成中", "生成哈希与元数据":"ハッシュとメタデータを生成中",
            "封装 ZIP":"ZIP をパッケージ中", "验证 ZIP":"ZIP を検証中", "发布文件":"ファイルを公開中",
            "完成":"完了", "失败":"失敗", "已取消":"キャンセル済み",
            "离线模拟采集":"オフライン模擬収集", "真实日志采集":"実ログ収集",
            "正在启动采集":"収集を開始中", "正在停止":"停止中", "已停止，等待保存":"停止済み · 保存待ち",
            "已保存并校验":"保存・検証済み", "已保存（部分证据）":"保存済み（部分証拠）",
            "采集被中断":"収集が中断されました", "采集失败":"収集に失敗しました",
            "采集已停止。请选择保存原始日志或丢弃；证据包必须另行明确导出。":"収集を停止しました。元ログを保存するか破棄してください。証拠パッケージは別途明示的にエクスポートする必要があります。",
            "导出已取消；原始日志保留。":"エクスポートをキャンセルしました。元ログは保持されています。",
            "证据包已生成并校验。":"証拠パッケージを生成し、検証しました。",
            "磁盘空间不足；原始日志保留，可重试。":"ディスク容量が不足しています。元ログは保持されており、再試行できます。",
            "监听启动失败：":"監視の開始に失敗：", "监听失败：":"監視に失敗：",
            "手动采集仍可用。":"手動収集は引き続き利用できます。",
            "检测到 Restore，但当前已有采集会话；未重复启动。":"Restore を検出しましたが、収集セッションが既にあります。重複して開始しませんでした。",
            "采集中（离线模拟）":"収集中（オフライン模擬）", "采集中（真实日志）":"収集中（実ログ）",
            "未导入":"未読み込み", "分析中":"分析中", "分析完成":"分析完了", "分析失败":"分析失敗",
            "选择历史日志进行只读分析；不会修改原文件。":"履歴ログを選択して読み取り専用分析を行います。元ファイルは変更しません。",
            "正在只读分析 ":"読み取り専用で分析中: ", "分析完成。原始日志未被修改。":"分析完了。元ログは変更されていません。",
            "分析失败：":"分析失敗：", "正在导出…":"エクスポート中…",
            "尚无采集会话":"収集セッションはまだありません", "保存失败；采集会话仍保留，可重试。":"保存に失敗しました。収集セッションは保持されており、再試行できます。",
            "证据包和原始日志均已保存。":"証拠パッケージと元ログを保存しました。",
            "证据包已保存；原始日志保存失败。":"証拠パッケージは保存されましたが、元ログの保存に失敗しました。",
            "原始日志已保存；证据包保存失败。":"元ログは保存されましたが、証拠パッケージの保存に失敗しました。"
        ],
        "ko": [
            "日志抓取":"로그 캡처", "自动监控 Restore 开始":"Restore 시작 자동 모니터링",
            "采集中 · 监听已暂停":"캡처 중 · 모니터링 일시 중지",
            "监听中 · 等待 Configurator Restore":"모니터링 중 · Configurator Restore 대기",
            "监听中 · ":"모니터링 중 · ",
            "自动监控已开启，但当前未监听":"자동 모니터링이 켜져 있지만 현재 수신 중이 아닙니다",
            "未监听 · 手动采集仍可用":"모니터링 안 함 · 수동 캡처 사용 가능",
            "日志是 Apple Configurator / DeviceService 的系统采集范围，可能包含多台设备；当前左侧设备选择不决定日志归属。":"로그는 Apple Configurator / DeviceService 시스템 활동을 포함하며 여러 기기의 로그가 섞일 수 있습니다. 왼쪽에서 선택한 기기가 로그 소유자를 의미하지는 않습니다.",
            "停止采集":"캡처 중지", "开始采集":"캡처 시작",
            "本次采集时长":"캡처 시간", "当前日志大小":"현재 로그 크기", "已采集行数":"캡처된 줄",
            "尚无日志内容":"아직 로그 내용이 없습니다", "搜索没有匹配项":"일치하는 미리보기 줄이 없습니다",
            "预览已截取末尾；采集和保存始终使用完整原始日志。":"미리보기는 끝부분만 표시합니다. 캡처와 저장에는 항상 전체 원본 로그를 사용합니다.",
            "实时日志预览":"실시간 로그 미리보기", "最多":"최대", "行 · 完整原始日志不受影响":"줄 · 전체 원본 로그에는 영향 없음",
            "搜索":"검색", "自动滚动":"자동 스크롤", "继续预览":"미리보기 재개", "暂停预览":"미리보기 일시 중지", "复制预览":"미리보기 복사",
            "历史日志分析":"기록 로그 분석", "导入历史 .log…":"기록 .log 가져오기…", "打开诊断报告":"진단 보고서 열기",
            "原始":"원본", "行数":"줄 수", "终态":"종료 상태", "保留":"유지", "丢弃":"제외",
            "文件名":"파일 이름", "默认文件名":"기본 파일 이름", "取消导出":"내보내기 취소",
            "原始日志：":"원본 로그: ", "证据包：":"증거 패키지: ",
            "保存原始日志":"원본 로그 저장", "丢弃本次日志":"이번 로그 폐기",
            "导出 .log…":".log 내보내기…", "打开日志位置":"로그 위치 열기",
            "导出本次证据包":"이번 증거 패키지 내보내기", "证据包另存为…":"증거 패키지 다른 이름으로 저장…",
            "打开证据包位置":"증거 패키지 위치 열기",
            "日志与导出设置":"로그 및 내보내기 설정", "原始日志默认目录":"기본 원본 로그 폴더",
            "证据包默认目录":"기본 증거 패키지 폴더", "预览行数":"미리보기 줄 수",
            "证据包包含 timeline.json":"증거 패키지에 timeline.json 포함",
            "证据包包含 diagnostic_summary.md":"증거 패키지에 diagnostic_summary.md 포함",
            "证据包包含实际捕获的 updater output":"증거 패키지에 실제 캡처한 updater output 포함",
            "启用预览过滤（仅预览，不改原始日志）":"미리보기 필터 사용(미리보기에만 적용, 원본 로그는 변경하지 않음)",
            "范围":"범위", "选择…":"선택…", "显示":"보기",
            "选择历史原始日志进行只读分析":"읽기 전용 분석에 사용할 기록 원본 로그 선택",
            "选择原始日志默认目录":"기본 원본 로그 폴더 선택",
            "选择证据包默认目录":"기본 증거 패키지 폴더 선택", "分析":"분석", "选择":"선택", "导出":"내보내기",
            "原始日志导出":"원본 로그 내보내기", "证据包导出":"증거 패키지 내보내기",
            "取消":"취소", "当前阶段工作量无法可靠计算":"현재 단계의 남은 작업량을 정확히 계산할 수 없습니다",
            "秒":"초", "复制日志路径":"로그 경로 복사", "复制证据包路径":"증거 패키지 경로 복사",
            "准备导出":"내보내기 준비 중", "校验原始日志":"원본 로그 검증 중", "复制原始日志":"원본 로그 복사 중",
            "生成诊断附件":"진단 첨부 파일 생성 중", "生成哈希与元数据":"해시 및 메타데이터 생성 중",
            "封装 ZIP":"ZIP 패키징 중", "验证 ZIP":"ZIP 검증 중", "发布文件":"파일 게시 중",
            "完成":"완료", "失败":"실패", "已取消":"취소됨",
            "离线模拟采集":"오프라인 시뮬레이션 캡처", "真实日志采集":"실제 로그 캡처",
            "正在启动采集":"캡처 시작 중", "正在停止":"중지 중", "已停止，等待保存":"중지됨 · 저장 대기",
            "已保存并校验":"저장 및 검증됨", "已保存（部分证据）":"저장됨(부분 증거)",
            "采集被中断":"캡처 중단됨", "采集失败":"캡처 실패",
            "采集已停止。请选择保存原始日志或丢弃；证据包必须另行明确导出。":"캡처가 중지되었습니다. 원본 로그를 저장하거나 폐기하세요. 증거 패키지는 별도로 명시적으로 내보내야 합니다.",
            "导出已取消；原始日志保留。":"내보내기가 취소되었습니다. 원본 로그는 보존됩니다.",
            "证据包已生成并校验。":"증거 패키지가 생성되고 검증되었습니다.",
            "磁盘空间不足；原始日志保留，可重试。":"디스크 공간이 부족합니다. 원본 로그는 보존되며 다시 시도할 수 있습니다.",
            "监听启动失败：":"모니터링 시작 실패: ", "监听失败：":"모니터링 실패: ",
            "手动采集仍可用。":"수동 캡처는 계속 사용할 수 있습니다.",
            "检测到 Restore，但当前已有采集会话；未重复启动。":"Restore가 감지되었지만 이미 캡처 세션이 있어 중복 시작하지 않았습니다.",
            "采集中（离线模拟）":"캡처 중(오프라인 시뮬레이션)", "采集中（真实日志）":"캡처 중(실제 로그)",
            "未导入":"가져오지 않음", "分析中":"분석 중", "分析完成":"분석 완료", "分析失败":"분석 실패",
            "选择历史日志进行只读分析；不会修改原文件。":"기록 로그를 선택하여 읽기 전용 분석을 실행합니다. 원본 파일은 변경하지 않습니다.",
            "正在只读分析 ":"읽기 전용 분석 중: ", "分析完成。原始日志未被修改。":"분석 완료. 원본 로그는 변경되지 않았습니다.",
            "分析失败：":"분석 실패: ", "正在导出…":"내보내는 중…",
            "尚无采集会话":"캡처 세션이 없습니다", "保存失败；采集会话仍保留，可重试。":"저장 실패. 캡처 세션은 유지되며 다시 시도할 수 있습니다.",
            "证据包和原始日志均已保存。":"증거 패키지와 원본 로그를 모두 저장했습니다.",
            "证据包已保存；原始日志保存失败。":"증거 패키지는 저장되었지만 원본 로그 저장에 실패했습니다.",
            "原始日志已保存；证据包保存失败。":"원본 로그는 저장되었지만 증거 패키지 저장에 실패했습니다."
        ]
    ]

    private static let batch9: [String: [String: String]] = [
        "en": [
            "安全深度重置 Configurator":"Safe Configurator deep reset",
            "清理缓存并重启 Configurator":"Clear caches and restart Configurator",
            "退出后只读盘点当前容器和旧路径，只清理精确 Caches；Application Support 默认保留；不暂停 usbd；重新打开后验证置前。":"After quitting, inspect the current container and legacy paths read-only, then clear exact cache targets. Application Support is preserved by default. usbd is not paused. Reopening and foreground activation are verified.",
            "同时处理 Application Support（先保留可恢复副本）":"Also process Application Support (backup first)",
            "默认关闭；关闭时 Application Support 保持不变。":"Off by default. Application Support remains unchanged while this is off.",
            "安全深度重置":"Safe deep reset",
            "清理缓存并重启":"Clear caches and restart",
            "只读盘点":"Read-only inventory",
            "保留数据":"Preserve data",
            "保留 Application Support":"Preserve Application Support",
            "精确清理":"Exact cleanup",
            "备份 Application Support":"Back up Application Support",
            "置前当前窗口":"Bring current window forward",
            "无匹配":"No match",
            "跳过":"Skipped",
            "默认选择安全深度重置；修改设置本身不会执行操作。":"Safe deep reset is selected by default. Changing the setting does not execute it.",
            "A 型号未知":"A model unknown", "年份未知":"Year unknown",
            "A 型号待确认":"A model pending confirmation", "年份待确认":"Year pending confirmation",
            "身份冲突":"Identity conflict", "A/年份未定":"A/year unresolved",
            "当前无身份证据":"No current identity evidence",
            "识别状态":"Identity state", "机型":"Model", "设备类别":"Device category",
            "系列":"Series", "尺寸":"Size", "芯片/SoC":"Chip/SoC", "A 型号":"A model",
            "年份":"Year", "机型标识符":"Model identifier", "iBridge":"iBridge", "T2":"T2",
            "HardwareCode":"HardwareCode", "身份观察":"Identity observation",
            "观察代际":"Observation generation", "识别来源":"Identity source",
            "识别来源：":"Identity source: ",
            "冲突字段":"Conflict fields", "历史提示":"Historical hint",
            "同 ECID 旧记录":"Prior record with same ECID",
            "不参与当前确认":"does not participate in current confirmation",
            "确定（当前明确字段）":"Confirmed (current explicit field)",
            "仅历史提示":"Historical hint only", "笔记本":"Notebook", "台式机":"Desktop",
            "候选":"Candidate", "候选机型":"Candidate models", "冲突候选":"Conflicting candidates",
            "待确认":"Pending confirmation", "资料未收录":"Not in catalog",
            "未读取":"Not read", "唯一匹配":"Unique match", "确定":"Confirmed",
            "物理接口与设备（按证据优先级）":"Physical ports and devices (evidence priority)",
            "归属未证实的线材、伙伴与供电":"Cables, peers, and power without proven ownership",
            "物理归属未证实":"Physical ownership not proven",
            "未检测到 Mac、USB HUB 或外设":"No Mac, USB hub, or peripheral detected",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。":"USB observation sees a device, but the interface tree has no reliable physical-port attribution.",
            "原始 USB 拓扑":"Raw USB topology",
            "以下仅显示系统父子关系，不代表已确认物理接口。":"This only shows system parent/child relationships; physical ports are not confirmed.",
            "Mac 身份：":"Mac identity: ", "类别：":"Category: ", "系列：":"Series: ",
            "尺寸：":"Size: ", "芯片/SoC：":"Chip/SoC: ", "机型标识符：":"Model identifier: ",
            "物理端口待确认":"Physical port pending confirmation",
            "选中端口":"Selected Port", "端口已连接 · 设备身份未读取":"Port connected · device identity not read",
            "Mac 设备已连接 · 身份未知":"Mac device connected · identity unknown",
            "Helper 可用 · 签名授权通过":"Helper available · signature authorization passed",
            "Helper 调用可用 · 安装检测另有提示":"Helper callable · installation check has a separate warning",
            "Helper 已安装 · 调用未授权":"Helper installed · call not authorized",
            "设备控制调用不可用":"Device control call unavailable",
            "Helper 状态未知 · 调用不可用":"Helper state unknown · call unavailable",
            "Helper 检测失败 · 调用不可用":"Helper detection failed · call unavailable",
            "安装与服务检测：":"Installation and service check: ",
            "可用（签名授权与 socket 调用已通过）":"Available (signature authorization and socket call passed)",
            "主界面只读关联：":"Main-window read-only correlation: ",
            "不适用（该节点没有已证实的 USB location）":"Not applicable (no proven USB location for this node)",
            "未找到相同 USB location 的当前观察":"No current observation with the same USB location",
            "发现相同 location，但端口归属不唯一，保持未知":"The same location was found, but port ownership is not unique; keeping it unknown",
            "一致（不改变设备控制目标）":"Match (device control target unchanged)",
            "同端口只读 USB 全景":"Read-only USB panorama for this port",
            "当前没有可用于关联的明确 USB location；不强行分配外设或线材。":"No explicit USB location is available for correlation; peripherals and cables are not assigned.",
            "全景中暂无相同 USB location 的节点；这不代表端口没有设备。":"No panorama node currently shares this USB location; this does not mean the port has no device.",
            "物理归属来自同一当前 location 证据":"Physical ownership comes from the same current location evidence"
        ],
        "zh-Hant": [
            "安全深度重置 Configurator":"安全深度重設 Configurator",
            "清理缓存并重启 Configurator":"清除快取並重新開啟 Configurator",
            "退出后只读盘点当前容器和旧路径，只清理精确 Caches；Application Support 默认保留；不暂停 usbd；重新打开后验证置前。":"結束後先以唯讀方式盤點目前容器與舊路徑，只清除精確的 Caches；Application Support 預設保留；不暫停 usbd；重新開啟後驗證是否置前。",
            "同时处理 Application Support（先保留可恢复副本）":"同時處理 Application Support（先保留可還原副本）",
            "默认关闭；关闭时 Application Support 保持不变。":"預設關閉；關閉時 Application Support 保持不變。",
            "安全深度重置":"安全深度重設",
            "清理缓存并重启":"清除快取並重新開啟",
            "只读盘点":"唯讀盤點",
            "保留数据":"保留資料",
            "保留 Application Support":"保留 Application Support",
            "精确清理":"精確清理",
            "备份 Application Support":"備份 Application Support",
            "置前当前窗口":"將目前視窗置前",
            "无匹配":"無符合項目",
            "跳过":"略過",
            "默认选择安全深度重置；修改设置本身不会执行操作。":"預設選擇安全深度重設；修改設定本身不會執行操作。",
            "A 型号未知":"A 型號未知", "年份未知":"年份未知",
            "A 型号待确认":"A 型號待確認", "年份待确认":"年份待確認",
            "身份冲突":"身分衝突", "A/年份未定":"A／年份未定",
            "当前无身份证据":"目前沒有身分證據",
            "识别状态":"辨識狀態", "机型":"機型", "设备类别":"裝置類別",
            "系列":"系列", "尺寸":"尺寸", "芯片/SoC":"晶片/SoC", "A 型号":"A 型號",
            "年份":"年份", "机型标识符":"機型識別碼", "iBridge":"iBridge", "T2":"T2",
            "HardwareCode":"HardwareCode", "身份观察":"身分觀察",
            "观察代际":"觀察世代", "识别来源":"辨識來源",
            "识别来源：":"辨識來源：",
            "冲突字段":"衝突欄位", "历史提示":"歷史提示",
            "同 ECID 旧记录":"同 ECID 舊記錄",
            "不参与当前确认":"不參與目前確認",
            "确定（当前明确字段）":"確定（目前明確欄位）",
            "仅历史提示":"僅歷史提示", "笔记本":"筆記型電腦", "台式机":"桌上型電腦",
            "候选":"候選", "候选机型":"候選機型", "冲突候选":"衝突候選",
            "待确认":"待確認", "资料未收录":"資料未收錄",
            "未读取":"未讀取", "唯一匹配":"唯一符合", "确定":"確定",
            "物理接口与设备（按证据优先级）":"實體連接埠與裝置（依證據優先順序）",
            "归属未证实的线材、伙伴与供电":"尚未證實歸屬的線材、對端與供電",
            "物理归属未证实":"尚未證實實體歸屬",
            "未检测到 Mac、USB HUB 或外设":"未偵測到 Mac、USB HUB 或周邊裝置",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。":"USB 觀察已看到裝置，但介面樹尚無可靠實體連接埠歸屬。",
            "原始 USB 拓扑":"原始 USB 拓撲",
            "以下仅显示系统父子关系，不代表已确认物理接口。":"以下僅顯示系統父子關係，不代表已確認實體連接埠。",
            "Mac 身份：":"Mac 身分：", "类别：":"類別：", "系列：":"系列：",
            "尺寸：":"尺寸：", "芯片/SoC：":"晶片/SoC：", "机型标识符：":"機型識別碼：",
            "物理端口待确认":"實體連接埠待確認",
            "选中端口":"選取連接埠", "端口已连接 · 设备身份未读取":"連接埠已連接 · 尚未讀取裝置身分",
            "Mac 设备已连接 · 身份未知":"Mac 裝置已連接 · 身分未知",
            "Helper 可用 · 签名授权通过":"Helper 可用 · 簽章授權通過",
            "Helper 调用可用 · 安装检测另有提示":"Helper 呼叫可用 · 安裝檢查另有提示",
            "Helper 已安装 · 调用未授权":"Helper 已安裝 · 呼叫未授權",
            "设备控制调用不可用":"裝置控制呼叫不可用",
            "Helper 状态未知 · 调用不可用":"Helper 狀態未知 · 呼叫不可用",
            "Helper 检测失败 · 调用不可用":"Helper 偵測失敗 · 呼叫不可用",
            "安装与服务检测：":"安裝與服務檢查：",
            "可用（签名授权与 socket 调用已通过）":"可用（簽章授權與 socket 呼叫已通過）",
            "主界面只读关联：":"主畫面唯讀關聯：",
            "不适用（该节点没有已证实的 USB location）":"不適用（此節點沒有已證實的 USB location）",
            "未找到相同 USB location 的当前观察":"找不到相同 USB location 的目前觀察",
            "发现相同 location，但端口归属不唯一，保持未知":"找到相同 location，但連接埠歸屬不唯一，維持未知",
            "一致（不改变设备控制目标）":"一致（不變更裝置控制目標）",
            "同端口只读 USB 全景":"同一連接埠的唯讀 USB 全景",
            "当前没有可用于关联的明确 USB location；不强行分配外设或线材。":"目前沒有可用於關聯的明確 USB location；不會強行分配周邊或線材。",
            "全景中暂无相同 USB location 的节点；这不代表端口没有设备。":"全景目前沒有相同 USB location 的節點；這不代表連接埠沒有裝置。",
            "物理归属来自同一当前 location 证据":"實體歸屬來自相同的目前 location 證據"
        ],
        "ja": [
            "安全深度重置 Configurator":"Configurator 安全リセット",
            "清理缓存并重启 Configurator":"キャッシュを消去して Configurator を再起動",
            "退出后只读盘点当前容器和旧路径，只清理精确 Caches；Application Support 默认保留；不暂停 usbd；重新打开后验证置前。":"終了後に現在のコンテナと旧パスを読み取り専用で確認し、正確な Caches のみを消去します。Application Support は既定で保持し、usbd は停止しません。再起動後の前面表示も確認します。",
            "同时处理 Application Support（先保留可恢复副本）":"Application Support も処理する（先に復元可能なバックアップを作成）",
            "默认关闭；关闭时 Application Support 保持不变。":"既定ではオフです。オフの間、Application Support は変更されません。",
            "安全深度重置":"安全な詳細リセット",
            "清理缓存并重启":"キャッシュ消去と再起動",
            "只读盘点":"読み取り専用の確認",
            "保留数据":"データを保持",
            "保留 Application Support":"Application Support を保持",
            "精确清理":"正確な対象のみ消去",
            "备份 Application Support":"Application Support をバックアップ",
            "置前当前窗口":"現在のウインドウを前面へ",
            "无匹配":"一致なし",
            "跳过":"スキップ",
            "默认选择安全深度重置；修改设置本身不会执行操作。":"安全な詳細リセットが既定です。設定変更だけでは実行されません。",
            "A 型号未知":"A 型番不明", "年份未知":"年不明",
            "A 型号待确认":"A 型番確認待ち", "年份待确认":"年確認待ち",
            "身份冲突":"識別情報の競合", "A/年份未定":"A／年未確定",
            "当前无身份证据":"現在の識別情報なし",
            "识别状态":"識別状態", "机型":"機種", "设备类别":"デバイス分類",
            "系列":"シリーズ", "尺寸":"サイズ", "芯片/SoC":"チップ/SoC", "A 型号":"A 型番",
            "年份":"年", "机型标识符":"機種識別子", "iBridge":"iBridge", "T2":"T2",
            "HardwareCode":"HardwareCode", "身份观察":"識別観測",
            "观察代际":"観測世代", "识别来源":"識別ソース",
            "识别来源：":"識別ソース：",
            "冲突字段":"競合フィールド", "历史提示":"履歴ヒント",
            "同 ECID 旧记录":"同じ ECID の以前の記録",
            "不参与当前确认":"現在の確定には使用しません",
            "确定（当前明确字段）":"確定（現在の明示フィールド）",
            "仅历史提示":"履歴ヒントのみ", "笔记本":"ノートブック", "台式机":"デスクトップ",
            "候选":"候補", "候选机型":"候補機種", "冲突候选":"競合候補",
            "待确认":"確認待ち", "资料未收录":"資料に未収録",
            "未读取":"未取得", "唯一匹配":"一意に一致", "确定":"確定",
            "物理接口与设备（按证据优先级）":"物理ポートとデバイス（証拠の優先順）",
            "归属未证实的线材、伙伴与供电":"物理的な帰属が未確認のケーブル、接続相手、給電",
            "物理归属未证实":"物理的な帰属は未確認",
            "未检测到 Mac、USB HUB 或外设":"Mac、USB HUB、周辺機器を検出していません",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。":"USB 観察ではデバイスを検出していますが、インターフェイスツリーには信頼できる物理ポート帰属がありません。",
            "原始 USB 拓扑":"元の USB トポロジー",
            "以下仅显示系统父子关系，不代表已确认物理接口。":"以下はシステム上の親子関係のみで、物理ポートを確認したものではありません。",
            "Mac 身份：":"Mac 識別：", "类别：":"分類：", "系列：":"シリーズ：",
            "尺寸：":"サイズ：", "芯片/SoC：":"チップ/SoC：", "机型标识符：":"機種識別子：",
            "物理端口待确认":"物理ポート確認待ち",
            "选中端口":"選択ポート", "端口已连接 · 设备身份未读取":"ポート接続済み · デバイス識別情報は未取得",
            "Mac 设备已连接 · 身份未知":"Mac デバイス接続済み · 識別情報不明",
            "Helper 可用 · 签名授权通过":"Helper 利用可能 · 署名認証済み",
            "Helper 调用可用 · 安装检测另有提示":"Helper 呼び出し可能 · インストール検査に別の警告あり",
            "Helper 已安装 · 调用未授权":"Helper インストール済み · 呼び出し未認証",
            "设备控制调用不可用":"デバイス制御の呼び出しは利用できません",
            "Helper 状态未知 · 调用不可用":"Helper 状態不明 · 呼び出し不可",
            "Helper 检测失败 · 调用不可用":"Helper 検出失敗 · 呼び出し不可",
            "安装与服务检测：":"インストールとサービスの検査：",
            "可用（签名授权与 socket 调用已通过）":"利用可能（署名認証と socket 呼び出しに成功）",
            "主界面只读关联：":"メイン画面との読み取り専用の関連：",
            "不适用（该节点没有已证实的 USB location）":"該当なし（このノードには確認済みの USB location がありません）",
            "未找到相同 USB location 的当前观察":"同じ USB location の現在の観測はありません",
            "发现相同 location，但端口归属不唯一，保持未知":"同じ location を検出しましたが、ポートの所有関係が一意でないため不明のままです",
            "一致（不改变设备控制目标）":"一致（デバイス制御の対象は変更しません）",
            "同端口只读 USB 全景":"同じポートの読み取り専用 USB パノラマ",
            "当前没有可用于关联的明确 USB location；不强行分配外设或线材。":"関連付けに使える明確な USB location がありません。周辺機器やケーブルを強制的に割り当てません。",
            "全景中暂无相同 USB location 的节点；这不代表端口没有设备。":"パノラマに同じ USB location のノードはありません。ポートにデバイスがないという意味ではありません。",
            "物理归属来自同一当前 location 证据":"物理的な帰属は同じ現在の location 証拠に基づきます"
        ],
        "ko": [
            "安全深度重置 Configurator":"Configurator 안전 심층 초기화",
            "清理缓存并重启 Configurator":"캐시 정리 후 Configurator 재시작",
            "退出后只读盘点当前容器和旧路径，只清理精确 Caches；Application Support 默认保留；不暂停 usbd；重新打开后验证置前。":"종료 후 현재 컨테이너와 이전 경로를 읽기 전용으로 확인하고 정확한 Caches만 정리합니다. Application Support는 기본적으로 보존하며 usbd를 중지하지 않습니다. 다시 연 뒤 앞으로 가져오기를 검증합니다.",
            "同时处理 Application Support（先保留可恢复副本）":"Application Support도 처리(먼저 복원 가능한 백업 생성)",
            "默认关闭；关闭时 Application Support 保持不变。":"기본값은 꺼짐입니다. 꺼져 있으면 Application Support는 변경되지 않습니다.",
            "安全深度重置":"안전 심층 초기화",
            "清理缓存并重启":"캐시 정리 및 재시작",
            "只读盘点":"읽기 전용 목록 확인",
            "保留数据":"데이터 보존",
            "保留 Application Support":"Application Support 보존",
            "精确清理":"정확한 대상만 정리",
            "备份 Application Support":"Application Support 백업",
            "置前当前窗口":"현재 창을 앞으로 가져오기",
            "无匹配":"일치 항목 없음",
            "跳过":"건너뜀",
            "默认选择安全深度重置；修改设置本身不会执行操作。":"안전 심층 초기화가 기본 선택입니다. 설정 변경만으로 실행되지는 않습니다.",
            "A 型号未知":"A 모델 알 수 없음", "年份未知":"연도 알 수 없음",
            "A 型号待确认":"A 모델 확인 대기", "年份待确认":"연도 확인 대기",
            "身份冲突":"ID 정보 충돌", "A/年份未定":"A/연도 미정",
            "当前无身份证据":"현재 ID 증거 없음",
            "识别状态":"ID 상태", "机型":"모델", "设备类别":"기기 분류",
            "系列":"시리즈", "尺寸":"크기", "芯片/SoC":"칩/SoC", "A 型号":"A 모델",
            "年份":"연도", "机型标识符":"모델 식별자", "iBridge":"iBridge", "T2":"T2",
            "HardwareCode":"HardwareCode", "身份观察":"ID 관찰",
            "观察代际":"관찰 세대", "识别来源":"ID 출처",
            "识别来源：":"ID 출처: ",
            "冲突字段":"충돌 필드", "历史提示":"기록 힌트",
            "同 ECID 旧记录":"같은 ECID의 이전 기록",
            "不参与当前确认":"현재 확인에는 사용하지 않음",
            "确定（当前明确字段）":"확정(현재 명시 필드)",
            "仅历史提示":"기록 힌트만", "笔记本":"노트북", "台式机":"데스크탑",
            "候选":"후보", "候选机型":"후보 모델", "冲突候选":"충돌 후보",
            "待确认":"확인 대기", "资料未收录":"자료에 없음",
            "未读取":"읽지 않음", "唯一匹配":"고유 일치", "确定":"확정",
            "物理接口与设备（按证据优先级）":"물리 포트 및 기기(증거 우선순위)",
            "归属未证实的线材、伙伴与供电":"물리적 귀속이 확인되지 않은 케이블, 연결 상대, 전원",
            "物理归属未证实":"물리적 귀속 미확인",
            "未检测到 Mac、USB HUB 或外设":"Mac, USB HUB 또는 주변 기기를 감지하지 못함",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。":"USB 관찰에서는 기기를 확인했지만 인터페이스 트리에 신뢰할 수 있는 물리 포트 귀속이 없습니다.",
            "原始 USB 拓扑":"원본 USB 토폴로지",
            "以下仅显示系统父子关系，不代表已确认物理接口。":"시스템 상하위 관계만 표시하며 물리 포트가 확인된 것은 아닙니다.",
            "Mac 身份：":"Mac ID: ", "类别：":"분류: ", "系列：":"시리즈: ",
            "尺寸：":"크기: ", "芯片/SoC：":"칩/SoC: ", "机型标识符：":"모델 식별자: ",
            "物理端口待确认":"물리 포트 확인 대기",
            "选中端口":"선택한 포트", "端口已连接 · 设备身份未读取":"포트 연결됨 · 기기 ID를 아직 읽지 않음",
            "Mac 设备已连接 · 身份未知":"Mac 기기 연결됨 · ID 알 수 없음",
            "Helper 可用 · 签名授权通过":"Helper 사용 가능 · 서명 권한 확인됨",
            "Helper 调用可用 · 安装检测另有提示":"Helper 호출 가능 · 설치 검사에 별도 경고 있음",
            "Helper 已安装 · 调用未授权":"Helper 설치됨 · 호출 권한 없음",
            "设备控制调用不可用":"기기 제어 호출 사용 불가",
            "Helper 状态未知 · 调用不可用":"Helper 상태 알 수 없음 · 호출 불가",
            "Helper 检测失败 · 调用不可用":"Helper 감지 실패 · 호출 불가",
            "安装与服务检测：":"설치 및 서비스 검사: ",
            "可用（签名授权与 socket 调用已通过）":"사용 가능(서명 권한 및 socket 호출 통과)",
            "主界面只读关联：":"메인 창 읽기 전용 연계: ",
            "不适用（该节点没有已证实的 USB location）":"해당 없음(이 노드에 확인된 USB location이 없음)",
            "未找到相同 USB location 的当前观察":"같은 USB location의 현재 관찰을 찾지 못함",
            "发现相同 location，但端口归属不唯一，保持未知":"같은 location을 찾았지만 포트 귀속이 고유하지 않아 알 수 없음으로 유지",
            "一致（不改变设备控制目标）":"일치(기기 제어 대상은 변경하지 않음)",
            "同端口只读 USB 全景":"같은 포트의 읽기 전용 USB 파노라마",
            "当前没有可用于关联的明确 USB location；不强行分配外设或线材。":"연계에 사용할 명확한 USB location이 없습니다. 주변 기기나 케이블을 강제로 할당하지 않습니다.",
            "全景中暂无相同 USB location 的节点；这不代表端口没有设备。":"파노라마에 같은 USB location의 노드가 없습니다. 포트에 기기가 없다는 뜻은 아닙니다.",
            "物理归属来自同一当前 location 证据":"물리적 귀속은 동일한 현재 location 증거에서 확인"
        ]
    ]

    private static let batch10: [String: [String: String]] = [
        "en": [
            "USB 时序观察":"USB timing observation",
            "接口与设备":"Ports and Devices",
            "Mac DFU · 型号待确认":"Mac DFU · model pending confirmation",
            "Mac Recovery · 型号待确认":"Mac Recovery · model pending confirmation",
            "Mac 已连接 · 型号待确认":"Mac connected · model pending confirmation",
            "Mac 未知模式 · 型号待确认":"Mac unknown mode · model pending confirmation",
            "未知模式":"Unknown mode",
            "当前：":"Current: ",
            "次":"times",
            "controller + PortNumber + RID + USB location 精确校准一致":"controller + PortNumber + RID + USB location exactly calibrated and matched",
            "USB location 未获可信端口归属":"USB location has no trusted port ownership",
            "未检测到目标 Mac":"No target Mac detected",
            "端口链路有连接；未枚举到目标设备":"Port link is connected; no target device enumerated",
            "当前没有目标设备":"No target device currently",
            "当前观察未知":"Current observation unknown",
            "上次观测 · 待确认":"Last observation · pending confirmation",
            "当前读取失败或尚未完成；不认定拔出":"Read failed or has not completed; disconnection is not inferred",
            "已确认当前枚举为 Mac；A 型号和年份未确定":"Current USB device is identified as a Mac; A model and year remain unknown",
            "型号待确认":"Model pending confirmation",
            "USB 设备已连接 · 身份待识别":"USB device connected · identity pending",
            "USB 外设，不冒充目标 Mac":"USB peripheral; not presented as the target Mac",
            "当前未检测到目标设备":"No target device currently detected",
            "当前 Mac 身份证据不足":"Current Mac identity evidence is insufficient",
            "观察不完整；缺失区间不计算精确次数":"Observation incomplete; exact counts are withheld for missing intervals",
            "复制当前口时序":"Copy this port's timing",
            "清零当前口统计":"Clear this port's timing",
            "已复制同屏快照":"Copied the same on-screen snapshot",
            "最近 10 条真实出现/消失":"Latest 10 observed appearance/removal events",
            "身份待识别":"Identity pending",
            "当前驻留：":"Current residence: ",
            "开始观察时已存在":"Already present when observation began",
            "清零后建立观察基线":"Observation baseline established after clear",
            "出现时间未知":"Appearance time unknown",
            "已观察至少":"observed for at least ",
            "当前未见可归属于此口的 USB 设备":"No USB device is currently attributable to this port",
            "上次驻留：":"Previous residence: ",
            "上次端口再出现间隔：":"Previous port reappearance gap: ",
            "最近 60 秒端口再出现：":"Port reappearances in the last 60 seconds: ",
            "其中同机重枚举：":"Same-machine re-enumerations: ",
            "同机重枚举：未知":"Same-machine re-enumerations: unknown",
            "事件不完整，至少丢失":"Event history incomplete; at least ",
            "条":" events missing",
            "最近 USB 系统通知：":"Recent USB system notifications:",
            "暂无":"None",
            "出现":"appeared",
            "消失":"removed",
            "实例 ID 未知":"instance ID unknown",
            "终止时使用留存字段":"retained fields used at termination",
            "同模式再枚举":"same-mode re-enumeration",
            "模式改变":"mode changed",
            "模式关系未知":"mode relationship unknown",
            "端口归属未知":"port ownership unknown",
            "时区：":"Time zone: ",
            "观察不完整：":"Observation incomplete: ",
            "未归属 USB 时序（最近 10 条）":"Unowned USB timing (latest 10)",
            "没有可信的当前 USB location 归属；不强行分配外设或线材。":"No trusted current USB location ownership; peripherals and cables are not assigned.",
            "USB 外设":"USB peripheral",
            "当前外设":"Current peripheral",
            "归属证据":"Ownership evidence",
            "端口控制器连接状态存在；当前未检测到目标设备":"Port controller connection exists; no target device is currently detected"
        ],
        "zh-Hant": [
            "USB 时序观察":"USB 時序觀察",
            "接口与设备":"連接埠與裝置",
            "Mac DFU · 型号待确认":"Mac DFU · 型號待確認",
            "Mac Recovery · 型号待确认":"Mac Recovery · 型號待確認",
            "Mac 已连接 · 型号待确认":"Mac 已連接 · 型號待確認",
            "Mac 未知模式 · 型号待确认":"Mac 未知模式 · 型號待確認",
            "未知模式":"未知的模式",
            "当前：":"目前：",
            "次":"次數",
            "controller + PortNumber + RID + USB location 精确校准一致":"controller + PortNumber + RID + USB location 精確校準一致",
            "USB location 未获可信端口归属":"USB location 尚未取得可信連接埠歸屬",
            "未检测到目标 Mac":"未偵測到目標 Mac",
            "端口链路有连接；未枚举到目标设备":"連接埠鏈路有連線；未列舉到目標裝置",
            "当前没有目标设备":"目前沒有目標裝置",
            "当前观察未知":"目前觀察未知",
            "上次观测 · 待确认":"上次觀測 · 待確認",
            "当前读取失败或尚未完成；不认定拔出":"目前讀取失敗或尚未完成；不判定為拔出",
            "已确认当前枚举为 Mac；A 型号和年份未确定":"已確認目前列舉為 Mac；A 型號與年份未確定",
            "型号待确认":"型號待確認",
            "USB 设备已连接 · 身份待识别":"USB 裝置已連接 · 身分待識別",
            "USB 外设，不冒充目标 Mac":"USB 周邊，不冒充目標 Mac",
            "当前未检测到目标设备":"目前未偵測到目標裝置",
            "当前 Mac 身份证据不足":"目前 Mac 身分證據不足",
            "观察不完整；缺失区间不计算精确次数":"觀察不完整；缺失區間不計算精確次數",
            "复制当前口时序":"複製目前連接埠時序",
            "清零当前口统计":"清除目前連接埠統計",
            "已复制同屏快照":"已複製同畫面快照",
            "最近 10 条真实出现/消失":"最近 10 筆真實出現/消失",
            "身份待识别":"身分待識別",
            "当前驻留：":"目前駐留：",
            "开始观察时已存在":"開始觀察時已存在",
            "清零后建立观察基线":"清零後建立觀察基線",
            "出现时间未知":"出現時間未知",
            "已观察至少":"已觀察至少 ",
            "当前未见可归属于此口的 USB 设备":"目前未見可歸屬於此連接埠的 USB 裝置",
            "上次驻留：":"上次駐留：",
            "上次端口再出现间隔：":"上次連接埠再出現間隔：",
            "最近 60 秒端口再出现：":"最近 60 秒連接埠再出現：",
            "其中同机重枚举：":"其中同機重新列舉：",
            "同机重枚举：未知":"同機重新列舉：未知",
            "事件不完整，至少丢失":"事件不完整，至少遺失 ",
            "条":" 筆",
            "最近 USB 系统通知：":"最近 USB 系統通知：",
            "暂无":"暫無",
            "出现":"出現",
            "消失":"消失",
            "实例 ID 未知":"實例 ID 未知",
            "终止时使用留存字段":"終止時使用留存欄位",
            "同模式再枚举":"同模式重新列舉",
            "模式改变":"模式改變",
            "模式关系未知":"模式關係未知",
            "端口归属未知":"連接埠歸屬未知",
            "时区：":"時區：",
            "观察不完整：":"觀察不完整：",
            "未归属 USB 时序（最近 10 条）":"未歸屬 USB 時序（最近 10 筆）",
            "没有可信的当前 USB location 归属；不强行分配外设或线材。":"沒有可信的目前 USB location 歸屬；不強行分配周邊或線材。",
            "USB 外设":"USB 周邊",
            "当前外设":"目前周邊",
            "归属证据":"歸屬證據",
            "端口控制器连接状态存在；当前未检测到目标设备":"連接埠控制器有連線狀態；目前未偵測到目標裝置"
        ],
        "ja": [
            "USB 时序观察":"USB タイミング観測",
            "接口与设备":"ポートとデバイス",
            "Mac DFU · 型号待确认":"Mac DFU · 機種確認待ち",
            "Mac Recovery · 型号待确认":"Mac Recovery · 機種確認待ち",
            "Mac 已连接 · 型号待确认":"Mac 接続済み · 機種確認待ち",
            "Mac 未知模式 · 型号待确认":"Mac 不明モード · 機種確認待ち",
            "未知模式":"不明なモード",
            "当前：":"現在：",
            "次":"回",
            "controller + PortNumber + RID + USB location 精确校准一致":"controller + PortNumber + RID + USB location が正確に校正一致",
            "USB location 未获可信端口归属":"USB location の信頼できるポート帰属なし",
            "未检测到目标 Mac":"対象 Mac は未検出",
            "端口链路有连接；未枚举到目标设备":"ポートリンクは接続中ですが、対象デバイスは列挙されていません",
            "当前没有目标设备":"現在対象デバイスはありません",
            "当前观察未知":"現在の観測は不明",
            "上次观测 · 待确认":"前回の観測 · 確認待ち",
            "当前读取失败或尚未完成；不认定拔出":"読み取り失敗または未完のため、取り外しとは判定しません",
            "已确认当前枚举为 Mac；A 型号和年份未确定":"現在の列挙は Mac と確認済み。A 型番と年式は未確定です",
            "型号待确认":"型番確認待ち",
            "USB 设备已连接 · 身份待识别":"USB デバイス接続済み · 識別情報待ち",
            "USB 外设，不冒充目标 Mac":"USB 周辺機器であり、対象 Mac として扱いません",
            "当前未检测到目标设备":"現在、対象デバイスは未検出",
            "当前 Mac 身份证据不足":"現在の Mac 識別証拠が不足しています",
            "观察不完整；缺失区间不计算精确次数":"観測が不完全なため、欠落区間の正確な回数は算出しません",
            "复制当前口时序":"選択ポートのタイミングをコピー",
            "清零当前口统计":"選択ポートの統計をクリア",
            "已复制同屏快照":"画面と同じスナップショットをコピーしました",
            "最近 10 条真实出现/消失":"最新 10 件の実際の出現/消失",
            "身份待识别":"識別情報待ち",
            "当前驻留：":"現在の滞在時間：",
            "开始观察时已存在":"観測開始時から存在",
            "清零后建立观察基线":"クリア後の観測基準",
            "出现时间未知":"出現時刻不明",
            "已观察至少":"少なくとも ",
            "当前未见可归属于此口的 USB 设备":"このポートに帰属できる USB デバイスは現在見つかりません",
            "上次驻留：":"前回の滞在時間：",
            "上次端口再出现间隔：":"前回のポート再出現間隔：",
            "最近 60 秒端口再出现：":"直近 60 秒のポート再出現：",
            "其中同机重枚举：":"同一 Mac の再列挙：",
            "同机重枚举：未知":"同一 Mac の再列挙：不明",
            "事件不完整，至少丢失":"イベント履歴が不完全で、少なくとも ",
            "条":" 件欠落",
            "最近 USB 系统通知：":"最近の USB システム通知：",
            "暂无":"なし",
            "出现":"出現",
            "消失":"消失",
            "实例 ID 未知":"インスタンス ID 不明",
            "终止时使用留存字段":"終了時に保持情報を使用",
            "同模式再枚举":"同一モードの再列挙",
            "模式改变":"モード変更",
            "模式关系未知":"モード関係不明",
            "端口归属未知":"ポート帰属不明",
            "时区：":"タイムゾーン：",
            "观察不完整：":"観測不完全：",
            "未归属 USB 时序（最近 10 条）":"帰属不明 USB タイミング（最新 10 件）",
            "没有可信的当前 USB location 归属；不强行分配外设或线材。":"信頼できる現在の USB location 帰属がないため、周辺機器やケーブルを割り当てません。",
            "USB 外设":"USB 周辺機器",
            "当前外设":"現在の周辺機器",
            "归属证据":"帰属証拠",
            "端口控制器连接状态存在；当前未检测到目标设备":"ポートコントローラに接続状態はありますが、対象デバイスは未検出です"
        ],
        "ko": [
            "USB 时序观察":"USB 타이밍 관찰",
            "接口与设备":"포트 및 기기",
            "Mac DFU · 型号待确认":"Mac DFU · 모델 확인 대기",
            "Mac Recovery · 型号待确认":"Mac Recovery · 모델 확인 대기",
            "Mac 已连接 · 型号待确认":"Mac 연결됨 · 모델 확인 대기",
            "Mac 未知模式 · 型号待确认":"Mac 알 수 없는 모드 · 모델 확인 대기",
            "未知模式":"알 수 없는 모드",
            "当前：":"현재: ",
            "次":"회",
            "controller + PortNumber + RID + USB location 精确校准一致":"controller + PortNumber + RID + USB location 정확히 보정 일치",
            "USB location 未获可信端口归属":"USB location의 신뢰할 수 있는 포트 귀속 없음",
            "未检测到目标 Mac":"대상 Mac가 감지되지 않음",
            "端口链路有连接；未枚举到目标设备":"포트 링크는 연결되어 있지만 대상 기기가 열거되지 않음",
            "当前没有目标设备":"현재 대상 기기 없음",
            "当前观察未知":"현재 관찰 상태 알 수 없음",
            "上次观测 · 待确认":"마지막 관측 · 확인 대기",
            "当前读取失败或尚未完成；不认定拔出":"읽기 실패 또는 미완료 상태이며 분리로 판단하지 않음",
            "已确认当前枚举为 Mac；A 型号和年份未确定":"현재 열거된 기기는 Mac로 확인되었지만 A 모델과 연도는 미확정",
            "型号待确认":"모델 확인 대기",
            "USB 设备已连接 · 身份待识别":"USB 기기 연결됨 · ID 확인 대기",
            "USB 外设，不冒充目标 Mac":"USB 주변기기이며 대상 Mac로 표시하지 않음",
            "当前未检测到目标设备":"현재 대상 기기가 감지되지 않음",
            "当前 Mac 身份证据不足":"현재 Mac ID 증거 부족",
            "观察不完整；缺失区间不计算精确次数":"관찰이 불완전하여 누락 구간의 정확한 횟수를 계산하지 않음",
            "复制当前口时序":"현재 포트 타이밍 복사",
            "清零当前口统计":"현재 포트 통계 지우기",
            "已复制同屏快照":"화면과 같은 스냅샷을 복사함",
            "最近 10 条真实出现/消失":"최근 실제 연결/분리 10건",
            "身份待识别":"ID 확인 대기",
            "当前驻留：":"현재 연결 유지 시간: ",
            "开始观察时已存在":"관찰 시작 시 이미 존재",
            "清零后建立观察基线":"지우기 후 관찰 기준 설정",
            "出现时间未知":"연결 시각 알 수 없음",
            "已观察至少":"최소 관찰 시간 ",
            "当前未见可归属于此口的 USB 设备":"현재 이 포트에 귀속할 USB 기기가 없음",
            "上次驻留：":"이전 연결 유지 시간: ",
            "上次端口再出现间隔：":"이전 포트 재등장 간격: ",
            "最近 60 秒端口再出现：":"최근 60초 포트 재등장: ",
            "其中同机重枚举：":"동일 기기 재열거: ",
            "同机重枚举：未知":"동일 기기 재열거: 알 수 없음",
            "事件不完整，至少丢失":"이벤트 이력이 불완전하며 최소 ",
            "条":"건 누락",
            "最近 USB 系统通知：":"최근 USB 시스템 알림:",
            "暂无":"없음",
            "出现":"연결",
            "消失":"분리",
            "实例 ID 未知":"인스턴스 ID 알 수 없음",
            "终止时使用留存字段":"종료 시 보관 필드 사용",
            "同模式再枚举":"동일 모드 재열거",
            "模式改变":"모드 변경",
            "模式关系未知":"모드 관계 알 수 없음",
            "端口归属未知":"포트 귀속 알 수 없음",
            "时区：":"시간대: ",
            "观察不完整：":"관찰 불완전: ",
            "未归属 USB 时序（最近 10 条）":"귀속되지 않은 USB 타이밍(최근 10건)",
            "没有可信的当前 USB location 归属；不强行分配外设或线材。":"신뢰할 수 있는 현재 USB location 귀속이 없어 주변기기나 케이블을 강제로 할당하지 않습니다.",
            "USB 外设":"USB 주변기기",
            "当前外设":"현재 주변기기",
            "归属证据":"귀속 증거",
            "端口控制器连接状态存在；当前未检测到目标设备":"포트 컨트롤러 연결 상태는 있지만 대상 기기는 감지되지 않음"
        ]
    ]

    private static let batch11: [String: [String: String]] = [
        "en": [
            "传输支持":"Supported transports",
            "传输配置":"Provisioned transports",
            "传输活动":"Active transports",
            "HPM 过流计数":"HPM overcurrent count",
            "未授权传输":"Unauthorized transports",
            "授权要求":"Authorization required",
            "用户授权状态":"User authorization status",
            "支持功能":"Supported features",
            "启用功能":"Enabled features",
            "端口与设备":"Ports and Devices",
            "供电与 PD":"Power and PD",
            "PD 合约":"PD contract",
            "link-error-count":"Link error count",
            "系统未提供":"Not provided by the system",
            "无（空列表）":"None (empty list)",
            "仅检测到非 USB-C 供电记录；未挂接":"Only a non-USB-C power record was found; not attached",
            "0xFFFF（饱和/不可用）":"0xFFFF (saturated/unavailable)",
            "请求已发送 · 观察中":"Request submitted · observing",
            "观察到 DFU · 结果未确认":"DFU observed · result unconfirmed",
            "已确认进入 DFU · 同一设备":"DFU confirmed · same device",
            "已确认该端口出现 DFU · 设备身份未确认":"DFU confirmed on this port · device identity unconfirmed",
            "结果未确认 · 观察窗口结束":"Outcome unconfirmed · observation window ended",
            "只读观察进行中；尚未确认设备进入 DFU。":"Read-only observation is in progress; the device has not entered DFU with sufficient evidence.",
            "本次请求后，同一设备已进入 DFU；这不代表 Restore 成功。":"The same device entered DFU after this request; this does not mean Restore succeeded.",
            "本次请求后，该物理端口出现 DFU；具体设备身份未确认。":"DFU appeared on this physical port after the request; the specific device identity is unconfirmed.",
            "本次操作已确认进入 DFU；当前端口未观察到 DFU。":"This operation was confirmed to enter DFU; DFU is not currently observed on the port.",
            "只读确认不会解锁按钮或改变发送链。":"Read-only confirmation does not unlock buttons or change the send chain."
        ],
        "zh-Hant": [
            "传输支持":"傳輸支援",
            "传输配置":"已配置傳輸",
            "传输活动":"活動傳輸",
            "HPM 过流计数":"HPM 過流計數",
            "未授权传输":"未授權傳輸",
            "授权要求":"授權要求",
            "用户授权状态":"使用者授權狀態",
            "支持功能":"支援功能",
            "启用功能":"已啟用功能",
            "端口与设备":"連接埠與裝置",
            "供电与 PD":"供電與 PD",
            "PD 合约":"PD 合約",
            "link-error-count":"鏈路錯誤次數",
            "系统未提供":"系統未提供",
            "无（空列表）":"無（空清單）",
            "仅检测到非 USB-C 供电记录；未挂接":"僅偵測到非 USB-C 供電記錄；未掛接",
            "0xFFFF（饱和/不可用）":"0xFFFF（飽和/不可用）",
            "请求已发送 · 观察中":"要求已傳送 · 觀察中",
            "观察到 DFU · 结果未确认":"觀察到 DFU · 結果未確認",
            "已确认进入 DFU · 同一设备":"已確認進入 DFU · 同一裝置",
            "已确认该端口出现 DFU · 设备身份未确认":"已確認此連接埠出現 DFU · 裝置身分未確認",
            "结果未确认 · 观察窗口结束":"結果未確認 · 觀察視窗結束",
            "只读观察进行中；尚未确认设备进入 DFU。":"唯讀觀察進行中；尚無足夠證據確認裝置進入 DFU。",
            "本次请求后，同一设备已进入 DFU；这不代表 Restore 成功。":"本次要求後，同一裝置已進入 DFU；這不代表 Restore 成功。",
            "本次请求后，该物理端口出现 DFU；具体设备身份未确认。":"本次要求後，此實體連接埠出現 DFU；具體裝置身分未確認。",
            "本次操作已确认进入 DFU；当前端口未观察到 DFU。":"本次操作已確認進入 DFU；目前連接埠未觀察到 DFU。",
            "只读确认不会解锁按钮或改变发送链。":"唯讀確認不會解鎖按鈕或變更傳送鏈。"
        ],
        "ja": [
            "传输支持":"対応トランスポート",
            "传输配置":"設定済みトランスポート",
            "传输活动":"アクティブトランスポート",
            "HPM 过流计数":"HPM 過電流回数",
            "未授权传输":"未承認トランスポート",
            "授权要求":"承認が必要",
            "用户授权状态":"ユーザー承認状態",
            "支持功能":"対応機能",
            "启用功能":"有効な機能",
            "端口与设备":"ポートとデバイス",
            "供电与 PD":"給電と PD",
            "PD 合约":"PD 契約",
            "link-error-count":"リンクエラー数",
            "系统未提供":"システムから提供されていません",
            "无（空列表）":"なし（空のリスト）",
            "仅检测到非 USB-C 供电记录；未挂接":"非 USB-C の給電記録のみを検出しました。関連付けていません",
            "0xFFFF（饱和/不可用）":"0xFFFF（飽和/利用不可）",
            "请求已发送 · 观察中":"要求送信済み · 観察中",
            "观察到 DFU · 结果未确认":"DFU を検出 · 結果未確認",
            "已确认进入 DFU · 同一设备":"DFU 進入を確認 · 同一デバイス",
            "已确认该端口出现 DFU · 设备身份未确认":"このポートで DFU を確認 · デバイス ID は未確認",
            "结果未确认 · 观察窗口结束":"結果未確認 · 観察時間終了",
            "只读观察进行中；尚未确认设备进入 DFU。":"読み取り専用の観察中です。デバイスが DFU に入ったことを確認する十分な証拠はまだありません。",
            "本次请求后，同一设备已进入 DFU；这不代表 Restore 成功。":"この要求後、同じデバイスが DFU に入りました。Restore の成功を示すものではありません。",
            "本次请求后，该物理端口出现 DFU；具体设备身份未确认。":"この要求後、この物理ポートで DFU を検出しました。具体的なデバイス ID は未確認です。",
            "本次操作已确认进入 DFU；当前端口未观察到 DFU。":"この操作で DFU 進入を確認しました。現在このポートでは DFU を検出していません。",
            "只读确认不会解锁按钮或改变发送链。":"読み取り専用の確認はボタンのロック解除や送信経路の変更を行いません。"
        ],
        "ko": [
            "传输支持":"지원 전송",
            "传输配置":"구성된 전송",
            "传输活动":"활성 전송",
            "HPM 过流计数":"HPM 과전류 횟수",
            "未授权传输":"승인되지 않은 전송",
            "授权要求":"승인 필요",
            "用户授权状态":"사용자 승인 상태",
            "支持功能":"지원 기능",
            "启用功能":"활성화된 기능",
            "端口与设备":"포트 및 기기",
            "供电与 PD":"전원 및 PD",
            "PD 合约":"PD 계약",
            "link-error-count":"링크 오류 횟수",
            "系统未提供":"시스템에서 제공하지 않음",
            "无（空列表）":"없음(빈 목록)",
            "仅检测到非 USB-C 供电记录；未挂接":"USB-C가 아닌 전원 기록만 감지되었으며 연결하지 않았습니다",
            "0xFFFF（饱和/不可用）":"0xFFFF(포화/사용 불가)",
            "请求已发送 · 观察中":"요청 전송됨 · 관찰 중",
            "观察到 DFU · 结果未确认":"DFU 감지 · 결과 미확인",
            "已确认进入 DFU · 同一设备":"DFU 진입 확인 · 동일 기기",
            "已确认该端口出现 DFU · 设备身份未确认":"이 포트에서 DFU 확인 · 기기 ID 미확인",
            "结果未确认 · 观察窗口结束":"결과 미확인 · 관찰 시간 종료",
            "只读观察进行中；尚未确认设备进入 DFU。":"읽기 전용 관찰 중이며 기기가 DFU에 진입했다는 충분한 증거가 아직 없습니다.",
            "本次请求后，同一设备已进入 DFU；这不代表 Restore 成功。":"이 요청 후 동일 기기가 DFU에 진입했습니다. Restore 성공을 의미하지 않습니다.",
            "本次请求后，该物理端口出现 DFU；具体设备身份未确认。":"이 요청 후 해당 물리 포트에서 DFU가 나타났으며 구체적인 기기 ID는 확인되지 않았습니다.",
            "本次操作已确认进入 DFU；当前端口未观察到 DFU。":"이 작업의 DFU 진입은 확인되었으며 현재 포트에서는 DFU가 관찰되지 않습니다.",
            "只读确认不会解锁按钮或改变发送链。":"읽기 전용 확인은 버튼 잠금 해제 또는 전송 체인 변경을 수행하지 않습니다."
        ]
    ]

    private static let batch6: [String: [String: String]] = [
        "en": ["已保存：":"Saved: ","当前：":"Current: ","隔离保存：":"Isolated save: ","工具路径：":"Tool path: ","个":" items"],
        "zh-Hant": ["已保存：":"已儲存：","当前：":"目前：","隔离保存：":"隔離儲存：","工具路径：":"工具路徑：","个":" 個"],
        "ja": ["已保存：":"保存済み：","当前：":"現在：","隔离保存：":"隔離保存：","工具路径：":"ツールパス：","个":" 個"],
        "ko": ["已保存：":"저장됨: ","当前：":"현재: ","隔离保存：":"격리 저장: ","工具路径：":"도구 경로: ","个":"개"]
    ]

    private static let batch5: [String: [String: String]] = [
        "zh-Hant": [
            "English": "English",
            "© 2026 niubanxian1": "© 2026 niubanxian1",
            "仅添加模型、导入其他机型的包或套用布局，不会自动升级为「本机型已精确校准」或「机型已精确校准」。插拔「检测到唯一变化」仍在 B.1 工具中完成，需实机验收。": "僅新增模型、匯入其他機型的套件或套用版面配置，不會自動變成「本機型已精確校準」或「機型已精確校準」。插拔時的「偵測到唯一變化」仍須在 B.1 工具中完成，並需以實機驗收。",
            "关闭后立即回到完整原始预览，不会留下隐藏的活动过滤条件。保存始终为完整原始日志。主界面默认不显示实时日志行。": "關閉後會立即恢復完整的原始預覽，不會留下隱藏但仍生效的篩選條件。儲存時一律保留完整原始日誌。主畫面預設不顯示即時日誌行。",
            "只编辑槽位名称与朝向；PortNumber / RID 由按槽位校准写入，不从主机校准库猜测。": "僅編輯槽位名稱與方向；PortNumber / RID 由逐槽位校準寫入，不會根據主機校準資料庫推測。",
            "在本 App 内添加主机模型、导入已有模型包、编辑自定义布局，并按槽位完成「采基线 → 检测唯一变化 → 移除探针 → 确认映射」。保存后立即成为主界面与设置页共用的生效记录。": "在本 App 中新增主機模型、匯入現有模型套件、編輯自訂版面配置，並逐槽位完成「擷取基準值 → 偵測唯一變化 → 移除探針 → 確認對應關係」。儲存後，立即成為主畫面與設定頁共用的生效記錄。",
            "安装 Helper 需要 macOS 管理员授权。点击“授权安装”后，在系统授权窗口输入密码即可；只需点击一次。": "安裝 Helper 需要 macOS 管理員授權。按一下「授權安裝」，然後在系統授權視窗中輸入密碼即可；只需按一次。",
            "我希望这个工具不仅仅属于我一个人，而是能够通过大家的使用、研究和改进，逐渐变得更加完善。\n\n你可以自由使用、研究、修改和分发它，也欢迎在此基础上开发更强大的功能。\n\n如果你修复了问题，或者做出了更好的功能，我非常希望你能将这些改进分享回来，让更多人受益。\n\n分享不是义务，进步才是初衷。": "我希望這個工具不只屬於我一個人，而是能透過大家的使用、研究與改進，逐漸變得更加完善。\n\n你可以自由使用、研究、修改及散布它，也歡迎在此基礎上開發更強大的功能。\n\n如果你修復了問題，或開發出更好的功能，我非常希望你能將這些改進分享出來，讓更多人受益。\n\n分享不是義務，進步才是初衷。",
            "我是一名 MacBook 维修工程师。最初开发这个工具，只是想让日常 DFU、Revive 和 Restore 操作变得更方便、更稳定。\n\n现在，我希望把它免费分享给更多同行。": "我是一名 MacBook 維修工程師。最初開發這個工具，只是希望讓日常的 DFU、Revive 和 Restore 操作更方便、更穩定。\n\n現在，我希望把它免費分享給更多同行。",
            "我的开源理念": "我的開源理念",
            "打开模型校准工具…": "開啟模型校準工具…",
            "日本語": "日本語",
            "未找到随 App 打包的微信名片原图。": "找不到隨 App 一同封裝的微信名片原始圖片。",
            "每个槽位都按「采基线 → 插入探针 → 检测唯一变化 → 移除探针 → 确认映射」执行。读取的是主机端口连接状态，不发送 DFU／重启。": "每個槽位均依「擷取基準值 → 插入探針 → 偵測唯一變化 → 移除探針 → 確認對應關係」執行。只會讀取主機連接埠的連線狀態，不會傳送 DFU／重新啟動指令。",
            "测试假设：0/3/6/9/12 秒五次普通重启；15 秒窗口；不调用 serial/DVEn，不自动宣告恢复模式。": "測試假設：在 0/3/6/9/12 秒進行五次一般重新啟動；視窗為 15 秒；不呼叫 serial/DVEn，也不會自動宣告已進入恢復模式。",
            "添加主机模型…": "新增主機模型…",
            "添加模型、导入或套用布局都不会把本机标成「本机型精确校准」。只有完成全部槽位映射并保存，才会标记为精确校准；跳过槽位时为自定义布局。": "新增模型、匯入或套用版面配置，都不會將本機標記為「本機型精確校準」。只有完成所有槽位的對應關係並儲存後，才會標記為精確校準；若跳過槽位，則屬於自訂版面配置。",
            "用手机扫描下方原图即可添加。点击图片可放大查看。": "使用手機掃描下方的原始圖片即可新增聯絡人。點擊圖片可放大檢視。",
            "简体中文": "简体中文",
            "繁體中文": "繁體中文",
            "编辑自定义布局…": "編輯自訂版面配置…",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。": "裝置控制與日誌擷取 · 先確認連接埠和裝置，再擷取日誌；刷機仍使用 Apple Configurator。",
            "验收模拟模式：以下按钮只改变模拟端口状态，不是真实插拔。": "驗收模擬模式：下列按鈕只會變更模擬連接埠狀態，並非實際插拔。",
            "한국어": "한국어"
        ],
        "en": [
            "English": "English",
            "© 2026 niubanxian1": "© 2026 niubanxian1",
            "仅添加模型、导入其他机型的包或套用布局，不会自动升级为「本机型已精确校准」或「机型已精确校准」。插拔「检测到唯一变化」仍在 B.1 工具中完成，需实机验收。": "Adding a model, importing a package for another model, or applying a layout does not automatically change the status to “This model is precisely calibrated” or “Model is precisely calibrated.” The “detect a unique change” step during connection or disconnection must still be performed in the B.1 tool and verified on real hardware.",
            "关闭后立即回到完整原始预览，不会留下隐藏的活动过滤条件。保存始终为完整原始日志。主界面默认不显示实时日志行。": "Turning this off immediately restores the full raw preview, without leaving any hidden active filters. Saving always preserves the complete raw log. Live log lines are hidden on the main screen by default.",
            "只编辑槽位名称与朝向；PortNumber / RID 由按槽位校准写入，不从主机校准库猜测。": "Only slot names and orientation can be edited here. PortNumber / RID are written by per-slot calibration, not inferred from the host calibration database.",
            "在本 App 内添加主机模型、导入已有模型包、编辑自定义布局，并按槽位完成「采基线 → 检测唯一变化 → 移除探针 → 确认映射」。保存后立即成为主界面与设置页共用的生效记录。": "In this app, add a host model, import an existing model package, edit a custom layout, and complete “Capture baseline → Detect unique change → Remove probe → Confirm mapping” for each slot. Once saved, the record takes effect immediately and is shared by the main screen and Settings.",
            "安装 Helper 需要 macOS 管理员授权。点击“授权安装”后，在系统授权窗口输入密码即可；只需点击一次。": "Installing the Helper requires macOS administrator authorization. Click “Authorize Install” once, then enter your password in the system authorization dialog.",
            "我希望这个工具不仅仅属于我一个人，而是能够通过大家的使用、研究和改进，逐渐变得更加完善。\n\n你可以自由使用、研究、修改和分发它，也欢迎在此基础上开发更强大的功能。\n\n如果你修复了问题，或者做出了更好的功能，我非常希望你能将这些改进分享回来，让更多人受益。\n\n分享不是义务，进步才是初衷。": "I hope this tool will be more than something that belongs to me alone. Through everyone’s use, research, and improvements, I hope it will gradually become better.\n\nYou are free to use, study, modify, and distribute it, and you are welcome to build even more powerful features on top of it.\n\nIf you fix a problem or create a better feature, I would love for you to share those improvements so that more people can benefit.\n\nSharing is not an obligation. Making progress is the original goal.",
            "我是一名 MacBook 维修工程师。最初开发这个工具，只是想让日常 DFU、Revive 和 Restore 操作变得更方便、更稳定。\n\n现在，我希望把它免费分享给更多同行。": "I’m a MacBook repair technician. I originally built this tool simply to make everyday DFU, Revive, and Restore operations easier and more reliable.\n\nNow I want to share it with more fellow technicians for free.",
            "我的开源理念": "My Open-Source Philosophy",
            "打开模型校准工具…": "Open Model Calibration Tool…",
            "日本語": "日本語",
            "未找到随 App 打包的微信名片原图。": "The original WeChat contact-card image bundled with the app could not be found.",
            "每个槽位都按「采基线 → 插入探针 → 检测唯一变化 → 移除探针 → 确认映射」执行。读取的是主机端口连接状态，不发送 DFU／重启。": "For each slot, follow “Capture baseline → Insert probe → Detect unique change → Remove probe → Confirm mapping.” This only reads the host port connection state; it does not send DFU or reboot commands.",
            "测试假设：0/3/6/9/12 秒五次普通重启；15 秒窗口；不调用 serial/DVEn，不自动宣告恢复模式。": "Test hypothesis: five normal reboots at 0/3/6/9/12 seconds; a 15-second window; no calls to serial/DVEn; Recovery mode is not automatically declared.",
            "添加主机模型…": "Add Host Model…",
            "添加模型、导入或套用布局都不会把本机标成「本机型精确校准」。只有完成全部槽位映射并保存，才会标记为精确校准；跳过槽位时为自定义布局。": "Adding a model, importing a package, or applying a layout will not mark this host as “Precisely calibrated for this model.” It is marked as precisely calibrated only after every slot is mapped and saved. If a slot is skipped, the result is a custom layout.",
            "用手机扫描下方原图即可添加。点击图片可放大查看。": "Scan the original image below with your phone to add this contact. Click the image to enlarge it.",
            "简体中文": "简体中文",
            "繁體中文": "繁體中文",
            "编辑自定义布局…": "Edit Custom Layout…",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。": "Device Control & Log Capture · Check the port and device before capturing logs; continue using Apple Configurator for firmware restores.",
            "验收模拟模式：以下按钮只改变模拟端口状态，不是真实插拔。": "Acceptance-test simulation mode: the buttons below change simulated port states only; they do not physically connect or disconnect a device.",
            "한국어": "한국어"
        ],
        "ja": [
            "English": "English",
            "© 2026 niubanxian1": "© 2026 niubanxian1",
            "仅添加模型、导入其他机型的包或套用布局，不会自动升级为「本机型已精确校准」或「机型已精确校准」。插拔「检测到唯一变化」仍在 B.1 工具中完成，需实机验收。": "モデルの追加、別の機種用パッケージのインポート、またはレイアウトの適用だけでは、「この機種は精密に校正済み」や「機種は精密に校正済み」の状態には自動的に切り替わりません。接続・取り外し時の「一意の変化を検出」は引き続き B.1 ツールで行い、実機で検証する必要があります。",
            "关闭后立即回到完整原始预览，不会留下隐藏的活动过滤条件。保存始终为完整原始日志。主界面默认不显示实时日志行。": "オフにすると、非表示の有効なフィルターを残さず、完全な元ログのプレビューにすぐ戻ります。保存されるのは常に完全な元ログです。メイン画面では、リアルタイムのログ行は既定で表示されません。",
            "只编辑槽位名称与朝向；PortNumber / RID 由按槽位校准写入，不从主机校准库猜测。": "ここではスロット名と向きのみを編集します。PortNumber / RID はスロットごとの校正で書き込まれ、ホストの校正データベースから推測されることはありません。",
            "在本 App 内添加主机模型、导入已有模型包、编辑自定义布局，并按槽位完成「采基线 → 检测唯一变化 → 移除探针 → 确认映射」。保存后立即成为主界面与设置页共用的生效记录。": "このアプリ内でホストのモデルを追加し、既存のモデルパッケージをインポートし、カスタムレイアウトを編集できます。各スロットで「基準値を取得 → 一意の変化を検出 → プローブを取り外す → 対応付けを確定」を行ってください。保存すると、メイン画面と設定画面で共通して使われる有効な記録になります。",
            "安装 Helper 需要 macOS 管理员授权。点击“授权安装”后，在系统授权窗口输入密码即可；只需点击一次。": "Helper のインストールには macOS の管理者認証が必要です。「インストールを承認」を一度だけクリックし、システムの認証ダイアログでパスワードを入力してください。",
            "我希望这个工具不仅仅属于我一个人，而是能够通过大家的使用、研究和改进，逐渐变得更加完善。\n\n你可以自由使用、研究、修改和分发它，也欢迎在此基础上开发更强大的功能。\n\n如果你修复了问题，或者做出了更好的功能，我非常希望你能将这些改进分享回来，让更多人受益。\n\n分享不是义务，进步才是初衷。": "このツールを自分一人だけのものにせず、皆さんに使っていただき、研究や改良を重ねることで、少しずつより良いものにしていきたいと考えています。\n\n自由に利用・研究・改変・再配布していただいて構いません。このツールを基に、さらに優れた機能を開発していただくことも歓迎します。\n\n不具合を修正したり、より良い機能を開発したりした場合は、その改善を共有していただけるとうれしいです。より多くの人に役立つことを願っています。\n\n共有は義務ではありません。進歩こそが、最初からの願いです。",
            "我是一名 MacBook 维修工程师。最初开发这个工具，只是想让日常 DFU、Revive 和 Restore 操作变得更方便、更稳定。\n\n现在，我希望把它免费分享给更多同行。": "私は MacBook の修理技術者です。このツールは、日常の DFU・Revive・Restore 操作をもっと手軽で安定したものにしたいという思いから開発を始めました。\n\n今では、より多くの同業者の皆さんに無料で共有したいと考えています。",
            "我的开源理念": "私のオープンソースに対する考え方",
            "打开模型校准工具…": "モデル校正ツールを開く…",
            "日本語": "日本語",
            "未找到随 App 打包的微信名片原图。": "アプリに同梱されている WeChat 連絡先カードの元画像が見つかりません。",
            "每个槽位都按「采基线 → 插入探针 → 检测唯一变化 → 移除探针 → 确认映射」执行。读取的是主机端口连接状态，不发送 DFU／重启。": "各スロットで「基準値を取得 → プローブを挿入 → 一意の変化を検出 → プローブを取り外す → 対応付けを確定」を実行します。ホストポートの接続状態を読み取るだけで、DFU コマンドや再起動コマンドは送信しません。",
            "测试假设：0/3/6/9/12 秒五次普通重启；15 秒窗口；不调用 serial/DVEn，不自动宣告恢复模式。": "テスト上の仮定：0/3/6/9/12 秒に通常の再起動を計 5 回実行し、ウィンドウは 15 秒とします。serial/DVEn は呼び出さず、リカバリーモードに入ったとは自動判定しません。",
            "添加主机模型…": "ホストモデルを追加…",
            "添加模型、导入或套用布局都不会把本机标成「本机型精确校准」。只有完成全部槽位映射并保存，才会标记为精确校准；跳过槽位时为自定义布局。": "モデルの追加、インポート、またはレイアウトの適用だけでは、このホストは「この機種に対して精密校正済み」とは表示されません。すべてのスロットの対応付けを完了して保存した場合にのみ、精密校正済みと表示されます。スロットをスキップした場合はカスタムレイアウトになります。",
            "用手机扫描下方原图即可添加。点击图片可放大查看。": "スマートフォンで下の元画像をスキャンすると、連絡先を追加できます。画像をクリックすると拡大表示できます。",
            "简体中文": "简体中文",
            "繁體中文": "繁體中文",
            "编辑自定义布局…": "カスタムレイアウトを編集…",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。": "デバイス制御とログ収集 · ログを収集する前にポートとデバイスを確認してください。ファームウェアの復元には引き続き Apple Configurator を使用します。",
            "验收模拟模式：以下按钮只改变模拟端口状态，不是真实插拔。": "受け入れテスト用シミュレーションモード：以下のボタンは模擬ポートの状態を変更するだけで、実際の接続・取り外しは行いません。",
            "한국어": "한국어"
        ],
        "ko": [
            "English": "English",
            "© 2026 niubanxian1": "© 2026 niubanxian1",
            "仅添加模型、导入其他机型的包或套用布局，不会自动升级为「本机型已精确校准」或「机型已精确校准」。插拔「检测到唯一变化」仍在 B.1 工具中完成，需实机验收。": "모델을 추가하거나 다른 기종의 패키지를 가져오거나 레이아웃을 적용하는 것만으로는 ‘이 기종 정밀 보정 완료’ 또는 ‘기종 정밀 보정 완료’ 상태로 자동 전환되지 않습니다. 연결·분리 시 ‘유일한 변화 감지’ 단계는 여전히 B.1 도구에서 수행하고 실제 기기로 검증해야 합니다.",
            "关闭后立即回到完整原始预览，不会留下隐藏的活动过滤条件。保存始终为完整原始日志。主界面默认不显示实时日志行。": "이 기능을 끄면 숨겨진 활성 필터를 남기지 않고 전체 원본 미리보기로 즉시 돌아갑니다. 저장할 때는 항상 전체 원본 로그가 보존됩니다. 기본적으로 메인 화면에는 실시간 로그 행이 표시되지 않습니다.",
            "只编辑槽位名称与朝向；PortNumber / RID 由按槽位校准写入，不从主机校准库猜测。": "여기서는 슬롯 이름과 방향만 편집합니다. PortNumber / RID는 슬롯별 보정을 통해 기록되며, 호스트 보정 데이터베이스에서 추정하지 않습니다.",
            "在本 App 内添加主机模型、导入已有模型包、编辑自定义布局，并按槽位完成「采基线 → 检测唯一变化 → 移除探针 → 确认映射」。保存后立即成为主界面与设置页共用的生效记录。": "이 앱에서 호스트 모델을 추가하고 기존 모델 패키지를 가져오며 사용자 지정 레이아웃을 편집할 수 있습니다. 각 슬롯에서 ‘기준값 수집 → 유일한 변화 감지 → 프로브 제거 → 매핑 확인’을 완료하세요. 저장하면 메인 화면과 설정 화면에서 함께 사용하는 적용 기록으로 즉시 반영됩니다.",
            "安装 Helper 需要 macOS 管理员授权。点击“授权安装”后，在系统授权窗口输入密码即可；只需点击一次。": "Helper를 설치하려면 macOS 관리자 인증이 필요합니다. ‘설치 승인’을 한 번만 클릭한 다음 시스템 인증 창에 암호를 입력하세요.",
            "我希望这个工具不仅仅属于我一个人，而是能够通过大家的使用、研究和改进，逐渐变得更加完善。\n\n你可以自由使用、研究、修改和分发它，也欢迎在此基础上开发更强大的功能。\n\n如果你修复了问题，或者做出了更好的功能，我非常希望你能将这些改进分享回来，让更多人受益。\n\n分享不是义务，进步才是初衷。": "이 도구가 저만의 것이 아니라, 많은 분이 사용하고 연구하고 개선하면서 점점 더 나아지기를 바랍니다.\n\n누구나 자유롭게 사용하고 연구하고 수정하고 배포할 수 있으며, 이를 바탕으로 더 강력한 기능을 개발하는 것도 환영합니다.\n\n문제를 해결하거나 더 좋은 기능을 만들었다면, 더 많은 사람이 혜택을 받을 수 있도록 그 개선 사항을 공유해 주시면 정말 기쁘겠습니다.\n\n공유는 의무가 아닙니다. 발전이야말로 처음부터 추구한 목표입니다.",
            "我是一名 MacBook 维修工程师。最初开发这个工具，只是想让日常 DFU、Revive 和 Restore 操作变得更方便、更稳定。\n\n现在，我希望把它免费分享给更多同行。": "저는 MacBook 수리 엔지니어입니다. 처음 이 도구를 만든 이유는 일상적인 DFU, Revive, Restore 작업을 더 편리하고 안정적으로 수행하기 위해서였습니다.\n\n이제 더 많은 동료 수리 기사에게 무료로 공유하고 싶습니다.",
            "我的开源理念": "나의 오픈 소스 철학",
            "打开模型校准工具…": "모델 보정 도구 열기…",
            "日本語": "日本語",
            "未找到随 App 打包的微信名片原图。": "앱에 포함된 WeChat 연락처 카드 원본 이미지를 찾을 수 없습니다.",
            "每个槽位都按「采基线 → 插入探针 → 检测唯一变化 → 移除探针 → 确认映射」执行。读取的是主机端口连接状态，不发送 DFU／重启。": "각 슬롯에서 ‘기준값 수집 → 프로브 삽입 → 유일한 변화 감지 → 프로브 제거 → 매핑 확인’ 순서로 진행합니다. 호스트 포트의 연결 상태만 읽으며 DFU 또는 재시동 명령은 보내지 않습니다.",
            "测试假设：0/3/6/9/12 秒五次普通重启；15 秒窗口；不调用 serial/DVEn，不自动宣告恢复模式。": "테스트 가정: 0/3/6/9/12초에 일반 재시동을 총 5회 수행하며, 관찰 구간은 15초입니다. serial/DVEn을 호출하지 않으며 복구 모드 진입을 자동으로 선언하지 않습니다.",
            "添加主机模型…": "호스트 모델 추가…",
            "添加模型、导入或套用布局都不会把本机标成「本机型精确校准」。只有完成全部槽位映射并保存，才会标记为精确校准；跳过槽位时为自定义布局。": "모델을 추가하거나 가져오거나 레이아웃을 적용해도 이 호스트가 ‘이 기종에 대해 정밀 보정 완료’로 표시되지는 않습니다. 모든 슬롯의 매핑을 완료하고 저장해야 정밀 보정 완료로 표시됩니다. 슬롯을 건너뛴 경우 사용자 지정 레이아웃으로 처리됩니다.",
            "用手机扫描下方原图即可添加。点击图片可放大查看。": "휴대전화로 아래 원본 이미지를 스캔하면 연락처를 추가할 수 있습니다. 이미지를 클릭하면 확대해서 볼 수 있습니다.",
            "简体中文": "简体中文",
            "繁體中文": "繁體中文",
            "编辑自定义布局…": "사용자 지정 레이아웃 편집…",
            "设备控制与日志采集 · 先看清端口和设备，再采集日志；刷机仍用 Apple Configurator。": "기기 제어 및 로그 수집 · 로그를 수집하기 전에 포트와 기기를 확인하세요. 펌웨어 복원은 계속 Apple Configurator에서 수행합니다.",
            "验收模拟模式：以下按钮只改变模拟端口状态，不是真实插拔。": "검수용 시뮬레이션 모드: 아래 버튼은 시뮬레이션 포트 상태만 변경하며, 실제로 기기를 연결하거나 분리하지 않습니다.",
            "한국어": "한국어"
        ],
    ]

    private static let batch4: [String: [String: String]] = [
        "en": ["技术详情":"Technical Details","按槽位校准…":"Calibrate by Slot…","授权安装":"Authorize Install",
               "文件名":"File Name","正面":"Front","添加":"Add","界面语言":"Interface Language",
               "端口校准":"Port Calibration","设置":"Settings","跟随系统":"Follow System",
               "跳过此槽位":"Skip This Slot","重新载入":"Reload","背面":"Rear","许可证：":"License:",
               "设备控制":"Device Control","实际采用：内置记录（如有）":"In use: built-in record (if any)",
               "尚未选择主机物理端口":"No host physical port selected","左侧":"Left","已读回的槽位":"Read-back slots","开发者":"Developer"],
        "zh-Hant": ["技术详情":"技術詳情","按槽位校准…":"依槽位校準…","授权安装":"授權安裝",
               "文件名":"檔名","正面":"正面","添加":"新增","界面语言":"介面語言",
               "端口校准":"連接埠校準","设置":"設定","跟随系统":"跟隨系統",
               "跳过此槽位":"跳過此槽位","重新载入":"重新載入","背面":"背面","许可证：":"授權條款：",
               "设备控制":"裝置控制","实际采用：内置记录（如有）":"實際採用：內建記錄（如有）",
               "尚未选择主机物理端口":"尚未選擇主機實體連接埠","左侧":"左側","已读回的槽位":"已讀回的槽位","开发者":"開發者"],
        "ja": ["技术详情":"技術詳細","按槽位校准…":"スロットごとに校正…","授权安装":"インストールを承認",
               "文件名":"ファイル名","正面":"前面","添加":"追加","界面语言":"表示言語",
               "端口校准":"ポート校正","设置":"設定","跟随系统":"システムに合わせる",
               "跳过此槽位":"このスロットをスキップ","重新载入":"再読み込み","背面":"背面","许可证：":"ライセンス：",
               "设备控制":"デバイス制御","实际采用：内置记录（如有）":"使用中：内蔵記録（ある場合）",
               "尚未选择主机物理端口":"ホスト物理ポートが未選択です","左侧":"左","已读回的槽位":"読み戻したスロット","开发者":"開発者"],
        "ko": ["技术详情":"기술 세부 정보","按槽位校准…":"슬롯별 보정…","授权安装":"설치 승인",
               "文件名":"파일 이름","正面":"앞면","添加":"추가","界面语言":"인터페이스 언어",
               "端口校准":"포트 보정","设置":"설정","跟随系统":"시스템 설정 따르기",
               "跳过此槽位":"이 슬롯 건너뛰기","重新载入":"다시 불러오기","背面":"뒷면","许可证：":"라이선스:",
               "设备控制":"기기 제어","实际采用：内置记录（如有）":"사용 중: 내장 기록(있는 경우)",
               "尚未选择主机物理端口":"호스트 물리 포트가 선택되지 않았습니다","左侧":"왼쪽","已读回的槽位":"다시 읽은 슬롯","开发者":"개발자"]
    ]

    private static let batch3: [String: [String: String]] = [
        "en": [
            "Helper / 运行环境":"Helper / Environment","作者":"Author","保存并立即应用":"Save and Apply",
            "停止后续":"Stop Remaining","关于这个项目":"About This Project","关闭":"Close",
            "刷机日志采集":"Restore Log Capture","单机刷机日志预览过滤":"Restore Log Preview Filter",
            "取消":"Cancel","只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"Display only; it does not change port selection, device state, DFU, restart, recovery sequence, or capture.",
            "只添加机型标识；不会自动套用布局，也不会标记精确校准。":"Adds a model identifier only; it does not apply a layout or mark exact calibration.",
            "在访达中显示":"Show in Finder","复制 ZIP":"Copy ZIP","复制邮箱":"Copy Email","完成":"Done",
            "导入已有模型包…":"Import Existing Model Pack…","尚无槽位。可先导入模型包，或编辑自定义布局添加槽位。":"No slots yet. Import a model pack or edit a custom layout to add slots.",
            "开始采集":"Start Capture","微信":"WeChat","微信名片原图":"WeChat Contact Image"
        ],
        "zh-Hant": [
            "Helper / 运行环境":"Helper / 執行環境","作者":"作者","保存并立即应用":"儲存並立即套用",
            "停止后续":"停止後續","关于这个项目":"關於這個專案","关闭":"關閉",
            "刷机日志采集":"刷機日誌擷取","单机刷机日志预览过滤":"單機刷機日誌預覽篩選",
            "取消":"取消","只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"只改變介面顯示，不會改變連接埠選擇、裝置狀態、DFU、重新啟動、恢復序列或擷取。",
            "只添加机型标识；不会自动套用布局，也不会标记精确校准。":"只新增機型標識；不會自動套用版面，也不會標記精確校準。",
            "在访达中显示":"在 Finder 中顯示","复制 ZIP":"複製 ZIP","复制邮箱":"複製電子郵件","完成":"完成",
            "导入已有模型包…":"匯入現有機型包…","尚无槽位。可先导入模型包，或编辑自定义布局添加槽位。":"尚無槽位。可先匯入機型包，或編輯自訂版面新增槽位。",
            "开始采集":"開始擷取","微信":"微信","微信名片原图":"微信名片原圖"
        ],
        "ja": [
            "Helper / 运行环境":"Helper / 実行環境","作者":"作者","保存并立即应用":"保存して適用",
            "停止后续":"残りを停止","关于这个项目":"このプロジェクトについて","关闭":"閉じる",
            "刷机日志采集":"復元ログ収集","单机刷机日志预览过滤":"復元ログプレビュー フィルター",
            "取消":"キャンセル","只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"表示のみを変更し、ポート選択、デバイス状態、DFU、再起動、リカバリ、収集には影響しません。",
            "只添加机型标识；不会自动套用布局，也不会标记精确校准。":"モデル識別子のみ追加し、レイアウト適用や正確な校正の marking は行いません。",
            "在访达中显示":"Finder に表示","复制 ZIP":"ZIP をコピー","复制邮箱":"メールをコピー","完成":"完了",
            "导入已有模型包…":"既存モデルパックを読み込む…","尚无槽位。可先导入模型包，或编辑自定义布局添加槽位。":"スロットがありません。モデルパックを読み込むか、カスタムレイアウトを編集して追加してください。",
            "开始采集":"収集開始","微信":"WeChat","微信名片原图":"WeChat 連絡先画像"
        ],
        "ko": [
            "Helper / 运行环境":"Helper / 실행 환경","作者":"작성자","保存并立即应用":"저장 및 적용",
            "停止后续":"나머지 중지","关于这个项目":"프로젝트 정보","关闭":"닫기",
            "刷机日志采集":"복원 로그 수집","单机刷机日志预览过滤":"복원 로그 미리보기 필터",
            "取消":"취소","只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"표시만 변경하며 포트 선택, 기기 상태, DFU, 재시작, 복구 시퀀스, 수집에는 영향을 주지 않습니다.",
            "只添加机型标识；不会自动套用布局，也不会标记精确校准。":"모델 식별자만 추가하며 레이아웃 적용이나 정확한 보정 표시는 하지 않습니다.",
            "在访达中显示":"Finder에서 보기","复制 ZIP":"ZIP 복사","复制邮箱":"이메일 복사","完成":"완료",
            "导入已有模型包…":"기존 모델 팩 가져오기…","尚无槽位。可先导入模型包，或编辑自定义布局添加槽位。":"슬롯이 없습니다. 모델 팩을 가져오거나 사용자 레이아웃을 편집해 슬롯을 추가하세요.",
            "开始采集":"수집 시작","微信":"WeChat","微信名片原图":"WeChat 연락처 이미지"
        ]
    ]

    private static let batch2: [String: [String: String]] = [
        "en": [
            "校准物理位置、PortNumber/RID、USB location。与模型校准分开保存；不替代模型校准。":"Calibrate physical position, PortNumber/RID, and USB location. Saved separately from model calibration.",
            "只读展示校准后的主机端口位置；编辑入口在“端口校准”，模型关联在“模型校准”。":"Read-only host port positions. Edit in Port Calibration; model mapping is in Model Calibration.",
            "接口位置图":"Port Location Map", "保存端口校准":"Save Port Calibration",
            "停止采集":"Stop Capture", "导出 ZIP…":"Export ZIP…",
            "作废本次日志":"Discard This Log", "复制摘要":"Copy Summary",
            "采集进行中":"Capture in progress"
        ],
        "zh-Hant": [
            "校准物理位置、PortNumber/RID、USB location。与模型校准分开保存；不替代模型校准。":"校準實體位置、PortNumber/RID、USB location。與機型校準分開儲存；不取代機型校準。",
            "只读展示校准后的主机端口位置；编辑入口在“端口校准”，模型关联在“模型校准”。":"唯讀顯示校準後的主機連接埠位置；編輯入口在「連接埠校準」，機型關聯在「機型校準」。",
            "接口位置图":"連接埠位置圖", "保存端口校准":"儲存連接埠校準",
            "停止采集":"停止擷取", "导出 ZIP…":"匯出 ZIP…",
            "作废本次日志":"作廢本次日誌", "复制摘要":"複製摘要",
            "采集进行中":"擷取進行中"
        ],
        "ja": [
            "校准物理位置、PortNumber/RID、USB location。与模型校准分开保存；不替代模型校准。":"物理位置、PortNumber/RID、USB location を校正します。モデル校正とは別に保存され、モデル校正の代わりにはなりません。",
            "只读展示校准后的主机端口位置；编辑入口在“端口校准”，模型关联在“模型校准”。":"校正済みホストポート位置を表示します。編集は「ポート校正」、モデル関連は「モデル校正」です。",
            "接口位置图":"ポート位置図", "保存端口校准":"ポート校正を保存",
            "停止采集":"収集を停止", "导出 ZIP…":"ZIP を書き出す…",
            "作废本次日志":"このログを破棄", "复制摘要":"概要をコピー",
            "采集进行中":"収集中"
        ],
        "ko": [
            "校准物理位置、PortNumber/RID、USB location。与模型校准分开保存；不替代模型校准。":"물리 위치, PortNumber/RID, USB location을 보정합니다. 모델 보정과 별도로 저장되며 모델 보정을 대체하지 않습니다.",
            "只读展示校准后的主机端口位置；编辑入口在“端口校准”，模型关联在“模型校准”。":"보정된 호스트 포트 위치를 읽기 전용으로 표시합니다. 편집은 포트 보정, 모델 연결은 모델 보정에서 합니다.",
            "接口位置图":"포트 위치 지도", "保存端口校准":"포트 보정 저장",
            "停止采集":"수집 중지", "导出 ZIP…":"ZIP 내보내기…",
            "作废本次日志":"이 로그 폐기", "复制摘要":"요약 복사",
            "采集进行中":"수집 중"
        ]
    ]

    private static let configFix: [String: [String: String]] = [
        "en": ["重置 Apple Configurator":"Reset Apple Configurator",
               "深度清理并重启 Configurator":"Deep Clean and Restart Configurator",
               "完整执行旧版重置：退出、清理 Caches 和 Application Support、重置 USB，然后重新打开并置顶。":"Run the legacy reset exactly: quit, clear Caches and Application Support, reset USB, then reopen and bring to front.",
               "默认选择深度清理并重启；修改设置本身不会执行操作。":"Deep clean and restart is selected by default; changing the setting does not run an action.",
               "这里操作的是本机上的 Apple Configurator 软件，不是左侧对目标设备的「重启设备」。进程存在并不表示正在刷机，也不表示软件空闲。":"This operates Apple Configurator on this Mac, not Restart Device for the target on the left. A running process does not mean a restore is in progress or that the app is idle.",
               "重新启动 Configurator 可能中断正在进行的刷机":"Restarting Configurator may interrupt a restore in progress.",
               "清理并重启 Configurator":"Clean Up and Restart Configurator","重新打开 Configurator":"Reopen Configurator","仅重新打开 Configurator":"Reopen Configurator Only",
               "保留缓存和用户数据":"Keep caches and user data","清理并重启":"Clean Up and Restart","重新打开":"Reopen",
               "取消":"Cancel","分步结果":"Step Results","成功":"Succeeded","失败":"Failed","可恢复副本：":"Recoverable copy: ",
               "本次将清理以下已核实的 Caches 路径：":"The following verified cache paths will be cleaned:",
               "本次默认清理以下已核实的 Caches 路径（若存在）：":"The following verified cache paths will be cleaned if present:",
               "Application Support 中的用户数据默认保留。":"User data in Application Support is kept by default.",
               "同时重置 Application Support（将先保留可恢复副本）":"Also reset Application Support (a recoverable copy is kept first)"],
        "zh-Hant": ["重置 Apple Configurator":"重設 Apple Configurator",
               "深度清理并重启 Configurator":"深度清理並重新啟動 Configurator",
               "完整执行旧版重置：退出、清理 Caches 和 Application Support、重置 USB，然后重新打开并置顶。":"依舊版流程完整執行：結束、清除 Caches 與 Application Support、重設 USB，然後重新開啟並置前。",
               "默认选择深度清理并重启；修改设置本身不会执行操作。":"預設選擇深度清理並重新啟動；修改設定不會執行操作。",
               "这里操作的是本机上的 Apple Configurator 软件，不是左侧对目标设备的「重启设备」。进程存在并不表示正在刷机，也不表示软件空闲。":"這裡操作的是本機上的 Apple Configurator 軟體，不是左側對目標裝置的「重新啟動裝置」。程序存在並不表示正在刷機，也不表示軟體閒置。",
               "重新启动 Configurator 可能中断正在进行的刷机":"重新啟動 Configurator 可能中斷正在進行的復原作業。",
               "清理并重启 Configurator":"清理並重新啟動 Configurator","仅重新打开 Configurator":"僅重新開啟 Configurator",
               "保留缓存和用户数据":"保留快取與使用者資料","清理并重启":"清理並重新啟動","重新打开":"重新開啟",
               "取消":"取消","分步结果":"分步結果","成功":"成功","失败":"失敗","可恢复副本：":"可還原的副本：",
               "本次将清理以下已核实的 Caches 路径：":"本次將清理下列已確認的快取路徑：",
               "本次默认清理以下已核实的 Caches 路径（若存在）：":"本次預設清理下列已確認的快取路徑（若存在）：",
               "Application Support 中的用户数据默认保留。":"Application Support 中的使用者資料預設會保留。",
               "同时重置 Application Support（将先保留可恢复副本）":"同時重設 Application Support（會先保留可還原的副本）"],
        "ja": ["重置 Apple Configurator":"Apple Configurator をリセット",
               "深度清理并重启 Configurator":"Configurator を詳細消去して再起動",
               "完整执行旧版重置：退出、清理 Caches 和 Application Support、重置 USB，然后重新打开并置顶。":"旧版の処理をそのまま実行：終了、Caches と Application Support を消去、USB をリセットし、再度開いて前面に表示します。",
               "默认选择深度清理并重启；修改设置本身不会执行操作。":"既定では詳細消去と再起動が選択されています。設定変更だけでは実行されません。",
               "这里操作的是本机上的 Apple Configurator 软件，不是左侧对目标设备的「重启设备」。进程存在并不表示正在刷机，也不表示软件空闲。":"この操作はこの Mac 上の Apple Configurator に対するもので、左側で選択した対象デバイスの「デバイスを再起動」ではありません。プロセスが起動していても、復元処理中かどうか、またアプリがアイドル状態かどうかは判断できません。",
               "重新启动 Configurator 可能中断正在进行的刷机":"Configurator を再起動すると、進行中の復元が中断される可能性があります。",
               "清理并重启 Configurator":"キャッシュを消去して Configurator を再起動","仅重新打开 Configurator":"Configurator を開き直すだけ",
               "保留缓存和用户数据":"キャッシュとユーザーデータを保持","清理并重启":"消去して再起動","重新打开":"開き直す",
               "取消":"キャンセル","分步结果":"ステップ結果","成功":"成功","失败":"失敗","可恢复副本：":"復元可能なコピー：",
               "本次将清理以下已核实的 Caches 路径：":"以下の確認済みキャッシュパスを削除します：",
               "本次默认清理以下已核实的 Caches 路径（若存在）：":"以下の確認済みキャッシュパスを存在する場合に削除します：",
               "Application Support 中的用户数据默认保留。":"Application Support のユーザーデータは既定で保持されます。",
               "同时重置 Application Support（将先保留可恢复副本）":"Application Support もリセットする（事前に復元可能なコピーを保存）"],
        "ko": ["重置 Apple Configurator":"Apple Configurator 재설정",
               "深度清理并重启 Configurator":"Configurator 정밀 정리 및 재시작",
               "完整执行旧版重置：退出、清理 Caches 和 Application Support、重置 USB，然后重新打开并置顶。":"이전 버전 절차를 그대로 실행합니다: 종료, Caches 및 Application Support 정리, USB 초기화 후 다시 열고 앞으로 가져옵니다.",
               "默认选择深度清理并重启；修改设置本身不会执行操作。":"기본값은 정밀 정리 및 재시작입니다. 설정 변경만으로는 실행되지 않습니다.",
               "这里操作的是本机上的 Apple Configurator 软件，不是左侧对目标设备的「重启设备」。进程存在并不表示正在刷机，也不表示软件空闲。":"이 작업은 왼쪽의 대상 기기를 재시동하는 것이 아니라 이 Mac의 Apple Configurator 앱을 대상으로 합니다. 프로세스가 실행 중이라는 사실만으로 복원이 진행 중이거나 앱이 유휴 상태라고 판단할 수는 없습니다.",
               "重新启动 Configurator 可能中断正在进行的刷机":"Configurator를 재시동하면 진행 중인 복원이 중단될 수 있습니다.",
               "清理并重启 Configurator":"캐시 정리 후 Configurator 재시동","仅重新打开 Configurator":"Configurator만 다시 열기",
               "保留缓存和用户数据":"캐시와 사용자 데이터 유지","清理并重启":"정리 후 재시동","重新打开":"다시 열기",
               "取消":"취소","分步结果":"단계 결과","成功":"성공","失败":"실패","可恢复副本：":"복구 가능한 사본: ",
               "本次将清理以下已核实的 Caches 路径：":"이번에 정리할 확인된 캐시 경로:",
               "本次默认清理以下已核实的 Caches 路径（若存在）：":"이번에 기본적으로 정리할 확인된 캐시 경로(있는 경우):",
               "Application Support 中的用户数据默认保留。":"Application Support의 사용자 데이터는 기본적으로 유지됩니다.",
               "同时重置 Application Support（将先保留可恢复副本）":"Application Support도 재설정(먼저 복구 가능한 사본 보관)"]
    ]


    private static let settingsFix: [String: [String: String]] = [
        "en": ["界面语言":"Interface Language","语言":"Language","跟随系统":"Follow System","模型校准":"Model Calibration",
               "端口 ID":"Port ID","显示名":"Display Name","方向":"Side","启用预览过滤":"Enable Preview Filter","预览范围":"Preview Scope",
               "完整原始":"Full Raw","当前设备":"Current Device","公共/未归属":"Public / Unassigned",
               "仅清理已存在的 Caches；Application Support 默认保留。":"Cleans existing Caches only; Application Support is kept by default.",
               "选择后立即保存；修改设置本身不会执行操作。":"Saves immediately; changing this setting does not execute anything.",
               "正在执行…":"Running…",
               "端口校准":"Port Calibration","校准与位置图":"Calibration & Location Map","日志预览过滤":"Log Preview Filter",
               "关于软件":"About Software","只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"Display only. Port selection, device state, DFU, restart, recovery sequence, and capture are unchanged.",
               "需要安装 Helper":"Install Helper Required","稍后":"Later"],
        "zh-Hant": ["界面语言":"介面語言","语言":"語言","跟随系统":"跟隨系統","模型校准":"機型校準","端口校准":"連接埠校準",
               "仅清理已存在的 Caches；Application Support 默认保留。":"僅清理已存在的 Caches；Application Support 預設保留。",
               "选择后立即保存；修改设置本身不会执行操作。":"選擇後立即儲存；修改設定本身不會執行操作。",
               "正在执行…":"正在執行…",
               "端口 ID":"連接埠 ID","显示名":"顯示名稱","方向":"方向","启用预览过滤":"啟用預覽篩選","预览范围":"預覽範圍",
               "完整原始":"完整原始","当前设备":"目前裝置","公共/未归属":"公共/未歸屬",
               "校准与位置图":"校準與位置圖","日志预览过滤":"日誌預覽篩選","关于软件":"關於軟體",
               "需要安装 Helper":"需要安裝 Helper","稍后":"稍後",
               "只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"只改變介面顯示，不會改變連接埠選擇、裝置狀態、DFU、重新啟動、恢復序列或擷取。"],
        "ja": ["界面语言":"表示言語","语言":"言語","跟随系统":"システムに合わせる","模型校准":"モデル校正","端口校准":"ポート校正",
               "仅清理已存在的 Caches；Application Support 默认保留。":"既存の Caches のみを清理します。Application Support は既定で保持されます。",
               "选择后立即保存；修改设置本身不会执行操作。":"選択するとすぐに保存されます。設定変更自体は操作を実行しません。",
               "正在执行…":"実行中…",
               "端口 ID":"ポート ID","显示名":"表示名","方向":"方向","启用预览过滤":"プレビュー フィルターを有効化","预览范围":"プレビュー範囲",
               "完整原始":"完全な生ログ","当前设备":"現在のデバイス","公共/未归属":"共通/未割り当て",
               "校准与位置图":"校正と位置図","日志预览过滤":"ログプレビュー フィルター","关于软件":"ソフトウェアについて",
               "需要安装 Helper":"Helper のインストールが必要","稍后":"後で",
               "只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"表示のみを変更し、ポート選択、デバイス状態、DFU、再起動、復元、収集には影響しません。"],
        "ko": ["界面语言":"인터페이스 언어","语言":"언어","跟随系统":"시스템 설정 따르기","模型校准":"모델 보정","端口校准":"포트 보정",
               "仅清理已存在的 Caches；Application Support 默认保留。":"기존 Caches만 정리합니다. Application Support는 기본적으로 유지됩니다.",
               "选择后立即保存；修改设置本身不会执行操作。":"선택 즉시 저장됩니다. 설정 변경 자체는 작업을 실행하지 않습니다.",
               "正在执行…":"실행 중…",
               "端口 ID":"포트 ID","显示名":"표시 이름","方向":"방향","启用预览过滤":"미리보기 필터 활성화","预览范围":"미리보기 범위",
               "完整原始":"전체 원본","当前设备":"현재 기기","公共/未归属":"공용/미할당",
               "校准与位置图":"보정 및 위치 지도","日志预览过滤":"로그 미리보기 필터","关于软件":"소프트웨어 정보",
               "需要安装 Helper":"Helper 설치 필요","稍后":"나중에",
               "只改变界面显示，不会改变端口选择、设备状态、DFU、重启、恢复序列或采集。":"표시만 변경하며 포트 선택, 기기 상태, DFU, 재시작, 복구, 수집에는 영향을 주지 않습니다."]
    ]

    private static let batch1: [String: [String: String]] = [
        "en": [
            "未识别到主机 AppleHPM 端口": "No host AppleHPM port detected",
            "插入": "Insert", "检测变化": "Detect Change",
            "确认已移除": "Confirm Removed", "重新读回": "Read Back",
            "添加端口": "Add Port", "布局名（可选）": "Layout name (optional)"
        ],
        "zh-Hant": [
            "未识别到主机 AppleHPM 端口": "未識別到主機 AppleHPM 連接埠",
            "插入": "插入", "检测变化": "偵測變化",
            "确认已移除": "確認已移除", "重新读回": "重新讀回",
            "添加端口": "新增連接埠", "布局名（可选）": "版面名稱（選填）"
        ],
        "ja": [
            "未识别到主机 AppleHPM 端口": "ホスト AppleHPM ポートが見つかりません",
            "插入": "挿入", "检测变化": "変化を検出",
            "确认已移除": "取り外しを確認", "重新读回": "再読み込み",
            "添加端口": "ポートを追加", "布局名（可选）": "レイアウト名（任意）"
        ],
        "ko": [
            "未识别到主机 AppleHPM 端口": "호스트 AppleHPM 포트를 찾지 못했습니다",
            "插入": "삽입", "检测变化": "변화 감지",
            "确认已移除": "제거 확인", "重新读回": "다시 읽기",
            "添加端口": "포트 추가", "布局名（可选）": "레이아웃 이름(선택)"
        ]
    ]

    private static let moduleC: [String: [String: String]] = [
        "en": [
            "模型校准":"Model Calibration","布局槽位":"Layout slots","添加主机模型":"Add Host Model",
            "编辑自定义布局":"Edit Custom Layout","按槽位校准":"Calibrate by Slot",
            "全部槽位已完成":"All slots complete","确认映射":"Confirm Mapping","检测变化":"Detect Change",
            "采基线":"Capture Baseline","移除":"Remove","添加槽位":"Add Slot","保存端口校准":"Save Port Calibration",
            "无效输入":"Invalid input","校验失败":"Validation failed","校准完成":"Calibration complete",
            "候选端口：":"Candidate port: ","当前槽位：":"Current slot: ","生效记录：":"Active record: ",
            "实际采用：":"In use: ","只添加机型标识":"Adds a model identifier only"
        ],
        "zh-Hant": [
            "模型校准":"機型校準","布局槽位":"版面槽位","添加主机模型":"新增主機機型",
            "编辑自定义布局":"編輯自訂版面","按槽位校准":"依槽位校準","全部槽位已完成":"所有槽位已完成",
            "确认映射":"確認映射","检测变化":"偵測變化","采基线":"採基準","移除":"移除",
            "添加槽位":"新增槽位","保存端口校准":"儲存連接埠校準","无效输入":"無效輸入",
            "校验失败":"驗證失敗","校准完成":"校準完成"
        ],
        "ja": [
            "模型校准":"モデル校正","布局槽位":"レイアウトスロット","添加主机模型":"ホストモデルを追加",
            "编辑自定义布局":"カスタムレイアウトを編集","按槽位校准":"スロットごとに校正",
            "全部槽位已完成":"すべてのスロット完了","确认映射":"マッピングを確認","检测变化":"変化を検出",
            "采基线":"ベースライン取得","移除":"削除","添加槽位":"スロットを追加",
            "保存端口校准":"ポート校正を保存","无效输入":"無効な入力","校验失败":"検証失敗",
            "校准完成":"校正完了"
        ],
        "ko": [
            "模型校准":"모델 보정","布局槽位":"레이아웃 슬롯","添加主机模型":"호스트 모델 추가",
            "编辑自定义布局":"사용자 레이아웃 편집","按槽位校准":"슬롯별 보정",
            "全部槽位已完成":"모든 슬롯 완료","确认映射":"매핑 확인","检测变化":"변화 감지",
            "采基线":"기준선 캡처","移除":"제거","添加槽位":"슬롯 추가",
            "保存端口校准":"포트 보정 저장","无效输入":"잘못된 입력","校验失败":"검증 실패",
            "校准完成":"보정 완료"
        ]
    ]

    private static let moduleB: [String: [String: String]] = [
        "en": [
            "未检测": "Not checked", "未安装": "Not installed", "未配置": "Not configured",
            "重新检测": "Check Again", "安装 Helper": "Install Helper", "修复 Helper": "Repair Helper",
            "升级 Helper": "Upgrade Helper", "卸载 Helper…": "Uninstall Helper…",
            "其他管理…": "Other Management…", "运行中": "Running", "已停止": "Stopped",
            "管理命令已完成。": "Management command completed.",
            "已有管理操作进行中。": "A management operation is already running.",
            "当前状态不提供该管理动作。": "This action is not available in the current state.",
            "这些检查只用于展示和管理入口，不会作为发送 DFU / 重启的新门槛。基线已有的 Helper 连接方式保持不变。": "These checks are for display and management only; they are not a new gate for DFU or restart."
        ],
        "zh-Hant": [
            "未检测": "未檢測", "未安裝": "未安裝", "未配置": "未設定",
            "重新检测": "重新檢測", "安装 Helper": "安裝 Helper", "修复 Helper": "修復 Helper",
            "升级 Helper": "升級 Helper", "卸载 Helper…": "解除安裝 Helper…",
            "其他管理…": "其他管理…", "运行中": "執行中", "已停止": "已停止",
            "管理命令已完成。": "管理命令已完成。",
            "已有管理操作进行中。": "已有管理操作進行中。",
            "当前状态不提供该管理动作。": "目前狀態不提供該管理動作。",
            "这些检查只用于展示和管理入口，不会作为发送 DFU / 重启的新门槛。基线已有的 Helper 连接方式保持不变。": "這些檢查僅用於顯示與管理入口，不會成為傳送 DFU / 重新啟動的新門檻。"
        ],
        "ja": [
            "未检测": "未確認", "未安装": "未インストール", "未配置": "未設定",
            "重新检测": "再確認", "安装 Helper": "Helper をインストール", "修复 Helper": "Helper を修復",
            "升级 Helper": "Helper をアップグレード", "卸载 Helper…": "Helper をアンインストール…",
            "其他管理…": "その他の管理…", "运行中": "実行中", "已停止": "停止",
            "管理命令已完成。": "管理コマンドが完了しました。",
            "已有管理操作进行中。": "別の管理操作を実行中です。",
            "当前状态不提供该管理动作。": "現在の状態ではこの操作を実行できません。",
            "这些检查只用于展示和管理入口，不会作为发送 DFU / 重启的新门槛。基线已有的 Helper 连接方式保持不变。": "この確認は表示と管理のみに使用され、DFU / 再起動の新しい条件にはなりません。"
        ],
        "ko": [
            "未检测": "확인 안 됨", "未安装": "설치 안 됨", "未配置": "구성 안 됨",
            "重新检测": "다시 확인", "安装 Helper": "Helper 설치", "修复 Helper": "Helper 복구",
            "升级 Helper": "Helper 업그레이드", "卸载 Helper…": "Helper 제거…",
            "其他管理…": "기타 관리…", "运行中": "실행 중", "已停止": "중지됨",
            "管理命令已完成。": "관리 명령이 완료되었습니다.",
            "已有管理操作进行中。": "이미 관리 작업이 진행 중입니다.",
            "当前状态不提供该管理动作。": "현재 상태에서는 이 작업을 사용할 수 없습니다.",
            "这些检查只用于展示和管理入口，不会作为发送 DFU / 重启的新门槛。基线已有的 Helper 连接方式保持不变。": "이 검사는 표시와 관리용이며 DFU/재시작의 새로운 조건이 아닙니다."
        ]
    ]

    private static let moduleA: [String: [String: String]] = [
        "en": [
            "最近连接变化": "Recent connection changes",
            "本次打开后暂无连接变化": "No connection changes since launch",
            "连接路径": "Connection path",
            "端口控制器": "Port controller", "控制器端口": "Controller port",
            "当前链路": "Current link", "当前协议": "Current protocol",
            "线材与能力": "Cable & capability", "线材标识": "Cable identity",
            "线材/端口能力": "Cable/port capability", "USB 超速活动": "USB SuperSpeed active",
            "已连接": "Connected", "无设备": "No device", "未识别设备": "Unidentified device",
            "重连耗时：": "Reconnect time: ", "收起": "Collapse", "展开": "Expand",
            "当前没有额外的连接路径信息": "No additional connection path details",
            "当前未识别到设备，没有可展示的连接路径": "No device identified; no connection path to show",
            "操作目标：": "Operation target: ", "端口详情": "Port details",
            "设备身份暂未读取": "Device identity not read yet",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "Port controller connected; USB/Configurator target identity not read",
            "已配置传输，观察": "transports provisioned (observed)",
            "（已配置传输，观察）": " (transports provisioned, observed)"
        ],
        "zh-Hant": [
            "最近连接变化": "最近連接變化", "本次打开后暂无连接变化": "本次開啟後暫無連接變化",
            "连接路径": "連接路徑", "端口控制器": "連接埠控制器", "控制器端口": "控制器連接埠",
            "当前链路": "目前鏈路", "当前协议": "目前協議", "线材与能力": "線材與能力",
            "线材标识": "線材標識", "线材/端口能力": "線材/連接埠能力", "USB 超速活动": "USB 超速活動",
            "已连接": "已連接", "无设备": "無裝置", "未识别设备": "未識別裝置",
            "重连耗时：": "重連耗時：", "收起": "收合", "展开": "展開",
            "操作目标：": "操作目標：", "端口详情": "連接埠詳情",
            "设备身份暂未读取": "裝置身分尚未讀取",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "連接埠控制器已確認連接；USB/Configurator 目標身分尚未讀取"
        ],
        "ja": [
            "最近连接变化": "最近の接続変化", "本次打开后暂无连接变化": "起動後の接続変化はありません",
            "连接路径": "接続経路", "端口控制器": "ポートコントローラ", "控制器端口": "コントローラポート",
            "当前链路": "現在のリンク", "当前协议": "現在のプロトコル", "线材与能力": "ケーブルと機能",
            "线材标识": "ケーブル識別", "线材/端口能力": "ケーブル/ポート機能", "USB 超速活动": "USB SuperSpeed 動作",
            "已连接": "接続済み", "无设备": "デバイスなし", "未识别设备": "未認識デバイス",
            "重连耗时：": "再接続時間：", "收起": "折りたたむ", "展开": "展開",
            "操作目标：": "操作対象：", "端口详情": "ポート詳細",
            "设备身份暂未读取": "デバイス情報は未取得です",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "ポートコントローラは接続済み。USB/Configurator のターゲット情報は未取得です"
        ],
        "ko": [
            "最近连接变化": "최근 연결 변화", "本次打开后暂无连接变化": "앱 실행 후 연결 변화 없음",
            "连接路径": "연결 경로", "端口控制器": "포트 컨트롤러", "控制器端口": "컨트롤러 포트",
            "当前链路": "현재 링크", "当前协议": "현재 프로토콜", "线材与能力": "케이블 및 기능",
            "线材标识": "케이블 식별", "线材/端口能力": "케이블/포트 기능", "USB 超速活动": "USB SuperSpeed 동작",
            "已连接": "연결됨", "无设备": "기기 없음", "未识别设备": "인식되지 않은 기기",
            "重连耗时：": "재연결 시간: ", "收起": "접기", "展开": "펼치기",
            "操作目标：": "작업 대상: ", "端口详情": "포트 세부 정보",
            "设备身份暂未读取": "기기 정보를 아직 읽지 못했습니다",
            "端口控制器已确认连接；USB/Configurator 目标身份暂未读取": "포트 컨트롤러는 연결됨. USB/Configurator 대상 정보는 아직 없음"
        ]
    ]

    static func yesNo(_ value: Bool) -> String {
        switch code() {
        case "zh-Hant": return value ? "是" : "否"
        case "ja": return value ? "はい" : "いいえ"
        case "ko": return value ? "예" : "아니요"
        case "en": return value ? "Yes" : "No"
        default: return value ? "是" : "否"
        }
    }

    /// R11.29: intentionally short so a single-line label can never end in an
    /// ellipsis. The port name is already shown by the surrounding title and the
    /// left rail selection, so it is no longer repeated here.
    static func readyPortDetail(_ port: String) -> String {
        _ = port
        switch code() {
        case "zh-Hant": return "就緒 · 目標連接埠已鎖定"
        case "en": return "Ready · target port locked"
        case "ja": return "準備完了 · 対象ポートを固定"
        case "ko": return "준비됨 · 대상 포트 고정"
        default: return "就绪 · 目标端口已锁定"
        }
    }

    static func hostModelSummary(host: String, layout: String) -> String {
        let localLayout: String
        switch code() {
        case "en": localLayout = layout.replacingOccurrences(of: "英寸", with: "-inch")
        case "zh-Hant": localLayout = layout.replacingOccurrences(of: "英寸", with: " 吋")
        case "ja": localLayout = layout.replacingOccurrences(of: "英寸", with: "インチ")
        case "ko": localLayout = layout.replacingOccurrences(of: "英寸", with: "형")
        default: localLayout = layout
        }
        switch code() {
        case "zh-Hant": return "主機 \(host) · 內建 \(localLayout)"
        case "en": return "Host \(host) · Built-in \(localLayout)"
        case "ja": return "ホスト \(host) · 内蔵 \(localLayout)"
        case "ko": return "호스트 \(host) · 내장 \(localLayout)"
        default: return "主机 \(host) · 内置 \(localLayout)"
        }
    }


    static func helperMacOSVersion(_ raw: String) -> String {
        switch code() {
        case "en":
            return raw.replacingOccurrences(of: "版本 ", with: "Version ")
                .replacingOccurrences(of: "（版号 ", with: " (Build ")
                .replacingOccurrences(of: "）", with: ")")
        case "zh-Hant": return raw.replacingOccurrences(of: "版号", with: "版號")
        case "ja": return raw.replacingOccurrences(of: "版本 ", with: "バージョン ")
        case "ko": return raw.replacingOccurrences(of: "版本 ", with: "버전 ")
                .replacingOccurrences(of: "版号", with: "빌드")
        default: return raw
        }
    }

    static func helperCompatibility(minOS: String) -> String {
        switch code() {
        case "en": return "App declares minOS \(minOS). Actual compatibility depends on whether macOS can load the component; this field shows declared compatibility information only."
        case "zh-Hant": return "App 宣告 minOS \(minOS)；實際相容性取決於 macOS 能否載入元件，此欄僅顯示宣告資訊。"
        case "ja": return "App の宣言 minOS \(minOS)。実際の互換性は macOS がコンポーネントを読み込めるかで決まり、この欄は宣言情報のみを表示します。"
        case "ko": return "App 선언 minOS \(minOS). 실제 호환성은 macOS가 구성 요소를 로드할 수 있는지에 따라 결정되며, 이 필드는 선언 정보만 표시합니다."
        default: return "App 声明 minOS \(minOS)；实际兼容性取决于 macOS 能否加载组件，此处仅展示声明信息。"
        }
    }


    static func logPreviewCaption() -> String {
        switch code() {
        case "en": return "Preview only · Used for one-Mac restore logs · Saved logs always remain complete raw logs"
        case "zh-Hant": return "僅影響預覽 · 單機刷機時使用 · 儲存始終為完整原始日誌"
        case "ja": return "プレビューのみ · 単一 Mac の復元ログで使用 · 保存ログは常に完全な生ログです"
        case "ko": return "미리보기 전용 · 단일 Mac 복원 로그에 사용 · 저장 로그는 항상 전체 원본 로그입니다"
        default: return "仅影响预览 · 单机刷机时使用 · 保存始终为完整原始日志"
        }
    }

    static func builtInStatus(host: String, layout rawLayout: String, partial: Bool, skipped: String) -> String {
        let layout: String
        switch code() {
        case "zh-Hant": layout = rawLayout.replacingOccurrences(of: "英寸", with: " 吋")
        case "ja": layout = rawLayout.replacingOccurrences(of: "英寸", with: "インチ")
        case "ko": layout = rawLayout.replacingOccurrences(of: "英寸", with: "인치")
        default: layout = rawLayout
        }
        let suffix: String
        if partial {
            switch code() {
            case "en": suffix = " (partial calibration; skipped \(skipped))"
            case "zh-Hant": suffix = "（部分校準；跳過 \(skipped)）"
            case "ja": suffix = "（部分校正、\(skipped) をスキップ）"
            case "ko": suffix = " (부분 보정, \(skipped) 건너뜀)"
            default: suffix = "（部分校准；跳过 \(skipped)）"
            }
        } else { suffix = "" }
        switch code() {
        case "en": return "Host \(host) · Built-in \(layout)\(suffix)"
        case "zh-Hant": return "主機 \(host) · 內建 \(layout)\(suffix)"
        case "ja": return "ホスト \(host) · 内蔵 \(layout)\(suffix)"
        case "ko": return "호스트 \(host) · 내장 \(layout)\(suffix)"
        default: return "主机 \(host) · 内置 \(layout)\(suffix)"
        }
    }

    static func hostCalibrationStatus(_ kind: String, host: String) -> String {
        switch (code(), kind) {
        case ("en", "exact"): return "Host \(host) · Model precisely calibrated"
        case ("en", "shared"): return "Host \(host) · Not precisely calibrated (confirmed shared layout)"
        case ("en", "reuse"): return "Host \(host) · Not precisely calibrated (same-mold layout)"
        case ("en", "unidentified"): return "Host model unidentified · Not calibrated"
        case ("en", "uncalibrated"): return "Host \(host) · Not calibrated"
        case ("zh-Hans", "exact"): return "主机 \(host) · 机型已精确校准"
        case ("zh-Hans", "shared"): return "主机 \(host) · 未精确校准（沿用已确认共享布局）"
        case ("zh-Hans", "reuse"): return "主机 \(host) · 未精确校准（沿用同模具布局）"
        case ("zh-Hans", "unidentified"): return "主机机型未识别 · 未校准"
        case ("zh-Hans", "uncalibrated"): return "主机 \(host) · 未校准"
        case ("zh-Hant", "exact"): return "主機 \(host) · 機型已精確校準"
        case ("zh-Hant", "shared"): return "主機 \(host) · 未精確校準（沿用已確認共享佈局）"
        case ("zh-Hant", "reuse"): return "主機 \(host) · 未精確校準（沿用同模具佈局）"
        case ("zh-Hant", "unidentified"): return "主機機型未識別 · 未校準"
        case ("zh-Hant", "uncalibrated"): return "主機 \(host) · 未校準"
        case ("ja", "exact"): return "ホスト \(host) · 機種は正確に校正済み"
        case ("ja", "shared"): return "ホスト \(host) · 正確な校正なし（確認済み共有レイアウトを使用）"
        case ("ja", "reuse"): return "ホスト \(host) · 正確な校正なし（同一金型レイアウトを使用）"
        case ("ja", "unidentified"): return "ホスト機種未識別 · 未校正"
        case ("ja", "uncalibrated"): return "ホスト \(host) · 未校正"
        case ("ko", "exact"): return "호스트 \(host) · 기종 정밀 보정 완료"
        case ("ko", "shared"): return "호스트 \(host) · 정밀 보정 안 됨(확인된 공유 레이아웃 사용)"
        case ("ko", "reuse"): return "호스트 \(host) · 정밀 보정 안 됨(동일 금형 레이아웃 사용)"
        case ("ko", "unidentified"): return "호스트 기종 미확인 · 보정 안 됨"
        case ("ko", "uncalibrated"): return "호스트 \(host) · 보정 안 됨"
        default: return "主机 \(host) · 未校准"
        }
    }


    static func faceLabel(_ face: String) -> String {
        switch (code(), face) {
        case ("en", "LEFT"): return "Left"
        case ("en", "RIGHT"): return "Right"
        case ("en", "FRONT"): return "Front"
        case ("en", "REAR"): return "Rear"
        case ("zh-Hant", "LEFT"): return "左側"
        case ("zh-Hant", "RIGHT"): return "右側"
        case ("zh-Hant", "FRONT"): return "正面"
        case ("zh-Hant", "REAR"): return "背面"
        case ("ja", "LEFT"): return "左"
        case ("ja", "RIGHT"): return "右"
        case ("ja", "FRONT"): return "前面"
        case ("ja", "REAR"): return "背面"
        case ("ko", "LEFT"): return "왼쪽"
        case ("ko", "RIGHT"): return "오른쪽"
        case ("ko", "FRONT"): return "앞면"
        case ("ko", "REAR"): return "뒷면"
        case (_, "LEFT"): return "左侧"
        case (_, "RIGHT"): return "右侧"
        case (_, "FRONT"): return "正面"
        case (_, "REAR"): return "背面"
        default: return face
        }
    }


    static func legacyRIDNote(_ count: Int) -> String {
        switch code() {
        case "en": return "Detected \(count) legacy RID-only custom entries; built-in slots take precedence and old rows are not deleted. Recalibrate by controller/PortNumber if they conflict."
        case "zh-Hant": return "偵測到 \(count) 筆舊式 RID-only 自訂資料；內建槽位優先，舊資料未刪除；如有衝突可依 controller/PortNumber 重新校準。"
        case "ja": return "\(count) 件の旧式 RID-only カスタム行を検出しました。内蔵スロットを優先し、旧行は削除していません。競合する場合は controller/PortNumber で再校正してください。"
        case "ko": return "레거시 RID-only 사용자 항목 \(count)개를 발견했습니다. 내장 슬롯을 우선하며 이전 행은 삭제하지 않았습니다. 충돌 시 controller/PortNumber로 다시 보정하세요."
        default: return "检测到旧式 RID-only 自定义行 \(count) 条；内置槽位优先，旧行未删除；如冲突可按 controller/PortNumber 重新校准。"
        }
    }

    static func unmatchedPortsNote(_ rids: String) -> String {
        switch code() {
        case "en": return "Unmatched ports are listed in details only: \(rids); not selected by default."
        case "zh-Hant": return "未匹配連接埠只列在詳情：\(rids)；不預設選取。"
        case "ja": return "未一致ポートは詳細にのみ表示されます：\(rids)。既定では選択されません。"
        case "ko": return "일치하지 않는 포트는 세부 정보에만 표시됩니다: \(rids). 기본적으로 선택되지 않습니다."
        default: return "未匹配端口只列在详情：\(rids)；不默认选中。"
        }
    }


    static func installAlertTitle() -> String {
        switch code() {
        case "zh-Hant": return "需要安裝 Helper"
        case "en": return "Install Helper Required"
        case "ja": return "Helper のインストールが必要"
        case "ko": return "Helper 설치 필요"
        default: return "需要安装 Helper"
        }
    }
    static func installAlertMessage() -> String {
        switch code() {
        case "zh-Hant": return "安裝 Helper 需要 macOS 管理員授權。按一下「授權安裝」，然後在系統授權視窗中輸入密碼即可；只需按一次。"
        case "en": return "Installing the Helper requires macOS administrator authorization. Click “Authorize Install” once, then enter your password in the system authorization dialog."
        case "ja": return "Helper のインストールには macOS の管理者認証が必要です。「インストールを承認」を一度だけクリックし、システムの認証ダイアログでパスワードを入力してください。"
        case "ko": return "Helper를 설치하려면 macOS 관리자 인증이 필요합니다. ‘설치 승인’을 한 번만 클릭한 다음 시스템 인증 창에 암호를 입력하세요."
        default: return "安装 Helper 需要 macOS 管理员授权。点击“授权安装”后，在系统授权窗口输入密码即可；只需点击一次。"
        }
    }
    static func installAlertButton() -> String {
        switch code() {
        case "zh-Hant": return "授權安裝"
        case "en": return "Authorize Install"
        case "ja": return "インストールを承認"
        case "ko": return "설치 승인"
        default: return "授权安装"
        }
    }


    static func wizardCurrentSlot(face: String, slotID: String) -> String {
        switch code() {
        case "en": return "Current slot: \(slotID) (\(faceLabel(face)))"
        case "zh-Hant": return "目前槽位：\(slotID)（\(faceLabel(face))）"
        case "ja": return "現在のスロット：\(slotID)（\(faceLabel(face))）"
        case "ko": return "현재 슬롯: \(slotID)(\(faceLabel(face)))"
        default: return "当前槽位：\(slotID)（\(faceLabel(face))）"
        }
    }


    static func portRowTitle(label: String, status: String) -> String {
        let knownLabels: [String: String]
        switch code() {
        case "en": knownLabels = ["左侧上方": "Upper Left", "左侧下方": "Lower Left", "右侧": "Right", "左侧": "Left"]
        case "zh-Hant": knownLabels = ["左侧上方": "左側上方", "左侧下方": "左側下方", "右侧": "右側", "左侧": "左側"]
        case "ja": knownLabels = ["左侧上方": "左上", "左侧下方": "左下", "右侧": "右側", "左侧": "左"]
        case "ko": knownLabels = ["左侧上方": "왼쪽 위", "左侧下方": "왼쪽 아래", "右侧": "오른쪽", "左侧": "왼쪽"]
        default: return "\(label) · \(status)"
        }
        let localizedLabel = knownLabels[label] ?? label
        let localizedStatus: String
        switch (code(), status) {
        case ("en", "已连接"): localizedStatus = "Connected"
        case ("en", "未识别设备"): localizedStatus = "Unidentified device"
        case ("zh-Hant", "已连接"): localizedStatus = "已連接"
        case ("zh-Hant", "未识别设备"): localizedStatus = "未識別裝置"
        case ("ja", "已连接"): localizedStatus = "接続済み"
        case ("ja", "未识别设备"): localizedStatus = "未認識デバイス"
        case ("ko", "已连接"): localizedStatus = "연결됨"
        case ("ko", "未识别设备"): localizedStatus = "인식되지 않은 기기"
        default: localizedStatus = status
        }
        return "\(localizedLabel) · \(localizedStatus)"
    }


    static func localizedPortName(_ name: String) -> String {
        let map: [String: String]
        switch code() {
        case "en": map = ["左侧上方":"Upper Left","左侧下方":"Lower Left","右侧":"Right","左侧":"Left"]
        case "zh-Hant": map = ["左侧上方":"左側上方","左侧下方":"左側下方","右侧":"右側","左侧":"左側"]
        case "ja": map = ["左侧上方":"左上","左侧下方":"左下","右侧":"右側","左侧":"左"]
        case "ko": map = ["左侧上方":"왼쪽 위","左侧下方":"왼쪽 아래","右侧":"오른쪽","左侧":"왼쪽"]
        default: return name
        }
        return map[name] ?? name
    }


    static func duration(seconds total: Int) -> String {
        let t = max(0, total)
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        switch code() {
        case "en":
            if h > 0 { return "\(h)h " + String(format: "%02dm %02ds", m, sec) }
            if m > 0 { return "\(m)m " + String(format: "%02ds", sec) }
            return "\(sec)s"
        case "zh-Hant":
            if h > 0 { return "\(h)小時" + String(format: "%02d分%02d秒", m, sec) }
            if m > 0 { return "\(m)分" + String(format: "%02d秒", sec) }
            return "\(sec)秒"
        case "ja":
            if h > 0 { return "\(h)時間" + String(format: "%02d分%02d秒", m, sec) }
            if m > 0 { return "\(m)分" + String(format: "%02d秒", sec) }
            return "\(sec)秒"
        case "ko":
            if h > 0 { return "\(h)시간 " + String(format: "%02d분 %02d초", m, sec) }
            if m > 0 { return "\(m)분 " + String(format: "%02d초", sec) }
            return "\(sec)초"
        default:
            if h > 0 { return "\(h)小时" + String(format: "%02d分%02d秒", m, sec) }
            if m > 0 { return "\(m)分" + String(format: "%02d秒", sec) }
            return "\(sec)秒"
        }
    }

    private static let restoreFix: [String: [String: String]] = [
        "en": [
            "固件与恢复": "Firmware & Restore",
            "Restore 目标": "Restore target",
            "本地 IPSW": "Local IPSW",
            "确认擦除数据并恢复…": "Confirm erase and restore…",
            "当前任务": "Current task",
            "整体进度：未知": "Overall progress: Unknown",
            "暂无恢复任务": "No restore task",
            "请求取消恢复": "Request restore cancellation",
            "强制结束无响应进程…": "Force-stop unresponsive process…",
            "打开本次原始日志目录": "Open raw output folder",
            "确认抹除并恢复？": "Erase and restore?",
            "抹除并恢复": "Erase and restore",
            "固件库": "Firmware Library",
            "刷新固件库": "Refresh Firmware Library",
            "恢复自动推荐": "Restore Automatic Recommendation",
            "校验完整 IPSW SHA-256…": "Verify Complete IPSW SHA-256…",
            "未选择固件来源": "No firmware source selected",
            "系统自动推荐": "Automatic system recommendation",
            "用户手动选择": "User manual selection",
            "已验证恢复记录": "Verified restore record",
            "用户显式默认": "Explicit user default",
            "本地元数据推断": "Local metadata inference",
            "需人工确认": "Manual confirmation required",
            "可用": "Available",
            "文件丢失": "File missing",
            "重定位有歧义": "Ambiguous relocation",
            "无效": "Invalid",
            "无法读取": "Unreadable",
            "iCloud 未下载": "iCloud item not downloaded",
            "已确认 DFU，可继续准备 Restore": "DFU confirmed. Continue preparing Restore",
            "操作端口：": "Port: ",
            "目标已选中；请选择本地 IPSW。": "Target selected; choose a local IPSW.",
            "准备此目标": "Prepare this target",
            "该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。": "DFU was confirmed on this physical port, but no unique Restore target is available yet. Wait for observation refresh.",
            "关闭提示": "Dismiss",
            "端口身份待确认": "Port identity pending confirmation",
            "用户手动选择的 IPSW；后台刷新不得覆盖。": "User-selected IPSW; background refresh must not replace it.",
            "同一机型最近一次通过原生 2.0.0 验证链确认成功的 IPSW。": "The most recent IPSW recorded as successful by the native 2.0.0 verification chain for the same model family.",
            "同一机型显式设置的机型默认固件。": "The explicitly configured model-default firmware.",
            "用户显式设置的全局默认固件。": "The explicitly configured global-default firmware.",
            "兼容候选优先，其次按分段数值 ProductVersion 与 Build 降序选择；仅基于本地元数据推断。": "Compatible candidates are preferred, then segmented numeric ProductVersion and Build descending. This is inferred from local metadata only.",
            "机型身份未知；仅预选用户显式设置的全局默认固件，需人工确认。": "The model family is unknown. Only an explicit global-default firmware is preselected, with manual confirmation required.",
        ],
        "zh-Hant": [
            "固件与恢复": "韌體與恢復",
            "Restore 目标": "Restore 目標",
            "本地 IPSW": "本機 IPSW",
            "确认擦除数据并恢复…": "確認清除資料並恢復…",
            "当前任务": "目前任務",
            "整体进度：未知": "整體進度：未知",
            "暂无恢复任务": "尚無恢復任務",
            "请求取消恢复": "要求取消恢復",
            "强制结束无响应进程…": "強制結束無回應程序…",
            "打开本次原始日志目录": "開啟本次原始日誌資料夾",
            "确认抹除并恢复？": "確認清除並恢復？",
            "抹除并恢复": "清除並恢復",
            "固件库": "韌體庫",
            "刷新固件库": "重新整理韌體庫",
            "恢复自动推荐": "恢復自動推薦",
            "校验完整 IPSW SHA-256…": "驗證完整 IPSW SHA-256…",
            "未选择固件来源": "尚未選擇韌體來源",
            "系统自动推荐": "系統自動推薦",
            "用户手动选择": "使用者手動選擇",
            "已验证恢复记录": "已驗證恢復記錄",
            "用户显式默认": "使用者明確預設",
            "本地元数据推断": "本機中繼資料推斷",
            "需人工确认": "需要人工確認",
            "可用": "可用",
            "文件丢失": "檔案遺失",
            "重定位有歧义": "重新定位有歧義",
            "无效": "無效",
            "无法读取": "無法讀取",
            "iCloud 未下载": "iCloud 項目尚未下載",
            "已确认 DFU，可继续准备 Restore": "已確認 DFU，可繼續準備 Restore",
            "操作端口：": "操作連接埠：",
            "目标已选中；请选择本地 IPSW。": "目標已選取；請選擇本機 IPSW。",
            "准备此目标": "準備此目標",
            "该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。": "此實體連接埠已確認出現 DFU；目前尚無可唯一歸屬的 Restore 目標，請等待觀察重新整理。",
            "关闭提示": "關閉提示",
            "端口身份待确认": "連接埠身分待確認",
            "用户手动选择的 IPSW；后台刷新不得覆盖。": "使用者手動選擇的 IPSW；背景重新整理不得覆蓋。",
            "同一机型最近一次通过原生 2.0.0 验证链确认成功的 IPSW。": "同一機型最近一次由原生 2.0.0 驗證鏈確認為成功的 IPSW。",
            "同一机型显式设置的机型默认固件。": "同一機型明確設定的機型預設韌體。",
            "用户显式设置的全局默认固件。": "使用者明確設定的全域預設韌體。",
            "兼容候选优先，其次按分段数值 ProductVersion 与 Build 降序选择；仅基于本地元数据推断。": "優先選擇相容候選，其次依分段數值 ProductVersion 與 Build 遞減排序；僅依本機中繼資料推斷。",
            "机型身份未知；仅预选用户显式设置的全局默认固件，需人工确认。": "機型身分未知；僅預選使用者明確設定的全域預設韌體，仍需人工確認。",
        ],
        "ja": [
            "固件与恢复": "ファームウェアと復元",
            "Restore 目标": "復元対象",
            "本地 IPSW": "ローカル IPSW",
            "确认擦除数据并恢复…": "消去して復元する…",
            "当前任务": "現在のタスク",
            "整体进度：未知": "全体の進捗：不明",
            "暂无恢复任务": "復元タスクはありません",
            "请求取消恢复": "復元のキャンセルを要求",
            "强制结束无响应进程…": "応答しないプロセスを強制終了…",
            "打开本次原始日志目录": "今回の生ログフォルダを開く",
            "确认抹除并恢复？": "消去して復元しますか？",
            "抹除并恢复": "消去して復元",
            "固件库": "ファームウェアライブラリ",
            "刷新固件库": "ファームウェアライブラリを更新",
            "恢复自动推荐": "自動推薦に戻す",
            "校验完整 IPSW SHA-256…": "IPSW 全体の SHA-256 を検証…",
            "未选择固件来源": "ファームウェアの選択元なし",
            "系统自动推荐": "システムの自動推薦",
            "用户手动选择": "ユーザーによる手動選択",
            "已验证恢复记录": "検証済み復元記録",
            "用户显式默认": "ユーザー指定の既定値",
            "本地元数据推断": "ローカルメタデータからの推定",
            "需人工确认": "手動確認が必要",
            "可用": "利用可能",
            "文件丢失": "ファイルなし",
            "重定位有歧义": "再配置候補が複数",
            "无效": "無効",
            "无法读取": "読み取り不可",
            "iCloud 未下载": "iCloud 項目は未ダウンロード",
            "已确认 DFU，可继续准备 Restore": "DFU を確認しました。Restore の準備を続けられます",
            "操作端口：": "操作ポート：",
            "目标已选中；请选择本地 IPSW。": "対象は選択済みです。ローカル IPSW を選択してください。",
            "准备此目标": "この対象を準備",
            "该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。": "この物理ポートで DFU を確認しましたが、一意に紐付けられる Restore 対象はまだありません。観測の更新を待ってください。",
            "关闭提示": "閉じる",
            "端口身份待确认": "ポート ID の確認待ち",
            "用户手动选择的 IPSW；后台刷新不得覆盖。": "ユーザーが手動選択した IPSW です。バックグラウンド更新で置き換えません。",
            "同一机型最近一次通过原生 2.0.0 验证链确认成功的 IPSW。": "同じ機種で、ネイティブ 2.0.0 検証経路により直近の成功が確認された IPSW です。",
            "同一机型显式设置的机型默认固件。": "同じ機種に明示設定された既定ファームウェアです。",
            "用户显式设置的全局默认固件。": "ユーザーが明示設定したグローバル既定ファームウェアです。",
            "兼容候选优先，其次按分段数值 ProductVersion 与 Build 降序选择；仅基于本地元数据推断。": "互換候補を優先し、その後に ProductVersion と Build を数値セグメントで降順比較します。ローカルメタデータからの推定です。",
            "机型身份未知；仅预选用户显式设置的全局默认固件，需人工确认。": "機種 ID は不明です。明示されたグローバル既定ファームウェアだけを予備選択し、手動確認を要求します。",
        ],
        "ko": [
            "固件与恢复": "펌웨어 및 복원",
            "Restore 目标": "복원 대상",
            "本地 IPSW": "로컬 IPSW",
            "确认擦除数据并恢复…": "데이터를 지우고 복원…",
            "当前任务": "현재 작업",
            "整体进度：未知": "전체 진행률: 알 수 없음",
            "暂无恢复任务": "복원 작업 없음",
            "请求取消恢复": "복원 취소 요청",
            "强制结束无响应进程…": "응답 없는 프로세스 강제 종료…",
            "打开本次原始日志目录": "이번 원본 로그 폴더 열기",
            "确认抹除并恢复？": "지우고 복원하시겠습니까?",
            "抹除并恢复": "지우고 복원",
            "固件库": "펌웨어 라이브러리",
            "刷新固件库": "펌웨어 라이브러리 새로 고침",
            "恢复自动推荐": "자동 추천 복원",
            "校验完整 IPSW SHA-256…": "전체 IPSW SHA-256 검증…",
            "未选择固件来源": "펌웨어 선택 출처 없음",
            "系统自动推荐": "시스템 자동 추천",
            "用户手动选择": "사용자 수동 선택",
            "已验证恢复记录": "검증된 복원 기록",
            "用户显式默认": "사용자 지정 기본값",
            "本地元数据推断": "로컬 메타데이터 추론",
            "需人工确认": "수동 확인 필요",
            "可用": "사용 가능",
            "文件丢失": "파일 없음",
            "重定位有歧义": "재배치 후보 모호",
            "无效": "유효하지 않음",
            "无法读取": "읽을 수 없음",
            "iCloud 未下载": "iCloud 항목이 다운로드되지 않음",
            "已确认 DFU，可继续准备 Restore": "DFU가 확인되었습니다. Restore 준비를 계속할 수 있습니다",
            "操作端口：": "작업 포트: ",
            "目标已选中；请选择本地 IPSW。": "대상이 선택되었습니다. 로컬 IPSW를 선택하십시오.",
            "准备此目标": "이 대상 준비",
            "该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。": "이 물리 포트에서 DFU가 확인되었지만 고유하게 연결된 Restore 대상이 아직 없습니다. 관찰 새로 고침을 기다리십시오.",
            "关闭提示": "닫기",
            "端口身份待确认": "포트 ID 확인 대기",
            "用户手动选择的 IPSW；后台刷新不得覆盖。": "사용자가 수동 선택한 IPSW이며 백그라운드 새로 고침으로 덮어쓰지 않습니다.",
            "同一机型最近一次通过原生 2.0.0 验证链确认成功的 IPSW。": "동일 모델에서 네이티브 2.0.0 검증 경로로 가장 최근 성공이 확인된 IPSW입니다.",
            "同一机型显式设置的机型默认固件。": "동일 모델에 명시적으로 설정된 모델 기본 펌웨어입니다.",
            "用户显式设置的全局默认固件。": "사용자가 명시적으로 설정한 전역 기본 펌웨어입니다.",
            "兼容候选优先，其次按分段数值 ProductVersion 与 Build 降序选择；仅基于本地元数据推断。": "호환 후보를 우선하고 ProductVersion과 Build를 숫자 구간으로 내림차순 비교합니다. 로컬 메타데이터 기반 추론입니다.",
            "机型身份未知；仅预选用户显式设置的全局默认固件，需人工确认。": "모델 ID를 알 수 없습니다. 명시된 전역 기본 펌웨어만 미리 선택하며 수동 확인이 필요합니다.",
        ],
    ]

    static let batch13: [String: [String: String]] = [
        "en": [
            "Configurator 存储只读盘点": "Read-only Configurator Storage Inventory",
            "仅扫描明确的 Configurator Group Container、App Container、用户缓存和临时目录；不扫描整个 /var/folders、IPSW、Blueprints、客户数据或未知目录。": "Only explicit Configurator group containers, app containers, user caches, and temporary directories are scanned. The entire /var/folders tree, IPSW files, Blueprints, customer data, and unknown directories are excluded.",
            "刷新只读盘点": "Refresh read-only inventory",
            "相关进程": "Related processes",
            "部分系统区域无法枚举；已知值不会显示为 0 B。": "Some system areas cannot be enumerated. Known values are not displayed as 0 B.",
            "等待只读盘点…": "Waiting for read-only inventory…",
            "清理 Configurator 数据": "Clean up Configurator data",
            "待白名单核验授权": "Awaiting whitelist verification authorization",
            "本页只读。不会删除、移动或写入 Configurator 容器、缓存、Blueprints 或其他用户文件。": "This page is read-only. It does not delete, move, or write Configurator containers, caches, Blueprints, or other user files.",
            "已排除": "Excluded",
            "个 Reference Lab、Blueprints、IPSW 或未知类型条目。": "Reference Lab, Blueprints, IPSW, or unknown-type entries.",
            "扫描完成": "Scan complete",
            "部分权限受限": "Partially permission-limited",
            "部分可读": "Partially readable",
            "扫描失败": "Scan failed",
            "内容大小：": "Content size: ",
            "磁盘占用：": "Disk usage: ",
            "目录不存在": "Directory does not exist",
            "权限受限，无法枚举内部占用": "Permission limited; internal usage cannot be enumerated",
            "已成功扫描 · 0 B": "Scanned successfully · 0 B",
            "运行中": "Running",
            "未运行": "Not running",
            "未知": "Unknown",
            "磁盘": "Disk",
            "已知至少": "Known minimum",
        ],
        "zh-Hant": [
            "Configurator 存储只读盘点": "Configurator 儲存唯讀盤點",
            "仅扫描明确的 Configurator Group Container、App Container、用户缓存和临时目录；不扫描整个 /var/folders、IPSW、Blueprints、客户数据或未知目录。": "僅掃描明確的 Configurator Group Container、App Container、使用者快取與暫存目錄；不掃描整個 /var/folders、IPSW、Blueprints、客戶資料或未知目錄。",
            "刷新只读盘点": "重新整理唯讀盤點",
            "相关进程": "相關程序",
            "部分系统区域无法枚举；已知值不会显示为 0 B。": "部分系統區域無法列舉；已知值不會顯示為 0 B。",
            "等待只读盘点…": "等待唯讀盤點…",
            "清理 Configurator 数据": "清理 Configurator 資料",
            "待白名单核验授权": "待白名單核驗授權",
            "本页只读。不会删除、移动或写入 Configurator 容器、缓存、Blueprints 或其他用户文件。": "本頁僅供唯讀。不會刪除、移動或寫入 Configurator 容器、快取、Blueprints 或其他使用者檔案。",
            "已排除": "已排除",
            "个 Reference Lab、Blueprints、IPSW 或未知类型条目。": "個 Reference Lab、Blueprints、IPSW 或未知類型項目。",
            "扫描完成": "掃描完成",
            "部分权限受限": "部分權限受限",
            "部分可读": "部分可讀",
            "扫描失败": "掃描失敗",
            "内容大小：": "內容大小：",
            "磁盘占用：": "磁碟佔用：",
            "目录不存在": "目錄不存在",
            "权限受限，无法枚举内部占用": "權限受限，無法列舉內部佔用",
            "已成功扫描 · 0 B": "已成功掃描 · 0 B",
            "运行中": "執行中",
            "未运行": "未執行",
            "未知": "未知",
            "磁盘": "磁碟",
            "已知至少": "已知至少",
        ],
        "ja": [
            "Configurator 存储只读盘点": "Configurator ストレージの読み取り専用調査",
            "仅扫描明确的 Configurator Group Container、App Container、用户缓存和临时目录；不扫描整个 /var/folders、IPSW、Blueprints、客户数据或未知目录。": "明示された Configurator Group Container、App Container、ユーザーキャッシュ、一時ディレクトリのみを調査します。/var/folders 全体、IPSW、Blueprints、顧客データ、不明なディレクトリは除外します。",
            "刷新只读盘点": "読み取り専用調査を更新",
            "相关进程": "関連プロセス",
            "部分系统区域无法枚举；已知值不会显示为 0 B。": "一部のシステム領域を列挙できません。既知の値を 0 B として表示しません。",
            "等待只读盘点…": "読み取り専用調査を待機中…",
            "清理 Configurator 数据": "Configurator データを整理",
            "待白名单核验授权": "ホワイトリスト検証の承認待ち",
            "本页只读。不会删除、移动或写入 Configurator 容器、缓存、Blueprints 或其他用户文件。": "このページは読み取り専用です。Configurator コンテナ、キャッシュ、Blueprints、その他のユーザーファイルを削除、移動、書き込みしません。",
            "已排除": "除外済み",
            "个 Reference Lab、Blueprints、IPSW 或未知类型条目。": "件の Reference Lab、Blueprints、IPSW、または不明な種類の項目。",
            "扫描完成": "調査完了",
            "部分权限受限": "一部権限制限あり",
            "部分可读": "一部読み取り可能",
            "扫描失败": "調査失敗",
            "内容大小：": "内容サイズ：",
            "磁盘占用：": "ディスク使用量：",
            "目录不存在": "ディレクトリがありません",
            "权限受限，无法枚举内部占用": "権限が制限され、内部使用量を列挙できません",
            "已成功扫描 · 0 B": "正常に調査済み · 0 B",
            "运行中": "実行中",
            "未运行": "停止中",
            "未知": "不明",
            "磁盘": "ディスク",
            "已知至少": "既知の最小値",
        ],
        "ko": [
            "Configurator 存储只读盘点": "Configurator 저장 공간 읽기 전용 목록",
            "仅扫描明确的 Configurator Group Container、App Container、用户缓存和临时目录；不扫描整个 /var/folders、IPSW、Blueprints、客户数据或未知目录。": "명시된 Configurator Group Container, App Container, 사용자 캐시 및 임시 디렉터리만 검사합니다. 전체 /var/folders, IPSW, Blueprints, 고객 데이터 및 알 수 없는 디렉터리는 제외합니다.",
            "刷新只读盘点": "읽기 전용 목록 새로 고침",
            "相关进程": "관련 프로세스",
            "部分系统区域无法枚举；已知值不会显示为 0 B。": "일부 시스템 영역은 열거할 수 없습니다. 알려진 값을 0 B로 표시하지 않습니다.",
            "等待只读盘点…": "읽기 전용 목록 대기 중…",
            "清理 Configurator 数据": "Configurator 데이터 정리",
            "待白名单核验授权": "화이트리스트 검증 승인 대기",
            "本页只读。不会删除、移动或写入 Configurator 容器、缓存、Blueprints 或其他用户文件。": "이 페이지는 읽기 전용입니다. Configurator 컨테이너, 캐시, Blueprints 또는 기타 사용자 파일을 삭제, 이동 또는 기록하지 않습니다.",
            "已排除": "제외됨",
            "个 Reference Lab、Blueprints、IPSW 或未知类型条目。": "개의 Reference Lab, Blueprints, IPSW 또는 알 수 없는 유형 항목.",
            "扫描完成": "검사 완료",
            "部分权限受限": "일부 권한 제한",
            "部分可读": "일부 읽기 가능",
            "扫描失败": "검사 실패",
            "内容大小：": "콘텐츠 크기: ",
            "磁盘占用：": "디스크 사용량: ",
            "目录不存在": "디렉터리가 없습니다",
            "权限受限，无法枚举内部占用": "권한이 제한되어 내부 사용량을 열거할 수 없습니다",
            "已成功扫描 · 0 B": "검사 성공 · 0 B",
            "运行中": "실행 중",
            "未运行": "실행 중 아님",
            "未知": "알 수 없음",
            "磁盘": "디스크",
            "已知至少": "알려진 최소값",
        ],
    ]

    private static let workbenchFix: [String: [String: String]] = [
        "en": [
            "模拟环境": "SIMULATED",
            "专业 Mac 设备控制、USB-C 证据与 Restore 工作台": "Professional Mac control, USB-C evidence, and Restore workspace",
            "Configurator 存储": "Configurator Storage",
            "快捷控制": "Quick Controls",
            "物理端口": "Physical Ports",
            "RLM 日志": "RLM Logs",
            "只读盘点 Configurator 存储；不提供未授权清理": "Read-only Configurator storage inventory; no unauthorized cleanup.",
            "查看目标与控制目标、Restore 锁定目标相互独立": "The viewed port, Control target, and locked Restore target are independent.",
            "Restore 任务保持独立运行；切换查看工作区不会改变锁定目标。": "The Restore task keeps running independently; switching workspaces does not change the locked target.",
            "关闭提示": "Dismiss",
            "减少动态效果": "Reduce Motion",
            "降低透明度": "Reduce Transparency",
            "提高对比度": "Increase Contrast",
            "显示密度": "Display Density",
            "当前查看 · 跟随左侧": "Viewing · Follow Left",
            "当前查看 · ": "Viewing · ",
            "固定查看：": "Pin View: ",
            "已固定端口不可用": "Pinned port unavailable",
            "详情": "Details",
            "仅当前操作接口": "Active control port only",
            "简洁": "Simple",
            "常用": "Standard",
            "全部": "All",
            "当前状态": "Current state",
            "上次识别": "Last seen",
            "当前没有可展示的操作端口": "No active control port to display",
            "展开接口与设备树": "Expand interface and device tree",
            "采集会话不会被清空；执行时使用当前端口/控制器/RID。": "The capture session will not be cleared. Execution uses the current port, controller, and RID.",
            "刷新": "Refresh",
            "导出诊断 JSON": "Export Diagnostic JSON",
            "正在后台读取系统信息…": "Reading system information in the background…",
            "系统只读快照 · 物理接口归属待确认": "Read-only system snapshot · Physical-port attribution pending",
            "原始只读属性": "Raw read-only properties",
            "Thunderbolt / USB4 系统报告": "Thunderbolt / USB4 system report",
            "选择左侧节点查看系统记录。": "Select a node on the left to view its system record.",
            "控制接口": "Control port",
            "端口校准": "Port calibration",
            "设备身份": "Device identity",
            "识别状态": "Identity status",
            "机型": "Model",
            "型号待确认": "Model pending confirmation",
            "上游节点": "Upstream node",
            "物理端口待确认": "Physical port pending confirmation",
            "主界面只读关联": "Main UI read-only association",
            "供电选项": "Power options",
            "系统未提供": "Not provided by system",
            "物理归属未证实": "Physical ownership not proven",
            "完整设备身份、USB-C、PD、HPM、USB4、Thunderbolt 与设备树": "Full device identity, USB-C, PD, HPM, USB4, Thunderbolt, and device tree",
            "锁定目标、固件身份、任务状态与真实执行输出": "Locked target, firmware identity, task state, and real execution output",
            "独立 RLM 会话与原始记录；不与 cfgutil 实时输出混用": "Independent RLM session and raw records, kept separate from cfgutil live output",
            "进入恢复模式": "Enter Recovery",
            "跟随当前操作接口": "Follow Active Port",
            "自动跟随": "Auto-follow",
            "恢复自动跟随": "Resume Auto-follow",
            "自动导航": "Auto Navigation",
            "恢复自动导航": "Resume Auto Navigation",
            "前往固件与恢复": "Open Firmware & Restore",
            "外观与动效": "Appearance & Motion",
            "视觉参数只改变材质、空间和反馈，不参与设备控制、端口解析、Restore 或 RLM 的状态判断。": "Visual settings change only materials, depth, and feedback. They never affect device control, port parsing, Restore, or RLM state.",
            "实时预览": "Live Preview",
            "当前操作接口": "Active Control Port",
            "未选择物理端口": "No physical port selected",
            "预设": "Presets",
            "视觉方向": "Visual Direction",
            "外观": "Appearance",
            "材质、空间与动效": "Material, Depth & Motion",
            "装饰动效": "Decorative Motion",
            "系统辅助功能": "System Accessibility",
            "恢复默认": "Restore Defaults",
            "纯净": "Pure",
            "均衡": "Balanced",
            "沉浸": "Immersive",
            "自定义": "Custom",
            "低装饰、低动效，优先长时间阅读与稳定功耗": "Low decoration and motion for long reading sessions and stable power use.",
            "克制的材质与反馈，日常维修推荐默认": "Restrained materials and feedback for everyday repair work.",
            "更完整的层次与局部环境反馈": "Deeper hierarchy and local ambient feedback.",
            "独立参数，不再跟随预设覆盖": "Independent parameters no longer controlled by a preset.",
            "轻盈材质与克制层次，接近 Apple 原生表达": "Light materials and restrained hierarchy close to Apple’s native expression.",
            "石墨工程表面、清晰字段与低强度状态光": "Graphite engineering surfaces, crisp fields, and low-intensity status light.",
            "更明显的空间层次，仍保持专业数据可读性": "More spatial depth while keeping technical data readable.",
            "跟随系统": "Use System Setting",
            "浅色": "Light",
            "深色": "Dark",
            "玻璃材质强度": "Glass Strength",
            "影响工具栏与浮层；工程数据面保持不透明": "Affects toolbars and floating surfaces; technical data surfaces remain opaque.",
            "边缘光效": "Edge Light",
            "只影响 Hover、选中和焦点边缘": "Affects only hover, selection, and focused edges.",
            "空间悬浮深度": "Floating Depth",
            "影响阴影、层差和轻微抬升": "Affects shadows, layer separation, and subtle lift.",
            "动效强度": "Motion Strength",
            "影响 Hover、按压、工作区切换和相关动画": "Affects hover, press, workspace transitions, and related animation.",
            "环境呼吸": "Ambient Breathing",
            "窗口激活时显示极低频背景亮度变化": "Adds a very slow background luminance change while the window is active.",
            "粒子背景": "Particle Background",
            "少量低速点光；默认关闭，不影响按钮命中区": "A small number of slow points. Off by default and never changes button hit areas.",
            "视差与局部高光": "Parallax & Local Highlight",
            "只改变光影，不移动控件点击区域": "Changes light only and never moves clickable areas.",
            "高级 3D": "Advanced 3D",
            "仅限轻微空间层次；Reduce Motion 时归零": "Limited to subtle depth and disabled by Reduce Motion.",
            "辅助功能优先于视觉预设。降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "Accessibility overrides visual presets. Reduced motion or transparency keeps all device control, Restore, and logging available.",
            "当前参数已偏离预设，自动标记为“自定义”。": "Current values differ from a preset and are marked as Custom.",
            "锁定的 Restore 目标": "Locked Restore Target",
            "查看锁定目标与本次日志策略": "Review Locked Target and This Run's Log Policy",
            "控制目标不会被左侧端口或右侧查看端口切换": "The Control target does not change when the left Control port or right Observe port changes.",
            "Restore 尝试：": "Restore attempt: ",
            "Restore 实时输出": "Restore Live Output",
            "cfgutil 内存尾部": "cfgutil in-memory tail",
            "此面板仅展示当前 cfgutil 子进程的有界内存输出；原始日志保存和 RLM 状态以锁定任务摘要为准。": "This panel shows only bounded in-memory output from the current cfgutil subprocess. Raw-log saving and RLM status are shown in the locked task summary.",
            "等待 cfgutil 输出…": "Waiting for cfgutil output…",
            "cfgutil 尚未实际启动；当前没有子进程输出。": "cfgutil has not actually started; there is no subprocess output yet.",
            "Restore 正在执行；取消入口保持可见。": "Restore is running; Cancel remains visible.",
            "Restore 启动准备中；cfgutil 尚未确认运行。": "Restore startup is being prepared; cfgutil has not been confirmed running.",
            "本次原始日志：已请求保存": "Raw log for this run: requested",
            "本次原始日志：未保存": "Raw log for this run: not saved",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。": "USB observation sees a device, but the interface tree has no reliable physical-port attribution.",
            "Helper：": "Helper: ",
            "已授权": "Authorized",
            "未授权": "Not authorized",
            "检测失败": "Detection failed",
            "已启用": "Enabled",
            "已选择": "Selected",
            "未选择": "Not selected",
        ],
        "zh-Hant": [
            "模拟环境": "模擬環境",
            "专业 Mac 设备控制、USB-C 证据与 Restore 工作台": "專業 Mac 裝置控制、USB-C 證據與 Restore 工作台",
            "Configurator 存储": "Configurator 儲存",
            "快捷控制": "快速控制",
            "物理端口": "實體連接埠",
            "RLM 日志": "RLM 日誌",
            "只读盘点 Configurator 存储；不提供未授权清理": "以唯讀方式盤點 Configurator 儲存空間；不提供未授權清理",
            "查看目标与控制目标、Restore 锁定目标相互独立": "檢視目標、控制目標與已鎖定的 Restore 目標彼此獨立",
            "Restore 任务保持独立运行；切换查看工作区不会改变锁定目标。": "Restore 任務會獨立持續執行；切換檢視工作區不會改變已鎖定目標。",
            "关闭提示": "關閉提示",
            "减少动态效果": "減少動態效果",
            "降低透明度": "降低透明效果",
            "提高对比度": "提高對比度",
            "显示密度": "顯示密度",
            "当前查看 · 跟随左侧": "目前檢視 · 跟隨左側",
            "当前查看 · ": "目前檢視 · ",
            "固定查看：": "固定檢視：",
            "已固定端口不可用": "已固定連接埠無法使用",
            "详情": "詳細資料",
            "仅当前操作接口": "僅限目前操作連接埠",
            "简洁": "簡潔",
            "常用": "常用",
            "全部": "全部",
            "当前状态": "目前狀態",
            "上次识别": "上次識別",
            "当前没有可展示的操作端口": "目前沒有可顯示的操作連接埠",
            "展开接口与设备树": "展開介面與裝置樹",
            "采集会话不会被清空；执行时使用当前端口/控制器/RID。": "擷取工作階段不會被清空；執行時使用目前連接埠、控制器與 RID。",
            "刷新": "重新整理",
            "导出诊断 JSON": "匯出診斷 JSON",
            "正在后台读取系统信息…": "正在背景讀取系統資訊…",
            "系统只读快照 · 物理接口归属待确认": "系統唯讀快照 · 實體連接埠歸屬待確認",
            "原始只读属性": "原始唯讀屬性",
            "Thunderbolt / USB4 系统报告": "Thunderbolt / USB4 系統報告",
            "选择左侧节点查看系统记录。": "選擇左側節點以查看系統記錄。",
            "控制接口": "控制連接埠",
            "端口校准": "連接埠校準",
            "设备身份": "裝置身分",
            "识别状态": "識別狀態",
            "机型": "機型",
            "型号待确认": "機型待確認",
            "上游节点": "上游節點",
            "物理端口待确认": "實體連接埠待確認",
            "主界面只读关联": "主介面唯讀關聯",
            "供电选项": "供電選項",
            "系统未提供": "系統未提供",
            "物理归属未证实": "實體歸屬未證實",
            "完整设备身份、USB-C、PD、HPM、USB4、Thunderbolt 与设备树": "完整裝置身分、USB-C、PD、HPM、USB4、Thunderbolt 與裝置樹",
            "锁定目标、固件身份、任务状态与真实执行输出": "鎖定目標、韌體身分、任務狀態與真實執行輸出",
            "独立 RLM 会话与原始记录；不与 cfgutil 实时输出混用": "獨立 RLM 工作階段與原始記錄；不與 cfgutil 即時輸出混用",
            "进入恢复模式": "進入復原模式",
            "跟随当前操作接口": "跟隨目前操作連接埠",
            "自动跟随": "自動跟隨",
            "恢复自动跟随": "恢復自動跟隨",
            "自动导航": "自動導覽",
            "恢复自动导航": "恢復自動導覽",
            "前往固件与恢复": "前往韌體與恢復",
            "外观与动效": "外觀與動效",
            "视觉参数只改变材质、空间和反馈，不参与设备控制、端口解析、Restore 或 RLM 的状态判断。": "視覺參數只改變材質、空間與回饋，不參與裝置控制、連接埠解析、Restore 或 RLM 狀態判斷。",
            "实时预览": "即時預覽",
            "当前操作接口": "目前操作連接埠",
            "未选择物理端口": "尚未選擇實體連接埠",
            "预设": "預設",
            "视觉方向": "視覺方向",
            "外观": "外觀",
            "材质、空间与动效": "材質、空間與動效",
            "装饰动效": "裝飾動效",
            "系统辅助功能": "系統輔助功能",
            "恢复默认": "恢復預設",
            "纯净": "純淨",
            "均衡": "均衡",
            "沉浸": "沉浸",
            "自定义": "自訂",
            "低装饰、低动效，优先长时间阅读与稳定功耗": "低裝飾、低動效，優先支援長時間閱讀與穩定功耗。",
            "克制的材质与反馈，日常维修推荐默认": "克制的材質與回饋，適合作為日常維修預設。",
            "更完整的层次与局部环境反馈": "更完整的層次與局部環境回饋。",
            "独立参数，不再跟随预设覆盖": "獨立參數，不再由預設覆寫。",
            "轻盈材质与克制层次，接近 Apple 原生表达": "輕盈材質與克制層次，接近 Apple 原生表現。",
            "石墨工程表面、清晰字段与低强度状态光": "石墨工程表面、清晰欄位與低強度狀態光。",
            "更明显的空间层次，仍保持专业数据可读性": "更明顯的空間層次，同時維持專業資料可讀性。",
            "跟随系统": "跟隨系統",
            "浅色": "淺色",
            "深色": "深色",
            "玻璃材质强度": "玻璃材質強度",
            "影响工具栏与浮层；工程数据面保持不透明": "影響工具列與浮層；工程資料面維持不透明。",
            "边缘光效": "邊緣光效",
            "只影响 Hover、选中和焦点边缘": "只影響 Hover、選取與焦點邊緣。",
            "空间悬浮深度": "空間懸浮深度",
            "影响阴影、层差和轻微抬升": "影響陰影、層差與輕微抬升。",
            "动效强度": "動效強度",
            "影响 Hover、按压、工作区切换和相关动画": "影響 Hover、按壓、工作區切換與相關動畫。",
            "环境呼吸": "環境呼吸",
            "窗口激活时显示极低频背景亮度变化": "視窗啟用時顯示極低頻背景亮度變化。",
            "粒子背景": "粒子背景效果",
            "少量低速点光；默认关闭，不影响按钮命中区": "少量低速點光；預設關閉，不影響按鈕點擊區。",
            "视差与局部高光": "視差與局部高光",
            "只改变光影，不移动控件点击区域": "只改變光影，不移動控制項點擊區。",
            "高级 3D": "進階 3D",
            "仅限轻微空间层次；Reduce Motion 时归零": "僅限輕微空間層次；Reduce Motion 時關閉。",
            "辅助功能优先于视觉预设。降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "輔助功能優先於視覺預設。降低動效或透明度後，全部裝置控制、Restore 與日誌功能仍可使用。",
            "当前参数已偏离预设，自动标记为“自定义”。": "目前參數已偏離預設，會自動標記為「自訂」。",
            "锁定的 Restore 目标": "鎖定的 Restore 目標",
            "查看锁定目标与本次日志策略": "查看鎖定目標與本次日誌策略",
            "控制目标不会被左侧端口或右侧查看端口切换": "左側控制連接埠或右側檢視連接埠切換時，不會改寫控制目標。",
            "Restore 尝试：": "Restore 嘗試：",
            "Restore 实时输出": "Restore 即時輸出",
            "cfgutil 内存尾部": "cfgutil 記憶體尾部",
            "此面板仅展示当前 cfgutil 子进程的有界内存输出；原始日志保存和 RLM 状态以锁定任务摘要为准。": "此面板僅顯示目前 cfgutil 子程序的有界記憶體輸出；原始日誌保存與 RLM 狀態以鎖定任務摘要為準。",
            "等待 cfgutil 输出…": "等待 cfgutil 輸出…",
            "cfgutil 尚未实际启动；当前没有子进程输出。": "cfgutil 尚未實際啟動；目前沒有子程序輸出。",
            "Restore 正在执行；取消入口保持可见。": "Restore 正在執行；取消入口保持可見。",
            "Restore 启动准备中；cfgutil 尚未确认运行。": "Restore 正在準備啟動；尚未確認 cfgutil 執行。",
            "本次原始日志：已请求保存": "本次原始日誌：已要求儲存",
            "本次原始日志：未保存": "本次原始日誌：未儲存",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。": "USB 觀察已看到裝置，但介面樹尚無可靠實體連接埠歸屬。",
            "Helper：": "Helper：",
            "已授权": "已授權",
            "未授权": "未授權",
            "检测失败": "偵測失敗",
            "已启用": "已啟用",
            "已选择": "已選取",
            "未选择": "未選取",
        ],
        "ja": [
            "模拟环境": "シミュレーション",
            "专业 Mac 设备控制、USB-C 证据与 Restore 工作台": "プロ向け Mac 制御、USB-C 証拠、Restore ワークスペース",
            "Configurator 存储": "Configurator ストレージ",
            "快捷控制": "クイック操作",
            "物理端口": "物理ポート",
            "RLM 日志": "RLM ログ",
            "只读盘点 Configurator 存储；不提供未授权清理": "Configurator ストレージを読み取り専用で一覧表示します。未承認のクリーンアップは行いません。",
            "查看目标与控制目标、Restore 锁定目标相互独立": "表示ポート、制御対象、ロックされた Restore 対象は互いに独立しています。",
            "Restore 任务保持独立运行；切换查看工作区不会改变锁定目标。": "Restore タスクは独立して継続します。表示ワークスペースを切り替えてもロック対象は変わりません。",
            "关闭提示": "通知を閉じる",
            "减少动态效果": "モーションを減らす",
            "降低透明度": "透明度を下げる",
            "提高对比度": "コントラストを上げる",
            "显示密度": "表示密度",
            "当前查看 · 跟随左侧": "表示対象 · 左側に追従",
            "当前查看 · ": "表示対象 · ",
            "固定查看：": "表示を固定：",
            "已固定端口不可用": "固定ポートは利用できません",
            "详情": "詳細",
            "仅当前操作接口": "現在の操作ポートのみ",
            "简洁": "簡潔",
            "常用": "標準",
            "全部": "すべて",
            "当前状态": "現在の状態",
            "上次识别": "前回の認識",
            "当前没有可展示的操作端口": "表示できる操作ポートがありません",
            "展开接口与设备树": "インターフェイスとデバイスツリーを展開",
            "采集会话不会被清空；执行时使用当前端口/控制器/RID。": "キャプチャセッションは消去されません。実行には現在のポート、コントローラ、RID を使用します。",
            "刷新": "更新",
            "导出诊断 JSON": "診断 JSON を書き出す",
            "正在后台读取系统信息…": "バックグラウンドでシステム情報を読み取り中…",
            "系统只读快照 · 物理接口归属待确认": "システムの読み取り専用スナップショット · 物理ポート帰属は確認待ち",
            "原始只读属性": "元の読み取り専用属性",
            "Thunderbolt / USB4 系统报告": "Thunderbolt / USB4 システムレポート",
            "选择左侧节点查看系统记录。": "左側のノードを選択してシステム記録を表示します。",
            "控制接口": "制御ポート",
            "端口校准": "ポート校正",
            "设备身份": "デバイス ID",
            "识别状态": "認識状態",
            "机型": "機種",
            "型号待确认": "機種確認待ち",
            "上游节点": "上流ノード",
            "物理端口待确认": "物理ポート確認待ち",
            "主界面只读关联": "メイン画面の読み取り専用関連",
            "供电选项": "給電オプション",
            "系统未提供": "システム未提供",
            "物理归属未证实": "物理的な帰属は未確認",
            "完整设备身份、USB-C、PD、HPM、USB4、Thunderbolt 与设备树": "完全なデバイス ID、USB-C、PD、HPM、USB4、Thunderbolt、デバイスツリー",
            "锁定目标、固件身份、任务状态与真实执行输出": "固定ターゲット、ファームウェア ID、タスク状態、実際の実行出力",
            "独立 RLM 会话与原始记录；不与 cfgutil 实时输出混用": "独立した RLM セッションと生ログ。cfgutil のライブ出力とは分離します。",
            "进入恢复模式": "リカバリモードへ",
            "跟随当前操作接口": "操作ポートに追従",
            "自动跟随": "自動追従",
            "恢复自动跟随": "自動追従を再開",
            "自动导航": "自動ナビゲーション",
            "恢复自动导航": "自動ナビゲーションを再開",
            "前往固件与恢复": "ファームウェアと復元を開く",
            "外观与动效": "外観とモーション",
            "视觉参数只改变材质、空间和反馈，不参与设备控制、端口解析、Restore 或 RLM 的状态判断。": "外観設定は素材、奥行き、フィードバックだけを変更し、デバイス制御、ポート解析、Restore、RLM の状態には影響しません。",
            "实时预览": "ライブプレビュー",
            "当前操作接口": "現在の操作ポート",
            "未选择物理端口": "物理ポートが未選択です",
            "预设": "プリセット",
            "视觉方向": "ビジュアル方向",
            "外观": "外観",
            "材质、空间与动效": "素材、奥行き、モーション",
            "装饰动效": "装飾モーション",
            "系统辅助功能": "システム補助機能",
            "恢复默认": "既定値に戻す",
            "纯净": "ピュア",
            "均衡": "バランス",
            "沉浸": "イマーシブ",
            "自定义": "カスタム",
            "低装饰、低动效，优先长时间阅读与稳定功耗": "装飾と動きを抑え、長時間の閲覧と安定した消費電力を優先します。",
            "克制的材质与反馈，日常维修推荐默认": "控えめな素材とフィードバックで、日常修理に推奨される既定値です。",
            "更完整的层次与局部环境反馈": "より豊かな階層と局所的な環境フィードバック。",
            "独立参数，不再跟随预设覆盖": "プリセットに上書きされない独立した設定です。",
            "轻盈材质与克制层次，接近 Apple 原生表达": "軽やかな素材と控えめな階層で、Apple のネイティブ表現に近づけます。",
            "石墨工程表面、清晰字段与低强度状态光": "グラファイト調の表面、明瞭な項目、低強度の状態光。",
            "更明显的空间层次，仍保持专业数据可读性": "専門データの可読性を保ちながら空間的な奥行きを強めます。",
            "跟随系统": "システムに合わせる",
            "浅色": "ライト",
            "深色": "ダーク",
            "玻璃材质强度": "ガラス素材の強さ",
            "影响工具栏与浮层；工程数据面保持不透明": "ツールバーと浮遊面に適用し、技術データ面は不透明のまま維持します。",
            "边缘光效": "エッジ光",
            "只影响 Hover、选中和焦点边缘": "Hover、選択、フォーカス時のエッジだけに適用します。",
            "空间悬浮深度": "浮遊する奥行き",
            "影响阴影、层差和轻微抬升": "影、レイヤー差、わずかな浮き上がりに影響します。",
            "动效强度": "モーション強度",
            "影响 Hover、按压、工作区切换和相关动画": "Hover、押下、ワークスペース切替などの動きに影響します。",
            "环境呼吸": "環境の呼吸",
            "窗口激活时显示极低频背景亮度变化": "ウィンドウがアクティブな間だけ、非常にゆっくりした背景の明暗変化を表示します。",
            "粒子背景": "パーティクル背景",
            "少量低速点光；默认关闭，不影响按钮命中区": "少数の低速な光点を表示します。既定ではオフで、ボタンのクリック領域を変えません。",
            "视差与局部高光": "視差と局所ハイライト",
            "只改变光影，不移动控件点击区域": "光だけを変更し、クリック領域は移動しません。",
            "高级 3D": "高度な 3D",
            "仅限轻微空间层次；Reduce Motion 时归零": "控えめな奥行きに限定し、Reduce Motion では無効になります。",
            "辅助功能优先于视觉预设。降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "補助機能は外観プリセットより優先されます。動きや透明性を減らしても、デバイス制御、Restore、ログ機能はすべて利用できます。",
            "当前参数已偏离预设，自动标记为“自定义”。": "現在の設定はプリセットから変更されており、カスタムとして扱われます。",
            "锁定的 Restore 目标": "固定された Restore ターゲット",
            "查看锁定目标与本次日志策略": "固定ターゲットと今回のログ方針を確認",
            "控制目标不会被左侧端口或右侧查看端口切换": "左側の制御ポートや右側の表示ポートを切り替えても制御ターゲットは変わりません。",
            "Restore 尝试：": "Restore 試行：",
            "Restore 实时输出": "Restore ライブ出力",
            "cfgutil 内存尾部": "cfgutil メモリ内テール",
            "此面板仅展示当前 cfgutil 子进程的有界内存输出；原始日志保存和 RLM 状态以锁定任务摘要为准。": "このパネルは現在の cfgutil 子プロセスの制限付きメモリ内出力のみを表示します。raw ログ保存と RLM 状態は固定タスク概要に表示されます。",
            "等待 cfgutil 输出…": "cfgutil の出力を待機中…",
            "cfgutil 尚未实际启动；当前没有子进程输出。": "cfgutil はまだ実際には起動しておらず、子プロセス出力はありません。",
            "Restore 正在执行；取消入口保持可见。": "Restore 実行中です。キャンセルは常に表示されます。",
            "Restore 启动准备中；cfgutil 尚未确认运行。": "Restore の起動を準備中です。cfgutil の実行はまだ確認されていません。",
            "本次原始日志：已请求保存": "今回の raw ログ：保存を要求済み",
            "本次原始日志：未保存": "今回の raw ログ：未保存",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。": "USB 観察ではデバイスを検出していますが、インターフェイスツリーには信頼できる物理ポート帰属がありません。",
            "Helper：": "Helper: ",
            "已授权": "認証済み",
            "未授权": "未認証",
            "检测失败": "検出失敗",
            "已启用": "有効",
            "已选择": "選択済み",
            "未选择": "未選択",
        ],
        "ko": [
            "模拟环境": "시뮬레이션 환경",
            "专业 Mac 设备控制、USB-C 证据与 Restore 工作台": "전문 Mac 제어, USB-C 증거 및 Restore 작업 공간",
            "Configurator 存储": "Configurator 저장 공간",
            "快捷控制": "빠른 제어",
            "物理端口": "물리 포트",
            "RLM 日志": "RLM 로그",
            "只读盘点 Configurator 存储；不提供未授权清理": "Configurator 저장 공간을 읽기 전용으로 점검하며 승인되지 않은 정리를 제공하지 않습니다.",
            "查看目标与控制目标、Restore 锁定目标相互独立": "보기 포트, 제어 대상, 잠긴 Restore 대상은 서로 독립적입니다.",
            "Restore 任务保持独立运行；切换查看工作区不会改变锁定目标。": "Restore 작업은 독립적으로 계속 실행되며 보기 작업 공간을 전환해도 잠긴 대상은 바뀌지 않습니다.",
            "关闭提示": "알림 닫기",
            "减少动态效果": "동작 줄이기",
            "降低透明度": "투명도 줄이기",
            "提高对比度": "대비 높이기",
            "显示密度": "표시 밀도",
            "当前查看 · 跟随左侧": "보기 · 왼쪽 따르기",
            "当前查看 · ": "보기 · ",
            "固定查看：": "보기 고정: ",
            "已固定端口不可用": "고정 포트를 사용할 수 없음",
            "详情": "세부 정보",
            "仅当前操作接口": "현재 작업 포트만",
            "简洁": "간단",
            "常用": "일반",
            "全部": "전체",
            "当前状态": "현재 상태",
            "上次识别": "마지막 인식",
            "当前没有可展示的操作端口": "표시할 작업 포트가 없습니다",
            "展开接口与设备树": "인터페이스 및 기기 트리 펼치기",
            "采集会话不会被清空；执行时使用当前端口/控制器/RID。": "캡처 세션은 지워지지 않습니다. 실행에는 현재 포트, 컨트롤러, RID를 사용합니다.",
            "刷新": "새로 고침",
            "导出诊断 JSON": "진단 JSON 내보내기",
            "正在后台读取系统信息…": "백그라운드에서 시스템 정보 읽는 중…",
            "系统只读快照 · 物理接口归属待确认": "시스템 읽기 전용 스냅샷 · 물리 포트 귀속 확인 대기",
            "原始只读属性": "원본 읽기 전용 속성",
            "Thunderbolt / USB4 系统报告": "Thunderbolt / USB4 시스템 보고서",
            "选择左侧节点查看系统记录。": "왼쪽 노드를 선택하여 시스템 기록을 확인하십시오.",
            "控制接口": "제어 포트",
            "端口校准": "포트 보정",
            "设备身份": "기기 ID",
            "识别状态": "인식 상태",
            "机型": "모델",
            "型号待确认": "모델 확인 대기",
            "上游节点": "상위 노드",
            "物理端口待确认": "물리 포트 확인 대기",
            "主界面只读关联": "기본 화면 읽기 전용 연결",
            "供电选项": "전원 옵션",
            "系统未提供": "시스템에서 제공하지 않음",
            "物理归属未证实": "물리적 귀속 미확인",
            "完整设备身份、USB-C、PD、HPM、USB4、Thunderbolt 与设备树": "전체 기기 ID, USB-C, PD, HPM, USB4, Thunderbolt 및 기기 트리",
            "锁定目标、固件身份、任务状态与真实执行输出": "고정 대상, 펌웨어 ID, 작업 상태 및 실제 실행 출력",
            "独立 RLM 会话与原始记录；不与 cfgutil 实时输出混用": "독립 RLM 세션과 원본 기록. cfgutil 실시간 출력과 혼용하지 않습니다.",
            "进入恢复模式": "복구 모드 진입",
            "跟随当前操作接口": "현재 작업 포트 따르기",
            "自动跟随": "자동 따르기",
            "恢复自动跟随": "자동 따르기 재개",
            "自动导航": "자동 탐색",
            "恢复自动导航": "자동 탐색 재개",
            "前往固件与恢复": "펌웨어 및 복원 열기",
            "外观与动效": "외관 및 모션",
            "视觉参数只改变材质、空间和反馈，不参与设备控制、端口解析、Restore 或 RLM 的状态判断。": "시각 설정은 재질, 깊이, 피드백만 변경하며 기기 제어, 포트 분석, Restore 또는 RLM 상태에는 영향을 주지 않습니다.",
            "实时预览": "실시간 미리보기",
            "当前操作接口": "현재 작업 포트",
            "未选择物理端口": "물리 포트가 선택되지 않음",
            "预设": "프리셋",
            "视觉方向": "시각 방향",
            "外观": "외관",
            "材质、空间与动效": "재질, 깊이 및 모션",
            "装饰动效": "장식 모션",
            "系统辅助功能": "시스템 접근성",
            "恢复默认": "기본값 복원",
            "纯净": "순수",
            "均衡": "균형",
            "沉浸": "몰입",
            "自定义": "사용자 설정",
            "低装饰、低动效，优先长时间阅读与稳定功耗": "장식과 모션을 줄여 장시간 읽기와 안정적인 전력 사용을 우선합니다.",
            "克制的材质与反馈，日常维修推荐默认": "절제된 재질과 피드백으로 일상 수리에 권장되는 기본값입니다.",
            "更完整的层次与局部环境反馈": "더 풍부한 계층과 국소 환경 피드백을 제공합니다.",
            "独立参数，不再跟随预设覆盖": "프리셋이 덮어쓰지 않는 독립 설정입니다.",
            "轻盈材质与克制层次，接近 Apple 原生表达": "가벼운 재질과 절제된 계층으로 Apple의 네이티브 표현에 가깝습니다.",
            "石墨工程表面、清晰字段与低强度状态光": "그래파이트 엔지니어링 표면, 선명한 필드, 낮은 강도의 상태광을 사용합니다.",
            "更明显的空间层次，仍保持专业数据可读性": "전문 데이터 가독성을 유지하면서 공간 계층을 더 분명하게 표현합니다.",
            "跟随系统": "시스템 설정 따르기",
            "浅色": "라이트",
            "深色": "다크",
            "玻璃材质强度": "유리 재질 강도",
            "影响工具栏与浮层；工程数据面保持不透明": "도구 막대와 부유 표면에 적용하며 기술 데이터 표면은 불투명하게 유지합니다.",
            "边缘光效": "가장자리 광효과",
            "只影响 Hover、选中和焦点边缘": "Hover, 선택 및 포커스 가장자리에만 적용합니다.",
            "空间悬浮深度": "공간 부유 깊이",
            "影响阴影、层差和轻微抬升": "그림자, 계층 간격 및 약한 부양 효과에 영향을 줍니다.",
            "动效强度": "모션 강도",
            "影响 Hover、按压、工作区切换和相关动画": "Hover, 누름, 작업 공간 전환 및 관련 애니메이션에 영향을 줍니다.",
            "环境呼吸": "환경 호흡",
            "窗口激活时显示极低频背景亮度变化": "창이 활성화된 동안 매우 느린 배경 밝기 변화를 표시합니다.",
            "粒子背景": "입자 배경",
            "少量低速点光；默认关闭，不影响按钮命中区": "소수의 느린 광점을 표시합니다. 기본적으로 꺼져 있으며 버튼 클릭 영역을 바꾸지 않습니다.",
            "视差与局部高光": "시차 및 국소 하이라이트",
            "只改变光影，不移动控件点击区域": "빛과 그림자만 바꾸며 클릭 영역은 이동하지 않습니다.",
            "高级 3D": "고급 3D",
            "仅限轻微空间层次；Reduce Motion 时归零": "미세한 공간 깊이에만 사용하며 Reduce Motion에서는 비활성화됩니다.",
            "辅助功能优先于视觉预设。降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "접근성 설정이 시각 프리셋보다 우선합니다. 모션 또는 투명도를 줄여도 모든 기기 제어, Restore 및 로그 기능은 계속 사용할 수 있습니다.",
            "当前参数已偏离预设，自动标记为“自定义”。": "현재 값이 프리셋과 달라 사용자 설정으로 표시됩니다.",
            "锁定的 Restore 目标": "고정된 Restore 대상",
            "查看锁定目标与本次日志策略": "고정 대상 및 이번 로그 정책 보기",
            "控制目标不会被左侧端口或右侧查看端口切换": "왼쪽 제어 포트 또는 오른쪽 보기 포트를 바꿔도 제어 대상은 변경되지 않습니다.",
            "Restore 尝试：": "Restore 시도: ",
            "Restore 实时输出": "Restore 실시간 출력",
            "cfgutil 内存尾部": "cfgutil 메모리 테일",
            "此面板仅展示当前 cfgutil 子进程的有界内存输出；原始日志保存和 RLM 状态以锁定任务摘要为准。": "이 패널은 현재 cfgutil 하위 프로세스의 제한된 메모리 출력만 표시합니다. raw 로그 저장 및 RLM 상태는 잠긴 작업 요약에 표시됩니다.",
            "等待 cfgutil 输出…": "cfgutil 출력 대기 중…",
            "cfgutil 尚未实际启动；当前没有子进程输出。": "cfgutil이 아직 실제로 시작되지 않아 하위 프로세스 출력이 없습니다.",
            "Restore 正在执行；取消入口保持可见。": "Restore 실행 중이며 취소는 항상 표시됩니다.",
            "Restore 启动准备中；cfgutil 尚未确认运行。": "Restore 시작을 준비 중이며 cfgutil 실행은 아직 확인되지 않았습니다.",
            "本次原始日志：已请求保存": "이번 원본 로그: 저장 요청됨",
            "本次原始日志：未保存": "이번 원본 로그: 저장 안 함",
            "USB 观察已看到设备，但接口树尚无可靠物理归属。": "USB 관찰에서는 기기를 확인했지만 인터페이스 트리에 신뢰할 수 있는 물리 포트 귀속이 없습니다.",
            "Helper：": "Helper: ",
            "已授权": "승인됨",
            "未授权": "승인되지 않음",
            "检测失败": "검사 실패",
            "已启用": "활성화됨",
            "已选择": "선택됨",
            "未选择": "선택되지 않음",
        ],
    ]

    private static let firmwarePreferencesFix: [String: [String: String]] = [
        "en": [
            "固件偏好": "Firmware Preferences",
            "偏好只决定 Restore 准备时的候选固件，不会自动开始刷机，也不会绕过文件身份、BuildManifest 与兼容性复验。": "Preferences only choose Restore preparation candidates. They never start a restore or bypass file identity, BuildManifest, and compatibility revalidation.",
            "本地固件库": "Local Firmware Library",
            "添加固件文件夹…": "Add Firmware Folder…",
            "刷新固件库": "Refresh Firmware Library",
            "个可用固件": "usable firmware files",
            "尚未设置全局默认": "No global default configured",
            "选择全局默认固件": "Choose Global Default Firmware",
            "全局默认固件": "Global Default Firmware",
            "全局默认只是跨机型首选。机型专属默认优先于全局默认；兼容性不足时仍需人工确认。": "A global default is only a cross-model preference. A model default takes precedence, and manual confirmation is still required when compatibility is uncertain.",
            "机型默认固件": "Model Default Firmware",
            "尚未配置机型默认固件": "No model default firmware configured",
            "添加机型默认固件": "Add Model Default Firmware",
            "机型标识符，例如 MacBookPro18,2": "Model identifier, e.g. MacBookPro18,2",
            "选择固件": "Choose Firmware",
            "已选择固件": "Firmware Selected",
            "添加": "Add",
            "使用当前设备机型：": "Use current model: ",
            "该机型标识符不在内置可靠机型目录中。": "This model identifier is not in the built-in verified model catalog.",
            "最近使用": "Recently Used",
            "尚无最近使用记录": "No recent use records",
            "尚无实际启动过 Restore 的固件记录": "No firmware has actually launched a Restore yet",
            "机型未知": "Model unknown",
            "使用": "Use",
            "更换": "Change",
            "删除": "Delete",
            "清除": "Clear",
            "设为全局默认": "Set as Global Default",
            "设为当前机型默认": "Set as Model Default",
            "备份并重置固件偏好…": "Back Up and Reset Firmware Preferences…",
            "固件偏好文件无法读取；已保留原文件，等待用户重新设置。": "The firmware preference file cannot be read. The original file was preserved and awaits an explicit reset.",
            "固件文件已移动、删除，或当前固件库尚未扫描到。": "The firmware file was moved, deleted, or has not been found by the current library scan.",
            "固件内容身份已变化（大小或 BuildManifest 不同），原偏好不会自动替换为另一份文件。": "The firmware file identity changed. The preference is not silently replaced with another file.",
            "该固件是 iCloud 占位文件，请先下载到本机。": "This firmware is an iCloud placeholder. Download it locally first.",
            "该固件当前无法读取。": "This firmware cannot currently be read.",
            "固件已损坏或缺少有效 BuildManifest。": "The firmware is damaged or lacks a valid BuildManifest.",
            "固件文件存在多个重定位候选，需人工确认。": "Multiple relocation candidates exist for this firmware; manual confirmation is required.",
            "固件文件身份与固件库记录一致。": "The firmware file identity matches the library record.",
            "固件文件身份与 BuildManifest 复验通过。": "The firmware identity and BuildManifest revalidation passed.",
            "当前机型默认固件不可用。": "The current model-default firmware is unavailable.",
            "全局默认固件不可用。": "The global default firmware is unavailable.",
            "macOS 系统辅助功能": "macOS System Accessibility",
            "系统状态（只读）": "System Status (Read Only)",
            "不会修改 macOS 全局设置": "Does not change macOS global settings",
            "打开 macOS 辅助功能设置…": "Open macOS Accessibility Settings…",
            "无法打开 macOS 辅助功能设置。": "Unable to open macOS Accessibility Settings.",
            "系统辅助功能优先于视觉预设。应用内动效强度不会改写这些系统状态；降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "System accessibility overrides visual presets. In-app motion strength never changes these system states, and all device control, Restore, and logging remain available with reduced motion or transparency.",
            "Restore 准备中": "Preparing Restore",
            "Restore 已结束": "Restore Finished",
            "等待真实活动": "Waiting for Real Activity",
            "整体进度：未知": "Overall Progress: Unknown",
            "等待 cfgutil 真实阶段输出。": "Waiting for a real cfgutil stage.",
            "cfgutil 尚未报告可识别的阶段。": "cfgutil has not reported a recognizable stage.",
            "该百分比只对应当前 Step，不能推导整体完成情况。": "This percentage applies only to the current Step and cannot be used to infer overall completion.",
            "cfgutil 已报告当前阶段完成，等待下一阶段真实输出。": "cfgutil reported that the current stage is complete. Waiting for the next real stage.",
            "设备操作已结束，结果来自 cfgutil 终态。": "Device activity ended; the result is the cfgutil terminal outcome.",
        ],
        "zh-Hant": [
            "固件偏好": "韌體偏好",
            "偏好只决定 Restore 准备时的候选固件，不会自动开始刷机，也不会绕过文件身份、BuildManifest 与兼容性复验。": "偏好只決定 Restore 準備時的候選韌體，不會自動開始刷機，也不會略過檔案身分、BuildManifest 與相容性複驗。",
            "本地固件库": "本機韌體庫",
            "添加固件文件夹…": "加入韌體資料夾…",
            "刷新固件库": "重新整理韌體庫",
            "个可用固件": "個可用韌體",
            "尚未设置全局默认": "尚未設定全域預設",
            "选择全局默认固件": "選擇全域預設韌體",
            "全局默认固件": "全域預設韌體",
            "全局默认只是跨机型首选。机型专属默认优先于全局默认；兼容性不足时仍需人工确认。": "全域預設只是跨機型的首選。機型專屬預設優先，相容性不足時仍需人工確認。",
            "机型默认固件": "機型預設韌體",
            "尚未配置机型默认固件": "尚未設定機型預設韌體",
            "添加机型默认固件": "加入機型預設韌體",
            "机型标识符，例如 MacBookPro18,2": "機型識別碼，例如 MacBookPro18,2",
            "选择固件": "選擇韌體",
            "已选择固件": "已選擇韌體",
            "添加": "加入",
            "使用当前设备机型：": "使用目前裝置機型：",
            "该机型标识符不在内置可靠机型目录中。": "此機型識別碼不在內建可靠機型目錄中。",
            "最近使用": "最近使用過的",
            "尚无最近使用记录": "尚無最近使用記錄",
            "尚无实际启动过 Restore 的固件记录": "尚無實際啟動過 Restore 的韌體記錄",
            "机型未知": "機型未知",
            "使用": "使用",
            "更换": "更換",
            "删除": "刪除",
            "清除": "清除",
            "设为全局默认": "設為全域預設",
            "设为当前机型默认": "設為目前機型預設",
            "备份并重置固件偏好…": "備份並重設韌體偏好…",
            "固件偏好文件无法读取；已保留原文件，等待用户重新设置。": "韌體偏好檔案無法讀取；已保留原檔案，等待使用者明確重設。",
            "固件文件已移动、删除，或当前固件库尚未扫描到。": "韌體檔案已移動、刪除，或目前韌體庫尚未掃描到。",
            "固件内容身份已变化（大小或 BuildManifest 不同），原偏好不会自动替换为另一份文件。": "韌體檔案身分已變更，原偏好不會自動替換成另一個檔案。",
            "该固件是 iCloud 占位文件，请先下载到本机。": "此韌體是 iCloud 預留檔，請先下載到本機。",
            "该固件当前无法读取。": "此韌體目前無法讀取。",
            "固件已损坏或缺少有效 BuildManifest。": "韌體已損壞或缺少有效 BuildManifest。",
            "固件文件存在多个重定位候选，需人工确认。": "韌體檔案存在多個重新定位候選，需人工確認。",
            "固件文件身份与固件库记录一致。": "韌體檔案身分與韌體庫記錄一致。",
            "固件文件身份与 BuildManifest 复验通过。": "韌體檔案身分與 BuildManifest 複驗通過。",
            "当前机型默认固件不可用。": "目前機型預設韌體不可用。",
            "全局默认固件不可用。": "全域預設韌體不可用。",
            "macOS 系统辅助功能": "macOS 系統輔助功能",
            "系统状态（只读）": "系統狀態（唯讀）",
            "不会修改 macOS 全局设置": "不會修改 macOS 全域設定",
            "打开 macOS 辅助功能设置…": "開啟 macOS 輔助功能設定…",
            "无法打开 macOS 辅助功能设置。": "無法開啟 macOS 輔助功能設定。",
            "系统辅助功能优先于视觉预设。应用内动效强度不会改写这些系统状态；降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "系統輔助功能優先於視覺預設。應用內動效強度不會改寫這些系統狀態；降低動效或透明度後，所有裝置控制、Restore 與日誌功能仍可使用。",
            "Restore 准备中": "Restore 準備中",
            "Restore 已结束": "Restore 已結束",
            "等待真实活动": "等待真實活動",
            "整体进度：未知": "整體進度：未知",
            "等待 cfgutil 真实阶段输出。": "等待 cfgutil 真實階段輸出。",
            "cfgutil 尚未报告可识别的阶段。": "cfgutil 尚未回報可辨識的階段。",
            "该百分比只对应当前 Step，不能推导整体完成情况。": "此百分比僅對應目前 Step，不能推導整體完成情況。",
            "cfgutil 已报告当前阶段完成，等待下一阶段真实输出。": "cfgutil 已回報目前階段完成，正在等待下一階段的真實輸出。",
            "设备操作已结束，结果来自 cfgutil 终态。": "裝置操作已結束，結果來自 cfgutil 終態。",
        ],
        "ja": [
            "固件偏好": "ファームウェア設定",
            "偏好只决定 Restore 准备时的候选固件，不会自动开始刷机，也不会绕过文件身份、BuildManifest 与兼容性复验。": "設定は Restore 準備時の候補を選ぶだけで、自動開始やファイル ID、BuildManifest、互換性の再検証を省略しません。",
            "本地固件库": "ローカルファームウェアライブラリ",
            "添加固件文件夹…": "ファームウェアフォルダを追加…",
            "刷新固件库": "ファームウェアライブラリを更新",
            "个可用固件": "個の利用可能なファームウェア",
            "尚未设置全局默认": "グローバル既定は未設定",
            "选择全局默认固件": "グローバル既定ファームウェアを選択",
            "全局默认固件": "グローバル既定ファームウェア",
            "全局默认只是跨机型首选。机型专属默认优先于全局默认；兼容性不足时仍需人工确认。": "グローバル既定は機種をまたぐ候補です。機種別既定が優先され、互換性が不明な場合は手動確認が必要です。",
            "机型默认固件": "機種別既定ファームウェア",
            "尚未配置机型默认固件": "機種別既定ファームウェアは未設定",
            "添加机型默认固件": "機種別既定ファームウェアを追加",
            "机型标识符，例如 MacBookPro18,2": "機種 ID（例: MacBookPro18,2）",
            "选择固件": "ファームウェアを選択",
            "已选择固件": "選択済み",
            "添加": "追加",
            "使用当前设备机型：": "現在の機種を使用: ",
            "该机型标识符不在内置可靠机型目录中。": "この機種 ID は内蔵の検証済み機種カタログにありません。",
            "最近使用": "最近使ったもの",
            "尚无最近使用记录": "最近使用の記録はありません",
            "尚无实际启动过 Restore 的固件记录": "Restore を実際に開始したファームウェアはまだありません",
            "机型未知": "機種不明",
            "使用": "使用",
            "更换": "変更",
            "删除": "削除",
            "清除": "消去",
            "设为全局默认": "グローバル既定に設定",
            "设为当前机型默认": "現在の機種の既定に設定",
            "备份并重置固件偏好…": "バックアップして設定をリセット…",
            "固件偏好文件无法读取；已保留原文件，等待用户重新设置。": "ファームウェア設定ファイルを読み取れません。元ファイルを保持し、明示的なリセットを待っています。",
            "固件文件已移动、删除，或当前固件库尚未扫描到。": "ファームウェアファイルが移動・削除されたか、現在のライブラリで未検出です。",
            "固件内容身份已变化（大小或 BuildManifest 不同），原偏好不会自动替换为另一份文件。": "ファイル ID が変わりました。別ファイルへ自動置換しません。",
            "该固件是 iCloud 占位文件，请先下载到本机。": "iCloud のプレースホルダです。先にローカルへダウンロードしてください。",
            "该固件当前无法读取。": "このファームウェアは現在読み取れません。",
            "固件已损坏或缺少有效 BuildManifest。": "ファームウェアが破損しているか、有効な BuildManifest がありません。",
            "固件文件存在多个重定位候选，需人工确认。": "再配置候補が複数あるため、手動確認が必要です。",
            "固件文件身份与固件库记录一致。": "ファイル ID はライブラリ記録と一致します。",
            "固件文件身份与 BuildManifest 复验通过。": "ファイル ID と BuildManifest の再検証に合格しました。",
            "当前机型默认固件不可用。": "現在の機種別既定ファームウェアは利用できません。",
            "全局默认固件不可用。": "グローバル既定ファームウェアは利用できません。",
            "macOS 系统辅助功能": "macOS システムアクセシビリティ",
            "系统状态（只读）": "システム状態（読み取り専用）",
            "不会修改 macOS 全局设置": "macOS のグローバル設定は変更しません",
            "打开 macOS 辅助功能设置…": "macOS アクセシビリティ設定を開く…",
            "无法打开 macOS 辅助功能设置。": "macOS アクセシビリティ設定を開けません。",
            "系统辅助功能优先于视觉预设。应用内动效强度不会改写这些系统状态；降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "システムのアクセシビリティが視覚プリセットより優先されます。アプリ内の動きの強さはシステム状態を変更せず、低減後もすべての制御、Restore、ログ機能を利用できます。",
            "Restore 准备中": "Restore 準備中",
            "Restore 已结束": "Restore 終了",
            "等待真实活动": "実際のアクティビティを待機",
            "整体进度：未知": "全体進捗：不明",
            "等待 cfgutil 真实阶段输出。": "cfgutil の実際の段階出力を待機しています。",
            "cfgutil 尚未报告可识别的阶段。": "cfgutil は認識可能な段階をまだ報告していません。",
            "该百分比只对应当前 Step，不能推导整体完成情况。": "この割合は現在の Step のみに対応し、全体の完了状況は推定できません。",
            "cfgutil 已报告当前阶段完成，等待下一阶段真实输出。": "cfgutil は現在の段階が完了したと報告しました。次の実際の段階出力を待っています。",
            "设备操作已结束，结果来自 cfgutil 终态。": "デバイス操作は終了し、結果は cfgutil の終端状態です。",
        ],
        "ko": [
            "固件偏好": "펌웨어 환경설정",
            "偏好只决定 Restore 准备时的候选固件，不会自动开始刷机，也不会绕过文件身份、BuildManifest 与兼容性复验。": "환경설정은 Restore 준비 후보만 선택하며 자동 시작이나 파일 ID, BuildManifest, 호환성 재검증을 생략하지 않습니다.",
            "本地固件库": "로컬 펌웨어 라이브러리",
            "添加固件文件夹…": "펌웨어 폴더 추가…",
            "刷新固件库": "펌웨어 라이브러리 새로 고침",
            "个可用固件": "개의 사용 가능한 펌웨어",
            "尚未设置全局默认": "전역 기본값이 설정되지 않음",
            "选择全局默认固件": "전역 기본 펌웨어 선택",
            "全局默认固件": "전역 기본 펌웨어",
            "全局默认只是跨机型首选。机型专属默认优先于全局默认；兼容性不足时仍需人工确认。": "전역 기본값은 여러 모델에 공통된 선호일 뿐입니다. 모델별 기본값이 우선하며 호환성이 불확실하면 수동 확인이 필요합니다.",
            "机型默认固件": "모델별 기본 펌웨어",
            "尚未配置机型默认固件": "모델별 기본 펌웨어가 없습니다",
            "添加机型默认固件": "모델별 기본 펌웨어 추가",
            "机型标识符，例如 MacBookPro18,2": "모델 식별자, 예: MacBookPro18,2",
            "选择固件": "펌웨어 선택",
            "已选择固件": "펌웨어 선택됨",
            "添加": "추가",
            "使用当前设备机型：": "현재 기기 모델 사용: ",
            "该机型标识符不在内置可靠机型目录中。": "이 모델 식별자는 내장 검증 모델 목록에 없습니다.",
            "最近使用": "최근 사용",
            "尚无最近使用记录": "최근 사용 기록 없음",
            "尚无实际启动过 Restore 的固件记录": "실제로 Restore를 시작한 펌웨어 기록이 없습니다",
            "机型未知": "모델 알 수 없음",
            "使用": "사용",
            "更换": "변경",
            "删除": "삭제",
            "清除": "지우기",
            "设为全局默认": "전역 기본값으로 설정",
            "设为当前机型默认": "현재 모델 기본값으로 설정",
            "备份并重置固件偏好…": "백업 후 펌웨어 설정 재설정…",
            "固件偏好文件无法读取；已保留原文件，等待用户重新设置。": "펌웨어 설정 파일을 읽을 수 없습니다. 원본을 보존하고 명시적 재설정을 기다립니다.",
            "固件文件已移动、删除，或当前固件库尚未扫描到。": "펌웨어 파일이 이동 또는 삭제되었거나 현재 라이브러리 검사에서 발견되지 않았습니다.",
            "固件内容身份已变化（大小或 BuildManifest 不同），原偏好不会自动替换为另一份文件。": "펌웨어 파일 ID가 변경되어 다른 파일로 자동 대체하지 않습니다.",
            "该固件是 iCloud 占位文件，请先下载到本机。": "이 펌웨어는 iCloud 자리 표시자입니다. 먼저 로컬로 다운로드하세요.",
            "该固件当前无法读取。": "이 펌웨어를 현재 읽을 수 없습니다.",
            "固件已损坏或缺少有效 BuildManifest。": "펌웨어가 손상되었거나 유효한 BuildManifest가 없습니다.",
            "固件文件存在多个重定位候选，需人工确认。": "여러 재배치 후보가 있어 수동 확인이 필요합니다.",
            "固件文件身份与固件库记录一致。": "펌웨어 파일 ID가 라이브러리 기록과 일치합니다.",
            "固件文件身份与 BuildManifest 复验通过。": "펌웨어 파일 ID와 BuildManifest 재검증을 통과했습니다.",
            "当前机型默认固件不可用。": "현재 모델 기본 펌웨어를 사용할 수 없습니다.",
            "全局默认固件不可用。": "전역 기본 펌웨어를 사용할 수 없습니다.",
            "macOS 系统辅助功能": "macOS 시스템 손쉬운 사용",
            "系统状态（只读）": "시스템 상태(읽기 전용)",
            "不会修改 macOS 全局设置": "macOS 전역 설정을 변경하지 않음",
            "打开 macOS 辅助功能设置…": "macOS 손쉬운 사용 설정 열기…",
            "无法打开 macOS 辅助功能设置。": "macOS 손쉬운 사용 설정을 열 수 없습니다.",
            "系统辅助功能优先于视觉预设。应用内动效强度不会改写这些系统状态；降低动效或透明度后，全部设备控制、Restore 与日志功能保持可用。": "시스템 손쉬운 사용 설정이 시각 프리셋보다 우선합니다. 앱 내 모션 강도는 시스템 상태를 바꾸지 않으며 모션 또는 투명도를 줄여도 모든 기기 제어, Restore 및 로그 기능을 사용할 수 있습니다.",
            "Restore 准备中": "Restore 준비 중",
            "Restore 已结束": "Restore 종료됨",
            "等待真实活动": "실제 활동 대기 중",
            "整体进度：未知": "전체 진행률: 알 수 없음",
            "等待 cfgutil 真实阶段输出。": "실제 cfgutil 단계 출력을 기다리는 중입니다.",
            "cfgutil 尚未报告可识别的阶段。": "cfgutil이 아직 인식 가능한 단계를 보고하지 않았습니다.",
            "该百分比只对应当前 Step，不能推导整体完成情况。": "이 백분율은 현재 Step에만 적용되며 전체 완료율을 추정하는 데 사용할 수 없습니다.",
            "cfgutil 已报告当前阶段完成，等待下一阶段真实输出。": "cfgutil이 현재 단계 완료를 보고했습니다. 다음 실제 단계 출력을 기다리는 중입니다.",
            "设备操作已结束，结果来自 cfgutil 终态。": "기기 작업이 종료되었으며 결과는 cfgutil 최종 상태입니다.",
        ],
    ]

    static func times(_ count: Int) -> String {
        switch code() {
        case "en": return count == 1 ? "1 time" : "\(count) times"
        case "zh-Hant": return "\(count) 次"
        case "ja": return "\(count) 回"
        case "ko": return "\(count) 회"
        default: return "\(count) 次"
        }
    }

    static func currentRestoreStage(_ stage: String) -> String {
        switch code() {
        case "en": return "Current stage: \(stage)"
        case "zh-Hant": return "目前階段：\(stage)"
        case "ja": return "現在の段階：\(stage)"
        case "ko": return "현재 단계: \(stage)"
        default: return "当前阶段：\(stage)"
        }
    }

    static func ports(_ count: Int) -> String {
        switch code() {
        case "en": return count == 1 ? "1 interface" : "\(count) interfaces"
        case "zh-Hant": return "\(count) 個介面"
        case "ja": return "\(count) ポート"
        case "ko": return "인터페이스 \(count)개"
        default: return "\(count) 个接口"
        }
    }


    static func portLocation(side: String, location: String) -> String {
        let knownSide: String?
        switch (code(), side) {
        case ("en", "左侧"): knownSide = "Left"
        case ("en", "右侧"): knownSide = "Right"
        case ("en", "正面"): knownSide = "Front"
        case ("en", "背面"): knownSide = "Rear"
        case ("zh-Hant", "左侧"): knownSide = "左側"
        case ("zh-Hant", "右侧"): knownSide = "右側"
        case ("zh-Hant", "正面"): knownSide = "正面"
        case ("zh-Hant", "背面"): knownSide = "背面"
        case ("ja", "左侧"): knownSide = "左"
        case ("ja", "右侧"): knownSide = "右"
        case ("ja", "正面"): knownSide = "前面"
        case ("ja", "背面"): knownSide = "背面"
        case ("ko", "左侧"): knownSide = "왼쪽"
        case ("ko", "右侧"): knownSide = "오른쪽"
        case ("ko", "正面"): knownSide = "앞면"
        case ("ko", "背面"): knownSide = "뒷면"
        case ("zh-Hans", "左侧"): knownSide = "左侧"
        case ("zh-Hans", "右侧"): knownSide = "右侧"
        case ("zh-Hans", "正面"): knownSide = "正面"
        case ("zh-Hans", "背面"): knownSide = "背面"
        default: knownSide = nil
        }
        let prefix: String
        switch code() {
        case "en": prefix = "Location"
        case "zh-Hant": prefix = "位置"
        case "ja": prefix = "位置"
        case "ko": prefix = "위치"
        default: prefix = "位置"
        }
        guard let knownSide, !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let unknown: String
            switch code() {
            case "en": unknown = "Unknown"
            case "zh-Hant": unknown = "未知"
            case "ja": unknown = "不明"
            case "ko": unknown = "알 수 없음"
            default: unknown = "未知"
            }
            return "\(prefix): \(unknown)"
        }
        return "\(prefix): \(knownSide) · \(location)"
    }


    static func connectionSummary(location: String) -> String {
        switch code() {
        case "en": return "Current connection: USB location \(location)"
        case "zh-Hant": return "目前連接：USB location \(location)"
        case "ja": return "現在の接続：USB location \(location)"
        case "ko": return "현재 연결: USB location \(location)"
        default: return "当前连接：USB location \(location)"
        }
    }
    static func customCalibrationSummary(label: String, physicalPort: String) -> String {
        switch code() {
        case "en": return "Custom calibration: \(label) · \(physicalPort)"
        case "zh-Hant": return "自訂校準：\(label) · \(physicalPort)"
        case "ja": return "カスタム校正：\(label) · \(physicalPort)"
        case "ko": return "사용자 보정: \(label) · \(physicalPort)"
        default: return "自定义校准：\(label) · \(physicalPort)"
        }
    }

    /// R10：预热刷机引擎 / Configurator 残留清理 / 独立预热包释放。
    private static let prewarmR10: [String: [String: String]] = [
        "en": [
            " · 可删除 ": " · deletable ",
            " 个预热包。": " prewarm bundle(s).",
            " 秒）": " s)",
            " 项": " items",
            " 项 · 占用 ": " items · ",
            " 项。": " item(s).",
            " 项失败（可能有刷机正在进行）。": " failed (a restore may be in progress).",
            " 项；": " item(s); ",
            "Configurator 临时目录残留（restore_bundle_*）": "Configurator temporary residue (restore_bundle_*)",
            "IPSW 不存在或不可读。": "The IPSW does not exist or is unreadable.",
            "MRA 预热包（可选）": "MRA prewarm bundles (optional)",
            "不是可预热的 Universal Mac IPSW。": "Not a prewarmable Universal Mac IPSW.",
            "不是普通文件。": "Not a regular file.",
            "不是目录": "Not a directory",
            "不是直接子项": "Not a direct child",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil": "Only speeds up erase Restore on M-series Macs; Revive and T2 still use the official cfgutil.",
            "仅解包本地 IPSW 以加速 M 系列抹盘 Restore；不会自动刷机。": "Only unpacks a local IPSW to speed up M-series erase Restore; it never starts a restore automatically.",
            "冷却中（剩余 ": "Cooling down (remaining ",
            "冷却状态未知": "Cooling state unknown",
            "列出并管理 MRA 预热包": "List and manage MRA prewarm bundles",
            "删除为永久删除，不会进入废纸篓；删除前会再次检查进程/操作锁、10 分钟冷却期和 inode，任何一项不安全即拒绝。本区块只删除 Configurator 临时残留，不会删除 MRA 预热包。": "Deletion is permanent and does not use the Trash; before deleting, the process/operation lock, 10-minute cooling period, and inode are checked again, and any unsafe condition is refused. This section deletes only Configurator temporary residue, never MRA prewarm bundles.",
            "刷新占用": "Refresh usage",
            "只扫描三个精确临时目录的直接子项 restore_bundle_*；普通用户权限，绝不递归、绝不走 root，也不会触碰 IPSW、Blueprints、客户数据或 MRA 预热包。": "Scans only direct children named restore_bundle_* under three exact temporary directories, with normal user privileges: never recursive, never root, never touching IPSW, Blueprints, customer data, or MRA prewarm bundles.",
            "可删除": "Deletable",
            "名称不在白名单": "Name not whitelisted",
            "启用预热刷机引擎": "Enable prewarm restore engine",
            "存储位置": "Storage location",
            "尚未预热任何固件。": "No firmware has been prewarmed yet.",
            "已关闭：固件列表不再显示预热入口；已预热的解包副本仍保留，可随时释放。": "Off: the firmware list no longer shows prewarm entries; existing unpacked copies are kept and can be released anytime.",
            "已独立释放全部预热包：": "Released all prewarm bundles separately: ",
            "已独立释放：": "Released separately: ",
            "已释放 ": "Released ",
            "已释放：": "Released: ",
            "已预热": "Prewarmed",
            "已预热：": "Prewarmed: ",
            "异属主：": "Different owner: ",
            "当前有活跃进程或恢复操作，批量删除已禁用。": "An active process or restore operation is running; batch delete is disabled.",
            "操作占用：": "Operation in progress: ",
            "无法创建预热存储目录。": "Cannot create the prewarm storage directory.",
            "未勾选：本区块不列出预热包，也不会删除任何预热包。": "Unchecked: this section lists no prewarm bundles and deletes nothing.",
            "校验中…": "Verifying…",
            "残留占用：": "Residue usage: ",
            "永久删除全部可删除项…": "Permanently delete all deletable items…",
            "状态未知（禁止删除）": "Status unknown (deletion blocked)",
            "独立释放": "Release separately",
            "确认永久删除这个刷机缓存目录？": "Permanently delete this restore cache directory?",
            "符号链接（拒绝跟随）": "Symbolic link (not followed)",
            "该路径已是恢复包目录，无需重复预热。": "That path is already a restore bundle directory; no need to prewarm again.",
            "读取失败：": "Read failed: ",
            "进程占用：": "Process active: ",
            "释放": "Release",
            "释放全部": "Release all",
            "释放全部预热包": "Release all prewarm bundles",
            "释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。": "Release deletes only MRA's unpacked copy, never the original IPSW; it is refused while a restore is running.",
            "释放失败：可能有刷机正在进行，或存储不可写。": "Release failed: a restore may be in progress, or storage is not writable.",
            "释放这个 MRA 预热包；不会删除原始 IPSW。": "Release this MRA prewarm bundle; the original IPSW is not deleted.",
            "重试": "Retry",
            "预热": "Prewarm",
            "预热中…": "Prewarming…",
            "预热刷机引擎": "Prewarm Restore Engine",
            "预热包完整性校验失败。": "Prewarm bundle integrity verification failed.",
            "预热失败": "Prewarm failed",
            "预热失败。": "Prewarm failed.",
            "预热引擎工作中…": "Prewarm engine working…",
            "预热引擎正忙，暂不能释放。": "The prewarm engine is busy; cannot release now.",
            "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。": "Unchecked by default. Configurator batch deletion never removes MRA prewarm bundles; only this section's independent release deletes unpacked copies, and the original IPSW is untouched.",
            "验证": "Verify",
            "只读复核预热包完整性；大包可能需要较长时间。": "Read-only integrity verification of the prewarm bundle; large bundles may take a while.",
            "完整性校验通过：": "Integrity verification passed: ",
            "发布时已完成完整性扫描；可在设置中重新校验。": "Integrity was scanned at publish time; you can verify again in Settings.",
        ],
        "zh-Hant": [
            " · 可删除 ": " · 可刪除 ",
            " 个预热包。": " 個預熱包。",
            " 秒）": " 秒）",
            " 项": " 項",
            " 项 · 占用 ": " 項 · 佔用 ",
            " 项。": " 項。",
            " 项失败（可能有刷机正在进行）。": " 項失敗（可能有刷機正在進行）。",
            " 项；": " 項；",
            "Configurator 临时目录残留（restore_bundle_*）": "Configurator 暫存目錄殘留（restore_bundle_*）",
            "IPSW 不存在或不可读。": "IPSW 不存在或無法讀取。",
            "MRA 预热包（可选）": "MRA 預熱包（選用）",
            "不是可预热的 Universal Mac IPSW。": "不是可預熱的 Universal Mac IPSW。",
            "不是普通文件。": "不是一般檔案。",
            "不是目录": "不是目錄",
            "不是直接子项": "不是直接子項",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil": "僅加速 M 系列抹盤 Restore，Revive 與 T2 仍走官方 cfgutil",
            "仅解包本地 IPSW 以加速 M 系列抹盘 Restore；不会自动刷机。": "僅解包本機 IPSW 以加速 M 系列抹盤 Restore；不會自動刷機。",
            "冷却中（剩余 ": "冷卻中（剩餘 ",
            "冷却状态未知": "冷卻狀態未知",
            "列出并管理 MRA 预热包": "列出並管理 MRA 預熱包",
            "删除为永久删除，不会进入废纸篓；删除前会再次检查进程/操作锁、10 分钟冷却期和 inode，任何一项不安全即拒绝。本区块只删除 Configurator 临时残留，不会删除 MRA 预热包。": "刪除為永久刪除，不會進入垃圾桶；刪除前會再次檢查程序/操作鎖、10 分鐘冷卻期和 inode，任何一項不安全即拒絕。本區塊只刪除 Configurator 暫存殘留，不會刪除 MRA 預熱包。",
            "刷新占用": "重新整理佔用",
            "只扫描三个精确临时目录的直接子项 restore_bundle_*；普通用户权限，绝不递归、绝不走 root，也不会触碰 IPSW、Blueprints、客户数据或 MRA 预热包。": "只掃描三個精確暫存目錄的直接子項 restore_bundle_*；一般使用者權限，絕不遞迴、絕不走 root，也不會碰觸 IPSW、Blueprints、客戶資料或 MRA 預熱包。",
            "可删除": "可刪除",
            "名称不在白名单": "名稱不在白名單",
            "启用预热刷机引擎": "啟用預熱刷機引擎",
            "存储位置": "儲存位置",
            "尚未预热任何固件。": "尚未預熱任何韌體。",
            "已关闭：固件列表不再显示预热入口；已预热的解包副本仍保留，可随时释放。": "已關閉：韌體列表不再顯示預熱入口；已預熱的解包副本仍保留，可隨時釋放。",
            "已独立释放全部预热包：": "已獨立釋放全部預熱包：",
            "已独立释放：": "已獨立釋放：",
            "已释放 ": "已釋放 ",
            "已释放：": "已釋放：",
            "已预热": "已預熱",
            "已预热：": "已預熱：",
            "异属主：": "異屬主：",
            "当前有活跃进程或恢复操作，批量删除已禁用。": "目前有活躍程序或復原操作，批次刪除已停用。",
            "操作占用：": "操作佔用：",
            "无法创建预热存储目录。": "無法建立預熱儲存目錄。",
            "未勾选：本区块不列出预热包，也不会删除任何预热包。": "未勾選：本區塊不列出預熱包，也不會刪除任何預熱包。",
            "校验中…": "校驗中…",
            "残留占用：": "殘留佔用：",
            "永久删除全部可删除项…": "永久刪除全部可刪除項…",
            "状态未知（禁止删除）": "狀態未知（禁止刪除）",
            "独立释放": "獨立釋放",
            "确认永久删除这个刷机缓存目录？": "確認永久刪除這個刷機快取目錄？",
            "符号链接（拒绝跟随）": "符號連結（拒絕跟隨）",
            "该路径已是恢复包目录，无需重复预热。": "該路徑已是復原包目錄，無需重複預熱。",
            "读取失败：": "讀取失敗：",
            "进程占用：": "程序佔用：",
            "释放": "釋放",
            "释放全部": "釋放全部",
            "释放全部预热包": "釋放全部預熱包",
            "释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。": "釋放只會刪除 MRA 的解包副本，不會刪除原始 IPSW；有刷機進行時會被管理器拒絕。",
            "释放失败：可能有刷机正在进行，或存储不可写。": "釋放失敗：可能有刷機正在進行，或儲存不可寫入。",
            "释放这个 MRA 预热包；不会删除原始 IPSW。": "釋放這個 MRA 預熱包；不會刪除原始 IPSW。",
            "重试": "重試",
            "预热": "預熱",
            "预热中…": "預熱中…",
            "预热刷机引擎": "預熱刷機引擎",
            "预热包完整性校验失败。": "預熱包完整性校驗失敗。",
            "预热失败": "預熱失敗",
            "预热失败。": "預熱失敗。",
            "预热引擎工作中…": "預熱引擎工作中…",
            "预热引擎正忙，暂不能释放。": "預熱引擎正忙，暫不能釋放。",
            "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。": "預設不勾選。Configurator 的批次刪除永遠不會刪除 MRA 預熱包；只有本區塊的獨立釋放會刪除解包副本，原始 IPSW 不受影響。",
            "验证": "驗證",
            "只读复核预热包完整性；大包可能需要较长时间。": "唯讀複核預熱包完整性；大包可能需要較長時間。",
            "完整性校验通过：": "完整性校驗通過：",
            "发布时已完成完整性扫描；可在设置中重新校验。": "發佈時已完成完整性掃描；可在設定中重新校驗。",
        ],
        "ja": [
            " · 可删除 ": " · 削除可能 ",
            " 个预热包。": " 件のウォームアップバンドル。",
            " 秒）": " 秒）",
            " 项": " 件",
            " 项 · 占用 ": " 件 · 使用 ",
            " 项。": " 件。",
            " 项失败（可能有刷机正在进行）。": " 件失敗（復元が実行中の可能性）。",
            " 项；": " 件；",
            "Configurator 临时目录残留（restore_bundle_*）": "Configurator 一時フォルダの残留（restore_bundle_*）",
            "IPSW 不存在或不可读。": "IPSW が存在しないか読み取れません。",
            "MRA 预热包（可选）": "MRA ウォームアップバンドル（任意）",
            "不是可预热的 Universal Mac IPSW。": "ウォームアップ可能な Universal Mac IPSW ではありません。",
            "不是普通文件。": "通常のファイルではありません。",
            "不是目录": "フォルダではありません",
            "不是直接子项": "直接の子ではありません",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil": "M シリーズの消去 Restore のみ高速化します。Revive と T2 は引き続き公式 cfgutil を使用します。",
            "仅解包本地 IPSW 以加速 M 系列抹盘 Restore；不会自动刷机。": "ローカル IPSW を展開して M シリーズの消去 Restore を高速化するだけです。自動で復元は開始しません。",
            "冷却中（剩余 ": "クールダウン中（残り ",
            "冷却状态未知": "クールダウン状態不明",
            "列出并管理 MRA 预热包": "MRA ウォームアップバンドルを一覧・管理",
            "删除为永久删除，不会进入废纸篓；删除前会再次检查进程/操作锁、10 分钟冷却期和 inode，任何一项不安全即拒绝。本区块只删除 Configurator 临时残留，不会删除 MRA 预热包。": "削除は完全削除でゴミ箱には入りません。削除前にプロセス/操作ロック、10 分間のクールダウン、inode を再確認し、少しでも安全でなければ拒否します。このセクションは Configurator の一時的な残留のみを削除し、MRA ウォームアップバンドルは削除しません。",
            "刷新占用": "使用量を更新",
            "只扫描三个精确临时目录的直接子项 restore_bundle_*；普通用户权限，绝不递归、绝不走 root，也不会触碰 IPSW、Blueprints、客户数据或 MRA 预热包。": "3 つの正確な一時フォルダ直下の restore_bundle_* のみをスキャンします。通常ユーザー権限で、再帰も root も使わず、IPSW、Blueprints、顧客データ、MRA ウォームアップバンドルには触れません。",
            "可删除": "削除可能",
            "名称不在白名单": "名前がホワイトリスト外",
            "启用预热刷机引擎": "リストアエンジンのウォームアップを有効にする",
            "存储位置": "保存場所",
            "尚未预热任何固件。": "まだウォームアップされたファームウェアはありません。",
            "已关闭：固件列表不再显示预热入口；已预热的解包副本仍保留，可随时释放。": "オフ：ファームウェア一覧にウォームアップ入口は表示されません。既存の展開済みコピーは保持され、いつでも解放できます。",
            "已独立释放全部预热包：": "すべてのウォームアップバンドルを個別に解放しました：",
            "已独立释放：": "個別に解放しました：",
            "已释放 ": "解放 ",
            "已释放：": "解放しました：",
            "已预热": "ウォームアップ済み",
            "已预热：": "ウォームアップ済み：",
            "异属主：": "別所有者：",
            "当前有活跃进程或恢复操作，批量删除已禁用。": "実行中のプロセスまたは復元操作があるため、一括削除は無効です。",
            "操作占用：": "操作中：",
            "无法创建预热存储目录。": "ウォームアップ保存先フォルダを作成できません。",
            "未勾选：本区块不列出预热包，也不会删除任何预热包。": "オフ：このセクションはウォームアップバンドルを表示せず、何も削除しません。",
            "校验中…": "検証中…",
            "残留占用：": "残留使用量：",
            "永久删除全部可删除项…": "削除可能な項目をすべて完全削除…",
            "状态未知（禁止删除）": "状態不明（削除禁止）",
            "独立释放": "個別に解放",
            "确认永久删除这个刷机缓存目录？": "この復元キャッシュフォルダを完全削除しますか？",
            "符号链接（拒绝跟随）": "シンボリックリンク（追従しない）",
            "该路径已是恢复包目录，无需重复预热。": "そのパスは既に復元バンドルフォルダです。再度ウォームアップする必要はありません。",
            "读取失败：": "読み取り失敗：",
            "进程占用：": "プロセス使用中：",
            "释放": "解放",
            "释放全部": "すべて解放",
            "释放全部预热包": "すべてのウォームアップバンドルを解放",
            "释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。": "解放は MRA の展開済みコピーのみを削除し、元の IPSW は削除しません。復元の実行中はマネージャーが拒否します。",
            "释放失败：可能有刷机正在进行，或存储不可写。": "解放に失敗：復元が実行中か、ストレージに書き込めません。",
            "释放这个 MRA 预热包；不会删除原始 IPSW。": "この MRA ウォームアップバンドルを解放します。元の IPSW は削除しません。",
            "重试": "再試行",
            "预热": "ウォームアップ",
            "预热中…": "ウォームアップ中…",
            "预热刷机引擎": "リストアエンジンのウォームアップ",
            "预热包完整性校验失败。": "ウォームアップバンドルの整合性検証に失敗しました。",
            "预热失败": "ウォームアップ失敗",
            "预热失败。": "ウォームアップに失敗しました。",
            "预热引擎工作中…": "ウォームアップエンジン実行中…",
            "预热引擎正忙，暂不能释放。": "ウォームアップエンジンがビジーで解放できません。",
            "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。": "既定ではオフです。Configurator の一括削除が MRA ウォームアップバンドルを削除することはありません。このセクションの独立した解放だけが展開済みコピーを削除し、元の IPSW は影響を受けません。",
            "验证": "検証",
            "只读复核预热包完整性；大包可能需要较长时间。": "ウォームアップバンドルの整合性を読み取り専用で再検証します。大きなバンドルは時間がかかる場合があります。",
            "完整性校验通过：": "整合性検証に合格：",
            "发布时已完成完整性扫描；可在设置中重新校验。": "公開時に整合性スキャン済みです。設定で再検証できます。",
        ],
        "ko": [
            " · 可删除 ": " · 삭제 가능 ",
            " 个预热包。": " 개 예열 번들.",
            " 秒）": " 초)",
            " 项": " 항목",
            " 项 · 占用 ": " 항목 · ",
            " 项。": " 항목.",
            " 项失败（可能有刷机正在进行）。": " 항목 실패(복원이 진행 중일 수 있음).",
            " 项；": " 항목; ",
            "Configurator 临时目录残留（restore_bundle_*）": "Configurator 임시 폴더 잔여물(restore_bundle_*)",
            "IPSW 不存在或不可读。": "IPSW가 없거나 읽을 수 없습니다.",
            "MRA 预热包（可选）": "MRA 예열 번들(선택)",
            "不是可预热的 Universal Mac IPSW。": "예열 가능한 Universal Mac IPSW가 아닙니다.",
            "不是普通文件。": "일반 파일이 아닙니다.",
            "不是目录": "폴더가 아님",
            "不是直接子项": "직접 하위 항목이 아님",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil": "M 시리즈 지우기 Restore만 가속합니다. Revive와 T2는 계속 공식 cfgutil을 사용합니다.",
            "仅解包本地 IPSW 以加速 M 系列抹盘 Restore；不会自动刷机。": "로컬 IPSW의 압축을 풀어 M 시리즈 지우기 Restore를 가속할 뿐이며 자동으로 복원을 시작하지 않습니다.",
            "冷却中（剩余 ": "쿨다운 중(남은 ",
            "冷却状态未知": "쿨다운 상태 불명",
            "列出并管理 MRA 预热包": "MRA 예열 번들 나열 및 관리",
            "删除为永久删除，不会进入废纸篓；删除前会再次检查进程/操作锁、10 分钟冷却期和 inode，任何一项不安全即拒绝。本区块只删除 Configurator 临时残留，不会删除 MRA 预热包。": "삭제는 영구 삭제이며 휴지통을 사용하지 않습니다. 삭제 전 프로세스/작업 잠금, 10분 쿨다운, inode를 다시 확인하며 안전하지 않으면 거부합니다. 이 섹션은 Configurator 임시 잔여물만 삭제하며 MRA 예열 번들은 삭제하지 않습니다.",
            "刷新占用": "사용량 새로고침",
            "只扫描三个精确临时目录的直接子项 restore_bundle_*；普通用户权限，绝不递归、绝不走 root，也不会触碰 IPSW、Blueprints、客户数据或 MRA 预热包。": "정확한 임시 폴더 세 곳의 직접 하위 항목 restore_bundle_*만 검사합니다. 일반 사용자 권한으로 재귀하지 않고 root를 사용하지 않으며 IPSW, Blueprints, 고객 데이터, MRA 예열 번들을 건드리지 않습니다.",
            "可删除": "삭제 가능",
            "名称不在白名单": "이름이 허용 목록에 없음",
            "启用预热刷机引擎": "복원 엔진 예열 사용",
            "存储位置": "저장 위치",
            "尚未预热任何固件。": "아직 예열된 펌웨어가 없습니다.",
            "已关闭：固件列表不再显示预热入口；已预热的解包副本仍保留，可随时释放。": "꺼짐: 펌웨어 목록에 예열 항목이 표시되지 않습니다. 기존 압축 해제 사본은 유지되며 언제든지 해제할 수 있습니다.",
            "已独立释放全部预热包：": "모든 예열 번들을 개별 해제했습니다: ",
            "已独立释放：": "개별 해제됨: ",
            "已释放 ": "해제 ",
            "已释放：": "해제됨: ",
            "已预热": "예열됨",
            "已预热：": "예열됨: ",
            "异属主：": "다른 소유자: ",
            "当前有活跃进程或恢复操作，批量删除已禁用。": "활성 프로세스 또는 복원 작업이 있어 일괄 삭제가 비활성화되었습니다.",
            "操作占用：": "작업 중: ",
            "无法创建预热存储目录。": "예열 저장 폴더를 만들 수 없습니다.",
            "未勾选：本区块不列出预热包，也不会删除任何预热包。": "선택 해제: 이 섹션은 예열 번들을 표시하지 않으며 아무것도 삭제하지 않습니다.",
            "校验中…": "확인 중…",
            "残留占用：": "잔여 사용량: ",
            "永久删除全部可删除项…": "삭제 가능한 모든 항목 영구 삭제…",
            "状态未知（禁止删除）": "상태 불명(삭제 금지)",
            "独立释放": "개별 해제",
            "确认永久删除这个刷机缓存目录？": "이 복원 캐시 폴더를 영구 삭제하시겠습니까?",
            "符号链接（拒绝跟随）": "심볼릭 링크(따르지 않음)",
            "该路径已是恢复包目录，无需重复预热。": "해당 경로는 이미 복원 번들 폴더이므로 다시 예열할 필요가 없습니다.",
            "读取失败：": "읽기 실패: ",
            "进程占用：": "프로세스 사용 중: ",
            "释放": "해제",
            "释放全部": "모두 해제",
            "释放全部预热包": "모든 예열 번들 해제",
            "释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。": "해제는 MRA의 압축 해제 사본만 삭제하며 원본 IPSW는 삭제하지 않습니다. 복원 중에는 관리자가 거부합니다.",
            "释放失败：可能有刷机正在进行，或存储不可写。": "해제 실패: 복원이 진행 중이거나 저장 공간에 쓸 수 없습니다.",
            "释放这个 MRA 预热包；不会删除原始 IPSW。": "이 MRA 예열 번들을 해제합니다. 원본 IPSW는 삭제하지 않습니다.",
            "重试": "다시 시도",
            "预热": "예열",
            "预热中…": "예열 중…",
            "预热刷机引擎": "복원 엔진 예열",
            "预热包完整性校验失败。": "예열 번들 무결성 확인에 실패했습니다.",
            "预热失败": "예열 실패",
            "预热失败。": "예열에 실패했습니다.",
            "预热引擎工作中…": "예열 엔진 작업 중…",
            "预热引擎正忙，暂不能释放。": "예열 엔진이 사용 중이라 해제할 수 없습니다.",
            "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。": "기본적으로 선택 해제됩니다. Configurator 일괄 삭제는 MRA 예열 번들을 절대 삭제하지 않습니다. 이 섹션의 독립 해제만 압축 해제 사본을 삭제하며 원본 IPSW는 영향을 받지 않습니다.",
            "验证": "확인",
            "只读复核预热包完整性；大包可能需要较长时间。": "예열 번들의 무결성을 읽기 전용으로 다시 확인합니다. 큰 번들은 시간이 걸릴 수 있습니다.",
            "完整性校验通过：": "무결성 확인 통과: ",
            "发布时已完成完整性扫描；可在设置中重新校验。": "게시 시 무결성 검사를 마쳤습니다. 설정에서 다시 확인할 수 있습니다.",
        ],
    ]




    // R11.32A6（Wave 2）：日志与诊断 / 工作台精修 / 软确认 / 深诊门禁新增文案（四语齐备）。
    private static let r1132a6Copy: [String: [String: String]] = [
        "zh-Hant": [
            "Hub 下游": "Hub 下游",
            "RLM 实时采集": "RLM 即時採集",
            "RLM 就绪": "RLM 就緒",
            "RLM 就绪检测中…": "RLM 就緒檢測中…",
            "RLM 未检测": "RLM 未檢測",
            "RestoreOS 描述符缺失机型 / A 号或 CPID / BDID，沿用本口活跃刷机任务冻结的机型 / A 号与 CPID / BDID。": "RestoreOS 描述符缺少機型 / A 號或 CPID / BDID，改用本埠活躍刷機任務凍結的機型 / A 號與 CPID / BDID。",
            "● 采集中": "● 採集中",
            "中文简略": "中文簡略",
            "仍要发送": "仍要傳送",
            "修复 (Revive)": "修復 (Revive)",
            "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。": "修復保留資料、還原會抹除磁碟；點按後仍需在確認彈窗確認。",
            "内存快照 · 最多 400 行，导出不受影响": "記憶體快照 · 最多 400 行，匯出不受影響",
            "冻结身份": "凍結身分",
            "原始原文": "原始原文",
            "只读查看本版与历史版本的更新内容": "唯讀檢視本版與歷史版本的更新內容",
            "只读查看该 Hub 下游设备；不切换物理控制口、不写校准。": "唯讀檢視該 Hub 下游裝置；不切換實體控制埠、不寫入校準。",
            "可查看": "可查看",
            "外接显示器（DP Alt Mode）": "外接顯示器（DP Alt Mode）",
            "尚无可预览的诊断日志；导出仍包含完整原始日志与派生日志。": "尚無可預覽的診斷日誌；匯出仍包含完整原始日誌與衍生日誌。",
            "当前没有可清空的本次日志。": "目前沒有可清空的本次日誌。",
            "当前没有命中报错的日志": "目前沒有命中錯誤的日誌",
            "日志与诊断": "日誌與診斷",
            "未知设备": "未知裝置",
            "本口检测到 DP 视频输出（显示器）": "本埠偵測到 DP 視訊輸出（顯示器）",
            "本口检测到外接设备 / 视频输出，仍要发送命令？": "本埠偵測到外接裝置 / 視訊輸出，仍要傳送命令？",
            "本口检测到非 Apple USB 外设": "本埠偵測到非 Apple USB 周邊",
            "本次日志已保存或已导出，证据不可清空。": "本次日誌已儲存或已匯出，證據不可清空。",
            "清空本次": "清空本次",
            "清空本次尚未保存的采集日志并复位预览（不删除已保存证据）。": "清空本次尚未儲存的採集日誌並重設預覽（不刪除已儲存證據）。",
            "点按重新检查 /usr/bin/log 与原始日志目录是否可用。": "點按重新檢查 /usr/bin/log 與原始日誌目錄是否可用。",
            "版本与更新日志": "版本與更新日誌",
            "目标已变化，本次不发送；请重新选择端口后再试。": "目標已變更，本次不傳送；請重新選擇連接埠後再試。",
            "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC": "經由外接 Hub · 僅透傳 USB 資料，無直連 PD / CC",
            "继续发送 DFU / 重启命令可能影响该外设或显示器；默认取消。": "繼續傳送 DFU / 重新啟動命令可能影響該周邊或顯示器；預設取消。",
            "自动采集已关闭": "自動採集已關閉",
            "自动采集已开启": "自動採集已開啟",
            "日志工具可用 · 日志目录可写 · 自动采集已开启": "日誌工具可用 · 日誌目錄可寫 · 自動採集已開啟",
            "日志工具可用 · 日志目录可写 · 自动采集已关闭": "日誌工具可用 · 日誌目錄可寫 · 自動採集已關閉",
            "诊断日志预览": "診斷日誌預覽",
            "通道：协商异常（请重连后重试）": "通道：協商異常（請重新連線後重試）",
            "通道：可用高速通道（等待协商速率）": "通道：可用高速通道（等待協商速率）",
            "通道：未获取（等待协商速率）": "通道：未取得（等待協商速率）",
            "通道：未连接（等待本口设备）": "通道：未連線（等待本埠裝置）",
            "通道：未选择物理端口": "通道：未選擇實體連接埠",
            "采集进行中；先停止采集再清空。": "採集進行中；請先停止採集再清空。",
            "非 Apple USB 外设": "非 Apple USB 周邊",
        ],
        "en": [
            "Hub 下游": "Hub downstream",
            "RLM 实时采集": "RLM Live Capture",
            "RLM 就绪": "RLM ready",
            "RLM 就绪检测中…": "Checking RLM readiness…",
            "RLM 未检测": "RLM not checked",
            "RestoreOS 描述符缺失机型 / A 号或 CPID / BDID，沿用本口活跃刷机任务冻结的机型 / A 号与 CPID / BDID。": "The RestoreOS descriptor lacks the model / A-number or CPID / BDID; showing the frozen model / A-number and CPID / BDID from this port's active restore task.",
            "● 采集中": "● Capturing",
            "中文简略": "Chinese summary",
            "仍要发送": "Send anyway",
            "修复 (Revive)": "Repair (Revive)",
            "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。": "Repair keeps your data; restore erases the disk. You still confirm in the dialog.",
            "内存快照 · 最多 400 行，导出不受影响": "In-memory snapshot · up to 400 lines; export is unaffected",
            "冻结身份": "Frozen identity",
            "原始原文": "Raw original",
            "只读查看本版与历史版本的更新内容": "Read-only view of this and previous releases",
            "只读查看该 Hub 下游设备；不切换物理控制口、不写校准。": "Read-only view of devices downstream of this Hub; does not switch the physical control port or write calibration.",
            "可查看": "Viewable",
            "外接显示器（DP Alt Mode）": "External display (DP Alt Mode)",
            "尚无可预览的诊断日志；导出仍包含完整原始日志与派生日志。": "No diagnostic log to preview yet; export still includes the full raw and derived logs.",
            "当前没有可清空的本次日志。": "There is no unsaved session log to clear.",
            "当前没有命中报错的日志": "No error lines matched.",
            "日志与诊断": "Logs & Diagnostics",
            "未知设备": "Unknown device",
            "本口检测到 DP 视频输出（显示器）": "DP video output (display) detected on this port",
            "本口检测到外接设备 / 视频输出，仍要发送命令？": "External device / video output detected on this port. Send the command anyway?",
            "本口检测到非 Apple USB 外设": "Non-Apple USB peripheral detected on this port",
            "本次日志已保存或已导出，证据不可清空。": "This session log is saved or exported; evidence cannot be cleared.",
            "清空本次": "Clear session",
            "清空本次尚未保存的采集日志并复位预览（不删除已保存证据）。": "Clear this session's unsaved capture log and reset the preview (saved evidence is not deleted).",
            "点按重新检查 /usr/bin/log 与原始日志目录是否可用。": "Click to re-check /usr/bin/log and whether the raw log directory is writable.",
            "版本与更新日志": "Version & Changelog",
            "目标已变化，本次不发送；请重新选择端口后再试。": "Target changed; nothing was sent. Reselect the port and try again.",
            "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC": "Via external Hub · USB data pass-through only; no direct PD / CC",
            "继续发送 DFU / 重启命令可能影响该外设或显示器；默认取消。": "Continuing may affect this peripheral or display; Cancel is the default.",
            "自动采集已关闭": "Auto capture off",
            "自动采集已开启": "Auto capture on",
            "日志工具可用 · 日志目录可写 · 自动采集已开启": "Log tool available · log directory writable · auto capture on",
            "日志工具可用 · 日志目录可写 · 自动采集已关闭": "Log tool available · log directory writable · auto capture off",
            "诊断日志预览": "Diagnostic log preview",
            "通道：协商异常（请重连后重试）": "Channel: negotiation error (reconnect and retry)",
            "通道：可用高速通道（等待协商速率）": "Channel: high-speed channel available (awaiting negotiated speed)",
            "通道：未获取（等待协商速率）": "Channel: not available (awaiting negotiated speed)",
            "通道：未连接（等待本口设备）": "Channel: not connected (waiting for a device on this port)",
            "通道：未选择物理端口": "Channel: no physical port selected",
            "采集进行中；先停止采集再清空。": "Capture in progress; stop capture before clearing.",
            "非 Apple USB 外设": "Non-Apple USB peripheral",
        ],
        "ja": [
            "Hub 下游": "Hub 下流",
            "RLM 实时采集": "RLM ライブ収集",
            "RLM 就绪": "RLM 準備完了",
            "RLM 就绪检测中…": "RLM 準備状態を確認中…",
            "RLM 未检测": "RLM 未確認",
            "RestoreOS 描述符缺失机型 / A 号或 CPID / BDID，沿用本口活跃刷机任务冻结的机型 / A 号与 CPID / BDID。": "RestoreOS 記述子にモデル / A 番号または CPID / BDID がないため、このポートの実行中復元タスクで凍結したモデル / A 番号と CPID / BDID を表示します。",
            "● 采集中": "● 収集中",
            "中文简略": "中国語要約",
            "仍要发送": "それでも送信",
            "修复 (Revive)": "修復 (Revive)",
            "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。": "修復はデータを保持し、復元はディスクを消去します。実行後も確認ダイアログでの確認が必要です。",
            "内存快照 · 最多 400 行，导出不受影响": "メモリスナップショット · 最大 400 行、書き出しには影響しません",
            "冻结身份": "凍結された識別情報",
            "原始原文": "原文",
            "只读查看本版与历史版本的更新内容": "この版と過去版の更新内容を読み取り専用で表示",
            "只读查看该 Hub 下游设备；不切换物理控制口、不写校准。": "この Hub の下流デバイスを読み取り専用で表示します。物理制御ポートの切替やキャリブレーションの書き込みは行いません。",
            "可查看": "表示可能",
            "外接显示器（DP Alt Mode）": "外部ディスプレイ（DP Alt Mode）",
            "尚无可预览的诊断日志；导出仍包含完整原始日志与派生日志。": "プレビューできる診断ログはまだありません。書き出しには完全な生ログと派生ログが含まれます。",
            "当前没有可清空的本次日志。": "クリアできる今回のログはありません。",
            "当前没有命中报错的日志": "エラーに該当するログはありません。",
            "日志与诊断": "ログと診断",
            "未知设备": "不明なデバイス",
            "本口检测到 DP 视频输出（显示器）": "このポートで DP 映像出力（ディスプレイ）を検出",
            "本口检测到外接设备 / 视频输出，仍要发送命令？": "このポートで外部デバイス / 映像出力を検出しました。それでもコマンドを送信しますか？",
            "本口检测到非 Apple USB 外设": "このポートで非 Apple USB ペリフェラルを検出",
            "本次日志已保存或已导出，证据不可清空。": "今回のログは保存済みまたは書き出し済みのため、証拠はクリアできません。",
            "清空本次": "今回分を消去",
            "清空本次尚未保存的采集日志并复位预览（不删除已保存证据）。": "今回の未保存の収集ログを消去してプレビューをリセットします（保存済み証拠は削除しません）。",
            "点按重新检查 /usr/bin/log 与原始日志目录是否可用。": "/usr/bin/log と生ログディレクトリの可用性を再確認します。",
            "版本与更新日志": "バージョンと更新履歴",
            "目标已变化，本次不发送；请重新选择端口后再试。": "ターゲットが変更されたため送信しませんでした。ポートを選び直して再試行してください。",
            "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC": "外付け Hub 経由 · USB データのみ中継、PD / CC の直結なし",
            "继续发送 DFU / 重启命令可能影响该外设或显示器；默认取消。": "送信を続けるとこのペリフェラルやディスプレイに影響する可能性があります。既定はキャンセルです。",
            "自动采集已关闭": "自動収集オフ",
            "自动采集已开启": "自動収集オン",
            "日志工具可用 · 日志目录可写 · 自动采集已开启": "ログツール利用可 · ログディレクトリ書き込み可 · 自動収集オン",
            "日志工具可用 · 日志目录可写 · 自动采集已关闭": "ログツール利用可 · ログディレクトリ書き込み可 · 自動収集オフ",
            "诊断日志预览": "診断ログプレビュー",
            "通道：协商异常（请重连后重试）": "チャネル：ネゴシエーション異常（再接続して再試行）",
            "通道：可用高速通道（等待协商速率）": "チャネル：高速チャネル利用可（速度ネゴシエーション待ち）",
            "通道：未获取（等待协商速率）": "チャネル：未取得（速度ネゴシエーション待ち）",
            "通道：未连接（等待本口设备）": "チャネル：未接続（このポートのデバイス待ち）",
            "通道：未选择物理端口": "チャネル：物理ポート未選択",
            "采集进行中；先停止采集再清空。": "収集実行中です。先に停止してからクリアしてください。",
            "非 Apple USB 外设": "非 Apple USB ペリフェラル",
        ],
        "ko": [
            "Hub 下游": "Hub 하위",
            "RLM 实时采集": "RLM 실시간 수집",
            "RLM 就绪": "RLM 준비됨",
            "RLM 就绪检测中…": "RLM 준비 상태 확인 중…",
            "RLM 未检测": "RLM 확인 안 됨",
            "RestoreOS 描述符缺失机型 / A 号或 CPID / BDID，沿用本口活跃刷机任务冻结的机型 / A 号与 CPID / BDID。": "RestoreOS 설명자에 모델 / A 번호 또는 CPID / BDID가 없어 이 포트의 활성 복원 작업에서 동결된 모델 / A 번호와 CPID / BDID를 표시합니다.",
            "● 采集中": "● 수집 중",
            "中文简略": "중국어 요약",
            "仍要发送": "그래도 전송",
            "修复 (Revive)": "복구 (Revive)",
            "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。": "복구는 데이터를 유지하고, 복원은 디스크를 지웁니다. 누른 뒤에도 확인 대화상자에서 확인해야 합니다.",
            "内存快照 · 最多 400 行，导出不受影响": "메모리 스냅샷 · 최대 400줄, 내보내기에 영향 없음",
            "冻结身份": "동결된 ID",
            "原始原文": "원문",
            "只读查看本版与历史版本的更新内容": "이 버전과 이전 버전의 변경 내용을 읽기 전용으로 표시",
            "只读查看该 Hub 下游设备；不切换物理控制口、不写校准。": "이 Hub 하위 기기를 읽기 전용으로 표시합니다. 물리 제어 포트 전환이나 캘리브레이션 기록은 하지 않습니다.",
            "可查看": "보기 가능",
            "外接显示器（DP Alt Mode）": "외장 디스플레이(DP Alt Mode)",
            "尚无可预览的诊断日志；导出仍包含完整原始日志与派生日志。": "미리 볼 진단 로그가 아직 없습니다. 내보내기에는 전체 원본 및 파생 로그가 포함됩니다.",
            "当前没有可清空的本次日志。": "지울 이번 세션 로그가 없습니다.",
            "当前没有命中报错的日志": "오류로 판정된 로그가 없습니다.",
            "日志与诊断": "로그 및 진단",
            "未知设备": "알 수 없는 기기",
            "本口检测到 DP 视频输出（显示器）": "이 포트에서 DP 영상 출력(디스플레이) 감지",
            "本口检测到外接设备 / 视频输出，仍要发送命令？": "이 포트에서 외부 기기 / 영상 출력이 감지되었습니다. 그래도 명령을 보낼까요?",
            "本口检测到非 Apple USB 外设": "이 포트에서 비 Apple USB 주변기기 감지",
            "本次日志已保存或已导出，证据不可清空。": "이번 로그는 저장 또는 내보내기 되었으므로 증거를 지울 수 없습니다.",
            "清空本次": "이번 세션 비우기",
            "清空本次尚未保存的采集日志并复位预览（不删除已保存证据）。": "이번 세션의 저장되지 않은 수집 로그를 지우고 미리보기를 초기화합니다(저장된 증거는 삭제하지 않음).",
            "点按重新检查 /usr/bin/log 与原始日志目录是否可用。": "/usr/bin/log와 원본 로그 디렉터리 사용 가능 여부를 다시 확인합니다.",
            "版本与更新日志": "버전 및 변경 로그",
            "目标已变化，本次不发送；请重新选择端口后再试。": "대상이 변경되어 전송하지 않았습니다. 포트를 다시 선택한 뒤 재시도하세요.",
            "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC": "외장 Hub 경유 · USB 데이터만 전달, PD / CC 직접 연결 없음",
            "继续发送 DFU / 重启命令可能影响该外设或显示器；默认取消。": "계속 전송하면 이 주변기기나 디스플레이에 영향을 줄 수 있습니다. 기본값은 취소입니다.",
            "自动采集已关闭": "자동 수집 꺼짐",
            "自动采集已开启": "자동 수집 켜짐",
            "日志工具可用 · 日志目录可写 · 自动采集已开启": "로그 도구 사용 가능 · 로그 디렉터리 쓰기 가능 · 자동 수집 켜짐",
            "日志工具可用 · 日志目录可写 · 自动采集已关闭": "로그 도구 사용 가능 · 로그 디렉터리 쓰기 가능 · 자동 수집 꺼짐",
            "诊断日志预览": "진단 로그 미리보기",
            "通道：协商异常（请重连后重试）": "채널: 협상 오류(다시 연결 후 재시도)",
            "通道：可用高速通道（等待协商速率）": "채널: 고속 채널 사용 가능(속도 협상 대기)",
            "通道：未获取（等待协商速率）": "채널: 가져오지 못함(속도 협상 대기)",
            "通道：未连接（等待本口设备）": "채널: 연결 안 됨(이 포트 기기 대기)",
            "通道：未选择物理端口": "채널: 물리 포트 선택 안 됨",
            "采集进行中；先停止采集再清空。": "수집 중입니다. 먼저 수집을 중지한 뒤 비우세요.",
            "非 Apple USB 外设": "비 Apple USB 주변기기",
        ],
    ]

    // R11.32A6（Wave 2）：带动态后缀的模板前缀（精确表命中不到时按子串替换）。
    private static let r1132a6Tokens: [String: [String: String]] = [
        "zh-Hant": [
            "Hub 口 ": "Hub 埠 ",
            "RLM 未就绪：": "RLM 未就緒：",
            "经由 ": "經由 ",
            "设备日志（未分类）：": "裝置日誌（未分類）：",
            "设备日志：": "裝置日誌：",
            "采集元信息（过滤条件）：": "採集中繼資料（過濾條件）：",
            "通道：USB 协商速率 ": "通道：USB 協商速率 ",
            "通道：正常刷机 · ": "通道：正常刷機 · ",
            "通道：高速通道 · ": "通道：高速通道 · ",
            "（通道类型未确认）": "（通道類型未確認）",
        ],
        "en": [
            "Hub 口 ": "Hub port ",
            "RLM 未就绪：": "RLM not ready: ",
            "经由 ": "via ",
            "设备日志（未分类）：": "Device log (unclassified): ",
            "设备日志：": "Device log: ",
            "采集元信息（过滤条件）：": "Capture metadata (filter): ",
            "通道：USB 协商速率 ": "Channel: USB negotiated speed ",
            "通道：正常刷机 · ": "Channel: Normal restore · ",
            "通道：高速通道 · ": "Channel: High-speed channel · ",
            "（通道类型未确认）": " (channel type unconfirmed)",
        ],
        "ja": [
            "Hub 口 ": "Hub ポート ",
            "RLM 未就绪：": "RLM 未準備：",
            "经由 ": "経由 ",
            "设备日志（未分类）：": "デバイスログ（未分類）：",
            "设备日志：": "デバイスログ：",
            "采集元信息（过滤条件）：": "収集メタデータ（フィルタ条件）：",
            "通道：USB 协商速率 ": "チャネル：USB ネゴシエート速度 ",
            "通道：正常刷机 · ": "チャネル：通常復元 · ",
            "通道：高速通道 · ": "チャネル：高速チャネル · ",
            "（通道类型未确认）": "（チャネル種別未確認）",
        ],
        "ko": [
            "Hub 口 ": "Hub 포트 ",
            "RLM 未就绪：": "RLM 준비 안 됨: ",
            "经由 ": "경유 ",
            "设备日志（未分类）：": "기기 로그(미분류): ",
            "设备日志：": "기기 로그: ",
            "采集元信息（过滤条件）：": "수집 메타데이터(필터): ",
            "通道：USB 协商速率 ": "채널: USB 협상 속도 ",
            "通道：正常刷机 · ": "채널: 정상 복원 · ",
            "通道：高速通道 · ": "채널: 고속 채널 · ",
            "（通道类型未确认）": "(채널 유형 미확인)",
        ],
    ]

    // R11.32A7（Wave 2）：通道灯真相 / 纯 CC 线缆引导 / 主动线标注 /
    // T2 主页快捷恢复联网路由与只读 bridgeOS 胶囊新增文案（四语齐备，
    // 键名与冻结中文原文逐字一致）。
    private static let r1132a7Copy: [String: [String: String]] = [
        "zh-Hant": [
            "主动线": "主動線",
            "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "主動雷靂線僅啟用 CC、未拉起 USB2 · 若已觸發 DFU 請拔插一次或換用一般 USB-C 線",
            "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "僅啟用 CC、未拉起 USB2 · 若已觸發 DFU 請拔插一次或換用一般 USB-C 線",
            "当前有任务在运行，T2 联网恢复暂不支持并行": "目前有任務在執行，T2 線上恢復暫不支援並行",
            "T2 联网恢复暂不可用；请稍后重试。": "T2 線上恢復暫不可用；請稍後重試。",
            "修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。": "修復韌體 (Revive) 由官方 cfgutil 線上取得簽署韌體（保留資料），無需本機 IPSW。",
            "bridgeOS（在线/缓存）": "bridgeOS（線上/快取）",
        ],
        "en": [
            "主动线": "Active cable",
            "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "Active Thunderbolt cable on CC only (no USB2) · if DFU was triggered, replug or use a standard USB-C cable",
            "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "CC only (no USB2) · if DFU was triggered, replug or use a standard USB-C cable",
            "当前有任务在运行，T2 联网恢复暂不支持并行": "A task is running; T2 online restore does not support parallel operation yet",
            "T2 联网恢复暂不可用；请稍后重试。": "T2 online restore is currently unavailable; please try again later.",
            "修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。": "Revive obtains signed firmware online through official cfgutil (keeps data); no local IPSW is needed.",
            "bridgeOS（在线/缓存）": "bridgeOS (online/cached)",
        ],
        "ja": [
            "主动线": "アクティブケーブル",
            "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "アクティブ Thunderbolt ケーブルが CC のみ（USB2 未接続）· DFU 開始済みなら抜き差しか通常の USB-C ケーブルへ",
            "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "CC のみ（USB2 未接続）· DFU 開始済みなら抜き差しか通常の USB-C ケーブルへ",
            "当前有任务在运行，T2 联网恢复暂不支持并行": "タスク実行中のため、T2 オンライン復元の並行実行には対応していません",
            "T2 联网恢复暂不可用；请稍后重试。": "T2 オンライン復元は現在利用できません。後でもう一度お試しください。",
            "修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。": "修復 (Revive) は公式 cfgutil がオンラインで署名済みファームウェアを取得します（データ保持）。ローカル IPSW は不要です。",
            "bridgeOS（在线/缓存）": "bridgeOS（オンライン/キャッシュ）",
        ],
        "ko": [
            "主动线": "액티브 케이블",
            "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "액티브 Thunderbolt 케이블이 CC만 활성(USB2 미연결) · DFU 시작 후라면 다시 꽂거나 일반 USB-C 케이블 사용",
            "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线": "CC만 활성(USB2 미연결) · DFU 시작 후라면 다시 꽂거나 일반 USB-C 케이블 사용",
            "当前有任务在运行，T2 联网恢复暂不支持并行": "작업이 실행 중이라 T2 온라인 복원은 병렬 실행을 지원하지 않습니다",
            "T2 联网恢复暂不可用；请稍后重试。": "T2 온라인 복원을 현재 사용할 수 없습니다. 나중에 다시 시도하세요.",
            "修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。": "복구 (Revive)는 공식 cfgutil이 온라인에서 서명된 펌웨어를 가져옵니다(데이터 유지). 로컬 IPSW가 필요하지 않습니다.",
            "bridgeOS（在线/缓存）": "bridgeOS(온라인/캐시)",
        ],
    ]
    // R11.32A8（Wave 2）：草稿代际/撤销横幅/闪断徽章/2006 硬件卡点两级诊断与
    // 深诊 4 项结论新增文案（四语齐备，键名与冻结中文原文逐字一致；带动态次数/
    // 错误码的模板保留 %@ 占位符）。
    private static let r1132a8Copy: [String: [String: String]] = [
        "zh-Hant": [
            "显示协处理器 (DCP)": "顯示協處理器 (DCP)",
            "存储控制器 (ANS)": "儲存控制器 (ANS)",
            "摄像头 (ISP)": "攝影機 (ISP)",
            "常开处理器 (AOP)": "常開處理器 (AOP)",
            "安全隔区 (SEP)": "安全隔離區 (SEP)",
            "图形与媒体模块 (GFX/AVE/ANE)": "圖形與媒體模組 (GFX/AVE/ANE)",
            "无法定位的具体组件": "無法定位的具體元件",
            "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电": "優先拔掉內屏排線複測；若仍報錯再查螢幕座子與顯示供電",
            "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路": "優先查硬碟供電（NAND/PPBUS 軌）與儲存晶片虛焊/短路",
            "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C": "優先拔掉前鏡頭/螢幕排線複測，排查攝影機供電與 I2C",
            "优先拔掉音频/传感器/触控 ID 外设排线复测": "優先拔掉音訊/感測器/觸控 ID 外設排線複測",
            "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板": "偏向主機板安全隔離區（SEP）供電或核心軌異常，建議換線後查主機板",
            "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对": "偏向 SoC 圖形/媒體模組供電或主機板端故障，建議換線並在深度診斷核對",
            "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件": "可先換被動 USB-C 資料線複測，或切「深度診斷」定位具體卡死的硬體元件",
            "拔内屏排线，裸板复测同一固件": "拔內屏排線，裸板複測同一韌體",
            "换好屏总成验证": "換好螢幕總成驗證",
            "查屏座 / eDP / 背光供电与相关 I2C 阻值": "查螢幕座 / eDP / 背光供電與相關 I2C 阻值",
            "查硬盘供电（NAND/PPBUS 轨）": "查硬碟供電（NAND/PPBUS 軌）",
            "查存储芯片虚焊 / 短路": "查儲存晶片虛焊 / 短路",
            "换线后复测：仍精确死在同一组件则按主板存储链路排查": "換線後複測：仍精確死在同一元件則按主機板儲存鏈路排查",
            "拔掉前摄 / 屏幕排线复测": "拔掉前鏡頭 / 螢幕排線複測",
            "查摄像头供电与 I2C": "查攝影機供電與 I2C",
            "换线后复测：仍精确死在同一组件则按摄像头链路排查": "換線後複測：仍精確死在同一元件則按攝影機鏈路排查",
            "拔掉音频 / 传感器 / 触控 ID 外设排线复测": "拔掉音訊 / 感測器 / 觸控 ID 外設排線複測",
            "查外设排线与座子": "查外設排線與座子",
            "换线后复测：仍精确死在同一组件则查 AOP 供电": "換線後複測：仍精確死在同一元件則查 AOP 供電",
            "先换被动 USB-C 数据线复测": "先換被動 USB-C 資料線複測",
            "查主板 SEP 供电与核心轨": "查主機板 SEP 供電與核心軌",
            "仍精确死在同一组件：按主板端故障送修排查": "仍精確死在同一元件：按主機板端故障送修排查",
            "对照深度诊断日志确认是否固定死在同一组件": "對照深度診斷日誌確認是否固定死在同一元件",
            "查 SoC 图形 / 媒体模块供电与主板端故障": "查 SoC 圖形 / 媒體模組供電與主機板端故障",
            "先换一根被动 USB-C 数据线复测": "先換一根被動 USB-C 資料線複測",
            "换端口 / 重新插拔后再刷一次": "換連接埠 / 重新插拔後再刷一次",
            "仍报 2006：官方 cfgutil 简洁输出可能不含组件名，切「深度诊断」看内存日志的最后下发组件": "仍報 2006：官方 cfgutil 簡潔輸出可能不含元件名，切「深度診斷」看記憶體日誌的最後下發元件",
            "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。": "按斷連前最後下發元件推斷，非 100% 實測定位；若換線後仍精確死在同一元件，硬體故障機率極高。",
            "固件下发阶段设备无响应（USB 2006）": "韌體下發階段裝置無回應（USB 2006）",
            "固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）": "韌體下發階段裝置無回應（0xe00002ed · kIOReturnNotResponding）",
            "固件下发阶段设备无响应（USB 2006 · 0xe00002ed）": "韌體下發階段裝置無回應（USB 2006 · 0xe00002ed）",
            "连接不稳定 · 近 1 分钟变化 %@ 次": "連線不穩定 · 近 1 分鐘變化 %@ 次",
            "上次恢复失败": "上次還原失敗",
            "上次唤醒失败": "上次喚醒失敗",
            "切深度诊断": "切深度診斷",
            "刷新目标并重试": "重新整理目標並重試",
            "近 1 分钟连接变化 %@ 次，请先检查线材或接口接触，再点「刷新目标并重试」。": "近 1 分鐘連線變化 %@ 次，請先檢查線材或接頭接觸，再點「重新整理目標並重試」。",
            "该口刚发生闪断重连，确认已撤销": "該埠剛發生瞬斷重連，確認已撤銷",
            "目标已变化或已断开，确认已撤销": "目標已變化或已中斷，確認已撤銷",
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。": "裝置狀態已更新或已更換目標，請核對目前裝置後點「重新整理目標並重試」。",
            "故障定位结论": "故障定位結論",
            "最后下发组件：": "最後下發元件：",
            "总线与复位特征：": "匯流排與重置特徵：",
            "已观察到重连回 Recovery": "已觀察到重新連線回 Recovery",
            "未观察到重连回 Recovery": "未觀察到重新連線回 Recovery",
            "建议排查顺序": "建議排查順序",
            "工程边界说明：": "工程邊界說明：",
        ],
        "en": [
            "显示协处理器 (DCP)": "Display coprocessor (DCP)",
            "存储控制器 (ANS)": "Storage controller (ANS)",
            "摄像头 (ISP)": "Camera (ISP)",
            "常开处理器 (AOP)": "Always-on processor (AOP)",
            "安全隔区 (SEP)": "Secure Enclave (SEP)",
            "图形与媒体模块 (GFX/AVE/ANE)": "Graphics & media (GFX/AVE/ANE)",
            "无法定位的具体组件": "Unidentified component",
            "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电": "First unplug the internal display cable and retest; if it still fails, inspect the display connector and display power rails.",
            "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路": "Check SSD power (NAND/PPBUS rails) and look for cold or shorted joints on the storage chips.",
            "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C": "Unplug the front camera and display cables, retest, then check camera power and I2C.",
            "优先拔掉音频/传感器/触控 ID 外设排线复测": "Unplug audio, sensor and Touch ID peripheral cables, then retest.",
            "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板": "Likely a Secure Enclave (SEP) power or core-rail fault on the logic board; after swapping the cable, inspect the board.",
            "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对": "Likely SoC graphics/media power or a logic-board fault; swap the cable and cross-check in Deep Diagnosis.",
            "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件": "Try a passive USB-C data cable first, or switch to Deep Diagnosis to identify the exact component that stalls.",
            "拔内屏排线，裸板复测同一固件": "Unplug the internal display cable and retest the same firmware on the bare board",
            "换好屏总成验证": "Verify with a known-good display assembly",
            "查屏座 / eDP / 背光供电与相关 I2C 阻值": "Check the display connector, eDP, backlight power and related I2C resistor values",
            "查硬盘供电（NAND/PPBUS 轨）": "Check SSD power (NAND/PPBUS rails)",
            "查存储芯片虚焊 / 短路": "Check the storage chips for cold joints or shorts",
            "换线后复测：仍精确死在同一组件则按主板存储链路排查": "Retest with a new cable; if it still stalls on the same component, inspect the board storage path",
            "拔掉前摄 / 屏幕排线复测": "Unplug the front camera / display cables and retest",
            "查摄像头供电与 I2C": "Check camera power and I2C",
            "换线后复测：仍精确死在同一组件则按摄像头链路排查": "Retest with a new cable; if it still stalls on the same component, inspect the camera path",
            "拔掉音频 / 传感器 / 触控 ID 外设排线复测": "Unplug audio / sensor / Touch ID peripheral cables and retest",
            "查外设排线与座子": "Check peripheral cables and connectors",
            "换线后复测：仍精确死在同一组件则查 AOP 供电": "Retest with a new cable; if it still stalls on the same component, check AOP power",
            "先换被动 USB-C 数据线复测": "Try a passive USB-C data cable first",
            "查主板 SEP 供电与核心轨": "Check logic-board SEP power and core rails",
            "仍精确死在同一组件：按主板端故障送修排查": "If it still stalls on the same component, treat it as a logic-board fault and escalate",
            "对照深度诊断日志确认是否固定死在同一组件": "Cross-check the Deep Diagnosis log to confirm it always stalls on the same component",
            "查 SoC 图形 / 媒体模块供电与主板端故障": "Check SoC graphics/media power and logic-board faults",
            "先换一根被动 USB-C 数据线复测": "Try another passive USB-C data cable first",
            "换端口 / 重新插拔后再刷一次": "Try another port / replug and restore once more",
            "仍报 2006：官方 cfgutil 简洁输出可能不含组件名，切「深度诊断」看内存日志的最后下发组件": "Still 2006: the official cfgutil output may omit the component name; switch to Deep Diagnosis and check the last sent component in the memory log",
            "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。": "Inferred from the last component sent before disconnect; not a 100% measured diagnosis. If it still stalls on the same component after a cable swap, a hardware fault is highly likely.",
            "固件下发阶段设备无响应（USB 2006）": "Device not responding during firmware download (USB 2006)",
            "固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）": "Device not responding during firmware download (0xe00002ed · kIOReturnNotResponding)",
            "固件下发阶段设备无响应（USB 2006 · 0xe00002ed）": "Device not responding during firmware download (USB 2006 · 0xe00002ed)",
            "连接不稳定 · 近 1 分钟变化 %@ 次": "Connection unstable · %@ changes in the last minute",
            "上次恢复失败": "Last restore failed",
            "上次唤醒失败": "Last revive failed",
            "切深度诊断": "Open Deep Diagnosis",
            "刷新目标并重试": "Refresh targets and retry",
            "近 1 分钟连接变化 %@ 次，请先检查线材或接口接触，再点「刷新目标并重试」。": "%@ connection changes in the last minute. Check the cable or connector contact, then tap \"Refresh targets and retry\".",
            "该口刚发生闪断重连，确认已撤销": "This port just flapped and reconnected; the confirmation was cancelled",
            "目标已变化或已断开，确认已撤销": "The target changed or disconnected; the confirmation was cancelled",
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。": "The device state was updated or the target changed. Verify the current device, then tap \"Refresh targets and retry\".",
            "故障定位结论": "Fault isolation result",
            "最后下发组件：": "Last sent component: ",
            "总线与复位特征：": "Bus and reset behavior: ",
            "已观察到重连回 Recovery": "Reconnected to Recovery observed",
            "未观察到重连回 Recovery": "No reconnection to Recovery observed",
            "建议排查顺序": "Recommended troubleshooting order",
            "工程边界说明：": "Engineering boundary: ",
        ],
        "ja": [
            "显示协处理器 (DCP)": "表示コプロセッサ (DCP)",
            "存储控制器 (ANS)": "ストレージコントローラ (ANS)",
            "摄像头 (ISP)": "カメラ (ISP)",
            "常开处理器 (AOP)": "常時稼働プロセッサ (AOP)",
            "安全隔区 (SEP)": "セキュアエンクレーブ (SEP)",
            "图形与媒体模块 (GFX/AVE/ANE)": "グラフィックス／メディア (GFX/AVE/ANE)",
            "无法定位的具体组件": "特定できないコンポーネント",
            "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电": "まず内蔵ディスプレイのフレキシブルケーブルを外して再試験し、まだ失敗する場合はディスプレイコネクタと表示電源を確認してください。",
            "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路": "まず SSD 電源（NAND/PPBUS レール）とストレージチップの半田不良・短絡を確認してください。",
            "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C": "まず前面カメラ／ディスプレイのケーブルを外して再試験し、カメラ電源と I2C を確認してください。",
            "优先拔掉音频/传感器/触控 ID 外设排线复测": "まずオーディオ／センサー／Touch ID の周辺ケーブルを外して再試験してください。",
            "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板": "メイン基板のセキュアエンクレーブ（SEP）電源またはコアレール異常の可能性が高く、ケーブル交換後に基板を点検してください。",
            "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对": "SoC グラフィックス／メディアの電源または基板側の故障の可能性が高く、ケーブル交換と深度診断での確認を推奨します。",
            "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件": "まずパッシブ USB-C データケーブルで再試験するか、「深度診断」で停止した具体的なコンポーネントを特定してください。",
            "拔内屏排线，裸板复测同一固件": "内蔵ディスプレイのケーブルを外し、ベアボードで同じファームウェアを再試験",
            "换好屏总成验证": "良品ディスプレイアセンブリで検証",
            "查屏座 / eDP / 背光供电与相关 I2C 阻值": "ディスプレイコネクタ、eDP、バックライト電源と関連 I2C の抵抗値を確認",
            "查硬盘供电（NAND/PPBUS 轨）": "SSD 電源（NAND/PPBUS レール）を確認",
            "查存储芯片虚焊 / 短路": "ストレージチップの半田不良・短絡を確認",
            "换线后复测：仍精确死在同一组件则按主板存储链路排查": "ケーブル交換後に再試験し、同じコンポーネントで停止する場合は基板のストレージ経路を確認",
            "拔掉前摄 / 屏幕排线复测": "前面カメラ／ディスプレイのケーブルを外して再試験",
            "查摄像头供电与 I2C": "カメラ電源と I2C を確認",
            "换线后复测：仍精确死在同一组件则按摄像头链路排查": "ケーブル交換後に再試験し、同じコンポーネントで停止する場合はカメラ経路を確認",
            "拔掉音频 / 传感器 / 触控 ID 外设排线复测": "オーディオ／センサー／Touch ID の周辺ケーブルを外して再試験",
            "查外设排线与座子": "周辺ケーブルとコネクタを確認",
            "换线后复测：仍精确死在同一组件则查 AOP 供电": "ケーブル交換後に再試験し、同じコンポーネントで停止する場合は AOP 電源を確認",
            "先换被动 USB-C 数据线复测": "まずパッシブ USB-C データケーブルで再試験",
            "查主板 SEP 供电与核心轨": "メイン基板の SEP 電源とコアレールを確認",
            "仍精确死在同一组件：按主板端故障送修排查": "同じコンポーネントで停止し続ける場合は基板故障として修理に回してください",
            "对照深度诊断日志确认是否固定死在同一组件": "深度診断ログを照合し、常に同じコンポーネントで停止するか確認",
            "查 SoC 图形 / 媒体模块供电与主板端故障": "SoC グラフィックス／メディアの電源と基板側の故障を確認",
            "先换一根被动 USB-C 数据线复测": "別のパッシブ USB-C データケーブルで再試験",
            "换端口 / 重新插拔后再刷一次": "別のポート／再挿抜でもう一度復元",
            "仍报 2006：官方 cfgutil 简洁输出可能不含组件名，切「深度诊断」看内存日志的最后下发组件": "2006 が続く場合：公式 cfgutil の出力にはコンポーネント名がないことがあります。「深度診断」に切り替え、メモリログの最後に送信したコンポーネントを確認してください",
            "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。": "切断前に最後に送信したコンポーネントからの推測であり、100% の実測特定ではありません。ケーブル交換後も同じコンポーネントで停止する場合、ハードウェア故障の可能性が非常に高いです。",
            "固件下发阶段设备无响应（USB 2006）": "ファームウェア送信段階でデバイスが応答しません（USB 2006）",
            "固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）": "ファームウェア送信段階でデバイスが応答しません（0xe00002ed · kIOReturnNotResponding）",
            "固件下发阶段设备无响应（USB 2006 · 0xe00002ed）": "ファームウェア送信段階でデバイスが応答しません（USB 2006 · 0xe00002ed）",
            "连接不稳定 · 近 1 分钟变化 %@ 次": "接続が不安定 · 直近 1 分で %@ 回変化",
            "上次恢复失败": "前回の復元に失敗",
            "上次唤醒失败": "前回の Revive に失敗",
            "切深度诊断": "深度診断へ",
            "刷新目标并重试": "ターゲットを更新して再試行",
            "近 1 分钟连接变化 %@ 次，请先检查线材或接口接触，再点「刷新目标并重试」。": "直近 1 分で %@ 回接続が変化しました。ケーブルやコネクタの接触を確認し、「ターゲットを更新して再試行」を押してください。",
            "该口刚发生闪断重连，确认已撤销": "このポートで瞬断と再接続が発生したため、確認を取り消しました",
            "目标已变化或已断开，确认已撤销": "ターゲットが変更または切断されたため、確認を取り消しました",
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。": "デバイス状態が更新されたかターゲットが変更されました。現在のデバイスを確認し、「ターゲットを更新して再試行」を押してください。",
            "故障定位结论": "故障特定の結論",
            "最后下发组件：": "最後に送信したコンポーネント：",
            "总线与复位特征：": "バスとリセットの特徴：",
            "已观察到重连回 Recovery": "Recovery への再接続を確認",
            "未观察到重连回 Recovery": "Recovery への再接続は未確認",
            "建议排查顺序": "推奨される確認順序",
            "工程边界说明：": "技術的限界：",
        ],
        "ko": [
            "显示协处理器 (DCP)": "디스플레이 코프로세서(DCP)",
            "存储控制器 (ANS)": "저장 장치 컨트롤러(ANS)",
            "摄像头 (ISP)": "카메라(ISP)",
            "常开处理器 (AOP)": "상시 구동 프로세서(AOP)",
            "安全隔区 (SEP)": "보안 영역(SEP)",
            "图形与媒体模块 (GFX/AVE/ANE)": "그래픽 및 미디어(GFX/AVE/ANE)",
            "无法定位的具体组件": "특정할 수 없는 구성 요소",
            "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电": "먼저 내장 디스플레이 케이블을 분리한 뒤 재시험하고, 계속 실패하면 디스플레이 커넥터와 표시 전원 회로를 점검하세요.",
            "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路": "먼저 SSD 전원(NAND/PPBUS 레일)과 저장 칩의 냉납/단락을 확인하세요.",
            "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C": "먼저 전면 카메라/디스플레이 케이블을 분리해 재시험하고 카메라 전원과 I2C를 점검하세요.",
            "优先拔掉音频/传感器/触控 ID 外设排线复测": "먼저 오디오/센서/Touch ID 주변기기 케이블을 분리한 뒤 재시험하세요.",
            "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板": "메인보드의 보안 영역(SEP) 전원 또는 코어 레일 이상 가능성이 높으니, 케이블 교체 후 보드를 점검하세요.",
            "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对": "SoC 그래픽/미디어 전원 또는 메인보드 측 이상 가능성이 높으니 케이블 교체 후 심층 진단에서 확인하세요.",
            "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件": "먼저 패시브 USB-C 데이터 케이블로 재시험하거나 '심층 진단'에서 멈춘 구체적 구성 요소를 확인하세요.",
            "拔内屏排线，裸板复测同一固件": "내장 디스플레이 케이블을 분리하고 베어보드에서 동일 펌웨어로 재시험",
            "换好屏总成验证": "정상 디스플레이 어셈블리로 검증",
            "查屏座 / eDP / 背光供电与相关 I2C 阻值": "디스플레이 커넥터, eDP, 백라이트 전원 및 관련 I2C 저항값 점검",
            "查硬盘供电（NAND/PPBUS 轨）": "SSD 전원(NAND/PPBUS 레일) 점검",
            "查存储芯片虚焊 / 短路": "저장 칩의 냉납/단락 점검",
            "换线后复测：仍精确死在同一组件则按主板存储链路排查": "케이블 교체 후 재시험; 동일 구성 요소에서 계속 멈추면 메인보드 저장 경로 점검",
            "拔掉前摄 / 屏幕排线复测": "전면 카메라/디스플레이 케이블을 분리해 재시험",
            "查摄像头供电与 I2C": "카메라 전원과 I2C 점검",
            "换线后复测：仍精确死在同一组件则按摄像头链路排查": "케이블 교체 후 재시험; 동일 구성 요소에서 계속 멈추면 카메라 경로 점검",
            "拔掉音频 / 传感器 / 触控 ID 外设排线复测": "오디오/센서/Touch ID 주변기기 케이블을 분리해 재시험",
            "查外设排线与座子": "주변기기 케이블과 커넥터 점검",
            "换线后复测：仍精确死在同一组件则查 AOP 供电": "케이블 교체 후 재시험; 동일 구성 요소에서 계속 멈추면 AOP 전원 점검",
            "先换被动 USB-C 数据线复测": "먼저 패시브 USB-C 데이터 케이블로 재시험",
            "查主板 SEP 供电与核心轨": "메인보드 SEP 전원과 코어 레일 점검",
            "仍精确死在同一组件：按主板端故障送修排查": "동일 구성 요소에서 계속 멈추면 메인보드 고장으로 보고 수리 의뢰",
            "对照深度诊断日志确认是否固定死在同一组件": "심층 진단 로그와 대조해 항상 동일 구성 요소에서 멈추는지 확인",
            "查 SoC 图形 / 媒体模块供电与主板端故障": "SoC 그래픽/미디어 전원과 메인보드 측 이상 점검",
            "先换一根被动 USB-C 数据线复测": "다른 패시브 USB-C 데이터 케이블로 재시험",
            "换端口 / 重新插拔后再刷一次": "다른 포트/재삽입 후 한 번 더 복원",
            "仍报 2006：官方 cfgutil 简洁输出可能不含组件名，切「深度诊断」看内存日志的最后下发组件": "계속 2006: 공식 cfgutil 출력에는 구성 요소 이름이 없을 수 있습니다. '심층 진단'으로 전환해 메모리 로그의 마지막 전송 구성 요소를 확인하세요",
            "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。": "연결이 끊기기 전 마지막으로 전송한 구성 요소를 기반으로 한 추정이며 100% 실측 진단이 아닙니다. 케이블 교체 후에도 동일 구성 요소에서 멈추면 하드웨어 고장 가능성이 매우 높습니다.",
            "固件下发阶段设备无响应（USB 2006）": "펌웨어 전송 단계에서 기기가 응답하지 않음(USB 2006)",
            "固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）": "펌웨어 전송 단계에서 기기가 응답하지 않음(0xe00002ed · kIOReturnNotResponding)",
            "固件下发阶段设备无响应（USB 2006 · 0xe00002ed）": "펌웨어 전송 단계에서 기기가 응답하지 않음(USB 2006 · 0xe00002ed)",
            "连接不稳定 · 近 1 分钟变化 %@ 次": "연결 불안정 · 최근 1분간 %@회 변화",
            "上次恢复失败": "지난 복원 실패",
            "上次唤醒失败": "지난 Revive 실패",
            "切深度诊断": "심층 진단으로",
            "刷新目标并重试": "대상 새로 고침 후 재시도",
            "近 1 分钟连接变化 %@ 次，请先检查线材或接口接触，再点「刷新目标并重试」。": "최근 1분간 연결이 %@회 변경되었습니다. 케이블 또는 커넥터 접촉을 확인한 뒤 '대상 새로 고침 후 재시도'를 누르세요.",
            "该口刚发生闪断重连，确认已撤销": "이 포트에서 순간 끊김 후 재연결되어 확인이 취소되었습니다",
            "目标已变化或已断开，确认已撤销": "대상이 변경되었거나 연결이 끊겨 확인이 취소되었습니다",
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。": "기기 상태가 업데이트되었거나 대상이 변경되었습니다. 현재 기기를 확인한 뒤 '대상 새로 고침 후 재시도'를 누르세요.",
            "故障定位结论": "고장 위치 판단 결과",
            "最后下发组件：": "마지막 전송 구성 요소: ",
            "总线与复位特征：": "버스 및 리셋 특징: ",
            "已观察到重连回 Recovery": "Recovery로 재연결 확인됨",
            "未观察到重连回 Recovery": "Recovery로 재연결 미확인",
            "建议排查顺序": "권장 점검 순서",
            "工程边界说明：": "엔지니어링 한계: ",
        ],
    ]

    // R11.32A8（Wave 2）：硬件卡点动态拼接串（组件名/错误码/次数）的片段替换。
    private static let r1132a8Tokens: [String: [String: String]] = [
        "zh-Hant": [
            "卡在": "卡在",
            "目标在固件下发阶段无响应 · 错误 ": "目標在韌體下發階段無回應 · 錯誤 ",
            " · 错误 ": " · 錯誤 ",
            "显示协处理器": "顯示協處理器",
            "存储控制器": "儲存控制器",
            "常开处理器": "常開處理器",
            "安全隔区": "安全隔離區",
            "图形与媒体模块": "圖形與媒體模組",
            "摄像头": "攝影機",
            "0xe00002ed (设备无响应)": "0xe00002ed (裝置無回應)",
        ],
        "en": [
            "卡在": "Stuck at ",
            "目标在固件下发阶段无响应 · 错误 ": "Target not responding during firmware download · error ",
            " · 错误 ": " · error ",
            "显示协处理器": "display coprocessor",
            "存储控制器": "storage controller",
            "常开处理器": "always-on processor",
            "安全隔区": "Secure Enclave",
            "图形与媒体模块": "graphics & media",
            "摄像头": "camera",
            "0xe00002ed (设备无响应)": "0xe00002ed (device not responding)",
        ],
        "ja": [
            "卡在": "停止: ",
            "目标在固件下发阶段无响应 · 错误 ": "ファームウェア送信段階でターゲットが応答しません · エラー ",
            " · 错误 ": " · エラー ",
            "显示协处理器": "表示コプロセッサ",
            "存储控制器": "ストレージコントローラ",
            "常开处理器": "常時稼働プロセッサ",
            "安全隔区": "セキュアエンクレーブ",
            "图形与媒体模块": "グラフィックス／メディア",
            "摄像头": "カメラ",
            "0xe00002ed (设备无响应)": "0xe00002ed (デバイスが応答しません)",
        ],
        "ko": [
            "卡在": "정지: ",
            "目标在固件下发阶段无响应 · 错误 ": "펌웨어 전송 단계에서 대상이 응답하지 않음 · 오류 ",
            " · 错误 ": " · 오류 ",
            "显示协处理器": "디스플레이 코프로세서",
            "存储控制器": "저장 장치 컨트롤러",
            "常开处理器": "상시 구동 프로세서",
            "安全隔区": "보안 영역",
            "图形与媒体模块": "그래픽 및 미디어",
            "摄像头": "카메라",
            "0xe00002ed (设备无响应)": "0xe00002ed (기기 응답 없음)",
        ],
    ]
}
