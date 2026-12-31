import AppKit
import Foundation
import Testing
import UltraViewerProtocol
@testable import MacViewer

@MainActor
struct ConnectionModelTests {
    @Test("Only authenticated peers enter history or display frames; passwords never enter defaults")
    func authenticationBoundary() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123 456-789"
        model.password = "private password"

        model.connect()
        #expect(model.password.isEmpty)
        #expect(model.phase == .connecting)
        try await settle { adapter.requests.count == 1 }
        #expect(adapter.requests.first?.partnerID == "123456789")
        #expect(adapter.requests.first?.password == "private password")
        #expect(model.recentPartners.isEmpty)

        let frame = try makeFrame()
        adapter.events[0].yield(.frame(frame))
        adapter.events[0].yield(.status("Authenticating"))
        try await settle { model.status == "Authenticating" }
        #expect(model.frame == nil)
        #expect(model.phase == .connecting)
        #expect(model.recentPartners.isEmpty)

        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected }
        #expect(model.recentPartners == ["123456789"])
        adapter.events[0].yield(.frame(frame))
        try await settle { model.frame != nil }
        #expect(model.frame?.image.width == 2)
        let persisted = defaults.persistentDomain(forName: defaultsSuite(defaults)) ?? [:]
        #expect(!persisted.description.contains("private password"))
        #expect(defaults.stringArray(forKey: "MacViewer.recentPartners") == ["123456789"])
        model.disconnect()
    }

    @Test("Invalid credentials do not reach the connection engine")
    func invalidCredentials() throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "invalid/path"
        model.password = "password"
        model.connect()
        #expect(model.phase == .idle)
        #expect(model.errorMessage == NativeSessionError.invalidPartnerID.localizedDescription)
        model.partnerID = "123456789"
        model.password = ""
        model.connect()
        #expect(model.errorMessage == NativeSessionError.missingPassword.localizedDescription)
        #expect(adapter.requests.isEmpty)
    }

    @Test("An ended stream cannot become an authenticated connection")
    func streamEndsBeforeAuthentication() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"
        model.password = "password"
        model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].finish()
        try await settle { model.phase == .disconnected }
        #expect(model.errorMessage == NativeSessionError.endedBeforeAuthentication.localizedDescription)
        #expect(model.recentPartners.isEmpty)
        #expect(model.remoteInfo == nil)
        #expect(adapter.disconnectCount == 1)
    }

    @Test("A cancelled engine call cannot replace a newer authenticated session")
    func cancelledConnectionCannotReplaceNewSession() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        adapter.suspendNextConnect = true
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "111111111"
        model.password = "first"
        model.connect()
        try await settle { adapter.suspendedConnect != nil }
        model.disconnect()
        model.partnerID = "222222222"
        model.password = "second"
        model.connect()
        try await settle { adapter.events.count == 2 }
        adapter.events[1].yield(.connected(RemoteSessionInfo(partnerID: "222222222")))
        try await settle { model.remoteInfo?.partnerID == "222222222" }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "111111111")))
        adapter.resumeSuspendedConnect()
        try await settle { adapter.suspendedCallReturned }
        #expect(model.phase == .connected)
        #expect(model.remoteInfo?.partnerID == "222222222")
        #expect(model.recentPartners == ["222222222"])
        model.disconnect()
    }

    @Test("Input requires peer capability and an explicit control toggle; failures release held input")
    func remoteInputBoundaryAndFailure() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"
        model.password = "password"
        let movement = RemoteInput.pointerMoved(x: 10, y: 20)
        model.send(movement)
        #expect(adapter.inputs.isEmpty)
        model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.send(movement)
        #expect(adapter.inputs.isEmpty)
        model.setControlEnabled(true)
        model.send(movement)
        try await settle { adapter.inputs == [movement] }
        model.setControlEnabled(false)
        try await settle { adapter.inputs.last == .releaseAll }
        #expect(!model.controlEnabled)
        model.setControlEnabled(true)
        adapter.failNextInput = true
        model.send(.pointerButton(button: 0, pressed: true, x: 10, y: 20))
        try await settle { model.errorMessage != nil && adapter.inputs.last == .releaseAll }
        #expect(adapter.inputs.suffix(2) == [.pointerButton(button: 0, pressed: true, x: 10, y: 20), .releaseAll])
        #expect(!model.controlEnabled)
        #expect(model.phase == .connected)
        model.disconnect()
    }

    @Test("View-only peers reject control and history can be disabled")
    func viewOnlyAndHistoryDisabled() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set(false, forKey: ConnectionModel.rememberPartnersKey)
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"
        model.password = "password"
        model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true)
        model.send(.pointerMoved(x: 0, y: 0))
        #expect(!model.controlEnabled)
        #expect(adapter.inputs.isEmpty)
        #expect(model.recentPartners.isEmpty)
        #expect(defaults.stringArray(forKey: "MacViewer.recentPartners") == nil)
        model.disconnect()
    }

    @Test("Permission suspension releases held input and recovery requires an explicit control toggle")
    func permissionRecovery() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"
        model.password = "password"
        model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true)
        let down = RemoteInput.pointerButton(button: 0, pressed: true, x: 5, y: 5)
        model.send(down)
        try await settle { adapter.inputs == [down] }
        adapter.events[0].yield(.inputPermissionChanged(false))
        try await settle { adapter.inputs.last == .releaseAll }
        #expect(!model.controlEnabled)
        #expect(model.remoteInfo?.allowsRemoteInput == false)
        model.setControlEnabled(true)
        model.send(.pointerMoved(x: 99, y: 99))
        #expect(!model.controlEnabled)
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.remoteInfo?.allowsRemoteInput == true }
        #expect(!model.controlEnabled)
        try await settle { adapter.inputs == [down, .releaseAll, .releaseAll] }
        model.setControlEnabled(true)
        model.send(.pointerMoved(x: 10, y: 10))
        try await settle { adapter.inputs.last == .pointerMoved(x: 10, y: 10) }
        model.disconnect()
    }

    @Test("A successful old held-button write still receives a release after permission recovery resets its queue")
    func successfulInputAfterRecoveryReleases() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true)
        adapter.suspendNextInput = true
        let down = RemoteInput.pointerButton(button: 0, pressed: true, x: 5, y: 5)
        model.send(down)
        try await settle { adapter.suspendedInput != nil }
        adapter.events[0].yield(.inputPermissionChanged(false))
        try await settle { model.remoteInfo?.allowsRemoteInput == false }
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.remoteInfo?.allowsRemoteInput == true }
        adapter.suspendedInput?.resume(returning: ()); adapter.suspendedInput = nil
        try await settle { adapter.suspendedInputReturned && adapter.inputs.last == .releaseAll }
        #expect(adapter.inputs == [down, .releaseAll])
        #expect(!model.controlEnabled)
        model.setControlEnabled(true)
        model.send(.pointerMoved(x: 7, y: 9))
        try await settle { adapter.inputs.last == .pointerMoved(x: 7, y: 9) }
        #expect(model.controlEnabled)
        model.disconnect()
    }

    @Test("An old input failure cannot disable control after screen recovery")
    func staleInputFailureAfterRecovery() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "password"
        model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true)
        adapter.suspendNextInput = true
        model.send(.pointerButton(button: 0, pressed: true, x: 5, y: 5))
        try await settle { adapter.suspendedInput != nil }
        adapter.events[0].yield(.inputPermissionChanged(false))
        try await settle { model.remoteInfo?.allowsRemoteInput == false }
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.remoteInfo?.allowsRemoteInput == true }
        model.setControlEnabled(true)
        adapter.suspendedInput?.resume(throwing: ControlledAdapter.Failure.inputWrite)
        adapter.suspendedInput = nil
        try await settle { adapter.suspendedInputReturned }
        model.send(.pointerMoved(x: 20, y: 30))
        try await settle { adapter.inputs.last == .pointerMoved(x: 20, y: 30) }
        #expect(model.controlEnabled)
        #expect(model.errorMessage == nil)
        model.disconnect()
    }

    @Test("Failed authentication preserves the saved PIN; successful authentication replaces it and autofills formatted IDs")
    func credentialAuthenticationAndAutofill() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let credentials = ModelTestCredentials()
        credentials.values["123456789"] = "old PIN"
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials, audioPlayer: ModelTestAudio())
        #expect(model.rememberPassword)
        model.partnerID = "123 456-789"
        #expect(model.password == "old PIN")
        model.password = "rejected PIN"
        model.partnerID = "123456789"
        #expect(model.password == "rejected PIN")
        model.connect()
        try await settle { adapter.events.count == 1 }
        #expect(credentials.savedIDs.isEmpty)
        adapter.events[0].finish(throwing: NativeSessionError.endedBeforeAuthentication)
        try await settle { model.phase == .disconnected }
        #expect(credentials.values["123456789"] == "old PIN")
        model.selectRecent("123456789")
        #expect(model.password == "old PIN")
        model.password = "accepted PIN"
        model.connect()
        try await settle { adapter.events.count == 2 }
        adapter.events[1].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected }
        #expect(credentials.values["123456789"] == "accepted PIN")
        #expect(credentials.savedIDs == ["123456789"])
        let persisted = defaults.persistentDomain(forName: defaultsSuite(defaults)) ?? [:]
        #expect(!persisted.description.contains("accepted PIN"))
        model.disconnect()
        model.setRememberPassword(false)
        model.selectRecent("123456789")
        #expect(model.password.isEmpty)
        #expect(credentials.values["123456789"] == "accepted PIN")
        model.forgetSavedPasswords()
        #expect(credentials.values.isEmpty)
    }

    @Test("A stale authenticated event cannot save a previous attempt's password")
    func staleCredentialGeneration() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let credentials = ModelTestCredentials()
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials, audioPlayer: ModelTestAudio())
        adapter.suspendNextConnect = true
        model.partnerID = "111111111"; model.password = "old attempt"
        model.connect()
        try await settle { adapter.suspendedConnect != nil }
        model.disconnect()
        model.partnerID = "222222222"; model.password = "current attempt"
        model.connect()
        try await settle { adapter.events.count == 2 }
        adapter.events[1].yield(.connected(RemoteSessionInfo(partnerID: "222222222")))
        try await settle { model.phase == .connected }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "111111111")))
        adapter.resumeSuspendedConnect()
        try await settle { adapter.suspendedCallReturned }
        #expect(credentials.savedIDs == ["222222222"])
        #expect(credentials.values["111111111"] == nil)
        model.disconnect()
    }

    @Test("Pending adjacent moves coalesce around ordered button, key and release boundaries")
    func pendingInputCoalescing() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true)
        adapter.suspendNextInput = true
        let initial = RemoteInput.pointerMoved(x: 0, y: 0)
        model.send(initial)
        try await settle { adapter.suspendedInput != nil }
        for x in 1...50 { model.send(.pointerMoved(x: x, y: 1)) }
        let down = RemoteInput.pointerButton(button: 0, pressed: true, x: 50, y: 1)
        model.send(down)
        model.send(.pointerMoved(x: 51, y: 2)); model.send(.pointerMoved(x: 52, y: 2))
        let key = RemoteInput.key(keyCode: 0, characters: "a", pressed: true, modifiers: [])
        model.send(key); model.releaseRemoteInput()
        adapter.suspendedInput?.resume(returning: ()); adapter.suspendedInput = nil
        try await settle { adapter.inputs.last == .releaseAll }
        #expect(adapter.inputs == [initial, .pointerMoved(x: 50, y: 1), down, .pointerMoved(x: 52, y: 2), key, .releaseAll])
        model.disconnect()
    }

    @Test("Input overflow disables control and releases only after the in-flight write completes")
    func inputOverflowRelease() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio(), inputBufferCapacity: 2)
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected }
        model.setControlEnabled(true); adapter.suspendNextInput = true
        let down = RemoteInput.pointerButton(button: 0, pressed: true, x: 0, y: 0)
        model.send(down)
        try await settle { adapter.suspendedInput != nil }
        model.send(.modifiers([.shift])); model.send(.modifiers([]))
        model.send(.pointerButton(button: 0, pressed: false, x: 0, y: 0))
        #expect(!model.controlEnabled)
        #expect(adapter.inputs == [down])
        adapter.suspendedInput?.resume(returning: ()); adapter.suspendedInput = nil
        try await settle { adapter.inputs.last == .releaseAll }
        #expect(adapter.inputs == [down, .releaseAll])
        model.disconnect()
    }

    @Test("Selected monitor crops frames and translates input and cursor from a negative virtual origin")
    func monitorInputAndCursorCoordinates() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        let monitors = try RemoteControlCommands.monitors(from: Data("-2:-1:0:1|0:-1:2:1|".utf8))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                                            monitors: monitors, virtualLeft: -2, virtualTop: -1)))
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 2)))
        try await settle { model.displayedFrame != nil }
        model.selectMonitor(2); model.setControlEnabled(true)
        #expect(model.displayedFrame?.image.width == 2 && model.displayedFrame?.image.height == 2)
        model.send(.pointerMoved(x: 0, y: 1))
        try await settle { adapter.inputs.last == .pointerMoved(x: 2, y: 1) }
        adapter.events[0].yield(.cursor(.position(x: 1, y: 0)))
        adapter.events[0].yield(.cursor(.selection(hash: -17)))
        adapter.events[0].yield(.cursor(.selection(hash: -17)))
        try await settle { model.remoteCursor?.position == CGPoint(x: 1, y: 1)
            && adapter.commands.contains(where: { $0.payload == Data("4|||-17".utf8) }) }
        #expect(adapter.commands.filter { $0.payload == Data("4|||-17".utf8) }.count == 1)
        #expect(adapter.commands.first(where: { $0.payload == Data("4|||-17".utf8) })?.formatFlag == false)
        model.selectMonitor(0)
        #expect(model.remoteCursor?.position == CGPoint(x: 3, y: 1))
        model.setShowRemoteCursor(false)
        #expect(model.remoteCursor == nil)
        model.setCustomImageQuality(87)
        try await settle { adapter.commands.contains(where: { $0.payload == Data("31|||87".utf8) }) }
        #expect(adapter.commands.contains(where: { $0.payload == Data("32|||2".utf8) && !$0.formatFlag }))
        model.disconnect()
        #expect(model.frame == nil && model.displayedFrame == nil && model.remoteCursor == nil)
    }

    @Test("Double-click is offset for the selected monitor like other clicks")
    func doubleClickMonitorOffset() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        let monitors = try RemoteControlCommands.monitors(from: Data("-2:-1:0:1|0:-1:2:1|".utf8))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                                            monitors: monitors, virtualLeft: -2, virtualTop: -1)))
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 2)))
        try await settle { model.displayedFrame != nil }
        model.selectMonitor(2); model.setControlEnabled(true)
        model.send(.doubleClick(button: 0, x: 0, y: 1))
        try await settle { adapter.inputs.last == .doubleClick(button: 0, x: 2, y: 1) }
        model.disconnect()
    }

    @Test("Control returns after a screen refresh that still allows input")
    func controlRestoredAfterRefresh() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected && model.controlEnabled }
        // refreshScreen() suspends permission before the new initialization.
        adapter.events[0].yield(.inputPermissionChanged(false))
        try await settle { !model.controlEnabled }
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789",
                                                                        allowsRemoteInput: true)))
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.controlEnabled }
        model.send(.pointerMoved(x: 9, y: 9))
        try await settle { adapter.inputs.last == .pointerMoved(x: 9, y: 9) }
        model.disconnect()
    }

    @Test("A real host revocation is never auto-restored after the host allows input again")
    func controlRevocationStaysOff() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected && model.controlEnabled }
        adapter.events[0].yield(.inputPermissionChanged(false))
        try await settle { !model.controlEnabled }
        // The host re-allows input without a screen refresh: not a refresh, so the
        // explicit Control toggle stays off.
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.remoteInfo?.allowsRemoteInput == true }
        #expect(!model.controlEnabled)
        model.disconnect()
    }

    @Test("A refresh while control was already off does not turn it back on")
    func refreshDoesNotEnableControl() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected && model.controlEnabled }
        model.setControlEnabled(false)
        adapter.events[0].yield(.inputPermissionChanged(false))
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789",
                                                                        allowsRemoteInput: true)))
        adapter.events[0].yield(.inputPermissionChanged(true))
        try await settle { model.remoteInfo?.allowsRemoteInput == true }
        #expect(!model.controlEnabled)
        model.disconnect()
    }

    @Test("A peer without binary keyboard support surfaces a keyboard notice")
    func keyboardCapabilityNotice() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                                            keyboardSupported: false)))
        try await settle { model.phase == .connected }
        #expect(model.keyboardNotice != nil)
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789",
                                                                        allowsRemoteInput: true,
                                                                        keyboardSupported: true)))
        try await settle { model.keyboardNotice == nil }
        model.disconnect()
    }

    @Test("A monitor that does not fit the image shows all monitors with a visible notice")
    func monitorGeometryMismatchNotice() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        let monitors = try RemoteControlCommands.monitors(from: Data("0:0:2:1|2:0:4:1|".utf8))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                                            monitors: monitors)))
        adapter.events[0].yield(.frame(try makeFrame(width: 2, height: 1)))
        try await settle { model.displayedFrame != nil }
        // Monitor 2 starts at x = 2 in a 2-pixel-wide image, so its region cannot fit.
        model.selectMonitor(2)
        #expect(model.selectedMonitor == 2)
        #expect(model.monitorNotice != nil)
        #expect(model.displayedFrame?.image.width == 2) // full desktop, not a bogus crop
        model.setControlEnabled(true)
        model.send(.pointerMoved(x: 1, y: 0))
        try await settle { adapter.inputs.last == .pointerMoved(x: 1, y: 0) } // no monitor offset
        let status = AgentBridge.statusText(for: model, allowScreen: true, allowInput: true, allowConnect: false)
        #expect(status.contains("Monitor notice:"))
        // Once a frame big enough for the monitor arrives the notice clears.
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 1)))
        try await settle { model.monitorNotice == nil }
        #expect(model.displayedFrame?.image.width == 2)
        model.selectMonitor(0)
        #expect(model.monitorNotice == nil)
        model.disconnect()
    }

    @Test("An agent sends a named file from the send folder and can follow its progress")
    func agentSendsFile() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacViewer-agent-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("echo".utf8).write(to: folder.appendingPathComponent("kvdebug.cmd"))

        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        defaults.set(true, forKey: AgentBridge.enabledKey)
        defaults.set(false, forKey: AgentBridge.askFirstKey)
        let agents = AgentBridge(model: model, defaults: defaults, sendFolder: folder)
        let client = MCPClientInfo(name: "test", version: nil)
        func send(_ name: String) async -> MCPToolResult {
            await agents.callTool("send_file", arguments: ["name": .string(name)], client: client)
        }

        #expect(agents.allowFiles == false)
        #expect(await send("kvdebug.cmd") == .error(MCPToolGate.filesDenied))
        agents.allowFiles = true
        #expect(await send("kvdebug.cmd").isError) // not connected yet

        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected && model.tools.canTransferFiles }

        #expect(await send("../kvdebug.cmd").isError)
        #expect(adapter.sentFiles.isEmpty)

        let sent = await send("kvdebug.cmd")
        #expect(!sent.isError, "\(sent)")
        #expect(adapter.sentFiles.map(\.path) == [folder.appendingPathComponent("kvdebug.cmd").path])
        func chat() async -> String {
            await agents.callTool("read_chat", arguments: .object([]), client: client).content.first?["text"]?.stringValue ?? ""
        }
        #expect(await chat() == "Me: kvdebug.cmd [file: waiting for the other computer to accept]")
        model.tools.fileCompleted("file-1")
        #expect(await chat() == "Me: kvdebug.cmd [file: completed]")

        adapter.failNextFile = true
        #expect(await send("kvdebug.cmd").isError)
        model.disconnect()
    }

    @Test("An agent saves an offered file into the received folder")
    func agentSavesFile() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacViewer-agent-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        defaults.set(true, forKey: AgentBridge.enabledKey)
        defaults.set(false, forKey: AgentBridge.askFirstKey)
        let agents = AgentBridge(model: model, defaults: defaults, receivedFolder: folder)
        agents.allowFiles = true
        let client = MCPClientInfo(name: "test", version: nil)
        func save(_ arguments: JSONValue = .object([])) async -> MCPToolResult {
            await agents.callTool("save_file", arguments: arguments, client: client)
        }

        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected && model.tools.canTransferFiles }
        #expect(await save().isError) // nothing was offered

        adapter.events[0].yield(.fileOffer(transferID: "a", name: "kv.log", size: 3))
        adapter.events[0].yield(.fileOffer(transferID: "b", name: "../evil.txt", size: 3))
        try await settle { model.tools.transfers.count == 2 }
        #expect(await save().isError) // two offers: the name is needed
        #expect(await save(["name": "other.log"]).isError)
        #expect(adapter.acceptedFiles.isEmpty)

        adapter.onAccept = { id in model.tools.fileCompleted(id) }
        let saved = await save(["name": "kv.log"])
        #expect(!saved.isError, "\(saved)")
        #expect(saved.content.first?["text"]?.stringValue?.contains(folder.appendingPathComponent("kv.log").path) == true)

        // The remaining offer has a hostile name; it must still land inside the folder.
        #expect(await save().isError == false)
        #expect(adapter.acceptedFiles.map { $0.deletingLastPathComponent().path } == [folder.path, folder.path])
        model.disconnect()
    }

    @Test("Zoom returns the full-resolution region and leaves mouse coordinates alone")
    func agentZooms() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        defaults.set(true, forKey: AgentBridge.enabledKey)
        defaults.set(false, forKey: AgentBridge.askFirstKey)
        let agents = AgentBridge(model: model, defaults: defaults)
        let client = MCPClientInfo(name: "test", version: nil)
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        adapter.events[0].yield(.frame(try makeFrame(width: 640, height: 400)))
        try await settle { model.displayedFrame != nil }

        _ = await agents.callTool("screenshot", arguments: ["max_width": .int(320)], client: client)
        let zoomed = await agents.callTool("zoom", arguments: ["x": .int(10), "y": .int(20),
                                                               "width": .int(100), "height": .int(50)], client: client)
        #expect(!zoomed.isError, "\(zoomed)")
        let data = try #require(Data(base64Encoded: zoomed.content.first?["data"]?.stringValue ?? ""))
        let image = try #require(NSBitmapImageRep(data: data))
        #expect(image.pixelsWide == 200 && image.pixelsHigh == 100)
        let point = agents.remotePoint(x: 100, y: 50, for: client.sessionToken)
        #expect(point.x == 200 && point.y == 100)

        let outside = await agents.callTool("zoom", arguments: ["x": .int(400), "y": .int(0),
                                                                "width": .int(10), "height": .int(10)], client: client)
        #expect(outside.isError)
        model.disconnect()
    }

    @Test("An agent switches Control and clipboard sharing only when allowed, and Stop undoes the sharing")
    func agentSwitchesSessionOptions() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        defaults.set(true, forKey: AgentBridge.enabledKey)
        defaults.set(false, forKey: AgentBridge.askFirstKey)
        let agents = AgentBridge(model: model, defaults: defaults)
        let client = MCPClientInfo(name: "test", version: nil)
        func set(_ arguments: JSONValue) async -> MCPToolResult {
            await agents.callTool("set_session_options", arguments: arguments, client: client)
        }

        #expect(agents.allowSwitches == false)
        #expect(await set(["control": true]) == .error(MCPToolGate.switchDenied))
        agents.allowSwitches = true
        #expect(await set(["control": true]).isError) // not connected

        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true)))
        try await settle { model.phase == .connected && model.controlEnabled }
        #expect(await set(.object([])).isError) // nothing to change

        #expect(await set(["control": false]).isError == false)
        #expect(model.controlEnabled == false)
        #expect(await set(["control": true, "share_clipboard": true]).isError == false)
        #expect(model.controlEnabled && model.tools.clipboardEnabled)
        #expect(adapter.sharingRequests == [true])

        agents.stopAgents()
        try await settle { !model.tools.clipboardEnabled && !model.tools.isUpdatingClipboard }
        #expect(adapter.sharingRequests == [true, false])
        #expect(await set(["share_clipboard": true]) == .error(MCPToolGate.stoppedForSession))
        model.disconnect()
    }

    @Test("A view-only partner cannot be controlled, and sharing the user turned on survives Stop")
    func agentRespectsViewOnlyAndUserSharing() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        defaults.set(true, forKey: AgentBridge.enabledKey)
        defaults.set(false, forKey: AgentBridge.askFirstKey)
        defaults.set(true, forKey: AgentBridge.allowSwitchesKey)
        let agents = AgentBridge(model: model, defaults: defaults)
        let client = MCPClientInfo(name: "test", version: nil)
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: false)))
        try await settle { model.phase == .connected && model.tools.isActive }
        let refused = await agents.callTool("set_session_options", arguments: ["control": true], client: client)
        #expect(refused.isError && !model.controlEnabled)

        model.tools.setClipboardEnabled(true) // the user's own choice
        try await settle { model.tools.clipboardEnabled }
        _ = await agents.callTool("set_session_options", arguments: ["share_clipboard": true], client: client)
        agents.stopAgents()
        #expect(model.tools.clipboardEnabled && !model.tools.isUpdatingClipboard)
        model.disconnect()
    }

    @Test("Monitor choice is remembered per partner and restored only while it exists")
    func monitorSelectionPersistence() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        let monitors = try RemoteControlCommands.monitors(from: Data("0:0:2:1|2:0:4:1|".utf8))
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", monitors: monitors)))
        try await settle { model.phase == .connected }
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 1)))
        try await settle { model.displayedFrame != nil }
        model.selectMonitor(2)
        #expect(defaults.integer(forKey: ConnectionModel.selectedMonitorKey(for: "123456789")) == 2)
        model.disconnect()

        // The next connection to the same partner restores monitor 2.
        model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 2 }
        adapter.events[1].yield(.connected(RemoteSessionInfo(partnerID: "123456789", monitors: monitors)))
        try await settle { model.phase == .connected }
        #expect(model.selectedMonitor == 2)
        adapter.events[1].yield(.frame(try makeFrame(width: 4, height: 1)))
        try await settle { model.displayedFrame?.image.width == 2 }
        model.disconnect()

        // A stale saved index that no longer exists falls back to all monitors.
        defaults.set(9, forKey: ConnectionModel.selectedMonitorKey(for: "123456789"))
        model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 3 }
        adapter.events[2].yield(.connected(RemoteSessionInfo(partnerID: "123456789", monitors: monitors)))
        try await settle { model.phase == .connected }
        #expect(model.selectedMonitor == 0)
        model.disconnect()
    }

    @Test("A metadata-less screen refresh keeps the selected monitor")
    func monitorSelectionSurvivesMetadataLessRefresh() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        let monitors = try RemoteControlCommands.monitors(from: Data("0:0:2:1|2:0:4:1|".utf8))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", monitors: monitors)))
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 1)))
        try await settle { model.displayedFrame != nil }
        model.selectMonitor(2)
        // A re-init without part 8 is missing metadata, not proof of one monitor.
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.remoteInfo?.monitors.count == 2 }
        #expect(model.selectedMonitor == 2)
        #expect(model.displayedFrame?.image.width == 2)
        #expect(model.monitorNotice == nil)
        // A list that really no longer contains the monitor resets to all.
        let onlyFirst = try RemoteControlCommands.monitors(from: Data("0:0:2:1|".utf8))
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789", monitors: onlyFirst)))
        try await settle { model.selectedMonitor == 0 }
        model.disconnect()
    }

    @Test("Monitor menu rows include the virtual-desktop offset")
    func monitorMenuPositionSuffix() throws {
        let monitors = try RemoteControlCommands.monitors(from: Data("-1920:0:0:1080|0:0:2560:1440|".utf8))
        #expect(monitors[0].menuPositionSuffix == " · (-1920, 0)")
        #expect(monitors[1].menuPositionSuffix == " · (0, 0)")
    }

    @Test("Monitor cycling releases input, updates the crop and persists per partner")
    func monitorCyclingPersists() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        let monitors = try RemoteControlCommands.monitors(from: Data("0:0:2:1|2:0:4:1|".utf8))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                                            monitors: monitors)))
        adapter.events[0].yield(.frame(try makeFrame(width: 4, height: 1)))
        try await settle { model.displayedFrame != nil }
        model.setControlEnabled(true)
        #expect(model.selectedMonitor == 0)

        model.selectNextMonitor()
        #expect(model.selectedMonitor == 1)
        #expect(defaults.integer(forKey: ConnectionModel.selectedMonitorKey(for: "123456789")) == 1)
        try await settle { adapter.inputs.contains(.releaseAll) }
        model.selectNextMonitor()
        #expect(model.selectedMonitor == 2)
        #expect(model.displayedFrame?.image.width == 2) // crop follows the selection
        model.selectNextMonitor()
        #expect(model.selectedMonitor == 0)
        model.selectPreviousMonitor()
        #expect(model.selectedMonitor == 2)
        model.selectPreviousMonitor()
        #expect(model.selectedMonitor == 1)

        // A single monitor has nothing to cycle.
        adapter.events[0].yield(.screenGeometryChanged(RemoteSessionInfo(partnerID: "123456789",
                                                                        monitors: Array(monitors.prefix(1)))))
        try await settle { model.remoteInfo?.monitors.count == 1 }
        model.selectNextMonitor()
        #expect(model.selectedMonitor == 1) // unchanged; the model guards before cycling
        model.disconnect()
    }

    @Test("Remote cursor visibility defaults on and persists across model instances")
    func cursorVisibilityPersists() throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let first = ConnectionModel(adapter: ControlledAdapter(), defaults: defaults,
                                    credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        #expect(first.showRemoteCursor)
        first.setShowRemoteCursor(false)
        #expect(!first.showRemoteCursor)
        #expect(defaults.bool(forKey: ConnectionModel.showRemoteCursorKey) == false)

        let second = ConnectionModel(adapter: ControlledAdapter(), defaults: defaults,
                                     credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        #expect(!second.showRemoteCursor)
        second.setShowRemoteCursor(true)
        #expect(defaults.bool(forKey: ConnectionModel.showRemoteCursorKey))
    }

    @Test("Display scale persistence uses stable raw values")
    func displayScaleStorage() {
        #expect(RemoteDisplayScale.storageKey == "MacViewer.remoteDisplayScale")
        #expect(RemoteDisplayScale.fit.rawValue == "fit")
        #expect(RemoteDisplayScale.actualSize.rawValue == "actualSize")
        #expect(RemoteDisplayScale(rawValue: "fit") == .fit)
        #expect(RemoteDisplayScale(rawValue: "actualSize") == .actualSize)
        #expect(RemoteDisplayScale.fit.shortTitle == "Fit")
        #expect(RemoteDisplayScale.actualSize.shortTitle == "Actual")
    }

    @Test("A delayed audio enable cannot override a later disable, and PCM is gated by active playback")
    func audioRevisionAndPlayback() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let adapter = ControlledAdapter()
        let audio = ModelTestAudio()
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: ModelTestCredentials(), audioPlayer: audio)
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.computerAudio(Data([1, 0, 2, 0])))
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected }
        #expect(audio.received.isEmpty)
        adapter.suspendNextAudio = true
        model.setComputerAudioEnabled(true)
        try await settle { adapter.suspendedAudio != nil }
        model.setComputerAudioEnabled(false)
        #expect(!model.computerAudioEnabled && !audio.enabled)
        adapter.suspendedAudio?.resume(); adapter.suspendedAudio = nil
        try await settle { !model.isChangingAudio }
        #expect(adapter.audioRequests == [true, false])
        #expect(!audio.enableCalls.contains(true))
        model.setComputerAudioEnabled(true)
        try await settle { model.computerAudioEnabled }
        let pcm = Data([1, 0, 2, 0])
        adapter.events[0].yield(.computerAudio(pcm))
        try await settle { audio.received == [pcm] }
        model.disconnect()
        #expect(!audio.enabled && !model.computerAudioEnabled && !model.isChangingAudio)
    }

    @Test("A remembered audio choice turns computer audio on at the next connection")
    func rememberedAudioEnablesOnConnect() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set(true, forKey: ConnectionModel.computerAudioKey)
        let adapter = ControlledAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.computerAudioEnabled }
        #expect(adapter.audioRequests == [true])
        model.setComputerAudioEnabled(false)
        #expect(!defaults.bool(forKey: ConnectionModel.computerAudioKey))
        model.disconnect()
    }

    @Test("A failed audio enable forgets the saved choice, so the next connection does not retry it")
    func failedAudioForgetsChoice() async throws {
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set(true, forKey: ConnectionModel.computerAudioKey)
        let adapter = ControlledAdapter()
        adapter.failAudioEnable = true
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: ModelTestCredentials(), audioPlayer: ModelTestAudio())
        model.setComputerAudioEnabled(true) // Not connected: must not be saved or applied.
        model.partnerID = "123456789"; model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 1 }
        adapter.events[0].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected && !model.isChangingAudio && model.errorMessage != nil }
        #expect(!defaults.bool(forKey: ConnectionModel.computerAudioKey))
        model.disconnect()
        model.password = "PIN"; model.connect()
        try await settle { adapter.events.count == 2 }
        adapter.events[1].yield(.connected(RemoteSessionInfo(partnerID: "123456789")))
        try await settle { model.phase == .connected }
        #expect(adapter.audioRequests == [true, false])
        #expect(model.errorMessage == nil)
        model.disconnect()
    }

    @Test("Saved volumes snap to a picker option and are applied without waiting for audio")
    func audioVolumeLevels() async throws {
        #expect(RemoteAudioPlayer.volumeLevel(0) == 0.25)
        #expect(RemoteAudioPlayer.volumeLevel(0.3) == 0.25)
        #expect(RemoteAudioPlayer.volumeLevel(0.7) == 0.75)
        let defaults = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let player = RemoteAudioPlayer(defaults: defaults)
        #expect(player.volume == 1)
        defaults.set(0.5, forKey: RemoteAudioPlayer.volumeKey)
        try await settle { player.volume == 0.5 }
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "MacViewerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(suite, forKey: "testSuiteName")
        return defaults
    }

    private func defaultsSuite(_ defaults: UserDefaults) -> String {
        defaults.string(forKey: "testSuiteName")!
    }

    private func settle(until predicate: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if predicate() { return }
            await Task.yield()
        }
        try #require(predicate(), "Asynchronous model operation did not reach its expected state")
    }

    private func makeFrame(width: Int = 2, height: Int = 2) throws -> RemoteScreenFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return RemoteScreenFrame(image: try #require(context.makeImage()))
    }
}

