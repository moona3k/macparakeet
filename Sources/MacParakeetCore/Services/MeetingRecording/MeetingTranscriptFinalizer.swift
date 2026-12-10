import Foundation

struct MeetingTranscriptFinalizer {
    struct SourceTranscript: Sendable {
        let source: AudioSource
        let result: STTResult
        let startOffsetMs: Int
    }

    struct TrackDiarization: Sendable {
        let speakers: [SpeakerInfo]
        let segments: [SpeakerSegment]
        /// Keyed by the same source-prefixed ids as `speakers`, empty when the
        /// diarizer produced none.
        let speakerEmbeddings: [String: SpeakerEmbedding]
        /// Speech per speaker id, in milliseconds.
        let speechMsBySpeaker: [String: Int]

        init(
            speakers: [SpeakerInfo],
            segments: [SpeakerSegment],
            speakerEmbeddings: [String: SpeakerEmbedding] = [:],
            speechMsBySpeaker: [String: Int] = [:]
        ) {
            self.speakers = speakers
            self.segments = segments
            self.speakerEmbeddings = speakerEmbeddings
            self.speechMsBySpeaker = speechMsBySpeaker
        }
    }

    struct FinalizedTranscript: Sendable {
        let rawTranscript: String
        let words: [WordTimestamp]
        let speakers: [SpeakerInfo]
        let diarizationSegments: [DiarizationSegmentRecord]
        let durationMs: Int?
    }

    static func diarizationSource(for transcripts: [SourceTranscript]) -> AudioSource? {
        if let system = transcripts.first(where: { $0.source == .system }) {
            if !system.result.words.isEmpty { return .system }
            if !system.result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        }
        return transcripts.contains {
            $0.source == .microphone && !$0.result.words.isEmpty
        } ? .microphone : nil
    }

    static func finalize(
        sourceTranscripts: [SourceTranscript],
        systemDiarization: TrackDiarization? = nil,
        microphoneDiarization: TrackDiarization? = nil
    ) -> FinalizedTranscript {
        let normalized = sourceTranscripts.sorted { lhs, rhs in
            if lhs.startOffsetMs == rhs.startOffsetMs {
                return sourceOrder(lhs.source) < sourceOrder(rhs.source)
            }
            return lhs.startOffsetMs < rhs.startOffsetMs
        }

        let shiftedWordsBySource = Dictionary(uniqueKeysWithValues: normalized.map { sourceTranscript in
            (
                sourceTranscript.source,
                shiftedWords(
                    for: sourceTranscript.result,
                    source: sourceTranscript.source,
                    offsetMs: sourceTranscript.startOffsetMs
                )
            )
        })

        let systemWords = shiftedWordsBySource[.system] ?? []
        let sourceReconciliation = MeetingTranscriptSourceReconciler.reconcile(
            microphoneWords: shiftedWordsBySource[.microphone] ?? [],
            systemWords: systemWords
        )
        var microphoneWords = sourceReconciliation.microphoneWords
        var microphoneSpeakers: [SpeakerInfo] = []
        if let microphoneDiarization {
            let attributed = attributeWords(microphoneWords, segments: microphoneDiarization.segments)
            let activeIDs = Set(attributed.compactMap(\.speakerId))
            let speakers = microphoneDiarization.speakers.filter { activeIDs.contains($0.id) }
            // Keep Me when only one cluster owns any timed words. Unclaimed
            // words in a multi-voice recording stay unassigned.
            if speakers.count > 1 {
                microphoneWords = attributed
                microphoneSpeakers = speakers
            }
        }

        let finalizedSystemWords: [WordTimestamp]
        if let systemDiarization {
            finalizedSystemWords = attributeWords(
                systemWords, segments: systemDiarization.segments, fallback: AudioSource.system.rawValue)
        } else {
            finalizedSystemWords = systemWords
        }

        var mergedWords = microphoneWords + finalizedSystemWords

        mergedWords.sort {
            if $0.startMs == $1.startMs {
                return sourceOrder(id: $0.speakerId) < sourceOrder(id: $1.speakerId)
            }
            return $0.startMs < $1.startMs
        }

        let speakers = activeSpeakers(from: mergedWords, systemDiarization: systemDiarization) + microphoneSpeakers
        let diarizationSegments = buildDiarizationSegments(from: mergedWords)
        let rawTranscript = finalTranscriptText(
            from: normalized,
            mergedWords: mergedWords,
            forceMergedWordText: sourceReconciliation.removedMicrophoneWordCount > 0
        )

        return FinalizedTranscript(
            rawTranscript: rawTranscript,
            words: mergedWords,
            speakers: speakers,
            diarizationSegments: diarizationSegments,
            durationMs: mergedWords.map(\.endMs).max()
        )
    }

