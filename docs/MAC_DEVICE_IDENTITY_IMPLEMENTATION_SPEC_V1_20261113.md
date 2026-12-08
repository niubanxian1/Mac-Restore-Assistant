# Mac 设备身份识别体系实施规范 v1

日期：2026-11-13  
适用项目：牛半仙 Mac 维修辅助工具 / Mac Restore Assistant 1.0.4  
任务性质：规划与审查；不实现代码，不构建 App，不发出 DFU、Reboot、Recovery、Restore 或配置命令。

## 1. 决策摘要

设备身份识别必须做成一个独立的、纯展示层Resolver。它读取当前连接代际中的只读证据，与版本固定的机型资料求交，生成“确定、唯一匹配、候选、冲突、未知、历史提示”六种结果，并将结果交给左侧接口行和右侧设备详情显示。

左侧接口只显示：

1. A 型号；
2. 年份；
3. 必要的模式或未知状态。

右侧设备详情显示：

- 笔记本或台式机；
- 系列、尺寸、芯片；
- A 型号；
- 机型标识符；
- iBridge / T2；
- ECID、CPID、BDID；
- 数据来源与置信等级；
- 候选、冲突和未读取字段。

身份识别结果只影响显示。它不得进入端口选择、Helper 授权、DFU/Reboot/Recovery 发送、ECID 绑定、任务接力或超时路径。现有控制目标仍由当前唯一端口的 `controller + PortNumber + RID` 决定。

## 2. 输入基线与审查范围

### 2.1 维修对照表

- 路径：`/Users/example-user/Desktop/MacBook报价/原始资料/Mac_2010-2026_型号维修对照.xlsx`
- SHA-256：`4c8b3c87c5b9238444e0b638169edb3daf89a31b6ab654eeb5684a63c774e16b`
- 文件大小：244,689 bytes
- 工作表：`Mac型号对照`、`维修费用明细`、`维修类目与选项`、`系统与Boot Camp`、`来源与说明`

主表 `Mac型号对照`：

- 标题和数据说明位于第 1–5 行；
- 第 6 行是字段名；
- 第 7–172 行是 166 条具体配置记录；
- 共 50 列，范围为 `A:AX`；
- 166 条记录均有非空 A 型号和机型标识符。

### 2.2 现有项目资料

- 工程：`MRA_1.0.4_RC_WORK_20261113/App`
- 版本：`1.0.4`，构建号 `20261113.1537`
- 固定硬件表：`Sources/DeviceCapturePrototype/fixed-model-catalog.json`
  - SHA-256：`734e92466c2f512a4391caed5ac6bb13b0cfa845b5fb09ba322c7697b2b787db`
  - 上游提交：`3301fe7d834a485b368cd7edf20f7535d6d598b4`
  - 82 条：T2 16、Apple Silicon 65、开发者过渡套件 1
- 身份入口：`Models.swift`、`DeviceObserver.swift`
- 解析与映射：`TargetModelIdentification.swift`、`TargetModelReadOnlyResolver.swift`、`FixedModelCatalog.swift`
- 当前展示：`DeviceControlPresentation.swift`、`ContentView.swift`
- 现有离线测试：`TargetModelIdentificationTests.swift`、`TargetModelReadOnlyResolverTests.swift`、`FixedModelCatalogTests.swift`、`DeviceObserverTests.swift`

本轮只核对文件、结构、映射与源码语义；没有编译或运行新的硬件测试，也没有操作任何设备。

## 3. 维修对照表实际字段

### 3.1 身份与产品字段

| 范围 | 字段 |
|---|---|
| `A:I` | 对照表编号、产品线、年份、家族、系列归属、型号、法规型号（A）、机型标识符、EMC |
| `J:P` | 芯片/SoC、CPU/GPU配置明细、屏幕/尺寸、原装macOS、最高官方macOS、推荐安装、架构 |

这些列能够建立维修资料中的配置记录，但只有“机型标识符”可能作为 USB 识别字段。A 型号、年份、系列、尺寸和芯片都不能从 USB 描述符直接读取。

### 3.2 软件、接口和维修字段

| 范围 | 字段 |
|---|---|
| `Q:AC` | Boot Camp原生双系统、Windows建议、Boot Camp代际、Touch Bar、键盘结构、USB-C数量（含TB3+）、USB-A数量、雷雳1/2数量、HDMI、卡槽、耳机孔、充电/电源口 |
| `AD:AF` | 存储扩容、存储扩容条件、内存升级、内存升级条件 |

### 3.3 报价和识别标签

| 范围 | 字段 |
|---|---|
| `AG:AR` | 已录维修记录数、初稿记录合计（CNY，勿作整机价）、电池最低-全新第三方、电池最低-原装拆机、电池最低-来源待核实、屏幕最低-液晶、屏幕最低-总成、屏幕最低-镀膜、键盘最低-总成、扩容最低-SSD/NAND、扩容最低-可更换SSD、接口与端口明细 |
| `AS:AX` | 核实状态、备注/不确定性、快速识别标签、Apple技术规格、Apple机型页面、Mactracker在线数据 |

### 3.4 身份体系实际需要、但主表没有的字段

维修表没有以下列：

- iBridge ProductType；
- T2 分类；
- CPID；
- BDID；
- ECID；
- HardwareCode / 板级代号；
- USB 当前连接代际；
- 证据读取时间和来源等级。

这些字段必须由运行时的只读观察与固定硬件资料补齐，不能从 A 型号、年份或营销名称反推。

## 4. 覆盖与数据质量审查

### 4.1 覆盖规模

