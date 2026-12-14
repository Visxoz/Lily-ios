extension ReplayStats {
    private struct EraRun {
        var startMonth: Int
        var endMonth: Int
        var minutes: Int
        var artistKey: String?
        var artistName: String?

        var monthCount: Int { endMonth - startMonth + 1 }
        var isAnchoredArtist: Bool { artistKey != nil && monthCount >= 2 }
    }

    static func buildEras(
        monthArcs: [ReplayYearStory.MonthArc],
        busiestMonthIndex: Int?
    ) -> [ReplayYearStory.ListeningEra] {
        var runs: [EraRun] = []
        var activeMinutes: [Int] = []

        // Silent months are never covered and always break contiguity
        for arc in monthArcs where arc.minutes > 0 {
            activeMinutes.append(arc.minutes)
            let artistKey = arc.dominantArtistKey

            if let last = runs.last, last.endMonth + 1 == arc.month, last.artistKey == artistKey {
                runs[runs.count - 1].endMonth = arc.month
                runs[runs.count - 1].minutes += arc.minutes
            } else {
                runs.append(
                    EraRun(
                        startMonth: arc.month,
                        endMonth: arc.month,
                        minutes: arc.minutes,
                        artistKey: artistKey,
                        artistName: arc.dominantArtist
                    )
                )
            }
        }

        guard !runs.isEmpty else { return [] }

        let sortedActive = activeMinutes.sorted()
        let median: Double
        if sortedActive.count.isMultiple(of: 2) {
            let mid = sortedActive.count / 2
            median = Double(sortedActive[mid - 1] + sortedActive[mid]) / 2.0
        } else {
            median = Double(sortedActive[sortedActive.count / 2])
        }

        if runs.count > 4 {
            // Keep multi-month artist runs anchored while coalescing contiguous 1-month runs into phases
            var coalesced: [EraRun] = []
            for run in runs {
                if let last = coalesced.last,
                   last.endMonth + 1 == run.startMonth,
                   !last.isAnchoredArtist,
                   !run.isAnchoredArtist {
                    coalesced[coalesced.count - 1] = mergedRun(last, run)
                } else {
                    coalesced.append(run)
                }
            }
            runs = coalesced
        }

        while runs.count > 4 {
            // Merge the lowest-minutes contiguous pair so silent months stay untouched
            var bestPairIndex: Int?
            var bestPairMinutes = Int.max
            for index in 0..<(runs.count - 1) where runs[index].endMonth + 1 == runs[index + 1].startMonth {
                let combined = runs[index].minutes + runs[index + 1].minutes
                if combined < bestPairMinutes {
                    bestPairMinutes = combined
                    bestPairIndex = index
                }
            }
            if let pairIndex = bestPairIndex {
                let combined = mergedRun(runs[pairIndex], runs[pairIndex + 1])
                runs.replaceSubrange(pairIndex...(pairIndex + 1), with: [combined])
            } else {
                // Five or more isolated islands separated by silent months, so keep the four strongest in chronological order
                runs = runs.sorted { $0.minutes != $1.minutes ? $0.minutes > $1.minutes : $0.startMonth < $1.startMonth }
                    .prefix(4)
                    .sorted { $0.startMonth < $1.startMonth }
                break
            }
        }

        return runs.enumerated().map { index, run in
            let kind: ReplayYearStory.ListeningEra.Kind
            if let artistName = run.artistName, run.artistKey != nil {
                kind = .artist(artistName)
            } else {
                kind = classifyEraPhase(run: run, busiestMonthIndex: busiestMonthIndex, median: median)
            }
            return ReplayYearStory.ListeningEra(
                id: index,
                startMonth: run.startMonth,
                endMonth: run.endMonth,
                kind: kind
            )
        }
    }

    private static func mergedRun(_ first: EraRun, _ second: EraRun) -> EraRun {
        EraRun(
            startMonth: first.startMonth,
            endMonth: second.endMonth,
            minutes: first.minutes + second.minutes,
            artistKey: nil,
            artistName: nil
        )
    }

    private static func classifyEraPhase(
        run: EraRun,
        busiestMonthIndex: Int?,
        median: Double
    ) -> ReplayYearStory.ListeningEra.Kind {
        if let peak = busiestMonthIndex, (run.startMonth...run.endMonth).contains(peak + 1) {
            return .peakSeason
        }
        let average = Double(run.minutes) / Double(max(1, run.monthCount))
        if median > 0, average >= 1.25 * median { return .heavyRotation }
        if median > 0, average <= 0.70 * median { return .chillPhase }
        return .exploration
    }
}