@MainActor
private final class ControlledAdapter: MacViewerSessionAdapter {
    struct Request { let partnerID: String; let password: String }
    enum Failure: Error { case inputWrite, audio }

    var availability: SessionAvailability { .available }
    var requests: [Request] = []
    var events: [AsyncThrowingStream<RemoteSessionEvent, Error>.Continuation] = []
    var inputs: [RemoteInput] = []
    var disconnectCount = 0
    var suspendNextConnect = false
    var suspendedConnect: CheckedContinuation<Void, Never>?
    var suspendedCallReturned = false
    var failNextInput = false
    var suspendNextInput = false
    var suspendedInput: CheckedContinuation<Void, any Error>?
    var suspendedInputReturned = false
    var commands: [RemoteControlCommands.Message] = []
    var audioRequests: [Bool] = []
    var suspendNextAudio = false
    var failAudioEnable = false
    var suspendedAudio: CheckedContinuation<Void, Never>?

    func connect(partnerID: String, password: String) async throws -> AsyncThrowingStream<RemoteSessionEvent, Error> {
        requests.append(Request(partnerID: partnerID, password: password))
        let pair = AsyncThrowingStream<RemoteSessionEvent, Error>.makeStream()
        events.append(pair.continuation)
        if suspendNextConnect {
            suspendNextConnect = false
            await withCheckedContinuation { suspendedConnect = $0 }
            suspendedCallReturned = true
        }
        return pair.stream
    }