| 项目 | 数量 |
|---|---:|
| 年份 | 2010–2026，17 个年份均有记录 |
| 配置记录 | 166 |
| 不同机型标识符 | 144 |
| 不同 A 型号 | 92 |
| 笔记本配置行 | 102 |
| 台式机配置行 | 64 |
| 原始标记 Intel 行 | 101 |
| 原始标记 Apple Silicon 行 | 65 |
| 固定硬件资料唯一标识符 | 81 |
| 能与固定硬件资料匹配的配置行 | 86 |
| 无固定硬件资料的旧款 Intel 唯一标识符 | 63 |
| 无固定硬件资料的配置行 | 80 |

产品线分布：MacBook Pro 72、MacBook Air 25、MacBook 4、iMac 31、Mac mini 15、Mac Pro 9、iMac Pro 1、Mac Studio 8、MacBook Neo 1。

固定硬件资料覆盖 16 个 T2 标识符和 65 个 Apple Silicon 标识符。前者展开到维修表 19 行，后者展开到 67 行。旧款、非 T2 Intel 机型不能仅凭同一个通用的 `Mac` USB 产品名确定型号。

### 4.2 报价记录

`维修费用明细` 有 590 条有效记录，引用 83 个不同对照表编号。主表另有 83 行写“待录入”，合计与 590 条记录对应。报价记录不是身份证据，也不能证明型号映射或硬件 Profile 已实机验证。

### 4.3 必须修正的资料问题

1. `MAC-0131` 和 `MAC-0132` 均为 `Mac14,8` Mac Pro（2023，M2 Ultra），但 `架构` 列写成了 `Intel`。固定硬件资料标记为 Apple Silicon。规范化产品必须保留原始值，同时把运行与展示分类修正为 Apple Silicon。
2. `MAC-0161` 和 `MAC-0162` 都是 `Mac18,2`，A 型号写为 `A3589 / A3590（端口对应待核实）`。不得根据“四接口/两接口”在资料未确认时强行分配唯一 A 型号。
3. `MAC-0025` 的芯片、CPU/GPU、原装 macOS 和接口明细含“待核实”。
4. `MAC-0118` 的 CPU/GPU、屏幕、原装 macOS 和接口明细含“待核实”。
5. `MAC-0020`、`MAC-0023`、`MAC-0045`、`MAC-0160` 缺少 Apple 独立规格或机型页面链接。
6. 166 条记录中只有 153 条为统一的“已核实（Apple + Mactracker）”；其余 13 条带来源或端口对应限制。
7. 50 列“非空”不等于“已确认”。工作簿大量使用“待录入”“待核实”，这些必须解析为状态值，不能当成真实型号或数值。
8. `快速识别标签` 使用组合字符串，且 MacBook Pro 的 72 行全部写成 `MBP/MPB`；不同记录分成 5–7 段，可能含 Touch Bar、键盘等可选字段。该列不能作为运行时解析键，只能用于人工搜索。

## 5. 关系语义与冲突

### 5.1 基本关系

维修表至少包含三类多值关系：

- 一个 A 型号对应多个机型标识符：33 个 A 型号；
- 一个机型标识符落在多条年份或配置记录：20 个标识符；
- 一个机型标识符对应多个 A 型号：5 个标识符。

这不是简单数据去重问题。A 型号可能跨多个年度复用，机型标识符也可能跨年度或区分工作站/机架、端口配置。系统必须保存原始关系集合。

### 5.2 A2141 的规范示例

| 对照表编号 | 年份 | 型号 | A | 机型标识符 |
|---|---:|---|---|---|
| `MAC-0088` | 2019 | MacBook Pro (16-inch, 2019) | A2141 | MacBookPro16,1 |
| `MAC-0089` | 2019 | MacBook Pro (16-inch, 2019) | A2141 | MacBookPro16,4 |

固定硬件资料：

| iBridge ProductType | HardwareCode | CPID | BDID | 机型标识符 | A |
|---|---|---|---|---|---|
| `iBridge2,14` | `j152fap` | `0x8012` | `0x3A` | `MacBookPro16,1` | A2141 |
| `iBridge2,22` | `j215ap` | `0x8012` | `0x38` | `MacBookPro16,4` | A2141 |

当证据只能确定 `MacBookPro16,1` 或 `MacBookPro16,4` 的候选集合时，如果两个候选共同给出 A2141 和 2019，左侧可以显示：

```text
A2141 · 2019
DFU · 候选
```

当证据明确指出其中一个标识符时，右侧可显示该标识符；左侧仍以共同且维修人员最常用的 A2141/2019 为主。

## 6. 当前实现审查

### 6.1 应当保留的正确行为

- 通用 USB 产品名 `Mac` 和 `Apple Mobile Device (DFU Mode)` 不会成为机型标识符。
- 通用 `Mac` 被分类为“已连接”，不会误判为 DFU。
- DFU 无机型证据时显示 `DFU · 机型未识别`，ECID 仍可显示。
- 明确 `deviceType/ProductType/model` 中的真实标识符可以作为匹配入口。
- 固定表能读取 CPID、BDID、HardwareCode，并保留候选、来源和冲突字段。
- `cfgutil list` 是异步只读补充，不阻塞 USB 观察和发送路径。
- DFU、Reboot、Recovery 的控制目标来自当前唯一端口，而不是营销名称或 A 型号。

### 6.2 阻止实施的差距

