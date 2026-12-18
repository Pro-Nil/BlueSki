import Foundation
import AppKit

@main struct BridgeTests {
    @MainActor static func main() async throws {
        let open = ModelConfig(backend:.openAI,model:"test-model",secret:"synthetic")
        let local = ModelConfig(backend:.local,model:"local-test",secret:"never-forward")
        let gemini = ModelConfig(backend:.gemini,model:"gemini-2.5-flash",secret:"gem-synthetic")
        let router = ModelConfig(backend:.openRouter,model:"google/gemini-2.5-flash",secret:"or-synthetic")
        let allowed = ["answer","click","type","key"]
        for config in [open,local,gemini,router] {
            let req = try config.payload(system:"system",context:"demo",actions:allowed,image:nil)
            let json = try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
            let reply:[String:Any]
            let batchText = #"{"note":"Searching","steps":[{"action":"click","argument":"2"},{"action":"type","argument":"hello"},{"action":"key","argument":"enter"}]}"#
            let singleText = #"{"action":"answer","argument":"It works"}"#
            switch config.backend {
            case .openAI:
                precondition(json["model"] as? String == config.model)
                precondition(req.url!.absoluteString == "https://api.openai.com/v1/responses")
                precondition(req.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic")
                precondition(json["store"] as? Bool == false)
                reply = ["output":[["type":"message","content":[["type":"output_text","text":singleText]]]]]
                let batchReply:[String:Any] = ["output":[["type":"message","content":[["type":"output_text","text":batchText]]]]]
                let batch = try config.parseBatch(batchReply, actions:allowed)
                precondition(batch.steps.count == 3 && batch.note == "Searching")
            case .gemini:
                precondition(req.url!.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
                precondition(req.value(forHTTPHeaderField:"x-goog-api-key") == "gem-synthetic")
                precondition(req.value(forHTTPHeaderField:"Authorization") == nil)
                reply = ["candidates":[["content":["parts":[["text":singleText]]]]]]
                let batchReply:[String:Any] = ["candidates":[["content":["parts":[["text":batchText]]]]]]
                let batch = try config.parseBatch(batchReply, actions:allowed)
                precondition(batch.steps.count == 3 && batch.steps[2] == Decision(action:"key",argument:"enter"))
            case .openRouter:
                precondition(json["model"] as? String == config.model)
                precondition(req.url!.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
                precondition(req.value(forHTTPHeaderField:"Authorization") == "Bearer or-synthetic")
                reply = ["choices":[["message":["content":singleText]]]]
            default:
                precondition(json["model"] as? String == config.model)
                precondition(req.url!.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
                precondition(req.value(forHTTPHeaderField:"Authorization") == nil)
                reply = ["choices":[["message":["content":singleText]]]]
            }
            let decision = try config.parse(reply,actions:allowed)
            precondition(decision == Decision(action:"answer",argument:"It works"))
            precondition((try? config.parse(reply,actions:["open"])) == nil)
        }
        // Fenced markdown batch JSON extraction (as CLIs sometimes emit)
        let fenced = "```json\n{\"note\":\"Clicking chat\",\"steps\":[{\"action\":\"click\",\"argument\":\"3\"}]}\n```"
        let parsedFenced = try ModelConfig.parseBatch(text:fenced, actions:["click","answer"])
        precondition(parsedFenced.steps == [Decision(action:"click",argument:"3")] && parsedFenced.note == "Clicking chat")
        // Set-of-Mark image annotation smoke check
        let somCtx = CGContext(data:nil,width:400,height:300,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        somCtx.setFillColor(red:0.1,green:0.1,blue:0.1,alpha:1)
        somCtx.fill(CGRect(x:0,y:0,width:400,height:300))
        let annotated = WindowReader.annotate(somCtx.makeImage()!, marks:[MarkBox(index:1,minX:100,minY:100,width:120,height:50)], showGrid:true)
        precondition(annotated.width == 400 && annotated.height == 300)
        precondition(WindowReader.jpegData(annotated) != nil)
        let tmp = URL(fileURLWithPath:"/tmp/blue-"+UUID().uuidString.prefix(8))
        let server = AgentSocket(home:tmp.path)
        defer {server.stop();try? FileManager.default.removeItem(at:tmp)}
        var seen = 0
        try server.start { channel in
            seen += 1
            precondition(channel.connected)
            precondition(channel.request.client == "IntegrationTest")
            precondition(channel.request.description != nil)
            if seen == 1 {
                precondition(channel.request.tool == "blueski_type" && channel.request.value == "hello then click")
                channel.finish("Declined or expired.")
            } else if seen == 2 {
                precondition(channel.request.tool == "blueski_type" && channel.request.value == "hello then click")
                channel.finish("Approved synthetic value",ok:true)
            } else if seen == 3 {
                precondition(channel.request.tool == "blueski_click_xy" && channel.request.value == "820,65,left,2")
                channel.finish("Clicked (820,65)",ok:true)
            } else if seen == 4 {
                precondition(channel.request.tool == "blueski_visit" && channel.request.value == "Google Chrome|https://www.reddit.com/chat/")
                channel.finish("Opened https://www.reddit.com/chat/",ok:true)
            } else if seen == 6 {
                precondition(channel.request.tool == "blueski_point" && channel.request.value == "0,1000")
                channel.finish("Pointed",ok:true)
            } else if seen == 7 {
                precondition(channel.request.tool == "blueski_wait_for_change" && channel.request.value.isEmpty)
                channel.finish("No change",ok:true)
            } else if seen == 8 {
                precondition(channel.request.tool == "blueski_drag" && channel.request.value == "350,300->550,500|shift")
                channel.finish("Dragged (shift) (350,300) → (550,500)",ok:true)
            } else {
                precondition(channel.request.tool == "blueski_page" && channel.request.value.isEmpty)
                channel.finish("App: Google Chrome\nURL: https://www.reddit.com/",ok:true)
            }
        }
        let client = Process()
        client.executableURL = URL(fileURLWithPath:CommandLine.arguments[1])
        client.environment = ["HOME":tmp.path]
        let input = Pipe(),output = Pipe()
        client.standardInput = input;client.standardOutput = output
        try client.run()
        defer {client.terminate()}
        let passed = try await Task.detached {
            var buffer = Data()
            func readLine() -> Data {
                while true {
                    if let nl = buffer.firstIndex(of:10) {
                        let line = buffer.prefix(upTo:nl)
                        buffer.removeSubrange(...nl)
                        return Data(line)
                    }
                    let chunk = output.fileHandleForReading.availableData
                    precondition(!chunk.isEmpty, "EOF before newline")
                    buffer.append(chunk)
                }
            }
            func query(_ id:Int,_ method:String,_ params:[String:Any]) throws -> [String:Any] {
                var data = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":id,"method":method,"params":params])
                data.append(10)
                try input.fileHandleForWriting.write(contentsOf:data)
                let line = readLine()
                let decoded = try JSONSerialization.jsonObject(with:line) as! [String:Any]
                precondition(decoded["id"] as? Int == id)
                return decoded["result"] as! [String:Any]
            }
            let info = try query(1,"initialize",["protocolVersion":"2025-11-25","clientInfo":["name":"IntegrationTest"]])
            precondition(info["protocolVersion"] as? String == "2025-11-25")
            let list = try query(2,"tools/list",[:])
            precondition((list["tools"] as? [Any])?.count == 15)
            let discover = try query(3,"server/discover",[:])
            precondition(discover["resultType"] as? String == "complete")
            let request:[String:Any] = ["name":"blueski_type","arguments":["text":"hello then click"]]
            let decline = try query(4,"tools/call",request)
            let allow = try query(5,"tools/call",request)
            let clickXY = try query(6,"tools/call",["name":"blueski_click_xy","arguments":["x":820,"y":65,"clicks":2]])
            let visit = try query(7,"tools/call",["name":"blueski_visit","arguments":["url":"https://www.reddit.com/chat/","browser":"Google Chrome"]])
            let page = try query(8,"tools/call",["name":"blueski_page","arguments":[:]])
            let point = try query(9,"tools/call",["name":"blueski_point","arguments":["x":0,"y":1000]])
            let wait = try query(10,"tools/call",["name":"blueski_wait_for_change","arguments":[:]])
            let drag = try query(11,"tools/call",["name":"blueski_drag","arguments":["x1":350,"y1":300,"x2":550,"y2":500,"modifiers":["shift"]]])
            return point["isError"] as? Bool == false && wait["isError"] as? Bool == false && drag["isError"] as? Bool == false && decline["isError"] as? Bool == true
                && allow["isError"] as? Bool == false
                && clickXY["isError"] as? Bool == false
                && visit["isError"] as? Bool == false
                && page["isError"] as? Bool == false
        }.value
        precondition(passed && seen == 8)
        // Skydive/Mainplane continuous WebSocket + zero-reasoning + prefix-cache protocol verification
        let wsFrameData = try OpenAIResponsesSocket.buildRequestFrame(
            model:"gpt-4o",
            instructions:FastActionDSL.systemPrompt,
            promptText:"tick 1",
            imageBase64JPEG:"ZmFrZQ==",
            previousResponseID:"resp_prev_123",
            promptCacheKey:"blueski-cache-test",
            reasoningEffort:"none"
        )
        let wsJSON = try JSONSerialization.jsonObject(with:wsFrameData) as! [String:Any]
        precondition(wsJSON["type"] as? String == "response.create")
        precondition(wsJSON["store"] as? Bool == false)
        precondition(wsJSON["previous_response_id"] as? String == "resp_prev_123")
        precondition(wsJSON["prompt_cache_key"] as? String == "blueski-cache-test")
        precondition((wsJSON["reasoning"] as? [String:Any])?["effort"] as? String == "none")

        let evDelta = OpenAIResponsesSocket.parseSocketEvent(#"{"type":"response.output_text.delta","delta":"move 500,300\n"}"#)
        precondition(evDelta.deltaText == "move 500,300\n" && !evDelta.completed)
        let evDone = OpenAIResponsesSocket.parseSocketEvent(#"{"type":"response.completed","response":{"id":"resp_next_456"}}"#)
        precondition(evDone.completed && evDone.completedResponseID == "resp_next_456")
        let evChainErr = OpenAIResponsesSocket.parseSocketEvent(#"{"type":"error","error":{"message":"previous_response_id expired"}}"#)
        precondition(evChainErr.chainInvalidated)
        let evEffortErr = OpenAIResponsesSocket.parseSocketEvent(#"{"type":"error","error":{"message":"Unsupported reasoning effort value"}}"#)
        precondition(evEffortErr.reasoningUnsupported)

        let openFastReq = try open.conversationPayload(
            system:"sys",
            messages:[ModelConfig.LoopMessage(role:"user", text:"t1"), ModelConfig.LoopMessage(role:"assistant", text:"move 10,20"), ModelConfig.LoopMessage(role:"user", text:"t2")],
            actions:FastActionDSL.allLoopActions,
            fastLoop:true,
            promptCacheKey:"cache-k",
            structuredJSON:false
        )
        let openFastJSON = try JSONSerialization.jsonObject(with:openFastReq.httpBody!) as! [String:Any]
        precondition((openFastJSON["reasoning"] as? [String:Any])?["effort"] as? String == "none")
        precondition(openFastJSON["prompt_cache_key"] as? String == "cache-k")
        precondition(openFastJSON["text"] == nil)

        let gemFastReq = try gemini.conversationPayload(
            system:"sys",
            messages:[ModelConfig.LoopMessage(role:"user", text:"t1")],
            actions:FastActionDSL.allLoopActions,
            fastLoop:true,
            promptCacheKey:nil,
            structuredJSON:false
        )
        let gemFastJSON = try JSONSerialization.jsonObject(with:gemFastReq.httpBody!) as! [String:Any]
        let gemGen = gemFastJSON["generationConfig"] as? [String:Any]
        precondition((gemGen?["thinkingConfig"] as? [String:Any])?["thinkingBudget"] as? Int == 0)
        precondition(gemGen?["responseMimeType"] == nil)

        let routerFastReq = try router.conversationPayload(
            system:"sys",
            messages:[ModelConfig.LoopMessage(role:"user", text:"t1")],
            actions:FastActionDSL.allLoopActions,
            fastLoop:true,
            promptCacheKey:nil,
            structuredJSON:false
        )
        let routerFastJSON = try JSONSerialization.jsonObject(with:routerFastReq.httpBody!) as! [String:Any]
        precondition((routerFastJSON["reasoning"] as? [String:Any])?["effort"] as? String == "none")
        precondition(routerFastJSON["response_format"] == nil)

        print("PASS provider fixtures, key isolation, 15-tool Rust discovery, Swift socket, click_xy, drag, visit, page, deny and allow responses")
    }
}
