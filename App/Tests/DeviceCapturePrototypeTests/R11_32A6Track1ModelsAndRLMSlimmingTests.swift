import Darwin
import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A6 Track 1（RLM V3 谓词瘦身 / 首行假红统一修复 / 非 Apple 外设与 DP
/// 显示器软确认护栏 / 外接 Hub 下游 ECID 稳态投影 / RLM 就绪自检 / 版本更新日志）
/// 行为回归测试。
///
/// 纪律：
/// - 全部离线：不枚举真机、不启动 ioreg/Process、不弹任何真实对话框；
/// - 不用源码字符串 grep 冒充验收：每个断言都触达真实生产函数/真实代码路径
///   （谓词用 `NSPredicate` 真执行、护栏走真实竞速与裁决函数、日志走真实分类器）；
/// - 不 `XCTSkip`；异步用例只断言真实返回值与真实墙钟上界。
final class R11_32A6Track1ModelsAndRLMSlimmingTests: XCTestCase {
    // MARK: - 合同 §二.1：V3 谓词逐字冻结

    /// 合同 §二.1 原文（逐字冻结，禁止改写顺序/括号）。
    static let contractV3Predicate = #"(process CONTAINS[c] "DeviceService" OR process CONTAINS[c] "configurator" OR process CONTAINS[c] "MobileDevice" OR process CONTAINS[c] "AMPDevices" OR processImagePath CONTAINS[c] "DeviceService" OR senderImagePath CONTAINS[c] "MobileDevice" OR subsystem CONTAINS[c] "MobileDevice") AND NOT (subsystem == "com.apple.defaults") AND NOT (subsystem == "com.apple.CFBundle") AND NOT (subsystem == "com.apple.xpc.transaction") OR eventMessage CONTAINS[c] "device restore output" OR eventMessage CONTAINS[c] "update_mcdp29xx" OR eventMessage CONTAINS[c] "RamrodErrorDomain" OR eventMessage CONTAINS[c] "AMRestoreErrorDomain""#

    /// V2 冻结基线（R11.32A5 原文，`014IWorkflowIntegrationTests:31` 锁定其 id）。
    static let frozenV2Predicate = #"process CONTAINS[c] "DeviceService" OR process CONTAINS[c] "configurator" OR process CONTAINS[c] "MobileDevice" OR process CONTAINS[c] "AMPDevices" OR processImagePath CONTAINS[c] "DeviceService" OR senderImagePath CONTAINS[c] "MobileDevice" OR subsystem CONTAINS[c] "MobileDevice" OR eventMessage CONTAINS[c] "device restore output" OR eventMessage CONTAINS[c] "update_mcdp29xx" OR eventMessage CONTAINS[c] "RamrodErrorDomain" OR eventMessage CONTAINS[c] "AMRestoreErrorDomain""#

    func makePredicate(_ profile: CaptureProfile) -> NSPredicate {
        NSPredicate(format: profile.predicate)
    }

    func matches(_ profile: CaptureProfile, _ fields: [String: Any]) -> Bool {
        makePredicate(profile).evaluate(with: fields as NSDictionary)
    }

    // MARK: - 合同 §二.1：profile 身份与参数

    func testV3ProfileIdentityAndArguments() {
        let v3 = CaptureProfile.restore014APrimaryV3
        XCTAssertEqual(v3.id, "restore-014a-primary-v3")
        XCTAssertEqual(v3.level, "debug")
        XCTAssertEqual(v3.style, "ndjson")
        XCTAssertEqual(
            v3.additionalArguments,
            ["--no-backtrace", "--no-signpost", "--timeout", "43200s"])
        XCTAssertEqual(
            v3.commandArguments,
            ["stream", "--style", "ndjson", "--level", "debug"]
                + ["--no-backtrace", "--no-signpost", "--timeout", "43200s"]
                + ["--predicate", v3.predicate])
    }

