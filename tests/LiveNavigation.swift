import Foundation
import AppKit
@MainActor final class SpeechFixture:SpeechSource {
    var callback:((VoiceResult)->Void)?
    func start(update:@escaping(String)->Void, finished:@escaping(VoiceResult)->Void) async {callback=finished}
    func stop(){callback=nil}
}
@main struct Navigation {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let fake = SpeechFixture()
        let s = Session(source:fake)
        s.decide = {_,_ in fatalError("Unexpected AI request")}
        s.microphone()
        for _ in 0..<50 where fake.callback == nil {try await Task.sleep(nanoseconds:20_000_000)}
        precondition(fake.callback != nil)
        let start = ProcessInfo.processInfo.systemUptime
        fake.callback?(.words(" Open Google chrome and open wikipedia in a new tab "))
        for _ in 0..<1000 where s.busy {try await Task.sleep(nanoseconds:5_000_000)}
        let elapsed = (ProcessInfo.processInfo.systemUptime-start)*1000
        print("Delivery returned after \(elapsed) ms",s.status)
        precondition(!s.busy && s.target?.bundleIdentifier == "com.google.Chrome" && s.status.contains("wikipedia.org"))
        for _ in 0..<25 where fake.callback == nil {try await Task.sleep(nanoseconds:20_000_000)}
        precondition(fake.callback != nil && s.handsFree)
        print("Listening again", (ProcessInfo.processInfo.systemUptime-start)*1000, "ms after transcript.")
        s.stop()
    }
}
