import Foundation
import CoreGraphics
@main struct ModelTests {
    static func main() async throws {
        let ctx = CGContext(data:nil,width:400,height:400,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red:0,green:0,blue:1,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:400,height:400))
        ctx.setFillColor(red:1,green:1,blue:0,alpha:1)
        ctx.fillEllipse(in:CGRect(x:100,y:100,width:200,height:200))
        let finder = Observation(app:"Finder",title:"Documents",labels:["Back","Forward","Search"])
        let notes = Observation(app:"Notes",title:"All Notes",labels:["New Note","Show Folders","Search"])
        let request = "Bring up Notes and create a fresh note."
        let reddit = Observation(app:"Google Chrome",title:"Reddit - Dive into anything",url:"https://www.reddit.com/",labels:["Home","Popular","Open chat","Notifications"],controlCoords:[(80,150),(80,210),(820,45),(860,45)])
        let tests:[(Goal,Observation,String,String)] = [
            (Goal(request:request),finder,"open","Notes"),
            (Goal(request:request,history:["open Notes"]),notes,"click|key","1|cmd+n"),
            (Goal(request:"Which shape is in the middle and what color is it?"),Observation(app:"Preview",image:ctx.makeImage()),"answer","yellow"),
            (Goal(request:"Where can I turn off my microphone?"),Observation(app:"Meeting",labels:["Participants","Mute","Stop video"]),"point","2"),
            (Goal(request:"Look up beginner Swift tutorials on the web"),finder,"search","swift"),
            (Goal(request:"And what about Friday?",previous:["When is the Monday demo? Monday at 3."]),Observation(app:"Calendar",text:"Friday demo at 6 PM. Monday demo at 3 PM."),"answer","6"),
            (Goal(request:"Open my messages in Reddit"),reddit,"click|visit","3|reddit.com/chat")
        ]
        var failures = 0
        let selection = try await Planner.decide(Goal(request:"Press Option Shift Right Arrow once."),view:notes)
        if selection.action == "key", Shortcut.parse(selection.argument) == Shortcut.parse("alt+shift+right") {
            print("PASS on-device dynamic keyboard shortcut",selection)
        } else {
            print("FAIL on-device dynamic keyboard shortcut",selection)
            failures += 1
        }
        for (goal,view,kind,argument) in tests {
            let action = try await Planner.decide(goal,view:view)
            let raw = ["open","point","click","key"].contains(action.action)
            let pass = kind.split(separator:"|").contains(Substring(action.action)) && argument.split(separator:"|").contains{raw ? action.argument.lowercased() == $0.lowercased() : action.argument.lowercased().contains($0.lowercased())}
            print(pass ? "PASS":"FAIL",action)
            if !pass {failures += 1}
        }
        let redCtx = CGContext(data:nil,width:400,height:400,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        redCtx.setFillColor(red:1,green:1,blue:1,alpha:1)
        redCtx.fill(CGRect(x:0,y:0,width:400,height:400))
        redCtx.setFillColor(red:0.9,green:0.1,blue:0.1,alpha:1)
        redCtx.fillEllipse(in:CGRect(x:150,y:150,width:100,height:100))
        let visualTarget = Observation(app:"Google Chrome",title:"Demo",url:"https://example.com/",labels:[],image:redCtx.makeImage())
        let xyMove = try await Planner.decide(Goal(request:"Click the red circle in the center of the window"),view:visualTarget)
        if xyMove.action == "click_xy", let pt = NormalizedPoint.parse(xyMove.argument), (300...700).contains(pt.x), (300...700).contains(pt.y) {
            print("PASS", xyMove)
        } else {
            print("FAIL", xyMove)
            failures += 1
        }

        // v2.0 Pure AI `step_done` tests using real on-device Apple Intelligence (zero hardcoded site/route rules!)
        let aiChecks:[(String, String, Observation, String?, Bool)] = [
            ("Notes open complete", "Open Notes", notes, "Notes", true),
            ("Reddit Popular incomplete", "Open Chrome, navigate to Reddit and open my messages", Observation(app:"Google Chrome", title:"Popular - Reddit", url:"https://www.reddit.com/r/popular/", labels:["Home","Popular","Chat","Notifications"], text:"Trending posts on r/popular"), "Google Chrome", false),
            ("Google search incomplete", "Open Chrome, navigate to Reddit and open my messages", Observation(app:"Google Chrome", title:"reddit.com messages - Google Search", url:"https://www.google.com/search?q=reddit.com+messages", labels:["Search","Images","Videos"], text:"Google Search results for reddit.com messages"), "Google Chrome", false)
        ]
        for (label, goalText, obs, opened, expectDone) in aiChecks {
            let v = await TaskVerifier.verifyStepDone(task:goalText, summary:"Completed", observation:obs, provider:ModelConfig(backend:.apple), openedApp:opened)
            let ok = expectDone ? v.isVerified : v.isIncomplete
            print(ok ? "PASS" : "FAIL", "AI step_done [\(label)] ->", v)
            if !ok {failures += 1}
        }
        for phrase in ["Could you please help me with my", "Please open the Notes app"] {
            let decision = await SpeechIntent.classify(phrase)
            print("On-device speech classification",phrase,decision)
        }
        if failures > 0 {exit(1)}
    }
}
