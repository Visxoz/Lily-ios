import YTMCore

extension PlayerController {
    var guestAddedSong: Bool {
        guard let index = queue.currentIndex else { return false }
        return queue.entries[index].jamOrigin != nil
    }

    func isJamSelection(_ id: String) -> Bool {
        if jamGuest != nil { return true }
        guard let index = queue.currentIndex else { return false }
        if queue.entries[index].item.id == id, guestAddedSong { return true }
        guard let next = queue.nextIndex(user: false, repeat: repeatMode) else { return false }
        return queue.entries[next].item.id == id && queue.entries[next].jamOrigin != nil
    }

    public func decideJamRequest(_ slot: UInt8, approve: Bool) {
        guard let link = jamLink, jam?.isHost == true, jam?.status == .connected,
              let member = jam?.pending.first(where: { $0.slot == slot }) else { return }
        jam?.pending.removeAll { $0.slot == slot }
        if approve && link.room.approve(slot) {
            jam?.away.append(member)
            commandJam { await $0.approve(slot) }
        } else {
            commandJam { await $0.deny(slot) }
        }
    }

    public func removeJamGuest(_ slot: UInt8) {
        guard slot != 0, jam?.isHost == true, let link = jamLink else { return }
        commandJam { await $0.remove(slot) }
        depart(slot, link: link, away: false)
    }

    public func setJamLocked(_ locked: Bool) {
        guard jam?.isHost == true, jam?.status == .connected else { return }
        jam?.locked = locked
        if locked { jam?.pending.removeAll() }
        commandJam { await $0.lock(locked) }
    }

    public func setJamPermission(_ permission: JamPermissions, allowed: Bool) {
        guard jam?.isHost == true, jam?.status == .connected else { return }
        if allowed {
            jam?.permissions.insert(permission)
        } else {
            jam?.permissions.remove(permission)
            if permission == .add, let link = jamLink {
                for task in link.lookups.values { task.cancel() }
                link.lookups.removeAll()
                link.additions.removeAll()
            }
        }
        sendRoster()
        if permission == .hostOnly, let link = jamLink, (jam?.members.count ?? 0) > 1 { publishNow(link) }
    }

    func handleJamHost(_ event: JamEvent, link: JamLink) {
        switch event {
        case .hosting(let invite):
            let first = jam?.invite == nil
            jam?.status = .connected
            jam?.invite = invite
            if first {
                clearLoopState()
                audio.setLoop(nil)
                dropQueuedNext()
                audio.skipSilence = false
                applySpeed()
                prefetchSung()
            }
        case .knock(let member):
            guard jam?.pending.contains(member) == false else { return }
            jam?.pending.append(member)
        case .joined(let member):
            guard link.room.connected(member.slot, true) else { return }
            jam?.away.removeAll { $0.slot == member.slot }
            if jam?.members.contains(member) == false { jam?.members.append(member) }
            sendRoster()
            publishNow(link, to: member.slot)
        case .away(let slot): depart(slot, link: link, away: true)
        case .left(let slot): depart(slot, link: link, away: false)
        case .locked(let on): jam?.locked = on
        case .message(.request(let entry, let action), let slot):
            handleRequest(action, from: slot, against: entry, link: link)
        default: break
        }
    }

    private func depart(_ slot: UInt8, link: JamLink, away: Bool) {
        link.lookups.removeValue(forKey: slot)?.cancel()
        link.additions[slot] = nil
        let member = jam?.members.first { $0.slot == slot }
        if away {
            guard link.room.connected(slot, false) else { return }
            if let member { jam?.away.append(member) }
        } else {
            link.room.remove(slot)
            jam?.away.removeAll { $0.slot == slot }
            jam?.pending.removeAll { $0.slot == slot }
        }
        if member != nil {
            jam?.members.removeAll { $0.slot == slot }
            sendRoster()
        }
    }

