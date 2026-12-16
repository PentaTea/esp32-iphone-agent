import Foundation
import ImageIO

/// The endpoint the fast loop calls: any OpenAI-compatible chat API with tool calls (e.g. Cerebras serving
/// inkling-2-small, whose pixel coordinates are exact). Taken from Settings › Model when the run starts.
/// `locateKey`: a Manina key (Settings › Fast loop); with it a tap names its target and Locate finds it.
struct FastModel {
    let baseURL: String, apiKey: String, model: String
    var locateKey = ""
    /// Settings › Model's token parameter and extra body JSON, which each saved endpoint keeps, so picking another
    /// endpoint there changes the brain model for the next run with no rebuild. Sent as recorded but for the model's
    /// name, a fast-loop request is refused by OpenAI's gpt-6.1-terra twice over (2026-12-16): it wants
    /// max_completion_tokens, and reasoning_effort "none" with function tools. With token parameter
    /// max_completion_tokens and extra body {"reasoning_effort": "none", "service_tier": "fast"} it answered, a
    /// second turn too. A null in the extra body leaves a field out.
    var tokenParam = "max_tokens"
    var extra: [String: Any] = [:]
    /// The extra body's "fast_loop" object is the run's, not the server's:
    /// {"fast_loop": {"label": "terra", "film": false}}. label: a name for the variant, written in the trace. film:
    /// keep every picture the screen showed (FastFilm; on). No switch for the wait after an action: in the four
    /// recorded runs 44 of 47 waits ended at StepWaits.movingCap (0.8 s), not on the 0.5 s of quiet, so a shorter
    /// quiet would change nothing; the trace's frame times (FrameTimes) let a new wait be judged offline first.
    var label = "", film = true

    init(baseURL: String, apiKey: String, model: String, locateKey: String = "", tokenParam: String = "auto",
         extraBody: String = "{}") {
        self.baseURL = baseURL; self.apiKey = apiKey; self.model = model; self.locateKey = locateKey
        if tokenParam == "max_completion_tokens" { self.tokenParam = tokenParam }
        var extra = (extraBody.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        if let loop = extra.removeValue(forKey: "fast_loop") as? [String: Any] {
            label = loop["label"] as? String ?? ""
            film = loop["film"] as? Bool ?? true
        }
        self.extra = extra
    }

    /// The body of one chat call: the loop's own fields, then the endpoint's.
    func body(messages: [[String: Any]], tools: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": messages, "tools": tools, "tool_choice": "auto",
                                   tokenParam: 1024, "reasoning_effort": "low"]
        for (k, v) in extra { body[k] = v is NSNull ? nil : v }
        return body
    }

    /// The run's setup as the trace keeps it (never the key): which variant a run was is read here, not remembered.
    func setup(numbered: Bool, located: Bool) -> JObject {
        let sent = extra.keys.sorted().map { k in "\(k)=\(extra[k] is NSNull ? "(left out)" : "\(extra[k]!)")" }.joined(separator: " ")
        return ["label": .str(label), "model": .str(model), "host": .str(URL(string: baseURL)?.host ?? ""),
                "token_param": .str(tokenParam), "extra": .str(sent),
                "taps": .str(located ? "located" : numbered ? "numbered" : "x,y"), "long_side": .int(ScreenElements.longSide),
                "film": .bool(film)]
    }
}

/// Every picture the screen shows during a fast run, for the trace. A step's own picture is the screen once it has
/// settled, so what came and went in between was in no file: a toast that flashed while the screen settled, a
/// pop-up or a late load that arrived after the model had been sent the screen, the keyboard as a type found it.
/// The four recorded runs (2026-12-14) could not say whether Meituan showed a toast after the first +, nor what the
/// screen did in the 0.5 s it was waited on. The capture publishes a picture only when the screen changed, at most
/// four a second (CaptureOutput's throttle), so a step adds 3 to 8 pictures of ~60 KB.
@MainActor final class FastFilm {
    struct Shot { let at: Double; let jpeg: Data }
    /// The most kept between two steps; past it the newest replaces the last, so both ends of a long wait stay.
    static let most = 40
    private var shots: [Shot] = [], last = 0.0, left = 0
    private var watcher: Task<Void, Never>?