    /// Reuse file-transcript gap filling. Unclaimed system words keep
    /// their source ID so the roster can label them Unattributed (#1228).
    private static func attributeWords(
        _ words: [WordTimestamp],
        segments: [SpeakerSegment],
        fallback: String? = nil
    ) -> [WordTimestamp] {
        let unassigned = words.map { word in
            var word = word
            word.speakerId = nil
            return word
        }
        return SpeakerMerger.mergeWordTimestampsWithSpeakers(words: unassigned, segments: segments)
            .map { word in
                guard word.speakerId == nil, let fallback else { return word }
                var word = word
                word.speakerId = fallback
                return word
            }
    }

    private static func shiftedWords(
        for result: STTResult,
        source: AudioSource,
        offsetMs: Int
    ) -> [WordTimestamp] {
        result.words.map {
            WordTimestamp(
                word: $0.word,
                startMs: $0.startMs + offsetMs,
                endMs: $0.endMs + offsetMs,
                confidence: $0.confidence,
                speakerId: source.rawValue
            )
        }
    }

    private static func activeSpeakers(
        from words: [WordTimestamp],
        systemDiarization: TrackDiarization?
    ) -> [SpeakerInfo] {
        let activeIDs = Set(words.compactMap(\.speakerId))
        var speakers: [SpeakerInfo] = []

        if activeIDs.contains(AudioSource.microphone.rawValue) {
            speakers.append(SpeakerInfo(id: AudioSource.microphone.rawValue, label: AudioSource.microphone.displayLabel))
        }

        let clusters = systemDiarization?.speakers.filter { activeIDs.contains($0.id) } ?? []

        if activeIDs.contains(AudioSource.system.rawValue) {
            // Beside diarized clusters, the raw system id holds only words no
            // cluster claimed. "Others" would read as one more participant.
            let label = clusters.isEmpty
                ? AudioSource.system.displayLabel
                : SpeakerInfo.unattributedSystemLabel
            speakers.append(SpeakerInfo(id: AudioSource.system.rawValue, label: label))
        }

        speakers.append(contentsOf: clusters)

        return speakers
    }

    private static func buildDiarizationSegments(from words: [WordTimestamp]) -> [DiarizationSegmentRecord] {
        guard let firstIndex = words.firstIndex(where: { $0.speakerId != nil }),
            let firstSpeaker = words[firstIndex].speakerId
        else { return [] }
        let firstWord = words[firstIndex]

        var segments: [DiarizationSegmentRecord] = []
        var currentSpeaker = firstSpeaker
        var currentStart = firstWord.startMs
        var currentEnd = firstWord.endMs

        for word in words.dropFirst(firstIndex + 1) {
            guard let speakerId = word.speakerId else { continue }

            if speakerId == currentSpeaker, word.startMs - currentEnd <= 1500 {
                currentEnd = max(currentEnd, word.endMs)
            } else {
                segments.append(DiarizationSegmentRecord(
                    speakerId: currentSpeaker,
                    startMs: currentStart,
                    endMs: currentEnd
                ))
                currentSpeaker = speakerId
                currentStart = word.startMs
                currentEnd = word.endMs
            }
        }

        segments.append(DiarizationSegmentRecord(
            speakerId: currentSpeaker,
            startMs: currentStart,
            endMs: currentEnd
        ))
        return segments
    }

