import AVFoundation

enum ReplyPolicy {
    // Keep results available in the drawer even when routine acknowledgements
    // shouldn't reopen it or take the microphone away from the user.
    static func quietCompletion(request:String, response:String, badge:VerificationBadge?) -> Bool {
        guard badge == .executed || badge == .verified else {return false}
        let question = request.lowercased()
        let answer = response.lowercased()
        guard !Planner.isPureQuestion(request), !Planner.isLocateQuery(request),
              !question.contains("?"), !answer.contains("?"),
              !TaskVerifier.isIncompleteOrRefusalReply(response) else {return false}
        // Match result requests at word boundaries. "Open the report" and
        // "show the panel" must not be mistaken for "report back" or "how".
        let results = #"\b(?:tell me|let me know|show me|read|what|how|why|which|summari\w*|explain|describe|report back|compare|list|find|give me|answer|translate|transcribe|extract|respond|say|notify|confirm|calculate|count|return the)\b"#
        let issues = ["couldn’t","can't","can’t","could not","unable","uncertain","blocked",
                      "approval","permission","warning","failed","error","attention","not sure","please "]
        return question.range(of:results,options:.regularExpression) == nil && !issues.contains(where:answer.contains)
    }

    static func isFiller(_ words:String) -> Bool {
        let normalized = words.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
        return ["um","uh","umm","hmm","hm","uhh","er","ah","thanks","thank you","okay","ok"].contains(normalized)
    }
}

@MainActor extension Session {
    func speakReply(_ reply:String) {
        guard handsFree, !liveAudioActive, readReplies, !reply.isEmpty else {resumeVoice(); return}
        let utterance = AVSpeechUtterance(string:String(reply.prefix(420)))
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        let locale = Voice.activeLocaleIdentifier()
        utterance.voice = AVSpeechSynthesisVoice(language:locale) ?? AVSpeechSynthesisVoice(language:"en-US")
        run?.cancel()
        busy = true; speaking = true
        speaker.speak(utterance)
        let token = generation
        run = Task { [weak self] in
            // Wait up to 1.5s for cold TTS audio engines to report `isSpeaking == true`.
            let startLimit = ProcessInfo.processInfo.systemUptime + 1.5
            while !Task.isCancelled, let self, !self.speaker.isSpeaking, ProcessInfo.processInfo.systemUptime < startLimit {
                try? await Task.sleep(nanoseconds:60_000_000)
            }
            // Wait for speech to finish, bounded by a 30s watchdog in case audio route changes wedge AVSpeechSynthesizer.
            let endLimit = ProcessInfo.processInfo.systemUptime + 30.0
            while !Task.isCancelled, let self, self.speaker.isSpeaking, ProcessInfo.processInfo.systemUptime < endLimit {
                try? await Task.sleep(nanoseconds:100_000_000)
            }
            try? await Task.sleep(nanoseconds:320_000_000)
            guard let self, !Task.isCancelled, self.generation == token else {return}
            self.busy = false; self.speaking = false; self.resumeVoice()
        }
    }
}