    func start(_ screen: ScreenSource) {
        stop()
        last = screen.capturedAt
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if screen.capturedAt > self.last, let jpeg = screen.frame {
                    self.last = screen.capturedAt
                    if self.shots.count < Self.most { self.shots.append(Shot(at: self.last, jpeg: jpeg)) }
                    else { self.shots[Self.most - 1] = Shot(at: self.last, jpeg: jpeg); self.left += 1 }
                }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    /// The pictures since the last take, oldest first, without the one captured at `except` (the step's own
    /// picture, which the trace has), and how many were left out past `most`.
    func take(except: Double = 0) -> (shots: [Shot], left: Int) {
        defer { shots = []; left = 0 }
        return (shots.filter { $0.at != except }, left)
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
    }

    /// The pictures as the trace's files ("film-<ms>.jpg", ms since the run began) and their times for the row.
    static func files(_ shots: [Shot], began: Double) -> (files: [(name: String, data: Data)], at: JValue) {
        (shots.map { (String(format: "film-%06d.jpg", max(0, Int(($0.at - began) * 1000))), $0.jpeg) },
         .arr(shots.map { .num((($0.at) * 1000).rounded() / 1000) }))
    }
}

/// A JSON object as JSONSerialization reads and writes it.
typealias FastJSON = [String: Any]

/// Fast loop (Settings › Fast loop): one model call per step with native tool calls; the model sees the task and
/// the current screen only, and may put several actions in one call. Ported from fastphone.py, which ran the same
/// loop on a Mac against the board's AirPlay picture and reached the fastest task times there. Here the screen is
/// the phone's own (Screen Recording) and the gestures are Pointer's, so everything a run needs before its first
/// step (the sharing picker, calibration, leaving the app) is the normal run's; only the steps differ.
extension AgentLoop {
    static let fastSystem = """
    You operate a real iPhone for the user. Each turn you see the current screen.
    Work like a capable person who wants this done fast:
    - When you are confident what will happen, put several actions in one phone call.
    - Report only what you can see on screen. Call done with the result when finished.
    - If a step lands somewhere you did not mean to go, go back inside the app with its back button (usually the arrow at the top left). Going Home does not undo it: the app reopens on the same page.
    - Each phone call says in expect what the screen should show right after it. On the next screen, first compare with it. If it did not happen, deal with that first: close what covers it, go back, wait, or try another way. Do not repeat what did not work.
    - If the screen shows the task finished, call done now.
    - Adding, sending, paying, posting: do it once. If you cannot see whether it worked, check where the result shows (a count or badge, the cart, the chat) before doing it again.
    """

    /// Sent with a screen that reads like one before the last actions (`stuck`). A fact, not "they did not work": a
    /// tap's whole result can be a badge or a count, which the texts do not show (Meituan's red "1" on a + was read
    /// as no text at all), and told "they did not work. Try another way." on such an add (a badge drawn, no toast)
    /// the model tapped the same + again in 2 of 3 tries, adding a second one; with this note and the rule to do an
    /// add once, in none, and called done on the badge in 2.
    static let stuckNote = "The screen reads the same as before your last actions. Look closely where you acted: a count or badge may have changed. If they were to add, send, pay or post something, check whether it happened before doing it again; otherwise try another way."

