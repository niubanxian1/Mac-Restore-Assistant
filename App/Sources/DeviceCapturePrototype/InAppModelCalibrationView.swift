import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Settings → 模型校准, fully inside this App.
/// Add a host model, import a pack, edit a custom layout, calibrate each slot
/// against the read-only host-port connection state, then save and apply the
/// same effective record used by the main window.
struct InAppModelCalibrationView: View {
    @EnvironmentObject private var store: CalibrationStore
    @EnvironmentObject private var device: DeviceControlModel
    @State private var message = ""
    @State private var showAddModel = false
    @State private var showLayoutEditor = false
    @State private var showWizard = false
    @State private var draftSlots: [CalibrationSlotDraft] = []
    @State private var newModel = ""
    @State private var newLayoutName = ""
    @State private var selectedLibraryModel = ""
    /// A2-4 第 1 步：形态模板 + 实测对外口数（槽位数动态生成）。
    @State private var selectedTemplate: CalibrationFormTemplate = .macBookLeftRight
    @State private var measuredExternalPortCount = 3

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.t("模型校准")).font(.system(size: 15, weight: .semibold))
                Text(L10n.t("在本 App 内添加主机模型、导入已有模型包、编辑自定义布局，并按槽位完成「采基线 → 检测唯一变化 → 移除探针 → 确认映射」。保存后立即成为主界面与设置页共用的生效记录。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                statusCard
                modelLibraryCard
                templateStepCard

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
                    Button(L10n.t("添加主机模型…")) { showAddModel = true }
                    Button(L10n.t("导入已有模型包…")) { importPack() }
                    Button(L10n.t("编辑自定义布局…")) { showLayoutEditor = true }
                    Button(L10n.t("按槽位校准…")) { showWizard = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(draftSlots.isEmpty)
                    Button(L10n.t("保存并立即应用")) { applyDraft() }
                        .disabled(draftSlots.isEmpty)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.t("布局槽位")).font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text(L10n.t("\(draftSlots.count) 个")).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if draftSlots.isEmpty {
                        Text(L10n.t("尚无槽位。可先导入模型包，或编辑自定义布局添加槽位。"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(draftSlots) { slot in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(L10n.t(slot.displayName))
                                    .font(.system(size: 11, weight: .medium))
                                    .frame(width: 130, alignment: .leading)
                                Text(L10n.faceLabel(slot.face))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .leading)
                                Text(slot.portNumber.map { "PortNumber \($0)" } ?? "PortNumber 未校准")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(slot.portNumber == nil ? .secondary : .primary)
                                Text(slot.rid.map { "RID \($0)" } ?? "RID 未校准")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(slot.rid == nil ? .secondary : .primary)
                                if let controller = slot.controller {
                                    Text(controller)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))

                Text(L10n.t("添加模型、导入或套用布局都不会把本机标成「本机型精确校准」。只有完成全部槽位映射并保存，才会标记为精确校准；跳过槽位时为自定义布局。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(message.isEmpty ? (store.saveMessage.isEmpty ? " " : store.saveMessage) : message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(16)
        }
        .onAppear {
            reloadDraft()
            chooseDefaultLibraryModel()
            if ProcessInfo.processInfo.environment["MRA_UI_OPEN_MODEL_WIZARD"] == "1",
               !draftSlots.isEmpty {
                showWizard = true
            }
        }
        .sheet(isPresented: $showAddModel) { addModelSheet }
        .sheet(isPresented: $showLayoutEditor) {
            LayoutEditorSheet(slots: $draftSlots) { showLayoutEditor = false }
        }
        .sheet(isPresented: $showWizard) {
            CalibrationWizardSheet(slots: draftSlots, form: selectedTemplate) { layout, complete in
                store.applyInAppCalibration(
                    layout: layout,
                    displayName: complete ? "本机校准 \(store.hostModel)" : "自定义布局 \(store.hostModel)",
                    complete: complete)
                message = store.saveMessage
                reloadDraft()
                showWizard = false
            }
        }
    }

    private var modelLibraryCard: some View {
        HStack(spacing: 10) {
            Text(L10n.t("模型库")).font(.system(size: 12, weight: .semibold))
            Picker("", selection: $selectedLibraryModel) {
                ForEach(store.builtInLayouts.keys.sorted(), id: \.self) { model in
                    Text("\(model) · \(store.builtInLayouts[model]?.displayName ?? "")")
                        .tag(model)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 420)
            Button(L10n.t("导出所选模型包…")) { exportSelectedModel() }
                .disabled(store.builtInLayouts[selectedLibraryModel] == nil)
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t(device.hostCalibrationSummaryText)).font(.system(size: 12, weight: .medium))
            Text(L10n.t(store.builtInStatusText)).font(.system(size: 11)).foregroundStyle(.secondary)
            if let overlay = store.adoptedOverlay {
                Text(L10n.t("实际采用：\(overlay.sourceSummary)")).font(.system(size: 11))
                Text(overlay.displayName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.t("实际采用：内置记录（如有）")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(L10n.t("生效记录：\(store.adoptedLayoutFileURL.path)"))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
    }

    /// A2-4 第 1 步：选择形态模板（5 套正式模板 + 自定义），槽位数按实测对外口数
    /// 动态生成。模板只生成「槽位形状」，不写入任何 PortNumber / RID。
    private var templateStepCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("第 1 步 · 选择形态模板")).font(.system(size: 12, weight: .semibold))
            Text(L10n.t("5 套正式模板：MacBook 左右 / Mac mini 仅背面或前+后 / Mac Studio 前+后 / iMac 背面单侧（含坐标镜像）/ Mac Pro 塔式顶+后与机架前+后；也可自定义。槽位数按实测对外口数动态生成。"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Picker("", selection: $selectedTemplate) {
                    ForEach(CalibrationFormTemplate.allCases) { template in
                        Text(L10n.t(template.displayName)).tag(template)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
                Stepper(value: $measuredExternalPortCount, in: 0...10) {
                    Text(L10n.t("实测对外口：\(measuredExternalPortCount) 个")).font(.system(size: 11))
                }
                Button(L10n.t("按模板生成槽位")) { generateSlotsFromTemplate() }
                    .disabled(selectedTemplate == .custom)
                Spacer()
            }
            let preview = selectedTemplate.slots(externalPortCount: measuredExternalPortCount)
            if !preview.isEmpty {
                Text(L10n.t("将生成 \(preview.count) 个槽位：")
                    + preview.map { "\(L10n.t($0.displayName))/\(L10n.faceLabel($0.face))" }
                        .joined(separator: "、"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
    }

    private func generateSlotsFromTemplate() {
        let generated = selectedTemplate.slots(externalPortCount: measuredExternalPortCount)
        guard !generated.isEmpty else {
            message = "请先把实测对外口数设为 1–10。"
            return
        }
        draftSlots = generated
        message = "已按「\(selectedTemplate.displayName)」生成 \(generated.count) 个槽位；PortNumber / RID 仍需在第 2 步插线校准。"
    }

    private var addModelSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("添加主机模型")).font(.system(size: 15, weight: .semibold))
            Text(L10n.t("只添加机型标识；不会自动套用布局，也不会标记精确校准。"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            TextField("机型标识，例如 MacBookPro18,2", text: $newModel)
                .textFieldStyle(.roundedBorder)
            TextField("布局名（可选）", text: $newLayoutName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(L10n.t("取消")) { showAddModel = false }
                Button(L10n.t("添加")) {
                    store.addHostModel(newModel, layoutName: newLayoutName)
                    message = store.saveMessage
                    newModel = ""
                    newLayoutName = ""
                    showAddModel = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(newModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private func importPack() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip, .json]
        panel.message = "选择 Hardware Preview 模型包（report.json / ZIP）。只写入本 App 的生效记录。"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗不导入。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                _ = try store.importModelPack(from: url)
                store.applyImportedLayout()
                message = store.saveMessage
                reloadDraft()
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
        }
    }

    private func chooseDefaultLibraryModel() {
        guard selectedLibraryModel.isEmpty || store.builtInLayouts[selectedLibraryModel] == nil else { return }
        if store.builtInLayouts[store.hostModel] != nil {
            selectedLibraryModel = store.hostModel
        } else if let overlay = store.adoptedOverlay,
                  store.builtInLayouts[overlay.sourceHostModel] != nil {
            selectedLibraryModel = overlay.sourceHostModel
        } else {
            selectedLibraryModel = store.builtInLayouts.keys.sorted().first ?? ""
        }
    }

    private func exportSelectedModel() {
        guard let layout = store.builtInLayouts[selectedLibraryModel] else {
            message = "没有可导出的模型布局。"
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(selectedLibraryModel)-模型校准.zip"
        panel.message = "导出可重新导入的模型包（report.json + README.txt）。"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗不导出。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                _ = try store.exportModelPack(
                    to: url,
                    layout: layout,
                    hostModel: selectedLibraryModel)
                message = store.saveMessage
            } catch {
                message = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func reloadDraft() {
        store.reloadAdoptedOverlayFromDisk()
        draftSlots = CalibrationSlotDraft.from(store.adoptedLayout ?? store.builtInLayout)
    }

    private func applyDraft() {
        let mapped = draftSlots.filter { $0.portNumber != nil && $0.rid != nil }
        let layout = BuiltInLayout(
            displayName: "自定义布局 \(store.hostModel)",
            sourceFile: "",
            slots: draftSlots.map { $0.toBuiltInSlot(hostModel: store.hostModel) },
            partial: mapped.count != draftSlots.count,
            skippedSlots: draftSlots.filter { $0.portNumber == nil || $0.rid == nil }.map(\.displayName),
            generatedAt: ISO8601DateFormatter().string(from: Date()))
        store.applyInAppCalibration(
            layout: layout,
            displayName: "自定义布局 \(store.hostModel)",
            complete: false)
        message = store.saveMessage
    }
}

private struct LayoutEditorSheet: View {
    @Binding var slots: [CalibrationSlotDraft]
    let close: () -> Void
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("编辑自定义布局")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(L10n.t("完成")) { close() }
            }
            Text(L10n.t("只编辑槽位名称与朝向；PortNumber / RID 由按槽位校准写入，不从主机校准库猜测。"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach($slots) { $slot in
                        HStack(spacing: 8) {
                            TextField("槽位名称", text: $slot.label)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 160)
                            Picker("", selection: $slot.face) {
                                Text(L10n.t("左侧")).tag("LEFT")
                                Text(L10n.t("右侧")).tag("RIGHT")
                                Text(L10n.t("正面")).tag("FRONT")
                                Text(L10n.t("背面")).tag("REAR")
                            }
                            .labelsHidden()
                            .frame(width: 90)
                            Text(slot.portNumber.map { "PortNumber \($0)" } ?? "未校准")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(role: .destructive) {
                                slots.removeAll { $0.id == slot.id }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
            HStack {
                Button(L10n.t("添加槽位")) {
                    slots.append(CalibrationSlotDraft(face: "LEFT", label: "槽位 \(slots.count + 1)"))
                }
                Spacer()
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 620, height: 420)
    }
}

private struct CalibrationWizardSheet: View {
    let slots: [CalibrationSlotDraft]
    let form: CalibrationFormTemplate?
    let onSave: (BuiltInLayout, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: CalibrationStore
    @StateObject private var session: InAppCalibrationSession

    init(slots: [CalibrationSlotDraft],
         form: CalibrationFormTemplate? = nil,
         onSave: @escaping (BuiltInLayout, Bool) -> Void) {
        self.slots = slots
        self.form = form
        self.onSave = onSave
        let simulated = ProcessInfo.processInfo.environment["MRA_CALIBRATION_SIMULATION"] == "1"
        let source: CalibrationObservationSource
        if simulated {
            source = SimulatedCalibrationObservationSource(ports: Self.demoPorts)
        } else {
            source = LiveCalibrationObservationSource()
        }
        _session = StateObject(wrappedValue: InAppCalibrationSession(
            slots: slots, source: source, form: form))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("第 2 步 · 插线监听校准")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(session.progressText).font(.system(size: 11, design: .monospaced))
                Button(L10n.t("关闭")) { dismiss() }
            }
            Text(L10n.t("每次插线开启 10 秒监听窗口：「复用基线 → 唯一新增 → 确认拔出 → 确认映射/跳过」。CC 或 USB 事件都会唤醒重采样；读取失败不等于空集合；纯 PD 只确认物理连接，不生成 USB location / RID。"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let form {
                Text(L10n.t("形态模板：\(form.displayName)"))
                    .font(.system(size: 11, weight: .medium))
            }

            if session.source.isSimulated {
                Text(L10n.t("验收模拟模式：以下按钮只改变模拟端口状态，不是真实插拔。"))
                    .font(.system(size: 11)).foregroundStyle(.orange)
                if let sim = session.source as? SimulatedCalibrationObservationSource {
                    HStack(spacing: 6) {
                        ForEach(sim.ports) { port in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.t("P\(port.portNumber)")).font(.system(size: 10, design: .monospaced))
                                HStack(spacing: 4) {
                                    Button(L10n.t("插入")) {
                                        sim.setConnected(port.id, true)
                                        session.notifyHostEvent(.usbDevice)
                                    }
                                    Button(L10n.t("移除")) {
                                        sim.setConnected(port.id, false)
                                        session.notifyHostEvent(.ccConnection)
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            if let slot = session.currentSlot {
                Text(L10n.wizardCurrentSlot(face: slot.face, slotID: slot.id))
                    .font(.system(size: 12, weight: .medium))
            } else {
                Text(L10n.t("全部槽位已完成")).font(.system(size: 12, weight: .medium))
            }
            Text(session.statusMessage)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                switch session.step {
                case .idle:
                    Button(L10n.t("采基线并监听 10 秒")) {
                        Task { await session.beginListeningForCurrentSlot() }
                    }
                    .buttonStyle(.borderedProminent)
                case .waitingForInsert:
                    Button(L10n.t("重新监听 10 秒")) {
                        Task { await session.runListeningWindow() }
                    }
                    .buttonStyle(.borderedProminent)
                    Button(L10n.t("立即检测变化")) { Task { await session.detectChange() } }
                case .waitingForRemoval:
                    Button(L10n.t("确认已移除")) { Task { await session.confirmRemoved() } }
                        .buttonStyle(.borderedProminent)
                case .readyToConfirm:
                    Button(L10n.t("确认映射")) { Task { await session.confirmMapping() } }
                        .buttonStyle(.borderedProminent)
                case .complete:
                    Button(L10n.t("保存并立即应用")) {
                        let layout = session.makeLayout(
                            hostModel: store.hostModel,
                            displayName: session.canSaveExact
                                ? "本机校准 \(store.hostModel)"
                                : "自定义布局 \(store.hostModel)")
                        guard !session.slots.isEmpty else { return }
                        onSave(layout, session.canSaveExact)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if session.isListening {
                    Text(L10n.t(String(format: "监听中 · 剩余 %.1f 秒", session.listeningRemainingSeconds)))
                        .font(.system(size: 11, design: .monospaced))
                    Button(L10n.t("取消监听")) { session.cancelListening() }
                }
                if session.currentSlot != nil, session.step != .complete {
                    Button(L10n.t("跳过此槽位")) { Task { await session.skipSlot() } }
                }
                Spacer()
            }
            if let slot = session.currentSlot, let note = slot.coordinateNote, !note.isEmpty {
                Text(L10n.t(note))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let candidate = session.candidate {
                Text(L10n.t("候选端口：\(candidate.label)"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .padding(18)
        .frame(width: 720, height: 430)
    }

    private static let demoPorts: [CalibrationPortObservation] = [
        CalibrationPortObservation(id: "demo:1", controller: "demo", portNumber: 1, rid: 0, connected: false, transports: ["CC", "USB2"]),
        CalibrationPortObservation(id: "demo:2", controller: "demo", portNumber: 2, rid: 1, connected: false, transports: ["CC", "USB2"]),
        CalibrationPortObservation(id: "demo:3", controller: "demo", portNumber: 3, rid: 2, connected: false, transports: ["CC", "USB2"]),
    ]
}
