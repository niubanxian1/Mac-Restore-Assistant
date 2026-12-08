import Foundation

/// Freshness of the host-port read, kept separately from the last known
/// `livePorts` array. A failed read preserves the previous ports for display,
/// but must never be presented as a fresh calibration result.
enum HostPortReadState: Equatable {
    case notStarted
    case success(at: Date)
    case failed(reason: String, at: Date)

    static let staleAfter: TimeInterval = 8

    var lastReadAt: Date? {
        switch self {
        case .notStarted: return nil
        case .success(let date), .failed(_, let date): return date
        }
    }

    func isFresh(at now: Date = Date(),
                 maxAge: TimeInterval = HostPortReadState.staleAfter) -> Bool {
        guard case .success(let date) = self else { return false }
        return now.timeIntervalSince(date) <= maxAge
    }
}

/// Read-only reason why a current DFU/Recovery observation has no resolved
/// host port. `PortAssociationResolver.resolve` remains the sole matching
/// authority; this diagnosis only explains its `nil` result.
enum UnassignedDFUReason: String, Equatable, CaseIterable {
    case observationFailed
    case portReadFailed
    case portReadStale
    case noLivePorts
    case noLocation
    case locationEmpty
    case noCalibrationLocation
    case calibrationMismatch
    case ambiguousLivePort

    /// Source string passed through L10n.t by the presentation layer.
    var localizationKey: String {
        switch self {
        case .observationFailed: return "设备观察失败，无法判断未归属 DFU。"
        case .portReadFailed: return "主机端口读取失败，不能判定校准状态。"
        case .portReadStale: return "主机端口数据已过期，不能判定校准状态。"
        case .noLivePorts: return "未识别到主机 AppleHPM 端口。"
        case .noLocation: return "DFU 设备没有可用的 USB location。"
        case .locationEmpty: return "校准记录缺少 USB location，无法关联。"
        case .noCalibrationLocation: return "当前 USB location 没有端口校准记录。"
        case .calibrationMismatch: return "校准记录的 RID/控制器/端口号与当前端口不匹配。"
        case .ambiguousLivePort: return "同一 location 命中多个主机端口，归属不唯一。"
        }
    }
}

struct UnassignedDFUTarget: Identifiable, Equatable {
    let device: ObservedDevice
    let reason: UnassignedDFUReason
    var id: String { device.id }
}

struct EnabledPortStatusSummary: Equatable {
    let total: Int
    let dfu: Int

    var isCompact: Bool { total >= 4 }
}

struct HiddenDFUTarget: Identifiable, Equatable {
    let device: ObservedDevice
    let portKey: String
    let portLabel: String
    var id: String { "\(device.id)|\(portKey)" }
}

enum UnassignedDFUDiagnosis {
    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .uppercased()
    }

    static func targets(
        devices: [ObservedDevice],
        livePorts: [LiveHostPort],
        calibrationPorts: [PortCalibrationEntry],
        portReadState: HostPortReadState,
        now: Date = Date()
    ) -> [UnassignedDFUTarget] {
        devices.compactMap { device in
            guard device.mode == .dfu || device.mode == .recovery else { return nil }
            guard PortAssociationResolver.resolve(
                locationID: device.locationID,
                calibratedPorts: calibrationPorts,
                livePorts: livePorts) == nil else { return nil }
            return UnassignedDFUTarget(
                device: device,
                reason: reason(
                    for: device,
                    livePorts: livePorts,
                    calibrationPorts: calibrationPorts,
                    portReadState: portReadState,
                    now: now))
        }
    }

    static func reason(
        for device: ObservedDevice,
        livePorts: [LiveHostPort],
        calibrationPorts: [PortCalibrationEntry],
        portReadState: HostPortReadState,
        now: Date = Date()
    ) -> UnassignedDFUReason {
        let location = normalized(device.locationID)
        guard !location.isEmpty else { return .noLocation }

        switch portReadState {
        case .notStarted:
            return .portReadStale
        case .failed:
            return .portReadFailed
        case .success(let date):
            if now.timeIntervalSince(date) > HostPortReadState.staleAfter {
                return .portReadStale
            }
        }

        guard !livePorts.isEmpty else { return .noLivePorts }

        let locationEntries = calibrationPorts.filter {
            normalized($0.location) == location
        }
        guard !locationEntries.isEmpty else {
            let emptyLocationEntries = calibrationPorts.filter { entry in
                guard normalized(entry.location).isEmpty,
                      let entryRID = Int(entry.rid) else { return false }
                return livePorts.contains(where: { $0.rid == entryRID })
            }
            return emptyLocationEntries.isEmpty ? .noCalibrationLocation : .locationEmpty
        }

        var candidates: [LiveHostPort] = []
        for entry in locationEntries {
            guard let rid = Int(entry.rid) else { continue }
            candidates += livePorts.filter { live in
                live.rid == rid
                    && (entry.controller == nil || entry.controller == live.controller)
                    && (entry.portNumber == nil || entry.portNumber == live.portNumber)
            }
        }
        let unique = Dictionary(grouping: candidates, by: \.id)
            .compactMap { $0.value.first }
        if unique.count > 1 { return .ambiguousLivePort }
        if unique.isEmpty { return .calibrationMismatch }
        // Resolver still returned nil for a unique candidate: the calibration
        // row is internally inconsistent; fail closed rather than guessing.
        return .calibrationMismatch
    }
}