    func send(_ input: RemoteInput) async throws {
        inputs.append(input)
        if suspendNextInput {
            suspendNextInput = false
            defer { suspendedInputReturned = true }
            try await withCheckedThrowingContinuation { suspendedInput = $0 }
        }
        if failNextInput {
            failNextInput = false
            throw Failure.inputWrite
        }
    }

    func disconnect() { disconnectCount += 1 }

    var acceptedFiles: [URL] = []
    var onAccept: (@MainActor (String) -> Void)?
    func acceptFile(_ transferID: String, to destination: URL) async throws {
        acceptedFiles.append(destination)
        onAccept?(transferID)
    }
    var sharingRequests: [Bool] = []
    func setClipboardSharing(_ enabled: Bool) async throws { sharingRequests.append(enabled) }
    var sentFiles: [URL] = []
    var failNextFile = false
    func sendFile(_ url: URL) async throws -> String {
        if failNextFile {
            failNextFile = false
            throw Failure.inputWrite
        }
        sentFiles.append(url)
        return "file-\(sentFiles.count)"
    }

    func sendCommand(_ message: RemoteControlCommands.Message, requiresControl: Bool) async throws {
        commands.append(message)
    }

    func setComputerAudioEnabled(_ enabled: Bool) async throws {
        audioRequests.append(enabled)
        if enabled, failAudioEnable { throw Failure.audio }
        if suspendNextAudio {
            suspendNextAudio = false
            await withCheckedContinuation { suspendedAudio = $0 }
        }
    }

    func resumeSuspendedConnect() {
        suspendedConnect?.resume()
        suspendedConnect = nil
    }
}

@MainActor
private final class ModelTestCredentials: PartnerCredentialStore {
    var values: [String: String] = [:]
    var savedIDs: [String] = []
    func password(forID identifier: String) throws -> String? { values[identifier] }
    func store(password: String, forID identifier: String) throws {
        values[identifier] = password
        savedIDs.append(identifier)
    }
    func remove(forID identifier: String) throws { values.removeValue(forKey: identifier) }
    func removeAll() throws { values.removeAll() }
}

@MainActor
private final class ModelTestAudio: RemoteAudioPlayback {
    var onPlaybackError: ((Swift.Error) -> Void)?
    var enabled = false
    var received: [Data] = []
    var enableCalls: [Bool] = []
    func setEnabled(_ enabled: Bool) throws { self.enabled = enabled; enableCalls.append(enabled) }
    func play(_ pcm: Data) throws { received.append(pcm) }
    func stop() { enabled = false }
}