    struct FastError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func runFast(_ m: FastModel) async throws {
        guard let phone, let screen else { throw FastError(message: "no phone or screen") }
        var messages: [[String: Any]] = [["role": "system", "content": Self.fastSystem],
                                         ["role": "user", "content": "Task: \(task)"]]
        var toolsFor = "", tools: [[String: Any]] = []
        let began = now()
        var totals = (shot: 0.0, model: 0.0, act: 0.0, settle: 0.0)
        let numbered = await ScreenElements.ready()
        let located = !m.locateKey.isEmpty  // taps name their target and Manina's Locate finds it (Locate)
        if located { Locate.warm() }
        DebugLog.write(located ? "fast: each screen goes as a screenshot; taps name their target, found by Manina's Locate"
                               + (numbered ? " (the screen is still read here, for the on-screen keyboard)" : "")
                       : numbered ? "fast: each screen goes as its numbered elements and a \(ScreenElements.longSide) px screenshot"
                                  : "fast: no element detector, so each screen goes as the full screenshot")
        // the run as it can be told from another offline: its setup first, then every picture the screen showed
        trace?.write(kind: "fast_run", m.setup(numbered: numbered, located: located).merging(["began": .num(began)]))
        DebugLog.write("fast: " + PyJSON.dumps(.obj(m.setup(numbered: numbered, located: located)), ascii: false))
        let film = FastFilm()
        if m.film { film.start(screen) }
        defer {  // however the run ends (done, the step limit, an error, Stop): what the screen showed last
            film.stop()
            let rest = film.take()
            if !rest.shots.isEmpty {
                let f = FastFilm.files(rest.shots, began: began)
                trace?.write(kind: "fast_film", ["film_at": f.at, "left_out": .int(rest.left)], files: f.files)
            }
        }
        var pointer: CGPoint?  // where the last action left the mouse pointer, as a fraction of the screen
        // What the model said its last actions would show (the phone call's expect), restated with the next screen, and
        // what each earlier screen said (screenWords), to tell when actions change nothing (stuck). Why (2026-12-15,
        // 47 recorded steps replayed): an action counted as "ok" once sent, and on Meituan the model went on for 8 more
        // steps after "加入购物车成功" was on screen. Told what it expected and to stop when the screen shows the task
        // finished, it called done on 3 of the 4 finished screens (the recorded runs: 2) and on none of the 34
        // unfinished ones. The stuck test marked 5 of the 13 failed steps and none of the 32 that worked.
        var expected = "", seen: [Set<String>] = [], movedLast = false
        let ahead = ReadAhead()  // reads the frames that come while an action's result settles
        defer { ahead.stop() }
        for step in 1...max(stepLimit, 1) {
            try Task.checkCancellation()
            try screen.checkAvailability()
            StepWaits.reset()  // per step, as AgentLoop.step: a screen that kept moving caps the waits of its own step only
            // 1. look: the frame the last action's settle left (afterAction), or the current one at the start; with the
            // detector, as a numbered list of its elements and a small screenshot (ScreenElements)
            let t0 = now()
            guard let jpeg = screen.frame, case let (w, h)? = Self.pixelSize(jpeg) else { throw BlindError() }
            let lookedAt = screen.capturedAt  // when the screen showed this picture
            var elements: [ScreenElement] = [], space = (w, h)  // the pixels the model's x, y are in
            var parts: [FastJSON] = []
            var bytes = jpeg.count, screenFile: Data?
            var picture: (jpeg: Data, width: Int, height: Int)?  // the screen as Locate takes it
            var read = numbered ? await ahead.take(jpeg) : nil
            let early = read != nil
            if numbered, read == nil, let image = ScreenElements.image(jpeg) { read = await ScreenElements.read(image, pointer: pointer) }
            if let read, let small = ScreenElements.small(jpeg) {
                elements = read.elements; space = (small.width, small.height); bytes = small.jpeg.count
                screenFile = read.json(frame: (w, h), sent: space, early: early)
                let list = located ? "" : ScreenElements.listing(elements, frame: CGSize(width: w, height: h),
                                                                 sent: CGSize(width: small.width, height: small.height))
                parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + small.jpeg.base64EncodedString()]])
                if !located { parts.append(["type": "text", "text": "Elements (number, text or icon/img, center x,y):\n" + list]) }
                if located { picture = small.width == Locate.width ? small : Locate.picture(jpeg, frame: (w, h)) }
                DebugLog.write(String(format: "fast step %d screen%@: %@; sent %dx%d %.0f KB and a %d B list", step,
                                      early ? " (read while it settled)" : "", read.note,
                                      small.width, small.height, Double(small.jpeg.count) / 1024, list.utf8.count))
            } else {
                parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
                if located { picture = Locate.picture(jpeg, frame: (w, h)) }
            }
            // first the step's line: what the last actions were to show and, if the screen reads as before them, that
            // they did nothing (dropOld keeps this first part of every screen)
            let words = Self.screenWords(elements)
            let stuck = movedLast && Self.stuck(words, recent: seen.suffix(3))
            if stuck { DebugLog.write("fast step \(step): the screen reads as before the last actions, so the model is told they did not work") }
            seen.append(words)
            parts.insert(["type": "text", "text": Self.stepLine(step, expected: expected, stuck: stuck)], at: 0)
            let key = "\(space.0)x\(space.1) \(!elements.isEmpty) \(located)"
            if key != toolsFor { tools = Self.fastTools(space.0, space.1, numbered: !elements.isEmpty, located: located); toolsFor = key }
            Self.dropOld(&messages)
            messages.append(["role": "user", "content": parts])
            let shot = now() - t0
            // 2. decide
            let t1 = now()
            let (msg, server, wire, limits) = try await Self.fastChat(m, messages: messages, tools: tools, image: bytes)
            let think = (msg["reasoning"] as? String) ?? (msg["content"] as? String) ?? ""
            let model = now() - t1
            // the step as it can be replayed offline: the whole frame, how it was read, what went to the model and back
            var files: [(name: String, data: Data)] = [("request.json", wire.sent), ("response.json", wire.got)]
            if let screenFile { files.insert(("screen.json", screenFile), at: 0) }
            // with it the pictures since the last step's reply: that step's actions, its settle, and this step's look
            // and model call (what the screen did after the model was sent it)
            let reel = film.take(except: lookedAt), reelFiles = FastFilm.files(reel.shots, began: began)
            files += reelFiles.files
            let r3 = { (v: Double) in JValue.num((v * 1000).rounded() / 1000) }
            trace?.write(jpeg, kind: "fast", ["step": .int(step), "server": .str(server), "limits": .str(limits),
                                              "looked_at": r3(lookedAt), "asked_at": r3(t1), "answered_at": r3(t1 + model),
                                              "shot_s": r3(shot), "model_s": r3(model), "read_early": .bool(early),
                                              "expected": .str(expected), "stuck": .bool(stuck),
                                              "elements": .int(elements.count), "image_bytes": .int(bytes),
                                              "film_at": reelFiles.at, "film_left_out": .int(reel.left),
                                              // the screen changing after the look: the model answered an older screen
                                              "moved_after_look_s": .arr(FrameTimes.shared.since(lookedAt).map { r3($0 - lookedAt) })],
                         files: files)
            messages.append(msg.filter { !($0.value is NSNull) })
            // 3. act
            let t2 = now()
            var acted = 0
            var replies: [JValue] = [], spent: [JValue] = []  // each call's result as the model gets it; s per action
            var changing = 0  // of them, those that went out and were to change the screen (not a wait): for stuck
            let calls = msg["tool_calls"] as? [[String: Any]] ?? []
            if calls.isEmpty { messages.append(["role": "user", "content": "Use a tool: phone or done."]) }
            expected = ""
            // every target of this step's taps, looked up at once on the screen the model saw
            if located, picture == nil { throw FastError(message: "could not make the screenshot Manina's Locate looks at") }
            let finder = located ? picture.map { Locate.Finder(picture: $0, key: m.locateKey) } : nil
            finder?.start(calls.flatMap { call -> [String] in
                let fn = call["function"] as? [String: Any] ?? [:]
                let args = (fn["arguments"] as? String).flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                return (args["actions"] as? [[String: Any]] ?? []).compactMap { $0["target"] as? String }
            })
            for call in calls {
                let id = call["id"] as? String ?? ""
                let fn = call["function"] as? [String: Any] ?? [:]
                let args = (fn["arguments"] as? String).flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                var reply = "ok"
                switch fn["name"] as? String {
                case "phone":
                    var outs: [String] = []
                    let actions = args["actions"] as? [[String: Any]] ?? []
                    expected = (args["expect"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var ended = now()  // when the last action went out
                    for (i, a) in actions.enumerated() {
                        let type = a["type"] as? String ?? "?"
                        let began1 = now()
                        var on = (elements: elements, frame: (w, h))
                        // type taps the keys where they stand now: as the actions before it left them, or, when the
                        // screen the model saw had no keyboard, as the screen has become while the model answered. Why:
                        // on Meituan (2026-12-14, step 8) the search page was sent 0.8 s after the tap that opened it,
                        // its keyboard still on the way; type was refused on that picture with "tap the text field
                        // first" though the keyboard had been up for a second, and the model spent 4 steps tapping a
                        // field that already had the cursor (a paste menu came up).
                        if type == "type", !elements.isEmpty {
                            let noKeys = acted == 0 && ScreenKeyboard.keys(elements, width: Double(w), height: Double(h)).isEmpty
                            if acted > 0 { await screen.afterAction(since: ended, ignoring: [], busy: []) }
                            else if noKeys { await screen.settled() }
                            if acted > 0 || noKeys && screen.frame != jpeg, let f = screen.frame, let size = Self.pixelSize(f),
                               let image = ScreenElements.image(f), let r = await ScreenElements.read(image, pointer: pointer) {
                                on = (r.elements, size)
                                if acted == 0 { DebugLog.write("fast step \(step): no keyboard on the screen the model saw; type looks at the screen as it is now") }
                            }
                        }
                        let (ok, out, at) = try await fastAct(a, phone: phone, w: space.0, h: space.1, elements: on.elements,
                                                              frame: on.frame, finder: finder, think: think,
                                                              shot: acted == 0 ? jpeg : nil)
                        ended = now()
                        spent.append(.num(((ended - began1) * 100).rounded() / 100))
                        acted += 1
                        if let at { pointer = at }
                        // "sent", not "ok": whether it worked is for the next screen to show (expect)
                        outs.append("\(type): \(ok ? "sent" : "FAILED")" + (out.isEmpty ? "" : " (\(out))"))
                        if !ok { break }
                        if type != "wait" { changing += 1 }
                        // after typing the model looks first: at what went in and, on a Chinese keyboard, its candidates;
                        // after an open at the new screen (the numbers in the rest of the call were the old screen's)
                        if type == "type" && !elements.isEmpty || type == "open", i < actions.count - 1 {
                            outs.append("the rest of this call was not run: " + (type == "open" ? "look at the new screen first" : "check the field first"))
                            break
                        }
                    }
                    reply = outs.isEmpty ? "no actions" : outs.joined(separator: "; ")
                case "done" where acted > 0:
                    // done in the same answer as actions: nobody has seen what they did (the rule is to finish on a
                    // screen that shows the task finished)
                    reply = "not finished yet: look at the screen your actions left first, then call done if it shows the task finished"
                case "done":
                    record(nil, ["action": .str("done"), "answer": .str(args["result"] as? String ?? ""),
                                 "reason": .str(String(think.prefix(300)))])
                    DebugLog.write(String(format: "fast: done in %.1f s, %d steps (shot %.1f, model %.1f, act %.1f, settle %.1f)",
                                          now() - began, step, totals.shot, totals.model, totals.act, totals.settle))
                    trace?.write(kind: "fast_done", ["steps": .int(step), "seconds": r3(now() - began), "shot_s": r3(totals.shot),
                                                     "model_s": r3(totals.model), "act_s": r3(totals.act), "settle_s": r3(totals.settle)])
                    return
                default:
                    reply = "unknown tool"
                }
                messages.append(["role": "tool", "tool_call_id": id, "content": reply])
                replies.append(.str(reply))
            }
            // the screen once it shows what the actions did (Screen Recording sends frames only when it changes)
            let sent = now()
            if acted > 0 {
                if numbered { ahead.follow(screen, pointer: pointer) }
                await screen.afterAction(since: sent, ignoring: [], busy: [])
            }
            // a wait that changed nothing, or an action that was refused (its result says so), is not "your actions
            // changed nothing, try another way": after a wait on a page still loading that note sends the model away
            movedLast = changing > 0
            let act = sent - t2, settle = now() - sent
            // when the screen last changed (the capture sends frames only then): the rest of `settle` was waiting
            let changed = acted > 0 && screen.capturedAt > sent ? String(format: ", last change at %.2f s", screen.capturedAt - sent) : ""
            totals.shot += shot; totals.model += model; totals.act += act; totals.settle += settle
            // the step's end as numbers (the line below says the same in words, in debug.log only)
            trace?.write(kind: "fast_end", ["step": .int(step), "acted": .int(acted), "replies": .arr(replies), "action_s": .arr(spent),
                                            "sent_at": r3(sent), "act_s": r3(act), "settle_s": r3(settle),
                                            // the wait ran under the moving screen's cap (StepWaits.movingCap), not to quiet
                                            "settle_capped": .bool(StepWaits.moving || StepWaits.alwaysMoving),
                                            "last_change_s": acted > 0 && screen.capturedAt > sent ? r3(screen.capturedAt - sent) : .null,
                                            "changes_s": .arr(FrameTimes.shared.since(sent).map { r3($0 - sent) })])
            DebugLog.write(String(format: "fast step %d at %.1f s: shot %.2f s, model %.2f s (%@), act %.2f s, settle %.2f s%@, %d actions",
                                  step, now() - began, shot, model, server, act, settle, changed, acted))
        }
        record(nil, ["action": .str("fail"), "reason": .str(Self.stepLimitReason)])
    }