// MARK: - R11.25 未归属 DFU 端口绑定（视图辅助属性，纯投影）

/// 未归属 DFU 绑定区的可访问性标识。视图与结构测试共用同一组常量，避免
/// 识别符在复制粘贴后漂移。这里只定义标识符，不持久化、不读取设备。
enum UnassignedDFUBindingA11y {
    static let card = "port-device-unassigned-dfu-card"
    static let title = "unassigned-dfu-title"
    static let subtitle = "unassigned-dfu-subtitle"
    static let ecidPrefix = "unassigned-dfu-ecid"
    static let locationPrefix = "unassigned-dfu-location"
    static let inferredInterfacePrefix = "unassigned-dfu-inferred-interface"
    static let reasonPrefix = "unassigned-dfu-reason"
    static let ownerPrefix = "unassigned-dfu-owner"
    static let bindMenuPrefix = "unassigned-dfu-bind-menu"
    static let bindOptionPrefix = "unassigned-dfu-bind-option"
    static let unbindPrefix = "unassigned-dfu-unbind"
    static let feedback = "unassigned-dfu-binding-feedback"
    static let openCalibration = "unassigned-dfu-open-calibration"
    static let noCandidates = "unassigned-dfu-no-candidates"

    /// 每个未归属目标独占一份标识，避免多台设备互相覆盖辅助功能焦点。
    static func scoped(_ prefix: String, _ targetID: String) -> String {
        "\(prefix)-\(targetID)"
    }
}

/// 未归属 DFU 绑定区的文案键。视图统一经 `L10n.t` 渲染；键本身不含插值，
/// 端口名 / location / ECID 由独立字段拼接，避免本地化字典查不到整句。
enum UnassignedDFUBindingText {
    static let titleKey = "检测到未归属 DFU / Recovery 设备"
    static let subtitleKey = "这些设备的 USB location 还没有唯一解析到已配置物理端口；绑定只修改端口行的 USB location，不会发送任何设备指令。"
    static let ecidMissingKey = "ECID 未获取"
    static let usbLocationLabel = "USB location"
    static let locationMissingKey = "USB location 未获取"
    static let bindMenuKey = "绑定到指定物理端口"
    static let noCandidatesKey = "没有可绑定的已配置物理端口；请先在端口校准中启用带 RID 的物理端口。"
    static let bindHintKey = "只列出已配置的物理端口；绑定保留原 RID，不新增合成端口行，也不发送任何设备指令。"
    static let unbindKey = "解除归属"
    static let openCalibrationKey = "打开端口校准"
    static let ownerPrefixKey = "当前归属物理端口"
    static let blockedByActionKey = "当前有设备操作进行中，暂不能修改端口归属。"
    static let blockedByRestoreKey = "Restore 进行中，暂不能修改端口归属。"
    static let inferredPrefixKey = "推测接口"
    static let inferredFromCalibrationKey = "校准行 location 匹配，仅供核对"
    static let inferredFromLiveKey = "主机端口报告同一 location，尚未校准，仅供核对"
    static let inferredNoneKey = "未推断：没有校准行或主机端口报告该 location"
    static let inferredAmbiguousKey = "不唯一：多个来源报告同一 location"
    static let invalidLocationKey = "该设备没有可用的 USB location，无法绑定。"
    static let slotMissingKey = "没有找到该物理端口行；它可能已被改名或删除。"
    static let slotNotBindableKey = "该物理端口不可绑定：已停用、缺少 RID，或当前操作未结束。"
    static let slotOccupiedKey = "该 location 已被其他物理端口占用；请先解除归属再绑定。"
    static let boundKey = "已绑定到物理端口"
    static let unbindDoneKey = "已解除该 location 的端口归属。"
    static let unbindNothingKey = "没有可解除的端口归属。"
}