    func testV3PredicateIsVerbatimContractGrouping() {
        // 谓词必须逐字等于合同 §二.1，绝不允许被「优化」成 subsystem !=。
        XCTAssertEqual(CaptureProfile.restore014APrimaryV3.predicate,
                       Self.contractV3Predicate)
        XCTAssertFalse(CaptureProfile.restore014APrimaryV3.predicate
            .contains("subsystem !="))
        // 4 条 eventMessage 信号子句必须位于三条 NOT 排除括号之外。
        let predicate = CaptureProfile.restore014APrimaryV3.predicate
        guard let lastNot = predicate.range(
            of: #"NOT (subsystem == "com.apple.xpc.transaction")"#) else {
            return XCTFail("缺少 xpc.transaction 排除子句")
        }
        let tail = predicate[lastNot.upperBound...]
        for signal in [
            #"eventMessage CONTAINS[c] "device restore output""#,
            #"eventMessage CONTAINS[c] "update_mcdp29xx""#,
            #"eventMessage CONTAINS[c] "RamrodErrorDomain""#,
            #"eventMessage CONTAINS[c] "AMRestoreErrorDomain""#,
        ] {
            XCTAssertTrue(tail.contains(signal), "信号子句必须在排除括号之外：\(signal)")
        }
        // 谓词可被系统真正编译执行（非法语法会抛异常）。
        XCTAssertFalse(makePredicate(CaptureProfile.restore014APrimaryV3)
            .evaluate(with: ["process": "definitely-not-matched"] as NSDictionary))
    }

    func testV2ProfileAndDefaultRemainFrozen() {
        let v2 = CaptureProfile.restore014APrimaryV2
        XCTAssertEqual(v2.id, "restore-014a-primary-v2")
        XCTAssertEqual(v2.predicate, Self.frozenV2Predicate)
        XCTAssertEqual(v2.level, "debug")
        XCTAssertEqual(v2.style, "ndjson")
        XCTAssertNotEqual(v2.predicate, CaptureProfile.restore014APrimaryV3.predicate)
    }