| 优先级 | 当前行为 | 后果 | 规范要求 |
|---|---|---|---|
| P0 | `TargetModelReadOnlyResolver.swift:41-54` 在无 ECID 时，仅凭唯一 USB location 把 `cfgutil Type` 写入 `modelIdentifier`，未标记为候选 | 位置复用或迟到结果可能表现为确定机型 | 位置只能产生候选；无当前 ECID 或第二个当前字段佐证时不得视为当前确定结果 |
| P0 | `DeviceControlPresentation.swift:52-79` 标题只接收“机型 + 是否候选”，没有冲突状态 | 明确字段与 CPID/BDID 冲突时，标题仍可能显示确定营销名称 | 标题必须由统一 Resolution 状态生成；冲突时醒目显示“身份冲突” |
| P1 | `Models.swift:547-570` 同 ECID 进程内缓存可直接补入标题，界面没有“历史提示”语义 | 当前连接缺少证据时，旧缓存看起来像当前识别 | 缓存只能作为右栏历史提示，不能生成当前 A/年份主结果 |
| P1 | `FixedModelCatalog.swift:75-108` 对多组证据取并集；多组证据有交集时仍可能返回“冲突” | 会多显示候选，降低共同 A/年份的可用性 | 先逐字段建立候选集合，再求交集；交集为空才是冲突 |
| P1 | 当前 `ObservedDevice` 没有独立连接代际，未含 ECID 时用 `usb:location:mode` 作为记录键 | 同端口换机会影响旧状态隔离 | 保持控制键兼容，另加只用于身份观察的 `observation_id + connection_generation` |
| P1 | 当前右栏只显示营销机型、来源、CPID、BDID、硬件代号 | 用户要求的 A、年份、类别、系列、尺寸、芯片和 iBridge/T2 不完整 | 建立完整 `ResolvedMacIdentity` 展示模型 |
| P1 | 左栏 `compactRowTitle` 显示营销名称和模式，不显示 A/年份 | 维修人员必须展开右栏才能看到最常用的 A 编号 | 左栏改为 A/年份/状态投影 |
| P1 | 静态 Swift 名称表只覆盖维修表 144 个标识符中的 126 个 | 18 个多年度标识符只能显示原始标识符 | 由规范化数据包完整覆盖，删除多处重复硬编码名称源 |
| P2 | 现有测试未覆盖 A2141、共同 A 投影、iBridge/T2 字段、左栏 A/年份、明确机型与芯片字段冲突、旧缓存显示 | 回归风险高 | 按第 14.2–14.4 节增加离线通过/失败用例 |

静态名称表当前缺少的 18 个标识符为：

```text
Mac18,2
MacBookAir6,1
MacBookAir6,2
MacBookAir7,2
MacBookPro10,1
MacBookPro10,2
MacBookPro11,1
MacBookPro11,2
MacBookPro11,3
MacBookPro15,1
MacBookPro15,2
MacBookPro8,1
MacBookPro8,2
MacBookPro8,3
MacPro5,1
iMac12,1
iMac13,1
iMac15,1
```

## 7. 规范化数据包

应用运行时不解析 Excel。开发 Bot 应在离线构建步骤把输入转换为随 App 分发的只读 JSON 资源，并校验输入哈希。

### 7.1 `mac-model-catalog.v2.json`

每条维修配置保留独立 `record_id`。`model_identifier` 不是主键。

```json
{
  "schema_version": 2,
  "catalog_as_of": "2026-11-12",
  "source_sha256": {
    "repair_workbook": "4c8b3c87c5b9238444e0b638169edb3daf89a31b6ab654eeb5684a63c774e16b",
    "fixed_hardware_catalog": "734e92466c2f512a4391caed5ac6bb13b0cfa845b5fb09ba322c7697b2b787db"
  },
  "records": [
    {
      "record_id": "MAC-0088",
      "model_identifier": "MacBookPro16,1",
      "marketing_name": "MacBook Pro (16-inch, 2019)",
      "a_numbers": ["A2141"],
      "a_numbers_raw": "A2141",
      "year": 2019,
      "product_line": "MBP",
      "family": "MacBook Pro",
      "category": "notebook",
      "series": "MacBook Pro",
      "size_label": "16 英寸",
      "size_source_raw": "16-inch LED-backlit display with IPS technology / 3072 x 1920",
      "chip": "Intel Core i7 or i9 (9750H, 9850H, 9980HK)",
      "architecture": "intel",
      "emc": "3347",
      "verification": "verified",
      "verification_raw": "已核实（Apple + Mactracker）",
      "source_ids": ["S01", "S02", "S10"],
      "uncertainties": []
    }
  ]
}
```

生成规则：

- `record_id` 必须稳定且唯一。
- `a_numbers` 从原文抽取所有 `A\d{4}`，同时保留原文。
- 同一单元格中的多个 A 型号不得自动择一。
- `category` 只从明确的 family/product line 映射；笔记本为 MacBook、MacBook Air、MacBook Pro、MacBook Neo；台式机为 iMac、iMac Pro、Mac mini、Mac Pro、Mac Studio。
- `series` 使用 family 或系列归属中的稳定值，不拼接维修描述。
- `size` 保留原文，另外抽取可显示的英寸标签。无显示器尺寸的台式机使用 `not_applicable`，不能伪造尺寸。
- 含“待核实”的字段写为显式 `unknown`，不能当字符串值参与匹配。
- 修正 `Mac14,8` 的规范化 `architecture` 为 `apple_silicon`，原值另存为 `source_override_raw`.
- 不允许直接从 `快速识别标签` 做运行时分词。

### 7.2 `mac-hardware-identity.v1.json`

```json
{
  "schema_version": 1,
  "upstream": "libirecovery",
  "upstream_commit": "3301fe7d834a485b368cd7edf20f7535d6d598b4",
  "records": [
    {
      "hardware_profile_id": "HW-IBRIDGE-2-14",
      "product_type": "iBridge2,14",
      "bridge_product_type": "iBridge2,14",
      "hardware_code": "j152fap",
      "cpid": 32786,
      "bdid": 58,
      "classification": "T2",
      "model_identifier": "MacBookPro16,1",
      "source": "libirecovery@3301fe7d",
      "verification": "public_catalog"
    }
  ]
}
```

生成和校验：