/// 绑定结果 → UI 文案键 / 占用端口 / 是否成功。只做映射，不改变结果本身。
enum UnassignedDFUBindingOutcomeText {
    static func messageKey(
        for outcome: DeviceControlModel.UnassignedDFUBindingOutcome
    ) -> String {
        switch outcome {
        case .bound: return UnassignedDFUBindingText.boundKey
        case .invalidLocation: return UnassignedDFUBindingText.invalidLocationKey
        case .slotMissing: return UnassignedDFUBindingText.slotMissingKey
        case .slotNotBindable: return UnassignedDFUBindingText.slotNotBindableKey
        case .slotOccupied: return UnassignedDFUBindingText.slotOccupiedKey
        }
    }

    /// slotOccupied 时返回被占用端口，供 UI 显示端口名并给出一键「解除归属」。
    static func occupiedSlot(
        for outcome: DeviceControlModel.UnassignedDFUBindingOutcome
    ) -> String? {
        guard case .slotOccupied(let bySlot) = outcome else { return nil }
        return bySlot
    }

    static func isSuccess(
        _ outcome: DeviceControlModel.UnassignedDFUBindingOutcome
    ) -> Bool {
        if case .bound = outcome { return true }
        return false
    }

    /// 绑定成功时返回绑定的端口名，其余失败返回 nil。
    static func boundSlot(
        for outcome: DeviceControlModel.UnassignedDFUBindingOutcome
    ) -> String? {
        guard case .bound(let slot) = outcome else { return nil }
        return slot
    }

    /// 把 bind/`unbind` 结果投影成一条可显示的反馈。
    static func feedback(
        for outcome: DeviceControlModel.UnassignedDFUBindingOutcome,
        location: String,
        targetID: String
    ) -> UnassignedDFUBindingFeedback {
        let detail: String?
        switch outcome {
        case .bound(let slot):
            detail = "\(location) → \(slot)"
        case .invalidLocation:
            detail = location.isEmpty ? nil : location
        case .slotMissing(let slot), .slotNotBindable(let slot):
            detail = slot
        case .slotOccupied(let bySlot):
            detail = bySlot
        }
        return UnassignedDFUBindingFeedback(
            kind: isSuccess(outcome) ? .success : .warning,
            messageKey: messageKey(for: outcome),
            detail: detail,
            occupiedSlot: occupiedSlot(for: outcome),
            location: location,
            targetID: targetID)
    }

    static func unbindFeedback(
        didUnbind: Bool,
        location: String,
        targetID: String
    ) -> UnassignedDFUBindingFeedback {
        UnassignedDFUBindingFeedback(
            kind: didUnbind ? .success : .info,
            messageKey: didUnbind
                ? UnassignedDFUBindingText.unbindDoneKey
                : UnassignedDFUBindingText.unbindNothingKey,
            detail: location,
            occupiedSlot: nil,
            location: location,
            targetID: targetID)
    }
}

/// 绑定/解绑后的一条反馈（仅进程内 UI 状态，不持久化）。
struct UnassignedDFUBindingFeedback: Equatable {
    enum Kind: Equatable {
        case success
        case warning
        case info
    }

    let kind: Kind
    let messageKey: String
    let detail: String?
    /// 仅 slotOccupied 时非空；UI 据此显示占用端口并提供一键「解除归属」。
    let occupiedSlot: String?
    let location: String
    let targetID: String
}

/// 绑定菜单中的一个现成物理端口。候选来自
/// `UnassignedDFULocationBinding.candidates`：只包含已配置、已启用且有数字 RID
/// 的真实端口行，不会伪造 `dfu-<location>` 之类的合成端口。
struct UnassignedDFUPortOption: Identifiable, Equatable {
    let id: String
    let physicalPort: String
    let label: String
    let rid: String
    let isCurrentOwner: Bool
}

