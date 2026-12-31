import AVFoundation

extension PlaybackEngine {
    /// For after a media services reset, when the old graph no longer reaches the device. Drops anything playing; the
    /// mute, sound settings and speed carry over.
    func rebuildGraph() {
        clear()
        replaceGraph()
    }

    func replaceGraph() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        let old = graph
        old.engine.stop()
        graph = makeGraph()
        graph.adoptSettings(of: old)
        observeOutputChanges()
    }

    /// A device change stops the engine, so it reconnects at the new format and carries on.
    func observeOutputChanges() {
        guard observers.isEmpty else { return }
        observers = [
            NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: graph.engine, queue: nil
            ) { [weak self] _ in
                self?.send { $0.outputChanged() }
            },
        ]
        #if os(iOS)
        // Straight to the engine's queue, not through the main actor's, so the pause lands before, or close
        // behind, a device change restarting the sound on the speaker.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: nil
        ) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason == .oldDeviceUnavailable else { return }
            self?.send { $0.unplugged() }
        })
        #endif
    }

    /// Ahead of the controller, whose own pause still follows with the toast.
    func unplugged() {
        guard pauseOnUnplug, !paused, heard != nil else { return }
        pause()
        // Silent at once, as the pause's fade would play through the speaker
        graph.resetSound(dropping: true)
    }

    private func outputChanged() {
        graph.connectOutput()
        guard heard != nil else { return }
        seek(to: clock.position(), session: session)
    }

    func cancelIdleStop() {
        idleStop?.cancel()
        idleStop = nil
    }

    func stopOutputWhenIdle(after delay: DispatchTimeInterval? = nil) {
        cancelIdleStop()
        guard graph.engine.isRunning else {
            if heard == nil { releaseIdleModels() }
            return
        }
        // A fresh schedule cancels this at source so a quick skip leaves no wake behind
        let timer = DispatchSource.makeTimerSource(queue: queue)
        idleStop = timer
        let pauseToken = pauseToken
        timer.setEventHandler { [weak self] in
            self?.assumeIsolated { engine in
                engine.cancelIdleStop()
                guard engine.heard == nil || (engine.paused && engine.pauseToken == pauseToken) else { return }
                engine.stopOutput()
                if engine.heard == nil { engine.releaseIdleModels() }
            }
        }
        let now = DispatchTime.now()
        let deadline = now + (delay ?? Self.idleAfter)
        timer.schedule(deadline: deadline, leeway: deadline >= now + .seconds(5) ? .seconds(1) : .milliseconds(20))
        timer.activate()
    }

    private func releaseIdleModels() {
        guard beatTracker != nil || singingReader != nil else { return }
        let stoppedAt = ContinuousClock.now
        let (tracker, reader) = (beatTracker, singingReader)
        Task.detached(priority: .utility) {
            if let tracker { await tracker.evict(ifIdleSince: stoppedAt) }
            if let reader { await reader.evict(ifIdleSince: stoppedAt) }
        }
    }

    /// The stop reports the whole schedule as played, so its completions are ignored.
    func stopOutput(unlessInterrupted: Bool = false) {
        generation += 1
        playerRunning = false
        clock.hold()
        bufferPool.removeAll()
        // iOS wakes the app after a call only for an output it stopped itself
        if !unlessInterrupted || graph.engine.isRunning { graph.engine.stop() }
    }
}
