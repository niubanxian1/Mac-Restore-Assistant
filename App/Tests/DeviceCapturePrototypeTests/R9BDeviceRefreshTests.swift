import XCTest
@testable import DeviceCapturePrototype

/// R9B module 1: background device refresh coordinator.
///
/// These tests never create a real `IONotificationPort`, never register IOKit
/// notifications and never spawn `ioreg`. The IOKit notification surface is
/// injected, so `UI_ONLY_SKIP_IOKIT` / `MRA_UI_FIXTURE` can be proven to make
/// zero IOKit calls, and teardown ordering can be asserted against a recording
/// fake.
final class R9BDeviceRefreshTests: XCTestCase {

    // MARK: - Fixtures

    private func makeDevice(
        id: String,
        ecid: String? = nil,
        mode: ObservedDeviceMode = .dfu,
        product: String = "Apple Mobile Device (DFU Mode)",
        serial: String = "SDOM:01 ECID:0011223344556677",
        chipID: Int? = nil,
        locationID: String = "01100000"
    ) -> ObservedDevice {
        return ObservedDevice(
            id: id,
            ecid: ecid,
            mode: mode,
            locationID: locationID,
            product: product,
            serial: serial,
            chipID: chipID)
    }

    private func makeSuccessSnapshot(
        _ devices: [ObservedDevice],
        batchID: UInt64 = 0
    ) -> ObservedDeviceReadSnapshot {
        let now = Date()
        return ObservedDeviceReadSnapshot(
            result: .success(devices),
            batchID: batchID,
            readStartedAt: now,
            readCompletedAt: now)
    }

    private func makeFailureSnapshot(
        _ reason: String = "exit 1"
    ) -> ObservedDeviceReadSnapshot {
        let now = Date()
        return ObservedDeviceReadSnapshot(
            result: .failed(reason),
            batchID: 0,
            readStartedAt: now,
            readCompletedAt: now)
    }

    private func testTimings(
        debounce: TimeInterval = 0.01,
        fallbackInterval: TimeInterval = 60,
        backoff: TimeInterval = 0.8,
        readTimeout: TimeInterval = 10
    ) -> DeviceRefreshTimings {
        DeviceRefreshTimings(
            iokitDebounce: debounce,
            fallbackInterval: fallbackInterval,
            fallbackBackoff: backoff,
            readTimeout: readTimeout)
    }

    private func skipIOKitPolicy() -> DeviceRefreshPolicy {
        DeviceRefreshPolicy(environment: ["UI_ONLY_SKIP_IOKIT": "1"])
    }

    private func enabledPolicy() -> DeviceRefreshPolicy {
        DeviceRefreshPolicy(iOKitAvailability: .enabled)
    }

    // MARK: - Run-loop polling helper