/// 一张未归属 DFU 卡的纯投影：ECID、USB location、推测接口、原因、候选端口。
struct UnassignedDFUBindingTargetProjection: Identifiable, Equatable {
    let id: String
    let location: String
    let modeTitle: String
    let productText: String
    let ecidText: String
    let locationText: String
    /// 文案键：`UnassignedDFUBindingText.inferred*`；由视图经 `L10n.t` 渲染。
    let inferredInterfaceKey: String
    /// 端口名 / 控制器等只读证据片段，仅供核对，绝不参与绑定或控制判定。
    let inferredInterfaceDetail: String?
    /// 沿用 `UnassignedDFUReason.localizationKey`。
    let reasonKey: String
    /// 当前占用该 location 的真实物理端口；无唯一占用者为 nil。
    let ownerSlot: String?
    let portOptions: [UnassignedDFUPortOption]
    /// R11.32A2（Fix 4.2）：已由运行期链路证据唯一匹配到的物理口，
    /// 供「绑定到 S1 并记住」一键写入 location；无唯一匹配时为 nil。
    let quickBindOption: UnassignedDFUPortOption?
    let canBind: Bool
}

struct UnassignedDFUBindingCardProjection: Equatable {
    let targets: [UnassignedDFUBindingTargetProjection]
    /// 非空表示当前禁止改归属（设备操作中 / Restore 进行中）。
    let blockedReasonKey: String?

    var isEmpty: Bool { targets.isEmpty }
}

/// 未归属 DFU 绑定卡的投影与只读推断。全部为纯函数：不写校准、不持久化、
/// 不发设备指令；`PortAssociationResolver` 仍是唯一归属权威，这里只做展示。
enum UnassignedDFUBindingPresentation {
    /// - Parameter candidatePorts: 只传入 `DeviceControlModel
    ///   .candidateExistingPortsForUnassignedLocation` 的结果；UI 不自行
    ///   伪造端口，也不把停用/无 RID/合成占位行列进绑定菜单。
    static func card(
        targets: [UnassignedDFUTarget],
        livePorts: [LiveHostPort],
        candidatePorts: [PortCalibrationEntry],
        calibrationPorts: [PortCalibrationEntry],
        blockedReasonKey: String?
    ) -> UnassignedDFUBindingCardProjection {
        let projected = targets.map { target in
            let location = UnassignedDFULocationBinding.normalizedLocation(
                target.device.locationID)
            let owner = ownerSlot(for: location, in: calibrationPorts)
            let inference = inferredInterface(
                location: location,
                livePorts: livePorts,
                calibrationPorts: calibrationPorts)
            let ecid = target.device.ecid?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let options = candidatePorts.map { entry in
                UnassignedDFUPortOption(
                    id: entry.physicalPort,
                    physicalPort: entry.physicalPort,
                    label: entry.label,
                    rid: entry.rid,
                    isCurrentOwner: entry.physicalPort == owner)
            }
            let quick = quickBindOption(
                location: location,
                livePorts: livePorts,
                calibrationPorts: calibrationPorts,
                ownerSlot: owner)
            return UnassignedDFUBindingTargetProjection(
                id: target.id,
                location: location,
                modeTitle: target.device.mode.title,
                productText: target.device.product,
                ecidText: ecid.isEmpty
                    ? UnassignedDFUBindingText.ecidMissingKey
                    : "ECID \(ecid)",
                locationText: location.isEmpty
                    ? UnassignedDFUBindingText.locationMissingKey
                    : "\(UnassignedDFUBindingText.usbLocationLabel) \(location)",
                inferredInterfaceKey: inference.key,
                inferredInterfaceDetail: inference.detail,
                reasonKey: target.reason.localizationKey,
                ownerSlot: owner,
                portOptions: options,
                quickBindOption: quick,
                canBind: !options.isEmpty && blockedReasonKey == nil)
        }
        return UnassignedDFUBindingCardProjection(
            targets: projected,
            blockedReasonKey: blockedReasonKey)
    }