    private func sendRoster(to slot: UInt8? = nil) {
        guard let jam, jam.members.count > 1 else { return }
        sendJam(.roster(members: jam.members, permissions: jam.permissions), to: slot)
    }

    private func handleRequest(_ action: JamAction, from slot: UInt8, against entry: UInt32, link: JamLink) {
        guard let jam, jam.status == .connected, link.room.allows(slot) else { return }
        let current = queue.currentIndex.flatMap { UInt32(exactly: queue.entries[$0].id) }
        var allowed = jam.permissions
        if link.requiresLocalResume { allowed.remove(.control) }
        let now = JamClock.ticks
        if let reason = link.room.check(action, from: slot, against: entry, current: current, permissions: allowed, at: now) {
            return sendJam(.refused(reason), to: slot)
        }
        link.applyingGuestControl = true
        defer { link.applyingGuestControl = false }
        switch action {
        case .play: setPaused(false)
        case .pause: setPaused(true)
        case .next:
            // A radio still loading could start playing after an unplug or a change of permissions
            guard queue.nextIndex(user: true, repeat: repeatMode) != nil else {
                return sendJam(.refused(.unavailable), to: slot)
            }
            guard takeJamChange(\.songs, from: slot, at: now, link: link) else { return }
            next()
        case .previous:
            guard takeJamChange(\.songs, from: slot, at: now, link: link) else { return }
            previous()
        case .seek(let ms):
            let target = Double(ms) / 1_000
            // One this near the end is a way to skip songs. With no length yet, anywhere could be near it.
            let skipped = segments.reduce(0) { $0 + max(0, $1.end - max($1.start, target)) }
            if playback.duration - target - skipped < 6 {
                guard takeJamChange(\.songs, from: slot, at: now, link: link) else { return }
            }
            seek(to: target)
        case .jump(let target):
            guard let index = queue.entries.firstIndex(where: { UInt32(exactly: $0.id) == target }) else {
                return sendJam(.refused(.stale), to: slot)
            }
            guard takeJamChange(\.songs, from: slot, at: now, link: link) else { return }
            jump(to: index)
        case .resync:
            sendRoster(to: slot)
            publishNow(link, to: slot)
        case .add(let id, let next):
            if let reason = link.room.refusal(for: id, from: slot, queue: queue) {
                return sendJam(.refused(reason), to: slot)
            }
            let pending = link.additions[slot] ?? []
            guard pending.count < JamRoom.songsPerGuest else { return sendJam(.refused(.limit), to: slot) }
            guard !pending.contains(where: { $0.id == id }) else { return sendJam(.refused(.duplicate), to: slot) }
            link.additions[slot, default: []].append((id, next))
            if pending.isEmpty { lookUpAddition(from: slot, link: link) }
        case .move(let target, let anchor):
            guard let from = remainingIndex(of: target), let after = remainingIndex(of: anchor),
                  from != queue.currentIndex, from != after else { return sendJam(.refused(.stale), to: slot) }
            // Already there
            guard from != after + 1 else { return }
            guard takeJamChange(\.edits, from: slot, at: now, link: link) else { return }
            moveQueue(fromOffsets: [from], toOffset: after + 1)
        case .remove(let target):
            guard let index = remainingIndex(of: target), index != queue.currentIndex else {
                return sendJam(.refused(.stale), to: slot)
            }
            guard takeJamChange(\.edits, from: slot, at: now, link: link) else { return }
            removeEntries { UInt32(exactly: $0.id) == target }
        }
    }

    /// Refuses the request when it can't
    private func takeJamChange(_ kind: WritableKeyPath<JamRoom.Changes, JamMinute>, from slot: UInt8, at now: Int64, link: JamLink) -> Bool {
        if link.room.take(kind, from: slot, at: now) { return true }
        sendJam(.refused(.limit), to: slot)
        return false
    }

    /// From the current song on, as the queue can have changed since the window a guest saw
    private func remainingIndex(of id: UInt32) -> Int? {
        guard let current = queue.currentIndex else { return nil }
        return queue.entries[current...].firstIndex { UInt32(exactly: $0.id) == id }
    }