    @discardableResult
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        let result = condition()
        XCTAssertTrue(
            result,
            "Timed out waiting for \(description)",
            file: file,
            line: line)
        return result
    }

    // MARK: - 1. Timings + policy contract

    func testProductionTimingsStayWithinApprovedBounds() {
        let timings = DeviceRefreshTimings.production
        XCTAssertGreaterThanOrEqual(timings.iokitDebounce, 0.080)
        XCTAssertLessThanOrEqual(timings.iokitDebounce, 0.150)
        XCTAssertEqual(timings.fallbackInterval, 1.0)
        XCTAssertEqual(timings.fallbackBackoff, 0.8)
        XCTAssertGreaterThanOrEqual(timings.readTimeout, 2.0)
        XCTAssertLessThanOrEqual(timings.readTimeout, 3.0)
        XCTAssertLessThan(timings.fallbackBackoff, timings.fallbackInterval)
    }

    func testPolicySkipPrecedenceAndExplicitDisable() {
        XCTAssertEqual(
            DeviceRefreshPolicy(
                environment: ["UI_ONLY_SKIP_IOKIT": "1"]
            ).iOKitAvailability,
            .skippedByEnvironment)
        XCTAssertEqual(
            DeviceRefreshPolicy(
                environment: ["UI_ONLY_SKIP_IOKIT": "1", "MRA_UI_FIXTURE": "layout"]
            ).iOKitAvailability,
            .skippedByUIFixture)
        XCTAssertEqual(
            DeviceRefreshPolicy(
                environment: [:],
                uiFixtureIsActive: true
            ).iOKitAvailability,
            .skippedByUIFixture)
        XCTAssertEqual(
            DeviceRefreshPolicy(
                environment: ["UI_ONLY_SKIP_IOKIT": "0"]
            ).iOKitAvailability,
            .enabled)
        XCTAssertEqual(
            DeviceRefreshPolicy(environment: [:]).iOKitAvailability,
            .enabled)

        let fixturePolicy = DeviceRefreshPolicy(
            environment: ["MRA_UI_FIXTURE": "layout"])
        XCTAssertFalse(fixturePolicy.usesIOKit)
        XCTAssertFalse(fixturePolicy.observesDevices)
        XCTAssertFalse(fixturePolicy.usesFallbackPolling)

        let skipIOKitPolicy = skipIOKitPolicy()
        XCTAssertFalse(skipIOKitPolicy.usesIOKit)
        XCTAssertTrue(skipIOKitPolicy.observesDevices)
        XCTAssertTrue(skipIOKitPolicy.usesFallbackPolling)
    }

    // MARK: - 2. UI_ONLY_SKIP_IOKIT: zero IOKit touches, fallback still works

    func testUIOnlySkipIOKITNeverCreatesPortOrRegistersNotifications() {
        let factory = R9BRecordingNotificationFactory()
        let counter = R9BLockedCounter()
        let readOnMain = R9BLockedFlag()
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: factory,
            readHandler: {
                readOnMain.set(Thread.isMainThread)
                counter.increment()
                return self.makeSuccessSnapshot([
                    self.makeDevice(id: "ecid:0011223344556677", ecid: "0011223344556677")
                ])
            },
            timings: testTimings())
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }

        coordinator.start(initialRefresh: false)
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertEqual(
            coordinator.ioKitState,
            .skipped("UI_ONLY_SKIP_IOKIT"))
        XCTAssertTrue(factory.trace.isEmpty, "skip flag must not touch IOKit")

        // The 1 Hz fallback (or an explicit request) still observes devices.
        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("first fallback snapshot") {
            snapshots.count == 1
        })
        XCTAssertEqual(counter.value, 1)
        XCTAssertFalse(readOnMain.value, "ioreg read must run off main")
        XCTAssertEqual(snapshots[0].trigger, .manual)
        XCTAssertEqual(snapshots[0].deviceKeys, ["ecid:0011223344556677"])
        XCTAssertTrue(factory.trace.isEmpty, "no IOKit call after a read")
        coordinator.stop()
        XCTAssertTrue(factory.trace.isEmpty, "teardown must not touch IOKit either")
    }

    // MARK: - 3. MRA_UI_FIXTURE / UIFixture.isActive skips everything

    func testUIFixturePolicySkipsIOKitAndObservationEntirely() {
        let factory = R9BRecordingNotificationFactory()
        let counter = R9BLockedCounter()
        var events: [DeviceRefreshEvent] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: DeviceRefreshPolicy(environment: ["MRA_UI_FIXTURE": "layout"]),
            factory: factory,
            readHandler: {
                counter.increment()
                return self.makeSuccessSnapshot([])
            },
            timings: testTimings(fallbackInterval: 0.01))
        defer { coordinator.stop() }
        coordinator.onEvent = { events.append($0) }

        coordinator.start(initialRefresh: true)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertEqual(coordinator.ioKitState, .skipped("MRA_UI_FIXTURE"))
        XCTAssertTrue(waitUntil("skip event") {
            events.contains(.skipped(reason: "MRA_UI_FIXTURE"))
        })
        // Let any (incorrectly installed) fallback timer fire before asserting.
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(counter.value, 0, "fixture mode must not spawn ioreg")
        XCTAssertTrue(factory.trace.isEmpty, "fixture mode must not touch IOKit")
        XCTAssertFalse(coordinator.isRunning)
        coordinator.stop()
        XCTAssertTrue(factory.trace.isEmpty)

        // `UIFixture.isActive` (injected as the explicit main-actor flag) has
        // the same effect even when the fixture name is not in the environment.
        let explicit = DeviceRefreshCoordinator(
            policy: DeviceRefreshPolicy(environment: [:], uiFixtureIsActive: true),
            factory: factory,
            readHandler: {
                XCTFail("fixture policy must never read")
                return self.makeSuccessSnapshot([])
            },
            timings: testTimings())
        explicit.start(initialRefresh: true)
        XCTAssertFalse(explicit.isRunning)
        XCTAssertTrue(factory.trace.isEmpty)
        explicit.stop()
    }

    // MARK: - 4. ObservingDeviceReader remains the production parser

    func testDefaultReadSourceIsTheObservedDeviceReader() {
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: R9BRecordingNotificationFactory(),
            readHandler: nil,
            timings: testTimings())
        defer { coordinator.stop() }
        XCTAssertEqual(coordinator.readSource, .observedDeviceReader)
        // Starting without an initial read never invokes the blocking reader in
        // a unit test.
        coordinator.start(initialRefresh: false)
        XCTAssertTrue(coordinator.isRunning)
        coordinator.stop()
    }

    func testObservedDeviceReaderParseOutputIsTransportedUnchanged() {
        // Same fixture shape used by DeviceObserverTests; parse() is the only
        // parser and the coordinator must not transform identity.
        let text = """
        +-o Apple Mobile Device (DFU Mode)@01100000  <class IOUSBHostDevice, id 0x100000001>
          {
            "idProduct" = 1281
            "idVendor" = 1452
            "USB Product Name" = "Apple Mobile Device (DFU Mode)"
            "deviceType" = "MacBookPro18,2"
            "USB Serial Number" = "CPID:6001 BDID:0A ECID:0012682E0CFB401E"
            "locationID" = 17825792
          }
        +-o Mac@02100000  <class IOUSBHostDevice, id 0x10000695b>
          {
            "idProduct" = 6405
            "idVendor" = 1452
            "USB Product Name" = "Mac"
            "locationID" = 34603008
            "kUSBSerialNumberString" = "F969W4L272"
          }
        """
        let parsed = ObservedDeviceReader.parse(text)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed.map(\.mode), [.dfu, .connected])
        XCTAssertEqual(parsed[0].ecid, "0012682E0CFB401E")
        XCTAssertEqual(parsed[0].chipID, 0x6001)
        XCTAssertEqual(parsed[0].boardID, 0x0A)
        XCTAssertEqual(parsed[0].modelIdentifier, "MacBookPro18,2")

        let factory = R9BRecordingNotificationFactory()
        let source = ObservedDeviceReadSnapshot(
            result: .success(parsed),
            batchID: 7,
            readStartedAt: Date(),
            readCompletedAt: Date())
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: factory,
            readHandler: { source },
            timings: testTimings())
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }
        coordinator.start(initialRefresh: true)
        XCTAssertTrue(waitUntil("parsed snapshot") {
            snapshots.count == 1
        })
        guard let snapshot = snapshots.first else { return }
        XCTAssertEqual(snapshot.devices.map(\.id), parsed.map(\.id))
        XCTAssertEqual(snapshot.devices.map(\.mode), [.dfu, .connected])
        XCTAssertEqual(snapshot.devices[0].chipID, 0x6001)
        XCTAssertEqual(snapshot.devices[0].modelIdentifier, "MacBookPro18,2")
        XCTAssertEqual(snapshot.result, .success(parsed))
        XCTAssertEqual(snapshot.batchID, 7)
        XCTAssertTrue(factory.trace.isEmpty)
    }

    // MARK: - 5. Single flight + follow-up flag

    func testSingleFlightOneReadAtATimeAndFollowUpRunsAfterCompletion() {
        let gate = DispatchSemaphore(value: 0)
        let firstReadStarted = R9BLockedCounter()
        let readCount = R9BLockedCounter()
        let secondReadStarted = R9BLockedCounter()
        let deviceA = makeDevice(
            id: "ecid:000000000000000A",
            ecid: "000000000000000A")
        let readHandler: () -> ObservedDeviceReadSnapshot = {
            let call = readCount.increment()
            if call == 1 {
                firstReadStarted.increment()
                gate.wait()
            } else if call == 2 {
                secondReadStarted.increment()
            }
            return self.makeSuccessSnapshot([deviceA], batchID: UInt64(call))
        }
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: R9BRecordingNotificationFactory(),
            readHandler: readHandler,
            timings: testTimings())
        defer {
            gate.signal()
            gate.signal()
            coordinator.stop()
        }
        coordinator.onSnapshot = { snapshots.append($0) }

        coordinator.start(initialRefresh: false)
        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("first read started") {
            firstReadStarted.value == 1
        })

        // Two more requests while the first read is blocked: neither may start
        // a concurrent ioreg read.
        coordinator.requestRefresh()
        coordinator.requestRefresh()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(readCount.value, 1, "single flight must hold")
        XCTAssertEqual(secondReadStarted.value, 0)

        gate.signal()
        XCTAssertTrue(waitUntil("follow-up read completes") {
            snapshots.count >= 2 && secondReadStarted.value == 1
        })
        XCTAssertEqual(readCount.value, 2)
        XCTAssertEqual(snapshots[0].trigger, .manual)
        XCTAssertEqual(snapshots[1].trigger, .followUp)
        XCTAssertLessThan(snapshots[0].generation, snapshots[1].generation)
        XCTAssertEqual(snapshots[0].deviceKeys, snapshots[1].deviceKeys)
        coordinator.stop()
    }

    // MARK: - 6. Read timeout terminate + stale generation discard

    func testReadTimeoutTerminatesGenerationAndDiscardsLateResult() {
        let gate = DispatchSemaphore(value: 0)
        let readCount = R9BLockedCounter()
        let firstReadStarted = R9BLockedCounter()
        let lateDevice = makeDevice(
            id: "ecid:0000000000000001",
            ecid: "0000000000000001")
        let freshDevice = makeDevice(
            id: "ecid:0000000000000002",
            ecid: "0000000000000002")
        let readHandler: () -> ObservedDeviceReadSnapshot = {
            let call = readCount.increment()
            if call == 1 {
                firstReadStarted.increment()
                gate.wait()
                // This late result must never be published: the watchdog
                // terminated its generation while it was blocked.
                return self.makeSuccessSnapshot([lateDevice], batchID: 1)
            }
            return self.makeSuccessSnapshot([freshDevice], batchID: 2)
        }
        var snapshots: [DeviceRefreshSnapshot] = []
        var events: [DeviceRefreshEvent] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: R9BRecordingNotificationFactory(),
            readHandler: readHandler,
            timings: testTimings(readTimeout: 0.05))
        defer {
            gate.signal()
            coordinator.stop()
        }
        coordinator.onSnapshot = { snapshots.append($0) }
        coordinator.onEvent = { events.append($0) }

        coordinator.start(initialRefresh: true)
        XCTAssertTrue(waitUntil("first read started") {
            firstReadStarted.value == 1
        })
        XCTAssertTrue(waitUntil("read timeout event") {
            events.contains { event in
                if case .readTimedOut = event { return true }
                return false
            }
        })
        XCTAssertTrue(snapshots.isEmpty, "a timed-out read must not publish")

        gate.signal()
        XCTAssertTrue(waitUntil("follow-up fresh snapshot") {
            snapshots.count == 1
        })
        XCTAssertEqual(readCount.value, 2)
        XCTAssertEqual(snapshots[0].result, .success([freshDevice]))
        XCTAssertEqual(
            snapshots[0].deviceKeys,
            ["ecid:0000000000000002"],
            "late result of the terminated generation must be discarded")
        guard case .some(.readTimedOut(let timedOutGeneration)) = events.first(where: {
            if case .readTimedOut = $0 { return true }
            return false
        }) else {
            XCTFail("expected readTimedOut event")
            return
        }
        XCTAssertLessThan(timedOutGeneration, snapshots[0].generation)
        coordinator.stop()
    }

    // MARK: - 7. 800 ms fallback backoff

    func testFallbackTickIsSuppressedFor800MillisecondsAfterIOKitRefresh() {
        let base: UInt64 = 1_000_000_000
        XCTAssertFalse(DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: base,
            lastIOKitRefreshCompletedUptimeNanoseconds: nil,
            backoff: 0.8))
        XCTAssertTrue(DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: base,
            lastIOKitRefreshCompletedUptimeNanoseconds: base,
            backoff: 0.8))
        XCTAssertTrue(DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: base + 799_999_999,
            lastIOKitRefreshCompletedUptimeNanoseconds: base,
            backoff: 0.8))
        XCTAssertFalse(DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: base + 800_000_000,
            lastIOKitRefreshCompletedUptimeNanoseconds: base,
            backoff: 0.8))
        XCTAssertFalse(DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: base - 1,
            lastIOKitRefreshCompletedUptimeNanoseconds: base,
            backoff: 0.8))
    }

    func testFallbackTimerSkipsTickAfterRecentIOKitRefresh() {
        let factory = R9BRecordingNotificationFactory()
        let clock = R9BLockedValue<UInt64>(1_000_000_000)
        let readCount = R9BLockedCounter()
        let device = makeDevice(
            id: "ecid:0000000000000003",
            ecid: "0000000000000003")
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: enabledPolicy(),
            factory: factory,
            readHandler: {
                readCount.increment()
                return self.makeSuccessSnapshot([device])
            },
            timings: testTimings(
                debounce: 0.01,
                fallbackInterval: 0.05,
                backoff: 0.8,
                readTimeout: 10),
            nowUptimeNanoseconds: { clock.value })
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }

        coordinator.start(initialRefresh: false)
        XCTAssertEqual(coordinator.ioKitState, .active)
        XCTAssertEqual(factory.registrationKinds.count, 2)

        // IOKit wake: debounced read completes at clock 1.0 s.
        factory.fire(.firstMatch)
        XCTAssertTrue(waitUntil("IOKit-triggered snapshot") {
            snapshots.count == 1
        })
        XCTAssertEqual(readCount.value, 1)
        XCTAssertEqual(snapshots[0].trigger, .iokitFirstMatch)

        // 1.5 s: only 0.5 s since the IOKit read → fallback ticks are skipped.
        clock.set(1_500_000_000)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(
            readCount.value,
            1,
            "1 Hz fallback must back off for 800 ms after IOKit refreshed")

        // 2.0 s: more than 800 ms since the IOKit read → fallback observes.
        clock.set(2_000_000_000)
        XCTAssertTrue(waitUntil("fallback snapshot after backoff") {
            snapshots.count >= 2
        })
        // Stop immediately: this test uses a 50 ms fallback interval, so every
        // further tick is a legitimate fallback observation.
        coordinator.stop()
        XCTAssertGreaterThanOrEqual(readCount.value, 2)
        XCTAssertEqual(snapshots[0].trigger, .iokitFirstMatch)
        XCTAssertEqual(snapshots[1].trigger, .fallbackTimer)
    }

    func testTerminatedNotificationIsSeparatelyRegisteredAndTriggersRefresh() {
        let factory = R9BRecordingNotificationFactory()
        let device = makeDevice(
            id: "ecid:0000000000000004",
            ecid: "0000000000000004")
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: enabledPolicy(),
            factory: factory,
            readHandler: { self.makeSuccessSnapshot([device]) },
            timings: testTimings(fallbackInterval: 60))
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }
        coordinator.start(initialRefresh: false)

        factory.fire(.terminated)
        XCTAssertTrue(waitUntil("terminated-triggered snapshot") {
            snapshots.count == 1
        })
        XCTAssertEqual(snapshots[0].trigger, .iokitTerminated)
        XCTAssertEqual(factory.registrationKinds, [.firstMatch, .terminated])
        XCTAssertEqual(
            factory.registrationQueueLabels,
            ["com.mra.devicerefresh.state", "com.mra.devicerefresh.state"])
    }

    // MARK: - 8. Teardown ordering (pure lifecycle against recording fake)

    func testTeardownUnbindsQueueFirstThenReleasesIteratorsThenDestroysPort() {
        let factory = R9BRecordingNotificationFactory()
        let coordinator = DeviceRefreshCoordinator(
            policy: enabledPolicy(),
            factory: factory,
            readHandler: { self.makeSuccessSnapshot([]) },
            timings: testTimings())
        defer { coordinator.stop() }

        coordinator.start(initialRefresh: false)
        XCTAssertEqual(coordinator.ioKitState, .active)
        XCTAssertEqual(factory.registrationKinds, [.firstMatch, .terminated])
        XCTAssertEqual(factory.activeIteratorKinds, [.firstMatch, .terminated])
        XCTAssertEqual(
            factory.registrationQueueLabels,
            ["com.mra.devicerefresh.state", "com.mra.devicerefresh.state"],
            "notifications must register on the dedicated queue, never the main run loop")
        XCTAssertFalse(factory.registrationQueueLabels.contains("com.apple.main-thread"))
        XCTAssertEqual(factory.releasedIteratorKinds, [])
        XCTAssertEqual(
            factory.trace,
            [
                "createPort",
                "bindQueue",
                "register:firstMatch",
                "drain:firstMatch",
                "register:terminated",
                "drain:terminated"
            ])

        coordinator.stop()

        XCTAssertEqual(factory.releasedIteratorKinds, [.firstMatch, .terminated])
        XCTAssertEqual(factory.activeIteratorKinds, [])
        XCTAssertEqual(
            factory.trace,
            [
                "createPort",
                "bindQueue",
                "register:firstMatch",
                "drain:firstMatch",
                "register:terminated",
                "drain:terminated",
                "setDispatchQueue(nil)",
                "releaseIterator:firstMatch",
                "releaseIterator:terminated",
                "destroyPort"
            ])
        XCTAssertLessThan(
            factory.trace.firstIndex(of: "setDispatchQueue(nil)")!,
            factory.trace.firstIndex(of: "releaseIterator:firstMatch")!)
        XCTAssertLessThan(
            factory.trace.firstIndex(of: "setDispatchQueue(nil)")!,
            factory.trace.firstIndex(of: "releaseIterator:terminated")!)
        XCTAssertLessThan(
            factory.trace.firstIndex(of: "setDispatchQueue(nil)")!,
            factory.trace.firstIndex(of: "destroyPort")!)
        // stop is idempotent and must not touch IOKit twice.
        coordinator.stop()
        XCTAssertEqual(factory.trace.count, 10)
    }

    func testIOKitRegistrationDescriptorIsAppleVendorFilteredOnIOUSBHostDevice() {
        // Static descriptor probes only; no IOServiceMatching / no IOKit call.
        XCTAssertEqual(
            IOKitDeviceRefreshNotificationFactory.serviceClass,
            "IOUSBHostDevice")
        XCTAssertEqual(
            IOKitDeviceRefreshNotificationFactory.appleVendorID,
            0x05AC)
        XCTAssertEqual(
            DeviceRefreshNotificationKind.firstMatch.iokitNotificationName,
            "IOServiceFirstMatch")
        XCTAssertEqual(
            DeviceRefreshNotificationKind.terminated.iokitNotificationName,
            "IOServiceTerminate")
        XCTAssertNotEqual(
            DeviceRefreshNotificationKind.firstMatch.iokitNotificationName,
            DeviceRefreshNotificationKind.terminated.iokitNotificationName,
            "first-match and terminated need separate registrations")
    }

    // MARK: - 9. Stable device-key diff must not drift selection

    func testStableDeviceKeyDiffKeepsOrderAndSelectionAcrossRefreshes() {
        let deviceA = makeDevice(
            id: "ecid:000000000000000A",
            ecid: "000000000000000A",
            product: "Mac")
        let deviceB = makeDevice(
            id: "ecid:000000000000000B",
            ecid: "000000000000000B",
            mode: .recovery,
            product: "Apple Mobile Device (Recovery Mode)")
        let deviceC = makeDevice(
            id: "ecid:000000000000000C",
            ecid: "000000000000000C",
            product: "Mac")
        let readCount = R9BLockedCounter()
        let readHandler: () -> ObservedDeviceReadSnapshot = {
            switch readCount.increment() {
            case 1:
                return self.makeSuccessSnapshot([deviceA, deviceB], batchID: 1)
            case 2:
                // ioreg reordered the same devices; stable keys must not be
                // reordered and `updatedKeys` must ignore volatile metadata.
                return self.makeSuccessSnapshot([deviceB, deviceA], batchID: 2)
            case 3:
                return self.makeSuccessSnapshot([deviceA, deviceC], batchID: 3)
            default:
                var mutatedA = deviceA
                mutatedA.chipID = 0x6001
                return self.makeSuccessSnapshot(
                    [mutatedA, deviceC],
                    batchID: UInt64(readCount.value))
            }
        }
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: R9BRecordingNotificationFactory(),
            readHandler: readHandler,
            timings: testTimings())
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }

        coordinator.start(initialRefresh: false)

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("initial devices") { snapshots.count == 1 })
        XCTAssertEqual(snapshots[0].deviceKeys, [
            "ecid:000000000000000A",
            "ecid:000000000000000B"
        ])

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("reordered read") { snapshots.count == 2 })
        XCTAssertEqual(
            snapshots[1].deviceKeys,
            ["ecid:000000000000000A", "ecid:000000000000000B"],
            "read order must not drift the stable key order")
        XCTAssertEqual(snapshots[1].diff.addedKeys, [])
        XCTAssertEqual(snapshots[1].diff.removedKeys, [])
        XCTAssertEqual(snapshots[1].diff.retainedKeys, snapshots[0].deviceKeys)
        XCTAssertEqual(
            snapshots[1].diff.updatedKeys,
            [],
            "volatile observationID/read dates must not count as a change")
        XCTAssertTrue(snapshots[1].diff.keepsSelection("ecid:000000000000000A"))

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("add/remove read") { snapshots.count == 3 })
        XCTAssertEqual(snapshots[2].deviceKeys, [
            "ecid:000000000000000A",
            "ecid:000000000000000C"
        ])
        XCTAssertEqual(snapshots[2].diff.addedKeys, ["ecid:000000000000000C"])
        XCTAssertEqual(snapshots[2].diff.removedKeys, ["ecid:000000000000000B"])
        XCTAssertEqual(snapshots[2].diff.retainedKeys, ["ecid:000000000000000A"])
        XCTAssertTrue(snapshots[2].diff.keepsSelection("ecid:000000000000000A"))
        XCTAssertFalse(snapshots[2].diff.keepsSelection("ecid:000000000000000B"))
        XCTAssertEqual(
            snapshots[2].devices.map(\.id),
            ["ecid:000000000000000A", "ecid:000000000000000C"])

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("updated device read") { snapshots.count == 4 })
        XCTAssertEqual(
            snapshots[3].deviceKeys,
            ["ecid:000000000000000A", "ecid:000000000000000C"])
        XCTAssertEqual(snapshots[3].diff.updatedKeys, ["ecid:000000000000000A"])
        XCTAssertTrue(snapshots[3].diff.keepsSelection("ecid:000000000000000A"))

        XCTAssertEqual(
            snapshots.map(\.generation),
            snapshots.map(\.generation).sorted(),
            "generation must be monotonic")
        XCTAssertEqual(Set(snapshots.map(\.generation)).count, snapshots.count)
        coordinator.stop()
    }

    // MARK: - 10. A failed read keeps the stable order (no selection drift)

    func testFailedReadKeepsStableKeyOrderAndReportsNoRemovals() {
        let deviceA = makeDevice(
            id: "ecid:000000000000000D",
            ecid: "000000000000000D")
        let readCount = R9BLockedCounter()
        let readHandler: () -> ObservedDeviceReadSnapshot = {
            switch readCount.increment() {
            case 1:
                return self.makeSuccessSnapshot([deviceA], batchID: 1)
            case 2:
                return self.makeFailureSnapshot("exit 3")
            default:
                return self.makeSuccessSnapshot([deviceA], batchID: 3)
            }
        }
        var snapshots: [DeviceRefreshSnapshot] = []
        let coordinator = DeviceRefreshCoordinator(
            policy: skipIOKitPolicy(),
            factory: R9BRecordingNotificationFactory(),
            readHandler: readHandler,
            timings: testTimings())
        defer { coordinator.stop() }
        coordinator.onSnapshot = { snapshots.append($0) }
        coordinator.start(initialRefresh: false)

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("success snapshot") { snapshots.count == 1 })
        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("failed snapshot") { snapshots.count == 2 })
        XCTAssertTrue(snapshots[1].didFail)
        XCTAssertEqual(snapshots[1].devices, [])
        XCTAssertEqual(snapshots[1].diff.previousDeviceKeys, [
            "ecid:000000000000000D"
        ])
        XCTAssertEqual(snapshots[1].diff.removedKeys, [])
        XCTAssertEqual(snapshots[1].diff.retainedKeys, [
            "ecid:000000000000000D"
        ])
        XCTAssertTrue(snapshots[1].diff.keepsSelection("ecid:000000000000000D"))

        coordinator.requestRefresh()
        XCTAssertTrue(waitUntil("recovered snapshot") { snapshots.count == 3 })
        XCTAssertFalse(snapshots[2].didFail)
        XCTAssertEqual(snapshots[2].diff.previousDeviceKeys, [
            "ecid:000000000000000D"
        ])
        XCTAssertEqual(snapshots[2].deviceKeys, [
            "ecid:000000000000000D"
        ])
        XCTAssertEqual(snapshots[2].diff.removedKeys, [])
        coordinator.stop()
    }
}