- ProductType 必须唯一；当前 82 条资料中没有重复。
- HardwareCode 必须唯一；当前 82 条资料中没有重复。
- `CPID + BDID` 组合在当前 82 条资料中唯一，但单个 CPID 不唯一，单个 BDID 也不唯一。
- 关联到机型标识符后，再从 `mac-model-catalog.v2.json` 取得 A、年份、类别和展示名称。
- `t2_ibridge_models.json` 只作为用户来源补充和冲突审计，不得覆盖固定上游资料。其中 model_id 为空，且 `iBridge2,15` 的 J230k/j223k 文本冲突必须保留来源记录。
- 发布前核对上游数据许可与署名；不得把外部源码当作仓库内部代码复制。

### 7.3 构建期校验

以下条件任一失败，构建身份资料包必须失败：

1. 输入 SHA-256 与规范记录不一致；
2. 主表不是 166 条记录或表头指纹变化；
3. `record_id` 重复；
4. A 型号或机型标识符无法规范化；
5. 产品类别未知；
6. 一个硬件 Profile 同时指向多个不同机型；
7. `CPID + BDID`、ProductType 或 HardwareCode 在资料内意外重复；
8. 机型标识符在维修表找不到，但开发 Bot 未经白名单允许；
9. 未明确记录“候选/冲突/未知”的隐式默认值。

## 8. 运行时数据模型

建议新增纯值类型，避免继续在 `ObservedDevice` 上叠加布尔字段。

```swift
struct MacCatalogRecord: Codable, Hashable {
    let recordID: String
    let modelIdentifier: String
    let marketingName: String
    let aNumbers: [String]
    let year: Int
    let category: DeviceCategory
    let family: String
    let series: String
    let size: FieldValue<String>
    let chip: FieldValue<String>
    let architecture: String
    let sourceIDs: [String]
    let verification: String
}

struct HardwareIdentityRecord: Codable, Hashable {
    let profileID: String
    let productType: String
    let bridgeProductType: String?
    let hardwareCode: String?
    let cpid: UInt32?
    let bdid: UInt16?
    let classification: String
    let modelIdentifier: String
    let source: String
}

struct IdentityEvidence: Hashable {
    let evidenceID: String
    let field: IdentityField
    let rawValue: String
    let normalizedValue: String?
    let source: IdentitySource
    let capturedAt: Date
    let connectionGeneration: UInt64
    let observationID: String
    let quality: EvidenceQuality
}

struct ResolvedMacIdentity {
    let state: IdentityState
    let records: [MacCatalogRecord]
    let commonANumbers: [String]
    let commonYears: [Int]
    let commonCategory: DeviceCategory?
    let commonSeries: String?
    let commonSize: FieldValue<String>?
    let commonChip: FieldValue<String>?
    let evidence: [IdentityEvidence]
    let conflictFields: [String]
    let sourceSummary: [String]
    let historicalHint: HistoricalIdentityHint?
}
```

状态与字段值必须分开：

```swift
enum IdentityState {
    case confirmedCurrent
    case uniqueCurrentMatch
    case candidates
    case conflict
    case unknown
    case historicalHintOnly
}

enum DeviceCategory {
    case notebook
    case desktop
    case unknown
}

enum FieldValue<T> {
    case value(T)
    case unread
    case pending
    case conflict([T])
    case notInCatalog
    case notApplicable
}
```

## 9. 证据等级与来源

| 证据 | 能否直接确定型号 | 展示等级 | 规则 |
|---|---|---|---|
| 当前 USB/IOKit 明确机型标识符，如 `MacBookPro16,1` | 可以 | `confirmedCurrent` | 必须来自当前连接代际；与任何非空强字段冲突时改判冲突 |
| 当前 `cfgutil Type`，且 ECID 与当前 IOUSB 观察一致 | 可以匹配当前连接 | `uniqueCurrentMatch` | 记录 cfgutil 时间、ECID 和 location |
| `cfgutil Type`，仅以 location 关联、无当前 ECID | 不能确定 | `candidates` | 即使是唯一位置，也必须带“候选”；不得把 `modelIsCandidate` 设为 false |
| iBridge ProductType | 资料唯一时可唯一匹配 | `uniqueCurrentMatch` | T2 子系统字段，不得冒充营销机型字段；来源标为固定公开资料 |
| HardwareCode | 资料唯一时可唯一匹配 | `uniqueCurrentMatch` | 必须与其他非空字段求交 |
| CPID + BDID 组合 | 资料唯一时可唯一匹配 | `uniqueCurrentMatch` | 单独 CPID 或 BDID 都不够 |
| 多个当前字段 | 可提高确定性 | 按交集结果 | 所有非空字段必须一致；不得按第一个字段强选 |
| ECID | 不能确定型号 | 连续性证据 | 只建立设备身份提示和缓存键 |
| 端口、RID、USB location、Hub | 不能确定型号 | 连接相关性 | 不得在端口复用时把一个设备型号转给另一个设备 |
| 同 ECID 历史缓存 | 不能确定当前型号 | `historicalHintOnly` | 右栏显示“历史提示”，左栏当前 A/年份仍未知 |
| 通用 `Mac` 产品名、USB Product ID、设备模式 | 不能确定具体型号 | `unknown` | 只决定通用设备类别和模式 |

### 9.1 来源字符串

右栏必须显示可核查的短来源，例如：

- `当前 USB：deviceType=MacBookPro16,1`
- `当前 USB：CPID=0x8012 / BDID=0x3A`
- `当前 cfgutil：Type=Mac16,13 / ECID=…`
- `固定资料：libirecovery@3301fe7d`
- `机型资料：维修表 MAC-0088；Apple Support；Mactracker`
- `同 ECID 历史提示：2026-11-13 14:40，不参与当前确认`

不能用单一、模糊的“已识别”覆盖来源差异。

## 10. 解析算法

### 10.1 输入归一化