    func testCaptureConfigDefaultProfileIsV3() {
        let config = CaptureConfig(
            outputDirectory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(config.profile.id, "restore-014a-primary-v3")
    }

    // MARK: - 合同 §二.1 / §二.5：V3 谓词语义（NSPredicate 真执行）

    func testV3ExcludesNoiseSubsystemLineThatV2WouldCapture() {
        let line: [String: Any] = [
            "process": "DeviceService",
            "subsystem": "com.apple.defaults",
            "eventMessage": "ordinary defaults write debug line",
        ]
        // V2 只看进程信号会采集这三类噪声；V3 必须排除。
        XCTAssertTrue(matches(CaptureProfile.restore014APrimaryV2, line))
        XCTAssertFalse(matches(CaptureProfile.restore014APrimaryV3, line))

        let xpcLine: [String: Any] = [
            "process": "MobileDevice",
            "subsystem": "com.apple.xpc.transaction",
            "eventMessage": "transaction bookkeeping",
        ]
        XCTAssertFalse(matches(CaptureProfile.restore014APrimaryV3, xpcLine))
    }

    func testV3KeepsEmptySubsystemProgressSignalLine() {
        // 真实刷机里的有效行：DeviceService 进程 + 空 subsystem + progress -1。
        let line: [String: Any] = [
            "process": "DeviceService",
            "subsystem": "",
            "eventMessage": "progress -1 stage=Restore",
        ]
        XCTAssertTrue(matches(CaptureProfile.restore014APrimaryV3, line))
    }

    func testV3KeepsEventMessageSignalEvenWhenSubsystemIsExcluded() {
        // RamrodErrorDomain 信号必须留在排除括号之外：CFBundle subsystem 仍命中。
        let line: [String: Any] = [
            "process": "kernel",
            "subsystem": "com.apple.CFBundle",
            "eventMessage": "failed with RamrodErrorDomain code=12",
        ]
        XCTAssertTrue(matches(CaptureProfile.restore014APrimaryV3, line))
        // 空 eventMessage 的纯 CFBundle 噪声仍然被排除。
        let noise: [String: Any] = [
            "process": "DeviceService",
            "subsystem": "com.apple.CFBundle",
            "eventMessage": "bundle load bookkeeping",
        ]
        XCTAssertFalse(matches(CaptureProfile.restore014APrimaryV3, noise))
    }

    func testV3KeepsAllFourEventMessageSignals() {
        for signal in [
            "device restore output",
            "update_mcdp29xx result",
            "RamrodErrorDomain code=12",
            "AMRestoreErrorDomain code=4",
        ] {
            let line: [String: Any] = [
                "process": "configurator",
                "subsystem": "com.apple.defaults",
                "eventMessage": signal,
            ]
            XCTAssertTrue(
                matches(CaptureProfile.restore014APrimaryV3, line),
                "eventMessage 信号丢失：\(signal)")
        }
    }

    func testV3KeepsSenderImagePathMobileDeviceSignal() {
        let line: [String: Any] = [
            "process": "unknown",
            "senderImagePath": "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
            "subsystem": "com.apple.defaults",
        ]
        // 进程/路径信号为真但 subsystem 是排除项 → 只排除不误伤其它信号组；
        // senderImagePath 组命中后仍会被 NOT defaults 排除，这是 V3 的设计口径。
        XCTAssertFalse(matches(CaptureProfile.restore014APrimaryV3, line))
        let cleanLine: [String: Any] = [
            "process": "unknown",
            "senderImagePath": "/usr/lib/libMobileDevice.dylib",
            "subsystem": "com.apple.foo",
        ]
        XCTAssertTrue(matches(CaptureProfile.restore014APrimaryV3, cleanLine))
    }

    // MARK: - 合同 §二.3：首行假红统一修复

    static let captureMetadataLine = #"Filtering the log data using "process CONTAINS[c] "DeviceService" OR eventMessage CONTAINS[c] "RamrodErrorDomain" OR eventMessage CONTAINS[c] "AMRestoreErrorDomain""#

    func testCaptureMetadataLineNeverReportedAsError() {
        let line = Self.captureMetadataLine
        XCTAssertTrue(LogErrorClueClassifier.isCaptureMetadataLine(line))
        XCTAssertFalse(LogErrorClueClassifier.isErrorLine(line))
        let summary = LogErrorClueClassifier.summarize([line])
        XCTAssertTrue(summary.isEmpty)
        XCTAssertEqual(summary.hitCount, 0)
        XCTAssertTrue(summary.groups.isEmpty)
    }

    func testCaptureMetadataPrefixIsExact() {
        // 只有「精确前缀」才算采集元信息：前导空格 / 行中出现都不算。
        XCTAssertFalse(LogErrorClueClassifier.isCaptureMetadataLine(
            " " + Self.captureMetadataLine))
        XCTAssertFalse(LogErrorClueClassifier.isCaptureMetadataLine(
            "prefix " + Self.captureMetadataLine))
        XCTAssertFalse(LogErrorClueClassifier.isCaptureMetadataLine(
            #"Filtering the log data using"#))
        XCTAssertTrue(LogErrorClueClassifier.isCaptureMetadataLine(
            #"Filtering the log data using ""#))
    }

    func testRealErrorLinesStillDetectedAndCounted() {
        let realError = #"{"eventMessage":"AMRestoreErrorDomain code=4 restore failed","error":"failed"}"#
        XCTAssertFalse(LogErrorClueClassifier.isCaptureMetadataLine(realError))
        XCTAssertTrue(LogErrorClueClassifier.isErrorLine(realError))
        let summary = LogErrorClueClassifier.summarize(
            [Self.captureMetadataLine, realError])
        // 首行元信息被排除，真实报错仍然计入且只计一次。
        XCTAssertEqual(summary.hitCount, 1)
        XCTAssertEqual(summary.groups.reduce(0) { $0 + $1.count }, 1)
    }

    // MARK: - 合同 §二.2 / §二.5：严格端口归属纯函数

    private func usbSample(
        location: UInt32?,
        ancestors: [USBLinkAncestor] = [],
        vendor: UInt32 = 0x05AC,
        product: String? = "Apple Device"
    ) -> USBLinkSpeedRawSample {
        USBLinkSpeedRawSample(
            locationID: location,
            usbLinkSpeedBps: 480_000_000,
            deviceSpeedEnum: 2,
            serialNumber: nil,
            idVendor: vendor,
            idProduct: 0x1234,
            productName: product,
            ancestors: ancestors)
    }

    func testPortAttributionMatchesSelfAndAncestorLocationOnly() {
        let portHex = "0x01130000"
        let direct = usbSample(location: 0x0113_0000)
        let behindHub = usbSample(
            location: 0x0113_1000,
            ancestors: [USBLinkAncestor(
                className: "IOUSBHostDevice",
                productName: "Anker USB 3.1 Hub",
                locationID: 0x0113_0000)])
        let otherPort = usbSample(
            location: 0x0114_1000,
            ancestors: [USBLinkAncestor(
                className: "IOUSBHostDevice",
                productName: "Other Hub",
                locationID: 0x0114_0000)])
        // 仅前缀相近但不在本口祖先链上：绝不归属。
        let prefixOnly = usbSample(
            location: 0x0113_1000,
            ancestors: [USBLinkAncestor(
                className: "IOUSBHostDevice",
                productName: "Other Hub",
                locationID: 0x0114_0000)])
        let matched = PortCommandSafetyAttribution.downstreamUSBDevices(
            portLocationHex: portHex,
            samples: [direct, behindHub, otherPort, prefixOnly])
        XCTAssertEqual(matched.count, 2)
        XCTAssertEqual(Set(matched.compactMap(\.locationID)),
                       Set([0x0113_0000, 0x0113_1000]))
    }

    func testPortAttributionNormalizesCalibratedHex() {
        let samples = [
            usbSample(location: 0x0113_0000),
            usbSample(location: 0x0114_0000),
        ]
        // 校准串写法差异（0X 前缀 / 小写 / 缺前导零）归一化后等价。
        for raw in ["0x01130000", "0X1130000", "1130000", "0x0113 0000"] {
            let matched = PortCommandSafetyAttribution.downstreamUSBDevices(
                portLocationHex: raw, samples: samples)
            XCTAssertEqual(matched.count, raw.contains(" ") ? 0 : 1,
                           "校准 location 归一化异常：\(raw)")
        }
        // 非法 / 零值一律不归属（绝不猜）。
        XCTAssertTrue(PortCommandSafetyAttribution.downstreamUSBDevices(
            portLocationHex: "0x0", samples: samples).isEmpty)
        XCTAssertTrue(PortCommandSafetyAttribution.downstreamUSBDevices(
            portLocationHex: nil, samples: samples).isEmpty)
    }

    // MARK: - 合同 §二.2 / §二.5：软确认护栏离线注入

    private func target(
        calibrated: String? = nil,
        controller: String = "AppleHPMDevice",
        portNumber: Int = 1
    ) -> PortCommandSafetyTarget {
        PortCommandSafetyTarget(
            livePortID: "\(controller):\(portNumber)",
            controller: controller,
            portNumber: portNumber,
            rid: portNumber - 1,
            calibratedLocationHex: calibrated)
    }

    private struct StaticProbe: PortCommandSafetyProbing {
        let providedFacts: PortCommandSafetyProbeFacts
        func facts(for target: PortCommandSafetyTarget) throws
            -> PortCommandSafetyProbeFacts { providedFacts }
    }

    private enum StubProbeError: Error {
        case unavailable
    }

    private struct FailingProbe: PortCommandSafetyProbing {
        func facts(for target: PortCommandSafetyTarget) throws
            -> PortCommandSafetyProbeFacts { throw StubProbeError.unavailable }
    }

    private struct SlowProbe: PortCommandSafetyProbing {
        let delay: TimeInterval
        let providedFacts: PortCommandSafetyProbeFacts
        func facts(for target: PortCommandSafetyTarget) throws
            -> PortCommandSafetyProbeFacts {
            Thread.sleep(forTimeInterval: delay)
            return providedFacts
        }
    }

    func testNonApplePeripheralTriggersSoftConfirm() {
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .noActiveOutput,
            usbSamples: [
                usbSample(location: 0x0113_0000, product: "Apple Internal Keyboard"),
                usbSample(
                    location: 0x0113_1000,
                    ancestors: [USBLinkAncestor(
                        className: "IOUSBHostDevice",
                        productName: nil,
                        locationID: 0x0113_0000)],
                    vendor: 0x152D,
                    product: "JMS583 Portable SSD"),
            ])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: facts),
            .confirmNonAppleOrDisplay(
                deviceName: "JMS583 Portable SSD",
                kind: .nonAppleUSBPeripheral,
                reason: PortCommandSafetyGuard.reasonNonAppleUSBPeripheral))
    }

    func testAppleOnlyAndEmptyPortClear() {
        let appleOnly = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .noActiveOutput,
            usbSamples: [
                usbSample(location: 0x0113_0000, product: "iPhone"),
                usbSample(location: 0x0113_1000, product: "iPad"),
            ])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: appleOnly),
            .clearToSend(reason: PortCommandSafetyGuard.reasonAppleOnly))