// MARK: - Recording fakes

/// Records every factory/port/iterator operation so teardown order and
/// zero-touch skip behaviour can be asserted without real IOKit resources.
final class R9BRecordingNotificationFactory: DeviceRefreshNotificationFactory {
    private let lock = NSLock()
    private var _trace: [String] = []
    private var _callbacks: [DeviceRefreshNotificationKind: () -> Void] = [:]
    private var _iterators: [DeviceRefreshNotificationKind: R9BRecordingNotificationIterator] = [:]
    private var _registrationKinds: [DeviceRefreshNotificationKind] = []
    private var _releasedIteratorKinds: [DeviceRefreshNotificationKind] = []
    private var _registrationQueues: [DeviceRefreshNotificationKind: DispatchQueue] = [:]

    var trace: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _trace
    }

    var registrationKinds: [DeviceRefreshNotificationKind] {
        lock.lock()
        defer { lock.unlock() }
        return _registrationKinds
    }

    var releasedIteratorKinds: [DeviceRefreshNotificationKind] {
        lock.lock()
        defer { lock.unlock() }
        return _releasedIteratorKinds
    }

    var registrationQueueLabels: [String] {
        lock.lock()
        defer { lock.unlock() }
        return DeviceRefreshNotificationKind.allCases.compactMap { kind in
            _registrationQueues[kind]?.label
        }
    }

    var activeIteratorKinds: [DeviceRefreshNotificationKind] {
        lock.lock()
        defer { lock.unlock() }
        return DeviceRefreshNotificationKind.allCases.filter { kind in
            _iterators[kind]?.isReleased == false
        }
    }

    func record(_ event: String) {
        lock.lock()
        _trace.append(event)
        lock.unlock()
    }

    func recordReleased(_ kind: DeviceRefreshNotificationKind) {
        lock.lock()
        _releasedIteratorKinds.append(kind)
        lock.unlock()
    }

    func makeNotificationPort() throws -> any DeviceRefreshNotificationPort {
        record("createPort")
        return R9BRecordingNotificationPort(factory: self)
    }

    func makeMatchingIterator(
        port: any DeviceRefreshNotificationPort,
        kind: DeviceRefreshNotificationKind,
        queue: DispatchQueue,
        onNotification: @escaping () -> Void
    ) throws -> any DeviceRefreshNotificationIterator {
        record("register:\(kind.rawValue)")
        let iterator = R9BRecordingNotificationIterator(
            factory: self,
            kind: kind)
        lock.lock()
        _callbacks[kind] = onNotification
        _iterators[kind] = iterator
        _registrationKinds.append(kind)
        _registrationQueues[kind] = queue
        lock.unlock()
        return iterator
    }

    /// Simulates IOKit delivery. The coordinator hops to its own queue, so the
    /// firing thread does not matter.
    func fire(_ kind: DeviceRefreshNotificationKind) {
        lock.lock()
        let callback = _callbacks[kind]
        lock.unlock()
        callback?()
    }
}