- 去除空白但不把空值改成 `0`。
- ProductType 和机型标识符大小写不敏感，展示保留规范大小写。
- A 型号规范为 `A` 加四位数字；原字符串继续保留。
- HardwareCode 比较时转小写。
- CPID 显示 `0x` 加至少 4 位十六进制，BDID 显示 `0x` 加至少 2 位十六进制；内部按无符号整数比较。
- ECID 使用现有 `ECIDIdentity` 规范格式；空白、全零或“UNKNOWN”不得作为可信键。
- 每个观察值必须带读取时间、来源、`observation_id` 和 `connection_generation`。

### 10.2 候选集合

对每个可识别字段，分别建立匹配集合：

```text
S_product_type
S_hardware_code
S_cpid_bdid
S_cfgutil_ecid
S_explicit_model
```

然后：

```text
valid_sets = 非空集合中来源足以参与本次匹配的集合
I = valid_sets 的交集
```

严格规则：

1. 有当前明确机型标识符时，以该标识符为高等级证据。
2. 其他非空字段必须与它一致；不一致则 `conflict`。
3. 没有明确机型标识符时，对资料字段求交集。
4. 交集恰好一条：`uniqueCurrentMatch`。
5. 交集多条：`candidates`。
6. 交集为空：`conflict`，不得回退到并集或“第一个匹配”。
7. 只有弱字段：`candidates` 或 `unknown`，由第 9 节定义。
8. 只有通用产品名、模式或 ECID：`unknown`。
9. 只有同 ECID 缓存：`historicalHintOnly`。

伪代码：

```text
resolve(observation):
    evidence = currentGenerationEvidenceOnly(observation)
    normalized = normalize(evidence)
    sets = catalogCandidateSets(normalized)

    if explicitMachineIdentifier exists:
        direct = recordsForIdentifier(explicitMachineIdentifier)
        intersections = intersect([direct] + nonEmptyOtherSets)
        if any nonEmptyOtherSet conflicts with direct:
            return conflict(direct + conflictingRecords, conflictFields)
        return singleOrCandidate(intersections, confirmedCurrent)

    if sets.isEmpty:
        return unknown()

    intersection = intersect(nonEmptySets)
    if intersection.isEmpty:
        return conflict(unionForEvidenceOnly, conflictFields)
    if intersection.count == 1:
        return uniqueCurrentMatch(intersection[0])
    return candidates(intersection)
```

### 10.3 共同字段投影

只有当所有候选都同意时才投影为左栏主值：

- A：求各候选 `a_numbers` 集合的交集；
- 年份：所有候选必须相同；
- 类别、系列、尺寸、芯片：所有候选一致才显示为共同值。

若候选的共同 A 集合有 1–2 项，可显示 `A2141` 或 `A1991/A2304`。大于 2 项或不唯一时显示 `A 型号待确认`。

候选共同年份为 1 项时显示年份；有两项时可显示 `2018/2019` 并加候选状态；多于两项或缺失时显示 `年份待确认`。

### 10.4 缓存规则

- 缓存键使用规范化 ECID，不扩展为永久设备数据库。
- 缓存记录原始证据、来源、时间、置信等级和当时 A/年份。
- 新连接有直接证据时，新证据覆盖缓存，但冲突时保留双方证据并显示冲突。
- 新连接无直接证据时，缓存只进入右栏“历史提示”，不进入当前左栏 A/年份。
- 不同 ECID 出现在同一 location 时，不得使用旧位置记录的型号。
- 当前连接代际必须独立；不能仅用 location、mode 或时间窗口判断“还是同一台设备”。

## 11. UI 实施规范

### 11.1 左侧接口行

接口行保留物理端口名称和选择状态，机型摘要最多两行：

```text
左侧下方 · A2141 · 2019
DFU · 候选
```

显示规则：

| 状态 | 第一行 | 第二行 |
|---|---|---|
| 直接明确机型 | `A2141 · 2019` | `DFU` |
| 唯一资料匹配 | `A2442 · 2021` | `DFU · 唯一匹配` |
| 多候选但共同 A/年份 | `A2141 · 2019` | `DFU · 候选` |
| 多候选但 A 不唯一 | `A 型号待确认 · 2019` | `DFU · 候选 2` |
| 冲突 | `身份冲突` | `A/年份未定` |
| 无身份字段 | `A 型号未知 · 年份未知` | `DFU` 或 `已连接` |
| 仅有历史缓存 | `A 型号未知 · 年份未知` | `当前无身份证据` |
| 没有当前设备 | 保留现有 `未识别设备` | 不伪造 A/年份 |

营销名称、机型标识符、芯片、CPID、BDID 不得放进左侧接口摘要。完整文本放入工具的 accessibility label，避免只靠视觉缩写。

### 11.2 右侧设备详情

建议顺序：

1. 标题：`MacBook Pro（16 英寸，2019）`
2. 状态：`DFU · 候选` 或 `DFU · 冲突`
3. `设备类别：笔记本`
4. `系列：MacBook Pro`
5. `尺寸：16 英寸`
6. `芯片/SoC：Intel Core i7 …`
7. `A 型号：A2141`
8. `机型标识符：MacBookPro16,1 / MacBookPro16,4（候选）`
9. `iBridge：iBridge2,14（当前读取）`
10. `T2：是（固定资料匹配）`
11. `ECID：当前读取值`
12. `CPID：0x8012（当前读取）`
13. `BDID：0x3A（当前读取）`
14. `HardwareCode：j152fap（当前读取）`
15. `识别状态：唯一匹配 / 候选 / 冲突 / 未知`
16. `识别来源`：逐条列出当前字段和资料行
17. `候选明细`：多候选时展开显示每个标识符及其独有 A、年份、尺寸、芯片
18. `历史提示`：仅在存在同 ECID 缓存时显示

字段缺失必须区分：

| 显示 | 含义 |
|---|---|
| `未读取` | 当前连接没有读到该字段 |
| `待确认` | 候选集合中存在多个不同值 |
| `冲突` | 当前非空来源互相矛盾 |
| `资料未收录` | 资料库没有该值 |
| `—` | 该字段不适用于此机型 |