    /// R11.32A2（Fix 4.2）：只使用已有只读证据做「一键绑定」候选：
    /// 1. 运行期链路自身报告的 `portLocation` 唯一等于该 USB location；
    /// 2. 该链路唯一反查到一条 location 为空、控制资格有效的既有物理口行。
    /// 任何一步不唯一/无证据都返回 nil，绝不按端口顺序猜测。
    static func quickBindOption(
        location: String,
        livePorts: [LiveHostPort],
        calibrationPorts: [PortCalibrationEntry],
        ownerSlot: String?
    ) -> UnassignedDFUPortOption? {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        guard !normalized.isEmpty, ownerSlot == nil else { return nil }
        let liveMatches = livePorts.filter { live in
            UnassignedDFULocationBinding.normalizedLocation(
                live.link?.portLocation ?? "") == normalized
        }
        guard liveMatches.count == 1, let live = liveMatches.first else {
            return nil
        }
        let rows = calibrationPorts.filter { entry in
            guard !UnassignedDFULocationBinding.isSyntheticPlaceholder(entry),
                  entry.location.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty,
                  Int(entry.rid) == live.rid else { return false }
            if let controller = entry.controller, !controller.isEmpty,
               controller != live.controller { return false }
            if let portNumber = entry.portNumber,
               portNumber != live.portNumber { return false }
            return true
        }
        guard rows.count == 1, let row = rows.first else { return nil }
        return UnassignedDFUPortOption(
            id: row.physicalPort,
            physicalPort: row.physicalPort,
            label: row.label,
            rid: row.rid,
            isCurrentOwner: false)
    }

    /// 与 `DeviceControlModel.unassignedDFULocationOwnerSlot` 同规则：只统计
    /// 非合成物理行，且同一 location 命中多行时视为无唯一占用者。
    static func ownerSlot(
        for location: String,
        in calibrationPorts: [PortCalibrationEntry]
    ) -> String? {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        guard !normalized.isEmpty else { return nil }
        let owners = calibrationPorts.filter { entry in
            !UnassignedDFULocationBinding.isSyntheticPlaceholder(entry)
                && UnassignedDFULocationBinding.normalizedLocation(entry.location)
                    == normalized
        }
        guard owners.count == 1 else { return nil }
        return owners[0].physicalPort
    }

    /// 「推测接口」只使用已有只读证据：先看校准行 location 是否唯一命中，
    /// 再看主机端口自身报告的 link location。两条证据都不存在时明确回答
    /// 「未推断」，绝不按端口顺序或位置前缀猜测。
    static func inferredInterface(
        location: String,
        livePorts: [LiveHostPort],
        calibrationPorts: [PortCalibrationEntry]
    ) -> (key: String, detail: String?) {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        guard !normalized.isEmpty else {
            return (UnassignedDFUBindingText.inferredNoneKey, nil)
        }
        let calibrationMatches = calibrationPorts.filter { entry in
            !UnassignedDFULocationBinding.isSyntheticPlaceholder(entry)
                && UnassignedDFULocationBinding.normalizedLocation(entry.location)
                    == normalized
        }
        if calibrationMatches.count == 1 {
            let entry = calibrationMatches[0]
            return (UnassignedDFUBindingText.inferredFromCalibrationKey,
                    "\(entry.label) · \(entry.physicalPort)")
        }
        if calibrationMatches.count > 1 {
            return (UnassignedDFUBindingText.inferredAmbiguousKey, nil)
        }
        let liveMatches = livePorts.filter { live in
            UnassignedDFULocationBinding.normalizedLocation(
                live.link?.portLocation ?? "") == normalized
        }
        if liveMatches.count == 1, let live = liveMatches.first {
            // R11.31.6（契约 C4）：内置 / 同步行 controller 为 nil，按
            // (portNumber, rid) 反查已校准端口标签；不按列表顺序猜测。
            let calibrated = calibrationPorts.first { entry in
                !UnassignedDFULocationBinding.isSyntheticPlaceholder(entry)
                    && (entry.controller == nil || entry.controller == live.controller)
                    && entry.portNumber == live.portNumber
                    && entry.rid == String(live.rid)
            }
            let detail = calibrated.map { "\($0.label) · \($0.physicalPort)" }
                ?? "\(live.controller) · P\(live.portNumber) · RID \(live.rid)"
            return (UnassignedDFUBindingText.inferredFromLiveKey, detail)
        }
        if liveMatches.count > 1 {
            return (UnassignedDFUBindingText.inferredAmbiguousKey, nil)
        }
        return (UnassignedDFUBindingText.inferredNoneKey, nil)
    }
}