final class R9BRecordingNotificationPort: DeviceRefreshNotificationPort {
    private weak var factory: R9BRecordingNotificationFactory?

    init(factory: R9BRecordingNotificationFactory) {
        self.factory = factory
    }

    func setDispatchQueue(_ queue: DispatchQueue?) {
        if queue == nil {
            factory?.record("setDispatchQueue(nil)")
        } else {
            factory?.record("bindQueue")
        }
    }

    func destroy() {
        factory?.record("destroyPort")
    }
}

final class R9BRecordingNotificationIterator: DeviceRefreshNotificationIterator {
    private weak var factory: R9BRecordingNotificationFactory?
    let kind: DeviceRefreshNotificationKind
    private let lock = NSLock()
    private var _released = false

    init(factory: R9BRecordingNotificationFactory, kind: DeviceRefreshNotificationKind) {
        self.factory = factory
        self.kind = kind
    }

    var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _released
    }

    func drainInitialObjects() -> Int {
        factory?.record("drain:\(kind.rawValue)")
        // The real iterator releases every queued object; the fake reports a
        // count without creating IOKit resources.
        return 0
    }

    func release() {
        lock.lock()
        guard !_released else {
            lock.unlock()
            return
        }
        _released = true
        lock.unlock()
        factory?.record("releaseIterator:\(kind.rawValue)")
        factory?.recordReleased(kind)
    }
}

// MARK: - Thread-safe test helpers

final class R9BLockedCounter {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        storage += 1
        return storage
    }
}

final class R9BLockedFlag {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Bool) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

final class R9BLockedValue<Value> {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Value) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}