    private static func finalTranscriptText(
        from sourceTranscripts: [SourceTranscript],
        mergedWords: [WordTimestamp],
        forceMergedWordText: Bool = false
    ) -> String {
        if forceMergedWordText {
            return transcriptText(from: mergedWords)
        }

        let textualSourceTranscripts = sourceTranscripts.compactMap { sourceTranscript -> (source: AudioSource, text: String, hasWords: Bool)? in
            let text = sourceTranscript.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return (sourceTranscript.source, text, !sourceTranscript.result.words.isEmpty)
        }
        let nonEmptyTexts = textualSourceTranscripts.map(\.text)

        if nonEmptyTexts.count == 1 {
            return nonEmptyTexts[0]
        }

        if mergedWords.isEmpty {
            return nonEmptyTexts.joined(separator: "\n\n")
        }

        if let orderedSourceTexts = orderedSourceTextsIfContiguous(
            from: textualSourceTranscripts,
            mergedWords: mergedWords
        ) {
            return orderedSourceTexts.joined(separator: " ")
        }

        return transcriptText(from: mergedWords)
    }

    private static func transcriptText(from words: [WordTimestamp]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(words.count)

        for word in words {
            let token = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }

            if parts.isEmpty || shouldAttachWithoutLeadingSpace(token) {
                parts.append(token)
            } else {
                parts.append(" \(token)")
            }
        }

        return parts.joined()
    }

    private static func shouldAttachWithoutLeadingSpace(_ token: String) -> Bool {
        guard let first = token.first else { return false }
        return ",.!?;:%)]}".contains(first)
    }

    private static func sourceOrder(_ source: AudioSource) -> Int {
        switch source {
        case .microphone:
            return 0
        case .system:
            return 1
        }
    }

    private static func sourceOrder(id: String?) -> Int {
        switch id {
        case AudioSource.microphone.rawValue:
            return 0
        case let value? where value.hasPrefix("\(AudioSource.microphone.rawValue):"):
            return 0
        case AudioSource.system.rawValue:
            return 1
        case let value? where value.hasPrefix("\(AudioSource.system.rawValue):"):
            return 2
        default:
            return 3
        }
    }

    private static func orderedSourceTextsIfContiguous(
        from sourceTranscripts: [(source: AudioSource, text: String, hasWords: Bool)],
        mergedWords: [WordTimestamp]
    ) -> [String]? {
        let runSources = contiguousSources(from: mergedWords)
        guard !runSources.isEmpty else { return nil }
        guard Set(runSources).count == runSources.count else { return nil }
        let timedTextSources = sourceTranscripts.filter(\.hasWords).map(\.source)
        guard runSources == timedTextSources else { return nil }

        var orderedTexts: [String] = []
        orderedTexts.reserveCapacity(sourceTranscripts.count)
        for sourceTranscript in sourceTranscripts {
            guard !sourceTranscript.text.isEmpty else { return nil }
            orderedTexts.append(sourceTranscript.text)
        }
        return orderedTexts
    }

    private static func contiguousSources(from words: [WordTimestamp]) -> [AudioSource] {
        var sources: [AudioSource] = []
        var lastSource: AudioSource?

        for word in words {
            guard let source = source(for: word.speakerId) else { continue }
            guard source != lastSource else { continue }
            sources.append(source)
            lastSource = source
        }

        return sources
    }

    private static func source(for speakerID: String?) -> AudioSource? {
        switch speakerID {
        case AudioSource.microphone.rawValue:
            return .microphone
        case let value? where value.hasPrefix("\(AudioSource.microphone.rawValue):"):
            return .microphone
        case AudioSource.system.rawValue:
            return .system
        case let value? where value.hasPrefix("\(AudioSource.system.rawValue):"):
            return .system
        default:
            return nil
        }
    }
}