    /// One lookup per guest at a time so a slow answer can't reorder their songs
    private func lookUpAddition(from slot: UInt8, link: JamLink) {
        guard let request = link.additions[slot]?.first else { return }
        link.lookups[slot] = Task { [weak self, weak link, music, settings] in
            let track = try? await Self.checkedJamTrack(request.id, music: music, settings: settings)
            guard let self, let link, !Task.isCancelled, jamLink === link,
                  link.room.allows(slot), jam?.permissions.contains(.add) == true,
                  link.additions[slot]?.first?.id == request.id else { return }
            link.lookups[slot] = nil
            link.additions[slot]?.removeFirst()
            defer { lookUpAddition(from: slot, link: link) }
            guard let track else { return sendJam(.refused(.unavailable), to: slot) }
            if let reason = link.room.refusal(for: request.id, from: slot, queue: queue) {
                return sendJam(.refused(reason), to: slot)
            }
            let empty = queue.isEmpty
            queue.enqueue([track], next: request.next, from: link.room.origin(slot))
            if empty {
                // Adding a song never gives a guest permission to start the host's audio
                current = track
                duration = track.seconds
                playback.duration = duration
                playback.heldPosition = 0
                nowPlaying?.show(track, duration: duration, animatedArt: animatedArt, fetching: false)
                publishPlayback(at: 0)
            }
            queueEdited()
        }
    }

    func publishJam(at position: Double) {
        guard jam?.status == .connected, let link = jamLink, (jam?.members.count ?? 0) > 1,
              let now = link.session.relayNowMs else { return }
        link.publishing.schedule { [weak self, weak link] in
            guard let self, let link, jamLink === link else { return }
            publishNow(link, position: position, at: now)
        }
    }

    private func publishNow(_ link: JamLink, position: Double? = nil, at time: Int64? = nil, to slot: UInt8? = nil) {
        guard jam?.status == .connected, let now = time ?? link.session.relayNowMs else { return }
        if slot != nil { link.publishing.cancel() }
        let start = queue.currentIndex ?? queue.count
        // Guests move on to the next entry by themselves, so leave it out when this phone won't
        let staying = repeatMode == .one || sleepTimer == .endOfSong
        let hostOnly = jam?.permissions.contains(.hostOnly) == true
        let entries = queue.entries[start...].prefix(staying ? 1 : JamMessage.queueLimit).compactMap { entry -> JamEntry? in
            guard let key = UInt32(exactly: entry.id) else { return nil }
            let track = entry.item
            let privateFile = entry.jamOrigin == nil && files.has(track.id)
            let shared = track.seedsRadio && !privateFile && track.id.isYouTubeVideoID
            return JamEntry(
                entryID: key, videoID: shared && !hostOnly ? track.id : "", remoteID: shared && hostOnly ? track.id : "",
                title: shared ? track.title : "",
                artist: shared ? track.artistNames : "", durationS: shared ? UInt32(clamping: min(86_400, track.duration ?? 0)) : 0,
                isVideo: shared && track.isVideo, addedBySlot: link.room.credit(entry)
            )
        }
        // Someone joining now needn't learn which songs played before they arrived
        let changed = link.room.update(entries, fresh: slot != nil)
        if changed || slot != nil {
            sendJam(.queue(rev: link.room.revision, entries: link.room.window), to: changed ? nil : slot)
        }
        let seconds = position ?? currentTime
        let ms = UInt32(exactly: (min(86_400, max(0, seconds)) * 1_000).rounded()) ?? 0
        let state = JamState(queueRev: link.room.revision, entryID: entries.first?.entryID ?? 0, positionMs: ms, atRelayMs: now, playing: !entries.isEmpty && isAdvancing)
        if link.room.changed(state) {
            sendJam(.state(state))
        } else if let slot {
            sendJam(.state(state), to: slot)
        }
    }
}