`ECID`、`CPID`、`BDID` 的资料期望值可以放在次级子行，但必须与当前读取值分开。例如：

```text
CPID：0x8012（当前读取）
资料登记：0x8012（固定表）
```

若未读取，不得把资料期望值填到“当前读取”位置。

### 11.3 iBridge/T2 展示

- 当前读到 `ProductType = iBridge2,14`：显示 `iBridge2,14（当前读取）`。
- 当前没有 iBridge 字段，但唯一候选为 T2 Mac：显示 `T2：是（型号资料推断；当前 iBridge 未读取）`。
- 当前没有 iBridge 字段，但唯一候选为 Apple Silicon：显示 `T2：否（型号资料）`。
- 冲突时显示冲突字段，不显示单方面结论。
- `iBridge` 是 T2 子系统的 USB ProductType，不是整机机型标识符。

### 11.4 视觉与本地化

- 状态颜色只作辅助，文字始终表达状态。
- `候选`、`冲突`、`未知` 使用现有次要或警告样式，不把身份冲突变成控制失败。
- 五种现有界面语言都必须有对应文案。
- 候选列表可以折叠，但摘要必须显示候选数量。
- 右栏可滚动；不得压缩字号或截断 A、机型标识符、CPID、BDID。
- ECID、CPID、BDID、A、机型标识符支持选择和复制。

## 12. 控制路径隔离

以下内容保持不变：

- `DeviceControlModel.canControl`
- `disabledReason`
- 端口选择与 `selectPort`
- `isCompleteUniqueTarget`
- `DFUSequenceTarget`
- `performDFUSequence`
- `performSingle`
- `performRecoveryMode`
- Helper 请求参数、超时、重试和授权
- `direct_rid_dfu` 和 Helper 二进制
- 当前 ECID 绑定、任务归属和连接代际控制逻辑

身份 Resolver 必须满足：

1. 没有型号、A 或年份时，不新增控制阻断原因。
2. 有型号、有候选或发生身份冲突时，不改变 controller、PortNumber、RID。
3. 身份异步返回晚于用户点击时，不得改变已冻结的操作目标。
4. 身份失败、超时或资料包损坏只影响显示并给出原因，不改变控制状态。
5. 任何身份结果都不能自动选择端口、自动切换设备或重试命令。

## 13. 开发 Bot 实施顺序

### 阶段 A：数据包

- 新增离线转换工具，读取固定 SHA 的维修表和固定硬件表。
- 生成 `mac-model-catalog.v2.json` 与 `mac-hardware-identity.v1.json`。
- 加入资料哈希、来源和 schema 版本。
- 完成第 7.3 节构建校验。
- 修正 `Mac14,8` 的规范化架构，但保留原值。

### 阶段 B：纯 Resolver

- 新增 `MacIdentityCatalog`，提供按 A、机型标识符、ProductType、CPID/BDID、HardwareCode 建索引。
- 新增 `MacIdentityResolver`，输入当前代际证据，输出 `ResolvedMacIdentity`。
- 用交集算法替换当前并集/冲突混合逻辑。
- 将 `cfgutil` 位置关联降为候选证据。
- 将同 ECID 缓存降为历史提示。
- 不在 Resolver 中调用 Helper、port reader 或发送代码。

### 阶段 C：接入只读观察

- `ObservedDeviceReader` 继续只读解析 IOUSB。
- 为身份观察补充独立 `observation_id`、`connection_generation` 和证据时间。
- 明确保存原始 ProductType、HardwareCode、CPID、BDID、ECID。
- 保留现有 `ObservedDevice.id` 和端口关联行为，避免扩大控制层改动。

### 阶段 D：UI

- 左侧改为 A/年份/状态投影。
- 右侧加入完整身份区、候选区、来源区和历史提示区。
- 不再由多个分散布尔值直接生成标题。
- 保留设备模式、连接路径、链路和线材现有内容。

### 阶段 E：验证

- 先跑纯数据与 Resolver 单测；
- 再跑 SwiftUI 字符串和快照测试；
- 最后做控制路径回归；
- 真实 A2141 等设备观察另行取得硬件测试授权。

## 14. 验收测试矩阵

### 14.1 数据包与静态映射

| 用例 | 预期 |
|---|---|
| 主表记录数 | 166 |
| 不同机型标识符 | 144 |
| 不同 A 型号 | 92 |
| `A2141` | MacBookPro16,1 / MacBookPro16,4，两年份均为 2019 |
| `Mac18,2` | 保留 A3589/A3590 待确认 |
| `Mac14,8` | 运行分类为 Apple Silicon，原始错误值可追溯 |
| 固定硬件表 | 82 条，ProductType/HardwareCode/CPID+BDID 组合无意外重复 |
| 名称覆盖 | 144 个机型标识符全部有 canonical 记录 |

### 14.2 Resolver