    /// One action from the model on the phone: x, y in the pixels of the screenshot it was sent (`w`, `h`), or, for a
    /// tap or long press, `box`, the number of one of `elements` (pixels of the full frame, `frame`), whose center it
    /// goes to, or `target`, what to tap in words, which `finder` (Manina's Locate) finds. Returns whether it went out,
    /// a note, and where it left the pointer (a fraction of the screen). Throws only what ends the run: Locate refused.
    private func fastAct(_ a: [String: Any], phone: Gestures, w: Int, h: Int, elements: [ScreenElement], frame: (Int, Int),
                         finder: Locate.Finder?, think: String, shot: Data?) async throws -> (Bool, String, CGPoint?) {
        let fx = { (k: String) in ((a[k] as? NSNumber)?.doubleValue ?? 0) / Double(w) }
        let fy = { (k: String) in ((a[k] as? NSNumber)?.doubleValue ?? 0) / Double(h) }
        let type = a["type"] as? String ?? ""
        var step: JObject = ["action": .str(type), "reason": .str(String(think.prefix(300)))]
        var note = ""
        // where a tap or long press goes: where Locate finds the named target (nil: not on screen), the named
        // element's center, else x, y; nil too when the action says none of them (x and y read as 0, 0, the screen's
        // top-left corner, and the tap was reported as sent)
        let xy: (Double, Double)? = a["x"] is NSNumber && a["y"] is NSNumber ? (fx("x"), fy("y")) : nil
        func spot() async throws -> (Double, Double)? {
            if let finder, let target = a["target"] as? String, !target.isEmpty {
                let t = now()
                let hit = try await finder.find(target)
                step["target"] = .str(target)
                step["located"] = .str(hit.note)
                DebugLog.write(String(format: "fast locate \"%@\": %@ (%@), waited %.2f s", target,
                                      hit.point.map { String(format: "%.3f, %.3f", $0.x, $0.y) } ?? "not on screen", hit.note, now() - t))
                guard let p = hit.point else { return nil }
                note = "on \"\(target)\""
                return (Double(p.x), Double(p.y))
            }
            guard let n = (a["box"] as? NSNumber)?.intValue else {
                if xy == nil { note = elements.isEmpty ? "say where: x and y" : "say where: an element's number (box), or x and y" }
                return xy
            }
            guard let e = elements.first(where: { $0.id == n }) else {
                note = xy == nil ? "there is no element \(n) on this screen" : "there is no element \(n); went to x, y"
                return xy
            }
            step["box"] = .int(n)
            note = "on \(n)" + (e.text.isEmpty ? "" : " \(e.text)")
            return (Double(e.center.x) / Double(frame.0), Double(e.center.y) / Double(frame.1))
        }
        do {
            var at: CGPoint?
            switch type {
            case "tap", "longpress":
                // with Locate a tap names its target: the model's own x, y hit 25 of 34 labeled targets, Locate all 18
                // it was given (2026-12-14); and 2 of 14 replayed hard steps tapped by x, y with the tool saying not to
                if finder != nil, (a["target"] as? String ?? "").isEmpty {
                    let why = "name the target (target): x and y are for swipes"
                    step["result"] = .str(why)
                    record(shot, step)
                    return (false, why, nil)
                }
                guard let (x, y) = try await spot() else {
                    let why = note.isEmpty ? "not on screen: \(a["target"] as? String ?? "")" : note
                    step["result"] = .str(why)
                    record(shot, step)
                    return (false, why, nil)
                }
                step["x"] = .num(x); step["y"] = .num(y)
                if type == "tap" { try await phone.tap(x, y, aim: false) } else { try await phone.longPress(x, y) }
                at = CGPoint(x: x, y: y)
            case "swipe":
                guard xy != nil, a["x2"] is NSNumber, a["y2"] is NSNumber else {
                    return (false, "swipe needs x, y (from) and x2, y2 (to)", nil)
                }
                try await phone.swipe(fx("x"), fy("y"), fx("x2"), fy("y2"), hold: !(a["flick"] as? Bool ?? false))
                at = CGPoint(x: fx("x2"), y: fy("y2"))
            case "switcher":  // a slow drag up from the home bar that rests mid-screen opens the App Switcher
                try await phone.swipe(0.5, 0.999, 0.5, 0.5, hold: true)
            case "type" where !elements.isEmpty:  // by tapping the on-screen keyboard's letters (ScreenKeyboard)
                let text = a["text"] as? String ?? ""
                step["text"] = .str(text)
                let keys = ScreenKeyboard.keys(elements, width: Double(frame.0), height: Double(frame.1))
                let (letters, left) = ScreenKeyboard.letters(text)
                let unseen = Set(letters.filter { keys[$0] == nil }).sorted()
                guard !keys.isEmpty, !letters.isEmpty, unseen.isEmpty else {
                    let why = keys.isEmpty ? "no letter keyboard on screen: tap the text field first"
                        : letters.isEmpty ? "no letters in it: tap the keys for \(left) yourself"
                        : "no key found for " + String(unseen)
                    step["result"] = .str(why)
                    record(shot, step)
                    return (false, why, nil)
                }
                for c in letters {
                    let p = keys[c]!
                    try await phone.tapKey(Double(p.x) / Double(frame.0), Double(p.y) / Double(frame.1))
                    at = CGPoint(x: Double(p.x) / Double(frame.0), y: Double(p.y) / Double(frame.1))
                }
                step["typed"] = .str(letters)
                // where it found each key (fractions): a wrong letter in the field is then the keys read wrong or a tap
                // that missed, not a guess
                trace?.write(kind: "fast_keys", ["typed": .str(letters), "keys_on_screen": .int(keys.count),
                    "spots": .obj(JObject(Set(letters).sorted().map { c in
                        (String(c), JValue.arr([.num((Double(keys[c]!.x) / Double(frame.0) * 1000).rounded() / 1000),
                                                .num((Double(keys[c]!.y) / Double(frame.1) * 1000).rounded() / 1000)])) }))])
                note = "tapped " + letters + (left.isEmpty ? "" : "; not typed: \"\(left)\", other keys: tap them")
            case "type":  // no element list (no detector): the board's keyboard, as the normal run types
                let text = a["text"] as? String ?? ""
                step["text"] = .str(text)
                if let rest = try await phone.type(text) {  // part of it did not go in (Pointer.type)
                    step["result"] = .str("not typed: \(rest)")
                    record(shot, step)
                    return (false, "not typed: \(rest)", nil)
                }
            case "key":
                let keys = (a["keys"] as? String ?? "").lowercased()
                step["keys"] = .str(keys)
                try await phone.key(keys)
            case "home":
                try await phone.goHome(again: false)
            case "open":
                let app = a["app"] as? String ?? ""
                step["app"] = .str(app)
                let r = try await phone.openApp(app, handsOver: true)
                step["opened"] = .str(r.rawValue)
                record(shot, step)
                if r == .shown { return (true, "Spotlight is up with \(app) typed: tap the app itself (its icon), not a web search", nil) }
                return ([.opened, .already, .unchecked].contains(r), r.rawValue, nil)
            case "wait":
                let ms = max(0, min((a["ms"] as? NSNumber)?.intValue ?? 500, 5000))
                try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            default:
                return (false, "unknown action type \(type)", nil)
            }
            record(shot, step)
            return (true, note, at)
        } catch let error as Locate.ServiceError {
            throw error
        } catch {
            return (false, String(error.localizedDescription.prefix(200)), nil)
        }
    }