        let empty = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .noActiveOutput,
            usbSamples: [])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: empty),
            .clearToSend(reason: PortCommandSafetyGuard.reasonEmptyPort))
    }

    func testDisplayPortActiveOutputTriggersSoftConfirmIncludingAppleDisplay() {
        // Apple Studio Display 的 USB 侧是 Apple VID，只能由 DP 视频输出识别。
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .activeOutput(deviceName: "Studio Display"),
            usbSamples: [
                usbSample(location: 0x0113_0000, vendor: 0x05AC,
                          product: "Studio Display"),
            ])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: facts),
            .confirmNonAppleOrDisplay(
                deviceName: "Studio Display",
                kind: .displayPortSink,
                reason: PortCommandSafetyGuard.reasonDisplayPortSink))
    }

    func testMappingUnknownFailOpenWhenNoLocationSource() {
        // 无校准 location 且 HPM 读不到 → 归属未知，即使全宿主有非 Apple
        // 设备也必须 fail-open（绝不误伤其他口）。
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: nil,
            displayPort: .noActiveOutput,
            usbSamples: [
                usbSample(location: 0x0114_0000, vendor: 0x1234,
                          product: "Other Port Disk"),
            ])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: facts),
            .clearToSend(reason: PortCommandSafetyGuard.reasonMappingUnknown))
    }

    func testMappingUnknownWhenLocationSourcesConflict() {
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01140000",
            displayPort: .noActiveOutput,
            usbSamples: [usbSample(location: 0x0114_0000, vendor: 0x1234)])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(
                target: target(calibrated: "0x01130000"), facts: facts),
            .clearToSend(reason: PortCommandSafetyGuard.reasonMappingUnknown))
    }

    func testCalibratedLocationAloneIsEnough() {
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: nil,
            displayPort: .noActiveOutput,
            usbSamples: [usbSample(location: 0x0113_0000, vendor: 0x1234)])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(
                target: target(calibrated: "0x01130000"), facts: facts),
            .confirmNonAppleOrDisplay(
                deviceName: "Apple Device",
                kind: .nonAppleUSBPeripheral,
                reason: PortCommandSafetyGuard.reasonNonAppleUSBPeripheral))
    }

    func testDisplayPortUnknownFailOpenAfterOwnershipKnown() {
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .unknown,
            usbSamples: [usbSample(location: 0x0113_0000)])
        XCTAssertEqual(
            PortCommandSafetyGuard.evaluate(target: target(), facts: facts),
            .clearToSend(reason: PortCommandSafetyGuard.reasonMappingUnknown))
    }

    // MARK: - 合同 §二.5：软确认护栏异步入口（注入接缝真路径）

    func testInjectedProbeFactsFlowThroughAsyncEntry() async {
        let facts = PortCommandSafetyProbeFacts(
            hpmPortLocationHex: "0x01130000",
            displayPort: .noActiveOutput,
            usbSamples: [
                usbSample(location: 0x0113_0000, vendor: 0x1234,
                          product: "USB Microphone"),
            ])
        let result = await PortCommandSafetyGuard.evaluate(
            target: target(), probe: StaticProbe(providedFacts: facts))
        XCTAssertEqual(
            result,
            .confirmNonAppleOrDisplay(
                deviceName: "USB Microphone",
                kind: .nonAppleUSBPeripheral,
                reason: PortCommandSafetyGuard.reasonNonAppleUSBPeripheral))
    }

    func testProbeFailureFailsOpen() async {
        let result = await PortCommandSafetyGuard.evaluate(
            target: target(), probe: FailingProbe())
        XCTAssertEqual(
            result,
            .clearToSend(reason: PortCommandSafetyGuard.reasonProbeFailed))
    }

    func testWallClockTimeoutFailsOpenWithin500ms() async {
        // 假探针故意阻塞 1.2s；护栏必须在 500ms 墙钟处 fail-open，
        // 不等慢探针完成（证明超时是真实竞速而非装饰）。
        let slow = SlowProbe(
            delay: 1.2,
            providedFacts: PortCommandSafetyProbeFacts(
                hpmPortLocationHex: "0x01130000",
                displayPort: .noActiveOutput,
                usbSamples: [
                    usbSample(location: 0x0113_0000, vendor: 0x1234),
                ]))
        let start = Date()
        let result = await PortCommandSafetyGuard.evaluate(
            target: target(), probe: slow)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(
            result,
            .clearToSend(reason: PortCommandSafetyGuard.reasonTimeout))
        XCTAssertLessThan(elapsed, 0.95, "超时未在 500ms 墙钟内放行：\(elapsed)s")
    }

    func testFixtureModeShortCircuitsWithoutProbe() async {
        let previousFixture = getenv("MRA_UI_FIXTURE").map {
            String(cString: $0)
        }
        setenv("MRA_UI_FIXTURE", "R11_32A6Track1", 1)
        defer {
            if let previousFixture {
                setenv("MRA_UI_FIXTURE", previousFixture, 1)
            } else {
                unsetenv("MRA_UI_FIXTURE")
            }
        }
        // 探针会报错；若夹具短路失效则结果是 probeFailed 而不是 fixture。
        let result = await PortCommandSafetyGuard.evaluate(target: target())
        XCTAssertEqual(
            result,
            .clearToSend(reason: PortCommandSafetyGuard.reasonFixture))
    }

    // MARK: - 合同 §二.2 / §二.5：Hub 下游 ECID 稳态投影

    private func hubObservation(
        port: String = "AppleHPMDevice:2",
        hubName: String? = "Anker USB 3.1 Hub",
        hubPort: Int,
        ecid: String,
        name: String,
        branch: HubDownstreamUSBBranch,
        active: Bool = false
    ) -> HubDownstreamDeviceObservation {
        HubDownstreamDeviceObservation(
            parentPortKey: port,
            hubName: hubName,
            hubPortNumber: hubPort,
            canonicalECID: ecid,
            deviceName: name,
            isActiveRestore: active,
            branch: branch)
    }

    func testHubItemIdIsParentPortKeyPlusECID() {
        let items = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(hubPort: 3, ecid: "0x001d39003660801e",
                           name: "Mac14,2", branch: .usb31, active: true),
        ])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "AppleHPMDevice:2|001D39003660801E")
        XCTAssertEqual(items[0].canonicalECID, "001D39003660801E")
        XCTAssertEqual(items[0].hubPortNumber, 3)
        XCTAssertEqual(items[0].hubName, "Anker USB 3.1 Hub")
        XCTAssertTrue(items[0].isActiveRestore)
    }

    func testSameHubMultipleDevicesProjectOneRowEach() {
        let items = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(hubPort: 3, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb31),
            hubObservation(hubPort: 4, ecid: "001D39003660801F",
                           name: "Mac14,3", branch: .usb31),
        ])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.map(\.id), [
            "AppleHPMDevice:2|001D39003660801E",
            "AppleHPMDevice:2|001D39003660801F",
        ])
        XCTAssertEqual(items.map(\.hubPortNumber), [3, 4])
    }

    func testDualBranchEnumerationDeduplicatesByECID() {
        // 同一台设备同时出现在 USB 2.0（口 2）与 3.1（口 5）支路：
        // 只能有一行，且取高速支路的端口号，绝不出重复行。
        let items = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(hubPort: 2, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb2),
            hubObservation(hubPort: 5, ecid: "0x001d39003660801e",
                           name: "Mac14,2", branch: .usb31),
        ])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "AppleHPMDevice:2|001D39003660801E")
        XCTAssertEqual(items[0].hubPortNumber, 5)
        XCTAssertEqual(items[0].branch, .usb31)
    }

    func testBranchSwitchKeepsECIDIdentityStable() {
        let usb2Only = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(hubPort: 2, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb2, active: true),
        ])
        let usb31Only = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(hubPort: 5, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb31, active: true),
        ])
        XCTAssertEqual(usb2Only.count, 1)
        XCTAssertEqual(usb31Only.count, 1)
        // 行身份跨支路不变（id 稳定），只有端口号 / 支路字段随真实连接变化。
        XCTAssertEqual(usb2Only[0].id, usb31Only[0].id)
        XCTAssertEqual(usb2Only[0].hubPortNumber, 2)
        XCTAssertEqual(usb31Only[0].hubPortNumber, 5)
        XCTAssertEqual(usb2Only[0].branch, .usb2)
        XCTAssertEqual(usb31Only[0].branch, .usb31)
    }

    func testSameECIDOnDifferentParentPortsAreDifferentRows() {
        let items = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(port: "AppleHPMDevice:2", hubPort: 3,
                           ecid: "001D39003660801E", name: "Mac14,2",
                           branch: .usb31),
            hubObservation(port: "AppleHPMDevice:4", hubPort: 3,
                           ecid: "001D39003660801E", name: "Mac14,2",
                           branch: .usb31),
        ])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items.map(\.parentPortKey)),
                       Set(["AppleHPMDevice:2", "AppleHPMDevice:4"]))
    }

    func testInvalidObservationIsDroppedInsteadOfGuessed() {
        let items = HubDownstreamDeviceItemProjection.items(from: [
            hubObservation(port: "", hubPort: 3, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb31),
            hubObservation(hubPort: 0, ecid: "001D39003660801F",
                           name: "Mac14,3", branch: .usb31),
            hubObservation(hubPort: 3, ecid: "not-an-ecid",
                           name: "Mac14,4", branch: .usb31),
            hubObservation(hubPort: 3, ecid: "001D39003660801E",
                           name: "Mac14,2", branch: .usb31),
        ])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].canonicalECID, "001D39003660801E")
    }

    // MARK: - 合同 §二.2 / §二.5：RLM 就绪自检

    func testReadinessReadyForWritableDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "mra-a6-t1-rlm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let enabled = RLMReadinessProbe.evaluateSynchronously(
            rawLogDirectory: directory.path, autoMonitorEnabled: true)
        XCTAssertEqual(
            enabled,
            .ready(summary: "日志工具可用 · 日志目录可写 · 自动采集已开启"))
        let disabled = RLMReadinessProbe.evaluateSynchronously(
            rawLogDirectory: directory.path, autoMonitorEnabled: false)
        XCTAssertEqual(
            disabled,
            .ready(summary: "日志工具可用 · 日志目录可写 · 自动采集已关闭"))

        // 异步入口（Track 3 唯一调用形态）与同步实现结论一致。
        let asyncResult = await RLMReadinessProbe.run(
            rawLogDirectory: directory.path, autoMonitorEnabled: true)
        XCTAssertEqual(asyncResult, enabled)
    }

    func testReadinessWarnsWhenDirectoryIsNotWritable() async {
        // /dev/null 是字符设备，其下路径既不存在也不可创建 → 不可写警告。
        let result = await RLMReadinessProbe.run(
            rawLogDirectory: "/dev/null/mra-r11-32a6-not-writable",
            autoMonitorEnabled: true)
        XCTAssertEqual(
            result,
            .warning(reason: "rawLogDirectoryNotWritable"))
        // 空目录字符串不得冒充就绪。
        XCTAssertEqual(
            RLMReadinessProbe.evaluateSynchronously(
                rawLogDirectory: "  ", autoMonitorEnabled: true),
            .warning(reason: "rawLogDirectoryEmpty"))
    }

    // MARK: - 合同 §二.4：版本更新日志

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // repo root
    }

    func testChangelogCopiesAreByteIdentical() throws {
        let root = repositoryRoot.appendingPathComponent("CHANGELOG.md")
        let target = repositoryRoot.appendingPathComponent(
            "App/Sources/DeviceCapturePrototype/CHANGELOG.md")
        let rootData = try Data(contentsOf: root)
        let targetData = try Data(contentsOf: target)
        XCTAssertEqual(rootData, targetData, "两份 CHANGELOG.md 必须字节一致")
        XCTAssertFalse(rootData.isEmpty)
    }

    func testChangelogProviderParsesRealFileInDescendingOrder() throws {
        let url = repositoryRoot.appendingPathComponent("CHANGELOG.md")
        let markdown = try String(contentsOf: url, encoding: .utf8)
        let entries = AppChangelogProvider.parse(markdown)
        XCTAssertEqual(entries.map(\.version), [
            "R11.32A8", "R11.32A7", "R11.32A6", "R11.32A5", "R11.32A4",
            "R11.32A3",
        ])
        XCTAssertEqual(entries.map(\.id), entries.map(\.version))
        XCTAssertEqual(entries.first?.date, "2026-12-08")
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertTrue(entries.allSatisfy { !$0.highlights.isEmpty })
        let a6 = try XCTUnwrap(entries.first { $0.version == "R11.32A6" })
        XCTAssertEqual(a6.highlights.count, 8)
        XCTAssertTrue(markdown.contains("空载样本噪音减少约 94%"))
        XCTAssertTrue(markdown.contains("真实刷机样本减少约 64%"))
        XCTAssertTrue(markdown.contains("`RamrodErrorDomain`"))
    }

    func testChangelogProviderNeverCrashesAndFallsBack() {
        // 空文本 / 垃圾文本 → 解析为空，但 markdown()/entries() 仍可用。
        XCTAssertTrue(AppChangelogProvider.parse("").isEmpty)
        XCTAssertTrue(AppChangelogProvider.parse("随便一些没有标题的文字").isEmpty)
        let entries = AppChangelogProvider.entries()
        XCTAssertFalse(entries.isEmpty)
        XCTAssertEqual(entries.first?.version, "R11.32A8")
        // 资源自带或内置摘要都必须包含 A3–A6 四个版本（倒序首位 A6）。
        for version in ["R11.32A6", "R11.32A5", "R11.32A4", "R11.32A3"] {
            XCTAssertTrue(entries.contains { $0.version == version },
                          "缺少版本：\(version)")
        }
        XCTAssertFalse(AppChangelogProvider.markdown().isEmpty)
        // 内置摘要必须能独立解析（最后兜底不依赖任何文件）。
        let builtin = AppChangelogProvider.parse(
            AppChangelogProvider.builtinFallbackMarkdown)
        XCTAssertEqual(builtin.first?.version, "R11.32A6")
    }
}