| 用例 | 输入 | 预期 |
|---|---|---|
| 通用 Mac | 只有 `Mac` 产品名 | A/年份未知，模式已连接 |
| 无证据 DFU | 只有 DFU、ECID | A/年份未知，ECID 显示 |
| A2141 iBridge 14 | `iBridge2,14` | 唯一资料候选 MacBookPro16,1，共同 A2141/2019，标候选或唯一匹配 |
| A2141 iBridge 22 | `iBridge2,22` | 唯一资料候选 MacBookPro16,4，共同 A2141/2019 |
| A2141 三字段一致 | iBridge2,14 + j152fap + CPID/BDID 0x8012/0x3A | 唯一当前匹配 MacBookPro16,1 |
| 字段冲突 | iBridge2,14 + j215ap | 冲突，不自动选择任一机型 |
| CPID 单独 | 仅 CPID 0x8012 | 多候选，不显示确定型号 |
| CPID+BDID | 0x6031/0x44 | 资料中唯一匹配 Mac15,8，来源为固定公开资料 |
| 明确标识符与 BDID 冲突 | Mac16,8 + 0x6040/0x06 | 标题显示身份冲突，不显示确定的 Mac16,8 |
| cfgutil ECID 匹配 | 当前 ECID 与 cfgutil ECID 相同 | 可匹配当前连接，来源为 cfgutil |
| cfgutil 仅位置匹配 | 当前无 ECID，只有唯一 location | 候选，不得 `confirmedCurrent` |
| 同位置不同 ECID | 新 ECID 与原 hints 不同 | 不继承型号 |
| 同 ECID 缓存 | 当前无字段、旧 ECID 有型号 | 左栏 A/年份未知；右栏显示历史提示 |
| 旧款非 T2 Intel | 只有通用 Mac 或 DFU 字段 | 未知，不以 A 型号表或年份猜测 |

### 14.3 UI

| 用例 | 预期 |
|---|---|
| A2141 单一候选 | 左栏 `A2141 · 2019`，第二行 `DFU · 候选` |
| A2141 明确标识符 | 左栏 `A2141 · 2019`，右栏明确 MacBookPro16,1 或 16,4 |
| 两候选年份不同 | 左栏显示 `年份待确认` |
| 多 A 无法共同确定 | 左栏显示 `A 型号待确认` |
| 冲突 | 左栏 `身份冲突`，右栏列出冲突字段 |
| 字段未读取 | 右栏显示 `未读取`，不能显示资料期望值冒充当前值 |
| 候选超过 3 条 | 摘要显示数量并可展开完整列表 |
| 五语言 | 无截断、无未翻译回退 |

### 14.4 控制回归

| 用例 | 预期 |
|---|---|
| 身份未知 | 不新增 `canControl` 阻断 |
| 识别后端口不变 | 发送目标仍为同一 controller/PortNumber/RID |
| 选中 A 设备后身份回调返回 B 型号 | 不改变选择端口和已冻结目标 |
| 异步身份结果晚到 | 不触发重发、不自动重试、不跨设备写入 |
| DFU / Reboot / Recovery 回归 | 发送函数、参数和超时与基线一致 |

## 15. 完成标准

开发 Bot 只有在以下条件全部满足时才能宣称身份体系完成：

1. 数据包由固定输入哈希生成，静态校验通过。
2. 144 个机型标识符、92 个 A 型号和全部 166 条配置关系可查询。
3. 所有多候选均使用交集，不存在“取第一个”或“按 A 外形反选”的路径。
4. 通用 Mac、ECID-only、cfgutil-location-only、旧款非 T2 Intel 都保持未知或候选。
5. 左栏只出现 A、年份和状态。
6. 右栏完整显示用户指定的身份字段、来源和置信等级。
7. `候选`、`冲突`、`历史提示`、`未读取`、`资料未收录`、`—` 语义互不混用。
8. 离线单测、UI 文案测试和控制路径回归均通过。
9. 真实硬件测试只记录实际观察；没有观察到的字段不得填成当前值。
10. DFU、Reboot、Recovery 和 Helper 控制路径与实施前基线一致。

## 附录 A：维修表 50 列原文

```text
A  对照表编号
B  产品线
C  年份
D  家族
E  系列归属
F  型号
G  法规型号（A）
H  机型标识符
I  EMC
J  芯片/SoC
K  CPU/GPU配置明细
L  屏幕/尺寸
M  原装macOS
N  最高官方macOS
O  推荐安装
P  架构
Q  Boot Camp原生双系统
R  Windows建议
S  Boot Camp代际
T  Touch Bar
U  键盘结构
V  USB-C数量（含TB3+）
W  USB-A数量
X  雷雳1/2数量
Y  HDMI
Z  卡槽
AA 耳机孔
AB 充电/电源口
AC 存储扩容
AD 存储扩容条件
AE 内存升级
AF 内存升级条件
AG 已录维修记录数
AH 初稿记录合计（CNY，勿作整机价）
AI 电池最低-全新第三方
AJ 电池最低-原装拆机
AK 电池最低-来源待核实
AL 屏幕最低-液晶
AM 屏幕最低-总成
AN 屏幕最低-镀膜
AO 键盘最低-总成
AP 扩容最低-SSD/NAND
AQ 扩容最低-可更换SSD
AR 接口与端口明细
AS 核实状态
AT 备注/不确定性
AU 快速识别标签
AV Apple技术规格
AW Apple机型页面
AX Mactracker在线数据
```

## 附录 B：33 个一对多 A 型号