    static func pixelSize(_ jpeg: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// The first line of a step's screen: its number, what the last phone call expected to see (its expect), and the
    /// stuck note when the screen reads as before the last actions.
    static func stepLine(_ step: Int, expected: String, stuck: Bool) -> String {
        "Step \(step)." + (expected.isEmpty ? "" : " You expected: \(expected)") + (stuck ? "\n" + stuckNote : "")
            + (expected.isEmpty && !stuck ? " " : "\n") + "Current screen:"
    }

    /// What a screen says, to tell whether actions changed it: its elements' texts without spaces or case, leaving out
    /// what is on many screens or changes by itself (single keyboard letters, bare numbers, the clock) and icons.
    static func screenWords(_ elements: [ScreenElement]) -> Set<String> {
        Set(elements.compactMap { e -> String? in
            let t = String(e.text.lowercased().filter { !$0.isWhitespace })
            if t.isEmpty || t.count == 1 && t.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) }) { return nil }
            if t.allSatisfy({ $0.isNumber || $0 == "%" }) { return nil }
            if t.range(of: #"^\d{1,2}:\d{2}"#, options: .regularExpression) != nil { return nil }
            return t
        })
    }

    /// Whether a screen (its `screenWords`) reads like one of `recent` (the screens before the last few actions): at
    /// least 80% of the texts on either shared. On the 47 recorded steps this marked 5 failed steps (a tap or typing
    /// that did nothing, the same field tapped again and again) and none that worked. It cannot see a badge or a
    /// count change, so what it sends is worded as what the texts show (stuckNote). Pixels do not settle it either:
    /// Vision.changed reads a lone round badge as the pointer, and the pointer, masked, sits on the tapped +.
    static func stuck(_ words: Set<String>, recent: ArraySlice<Set<String>>) -> Bool {
        guard !words.isEmpty else { return false }
        return recent.contains { r in Double(words.intersection(r).count) / Double(words.union(r).count) >= 0.8 }
    }

    /// Only the newest screenshot is sent. The screen before it keeps its element list, so the model knows where
    /// its last action went and which element "on 20" was; older screens become a line of text (fastphone's
    /// keep_images=1). The model's earlier reasoning is left out; its calls and their results stay. Why the list: on
    /// a Duo run (2026-12-14) a tap on the wrong Meituan icon opened 情感陪伴, and the model, with only "(earlier
    /// screen)" behind it, went Home, which reopens the same page. That step replayed 5 times each: with this list
    /// and the back rule (fastSystem) it tapped the app's back arrow 3 times and meant to go back the other 2; with
    /// the rule alone it went Home 5 times, with the list alone back once. The list costs ~550 tokens a step; on a
    /// 22-step Meituan run the history had grown, reasoning sent back included, to ~2,000 tokens.
    static func dropOld(_ messages: inout [[String: Any]]) {
        let screens = messages.indices.filter { messages[$0]["role"] as? String == "user" && messages[$0]["content"] is [[String: Any]] }
        for i in screens {
            let parts = messages[i]["content"] as? [[String: Any]] ?? []
            let list = parts.dropFirst().filter { $0["type"] as? String == "text" }  // after "Step N. Current screen:"
            let rest = i == screens.last && !list.isEmpty ? Array(list) : [["type": "text", "text": "(earlier screen)"]]
            messages[i]["content"] = Array(parts.prefix(1)) + rest
        }
        for i in messages.indices where messages[i]["role"] as? String == "assistant" { messages[i]["reasoning"] = nil }
    }

    /// The tools, x, y in a `w` x `h` screenshot. `numbered`: the screen was read (elements), so type taps the
    /// on-screen keyboard, and each screen comes with its numbered elements, and a tap or long press names one (`box`);
    /// the description is then shorter (no pointer dot or coordinate advice). `located`: no list; a tap or long press
    /// names its target in words (`target`), which Manina's Locate finds.
    static func fastTools(_ w: Int, _ h: Int, numbered: Bool = false, located: Bool = false) -> [FastJSON] {
        let point: FastJSON = ["type": "number"]
        let string = { (d: String) -> FastJSON in ["type": "string", "description": d] }
        let kinds = ["tap", "longpress", "swipe", "type", "key", "home", "open", "switcher", "wait"]
        var fields: FastJSON = [
            "type": ["type": "string", "enum": kinds] as FastJSON,
            "x": point, "y": point, "x2": point, "y2": point,
            "text": string(numbered
                ? "for type: letters to tap on the on-screen keyboard, which must be open (tap the field first). Chinese "
                    + "as its pinyin (草莓: caomei; characters are turned into pinyin too), then tap the right candidate. "
                    + "Spaces, digits and punctuation are other keys: tap them yourself. A call ends after type, so you see "
                    + "what went in"
                : "for type: the text itself, Chinese as characters (西瓜, not xigua): it is entered as pinyin and "
                    + "committed for you, so check the field on the next screen. The keyboard opens in Chinese mode; "
                    + "leave it so (do not tap its 中/英 key)"),
            "app": string("for open: the app's name as on the Home Screen"),
            "flick": ["type": "boolean", "description": "for swipe: let go while still moving"] as FastJSON,
            "keys": string("for key: e.g. enter, esc, backspace, cmd+a"),
            "ms": ["type": "integer", "description": "for wait: milliseconds, at most 5000"] as FastJSON]
        if located {
            fields["target"] = string("for tap and longpress: the one thing to tap, by its text or its look and where it is")
        } else if numbered {
            fields["box"] = ["type": "integer", "description": "for tap and longpress: the element's number"] as FastJSON
        }
        let action: FastJSON = ["type": "object", "required": ["type"], "properties": fields]
        let actions: FastJSON = ["type": "array", "items": action]
        let brief = "Run these actions on the iPhone in order; you see the screen again once it has stopped changing. "
            + "A mouse and a keyboard are plugged into the phone: tap clicks, longpress holds the click, swipe drags slowly "
            + "and rests before letting go (scrolls, drags; flick lets go while moving), key presses a shortcut, home goes "
            + "to the Home Screen and leaves the app as it was, open opens an app by name. To close an app: switcher, then "
            + "swipe its card up with flick. Each screen comes with its elements: number, text (icon or img if none) and "
            + "center. Tap or long-press an element by its number (box); x and y, pixels in the screenshot "
            + "(\(w)x\(h), origin top-left), are for swipes and places no element covers."
        let named = "Run these actions on the iPhone in order; you see the screen again once it has stopped changing. "
            + "A mouse and a keyboard are plugged into the phone: tap clicks, longpress holds the click, swipe drags slowly "
            + "and rests before letting go (scrolls, drags; flick lets go while moving), key presses a shortcut, home goes "
            + "to the Home Screen and leaves the app as it was, open opens an app by name. To close an app: switcher, then "
            + "swipe its card up with flick. Tap or long-press by naming the target as you would point it out to someone "
            + "looking at this screen: its text, or what it looks like and where (\"search field at the top\", \"green + of "
            + "the ¥21 strawberry\"); it is found on the screen you see now. x and y, pixels in the screenshot "
            + "(\(w)x\(h), origin top-left), are for swipes."
        let full = "Run these actions on the iPhone in order; you see the screen again once it has stopped changing. "
                + "You act through a mouse pointer and a hardware keyboard plugged into the phone, not a finger: tap is a click, "
                + "longpress holds the click, swipe drags the pointer slowly and rests before letting go (it scrolls and drags; "
                + "with flick it lets go while moving, to throw a card away), key presses a keyboard shortcut, home goes to the "
                + "Home Screen, open opens an app by name through Spotlight. Home leaves an app as it was: opening it again "
                + "returns to the same page. To start an app over, close it: switcher opens the App Switcher, then swipe the "
                + "app's card up with flick. Put several actions in one call when you are confident what each will do. "
                + "The small gray dot on the screen is the mouse pointer: it stays where your last action left it, so it shows "
                + "where a tap landed. Coordinates: x and y are pixels in the screenshot (\(w)x\(h), origin top-left)."
        let phone: FastJSON = [
            "name": "phone",
            "description": located ? named : numbered ? brief : full,
            "parameters": ["type": "object", "required": ["actions", "expect"],
                           "properties": ["actions": actions,
                                          "expect": string("What the screen should show right after these actions, in a few words")]
                           as FastJSON] as FastJSON]
        let result: FastJSON = ["result": ["type": "string"]]
        let done: FastJSON = [
            "name": "done", "description": "Finish and report the result to the user.",
            "parameters": ["type": "object", "required": ["result"], "properties": result] as FastJSON]
        return [["type": "function", "function": phone], ["type": "function", "function": done]]
    }

    /// One chat completion with tools: the assistant message as JSON, what the server says it spent ("in 2100
    /// tok, out 120 tok (80 thinking), server 0.62 s (queue 0.01)"), and the request's body and the answer as they
    /// went (for the trace). Sent over the run's pool, whose connection to the
    /// model's host the run's start opened (LLMClient.warm, NetPool); the network side is logged as "net: fast …"
    /// (upload, new or reused connection, first byte). A server error ends the run with its message (CLAUDE.md:
    /// never retried in a loop or reported as something else). Only a call that got no answer at all (the connection
    /// was lost or stayed silent) is sent once more, on a new connection (NetPool.renew: a pooled connection can go
    /// dead without a word); a second failure ends the run.
    /// The token limit (FastModel.body) is 1024, not 4000: Cerebras takes prompt + max_tokens off the minute's 150k tokens when a call
    /// arrives (2026-12-16, its x-ratelimit-remaining-tokens-minute header: 4,000 less after a 20-token call), so a
    /// 3,500-token step cost 7,500 and 20 steps a minute were the limit, a 429 that ends the run. The longest answer
    /// in four runs was 486 tokens, thinking included.
    static func fastChat(_ m: FastModel, messages: [[String: Any]], tools: [[String: Any]],
                         image: Int) async throws -> ([String: Any], String, (sent: Data, got: Data), String) {
        var base = m.baseURL
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/chat/completions") else { throw FastError(message: "bad model URL: \(base)") }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(m.apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: m.body(messages: messages, tools: tools))
        let limits = LLMClient.timeouts(baseURL: url, freeLine: false)
        var session = NetPool.session(request: limits.request, resource: limits.resource)
        let label = String(format: "fast %@ (image %.0f KB)", m.model, Double(image) / 1024)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req, delegate: NetTimings(label: label))
        } catch let error as URLError where error.code != .cancelled && !Task.isCancelled {
            DebugLog.write("fast: no answer from the model server (\(error.localizedDescription)); once more on a new connection")
            NetPool.renew(session)
            session = NetPool.session(request: limits.request, resource: limits.resource)
            (data, response) = try await session.data(for: req, delegate: NetTimings(label: label + ", second try"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let text = String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? ""
            throw FastError(message: "the model server answered \(status): \(text)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]], let msg = choices.first?["message"] as? [String: Any] else {
            throw FastError(message: "the model server sent no message")
        }
        // which of Cloudflare's sites answered (cf-ray: "a6ab8fa8ed962081-IAD"): the wait for the first byte is mostly
        // the way there (2026-12-14: 1.1 s on the phone, of it 0.2 s the server's; 0.35 s from a data center)
        let edge = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "cf-ray")?.split(separator: "-").last
        return (msg, serverSpend(json) + (edge.map { ", edge \($0)" } ?? ""), (req.httpBody ?? Data(), data),
                limitsLeft(response as? HTTPURLResponse))
    }

    /// What the server says is left of its limits ("requests-minute 749, tokens-minute 147722, …"), from the
    /// x-ratelimit-remaining-* headers (Cerebras and OpenAI both send them): how near a run came to a limit, and how
    /// many more runs the day holds, without a run ending on it to find out.
    static func limitsLeft(_ response: HTTPURLResponse?) -> String {
        let prefix = "x-ratelimit-remaining-"
        return (response?.allHeaderFields ?? [:]).compactMap { k, v -> String? in
            guard let name = (k as? String)?.lowercased(), name.hasPrefix(prefix) else { return nil }
            return "\(name.dropFirst(prefix.count)) \(v)"
        }.sorted().joined(separator: ", ")
    }

    /// Tokens from `usage` and, from Cerebras, its own seconds (`time_info`): what the server spent of a call.
    static func serverSpend(_ json: [String: Any]) -> String {
        let usage = json["usage"] as? [String: Any] ?? [:]
        let int = { (v: Any?) in (v as? NSNumber)?.intValue }
        let thinking = int((usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"])
        var parts: [String] = []
        if let i = int(usage["prompt_tokens"]) { parts.append("in \(i) tok") }
        if let o = int(usage["completion_tokens"]) { parts.append("out \(o) tok" + (thinking.map { " (\($0) thinking)" } ?? "")) }
        if let t = json["time_info"] as? [String: Any], let total = (t["total_time"] as? NSNumber)?.doubleValue {
            parts.append(String(format: "server %.2f s (queue %.2f)", total, (t["queue_time"] as? NSNumber)?.doubleValue ?? 0))
        }
        return parts.isEmpty ? "no usage" : parts.joined(separator: ", ")
    }
}

/// When the screen changed, as the capture saw it: the time of every frame it delivered, before the 0.25 s throttle
/// that the published pictures go through (CaptureOutput). The step's "last change" is read off the published
/// pictures, so it is a quarter of a second coarse; these say when the screen really went quiet after an action,
/// which is what a shorter or longer wait after an action would have to be judged by, offline, before a run is
/// spent on it. Times only; the last `keep` of them.
final class FrameTimes: @unchecked Sendable {
    static let shared = FrameTimes()
    static let keep = 600
    private let lock = NSLock()
    private var times: [Double] = []

    func add(_ t: Double) {
        lock.lock(); defer { lock.unlock() }
        times.append(t)
        if times.count > Self.keep { times.removeFirst(times.count - Self.keep) }
    }

    func since(_ t: Double) -> [Double] {
        lock.lock(); defer { lock.unlock() }
        return times.filter { $0 > t }
    }
}