| A 型号 | 对应机型标识符 |
|---|---|
| A1278 | MacBookPro7,1, MacBookPro8,1, MacBookPro9,2 |
| A1286 | MacBookPro6,2, MacBookPro8,2, MacBookPro9,1 |
| A1297 | MacBookPro6,1, MacBookPro8,3 |
| A1311 | iMac11,2, iMac12,1 |
| A1312 | iMac11,3, iMac12,2 |
| A1347 | Macmini4,1, Macmini5,1, Macmini5,2, Macmini5,3, Macmini6,1, Macmini6,2, Macmini7,1 |
| A1369 | MacBookAir3,2, MacBookAir4,2 |
| A1370 | MacBookAir3,1, MacBookAir4,1 |
| A1398 | MacBookPro10,1, MacBookPro11,2, MacBookPro11,3, MacBookPro11,4, MacBookPro11,5 |
| A1418 | iMac13,1, iMac14,1, iMac14,4, iMac16,1, iMac16,2, iMac18,1, iMac18,2 |
| A1419 | iMac13,2, iMac14,2, iMac15,1, iMac17,1, iMac18,3 |
| A1465 | MacBookAir5,1, MacBookAir6,1, MacBookAir7,1 |
| A1466 | MacBookAir5,2, MacBookAir6,2, MacBookAir7,2 |
| A1502 | MacBookPro11,1, MacBookPro12,1 |
| A1534 | MacBook10,1, MacBook8,1, MacBook9,1 |
| A1706 | MacBookPro13,2, MacBookPro14,2 |
| A1707 | MacBookPro13,3, MacBookPro14,3 |
| A1708 | MacBookPro13,1, MacBookPro14,1 |
| A1932 | MacBookAir8,1, MacBookAir8,2 |
| A1990 | MacBookPro15,1, MacBookPro15,3 |
| A2115 | iMac19,1, iMac20,1, iMac20,2 |
| A2141 | MacBookPro16,1, MacBookPro16,4 |
| A2338 | Mac14,7, MacBookPro17,1 |
| A2442 | MacBookPro18,3, MacBookPro18,4 |
| A2485 | MacBookPro18,1, MacBookPro18,2 |
| A2615 | Mac13,1, Mac13,2 |
| A2779 | Mac14,5, Mac14,9 |
| A2780 | Mac14,10, Mac14,6 |
| A2901 | Mac14,13, Mac14,14 |
| A2991 | Mac15,11, Mac15,7, Mac15,9 |
| A2992 | Mac15,10, Mac15,6, Mac15,8 |
| A3143 | Mac15,14, Mac16,9 |
| A3389 | Mac15,14, Mac16,9 |

## 附录 C：机型标识符对应多个 A 型号

| 机型标识符 | A 型号 |
|---|---|
| Mac14,8 | A2786, A2787 |
| Mac15,14 | A3143, A3389 |
| Mac16,9 | A3143, A3389 |
| Mac18,2 | A3589, A3590 |
| MacPro7,1 | A1991, A2304 |

## 附录 D：20 个重复出现的机型标识符

| 机型标识符 | 记录数 | 对照表记录 |
|---|---:|---|
| Mac14,8 | 2 | MAC-0131/0132 |
| Mac18,2 | 2 | MAC-0161/0162 |
| MacBookAir6,1 | 2 | MAC-0043/0052 |
| MacBookAir6,2 | 2 | MAC-0044/0053 |
| MacBookAir7,2 | 2 | MAC-0061/0074 |
| MacBookPro10,1 | 2 | MAC-0029/0040 |
| MacBookPro10,2 | 2 | MAC-0028/0038 |
| MacBookPro11,1 | 2 | MAC-0039/0049 |
| MacBookPro11,2 | 2 | MAC-0041/0050 |
| MacBookPro11,3 | 2 | MAC-0042/0051 |
| MacBookPro15,1 | 2 | MAC-0081/0086 |
| MacBookPro15,2 | 2 | MAC-0080/0084 |
| MacBookPro8,1 | 2 | MAC-0012/0013 |
| MacBookPro8,2 | 2 | MAC-0014/0015 |
| MacBookPro8,3 | 2 | MAC-0016/0017 |
| MacPro5,1 | 4 | MAC-0010/0011/0036/0037 |
| MacPro7,1 | 2 | MAC-0093/0094 |
| iMac12,1 | 2 | MAC-0020/0021 |
| iMac13,1 | 2 | MAC-0032/0045 |
| iMac15,1 | 2 | MAC-0055/0066 |

## 附录 E：已定位的不确定资料行

| 对照表编号 | 问题 |
|---|---|
| MAC-0020 | 缺 Apple 独立规格/页面；Mactracker 已核实，Apple 链接待补 |
| MAC-0023 | 缺 Apple 独立规格/页面；Mactracker 已核实，Apple 链接待补 |
| MAC-0025 | 芯片、CPU/GPU、原装 macOS、接口明细待核实 |
| MAC-0045 | 缺 Apple 独立规格/页面；Mactracker 已核实，Apple 链接待补 |
| MAC-0118 | CPU/GPU、屏幕、原装 macOS、接口明细待核实 |
| MAC-0131 | `Mac14,8` 架构应为 Apple Silicon，原表写 Intel |
| MAC-0132 | `Mac14,8` 架构应为 Apple Silicon，原表写 Intel |
| MAC-0149 | A3375 由 AppleDB 补足，需保留来源 |
| MAC-0150 | A3468 由 AppleDB 补足，需保留来源 |
| MAC-0153 | A3536 由 AppleDB 补足，需保留来源 |
| MAC-0154 | A3376 由 AppleDB 补足，需保留来源 |
| MAC-0155 | A3469 由 AppleDB 补足，需保留来源 |
| MAC-0160 | Apple 独立识别页缺失，A 由 AppleDB 补足 |
| MAC-0161 | A3589/A3590 与四接口配置的对应关系待核实 |
| MAC-0162 | A3589/A3590 与两接口配置的对应关系待核实 |

## 附录 F：资料源

| 来源 ID | 来源 |
|---|---|
| S01 | Apple Support：识别各种 Mac 机型 |
| S02 | Apple Support：MacBook Pro 机型 |
| S03 | Apple Support：MacBook Air 机型 |
| S04 | Apple Support：iMac 机型 |
| S05 | Apple Support：Mac mini 机型 |
| S06 | Apple Support：Mac Studio 机型 |
| S07 | Apple Support：Mac Pro 机型 |
| S08 | Apple Support：MacBook 机型 |
| S09 | Apple Support：Boot Camp 和 Windows 10 |
| S10 | Mactracker 8.3.2 / Mactracker-online |
| S11 | AppleDB |
| S12 | 用户粘贴的维修价格与初稿 |
| S13 | libirecovery 固定提交 `3301fe7d834a485b368cd7edf20f7535d6d598b4` |

该规范本身是开发合同和验收基线。开发 Bot 实施后必须另附输入哈希、生成数据哈希、测试日志、UI 截图和未完成硬件验证清单。
