import CoreGraphics
import Foundation

struct CheckedActionOutcome: Sendable {
    let result: ActionResult
    let failureCode: String?
    let shouldTriggerFatalIfUnresolved: Bool

    init(
        result: ActionResult,
        failureCode: String? = nil,
        shouldTriggerFatalIfUnresolved: Bool = false
    ) {
        self.result = result
        self.failureCode = failureCode
        self.shouldTriggerFatalIfUnresolved = shouldTriggerFatalIfUnresolved
    }
}

enum InputDriver {
    typealias TypeTextOutcome = CheckedActionOutcome

    static func currentCursorLocation() -> CGPoint {
        return CGEvent(source: nil)?.location ?? .zero
    }

    static func moveCursorChecked(
        to target: Point2D,
        durationMs: Int = 280,
        startPoint: Point2D? = nil,
        stepGate: ((_ stepIndex: Int, _ totalSteps: Int, _ postStep: () -> Bool) -> Result<Bool, CaptureEngineError>)? = nil,
        stepPoster: ((_ point: CGPoint) -> Bool)? = nil
    ) -> CheckedActionOutcome {
        let clampedDuration = max(0, min(5000, durationMs))
        let end = CGPoint(x: target.x, y: target.y)
        let points: [CGPoint]
        let stepSleepSec: Double
        if clampedDuration <= 16 {
            points = [end]
            stepSleepSec = 0
        } else {
            let start = startPoint.map { CGPoint(x: $0.x, y: $0.y) } ?? currentCursorLocation()
            let steps = max(8, min(60, clampedDuration / 16))
            let stepNs = UInt64(max(8, clampedDuration / steps)) * 1_000_000
            stepSleepSec = Double(stepNs) / 1_000_000_000.0
            points = (1...steps).map { i in
                let t = Double(i) / Double(steps)
                // Smooth cubic ease-in-out for natural cursor travel
                let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
                return CGPoint(
                    x: start.x + (end.x - start.x) * eased,
                    y: start.y + (end.y - start.y) * eased
                )
            }
        }

        let postPoint = stepPoster ?? { pt in
            guard let ev = CGEvent(
                mouseEventSource: nil,
                mouseType: .mouseMoved,
                mouseCursorPosition: pt,
                mouseButton: .left
            ) else {
                return false
            }
            ev.post(tap: .cghidEventTap)
            return true
        }

        var postedCount = 0
        for (idx, pt) in points.enumerated() {
            let doPost = { postPoint(pt) }
            let posted: Bool
            if let stepGate {
                switch stepGate(idx, points.count, doPost) {
                case .success(let ok):
                    posted = ok
                case .failure(let capErr):
                    let nowNs = MonotonicClock.nowNs()
                    let effect: ActionEffect = postedCount > 0 ? ActionEffect.partial : ActionEffect.none
                    let detail = postedCount > 0
                        ? "\(capErr.localizedDescription) (aborted before move step \(idx + 1)/\(points.count) after \(postedCount) step(s))"
                        : capErr.localizedDescription
                    return CheckedActionOutcome(
                        result: ActionResult(
                            ok: false,
                            action: "move",
                            hostTimeNs: nowNs,
                            hostTimeNsStr: String(nowNs),
                            point: target,
                            detail: detail,
                            actionEffect: effect
                        ),
                        failureCode: capErr.errorCode,
                        shouldTriggerFatalIfUnresolved: capErr.isFatalSessionError
                    )
                }
            } else {
                posted = doPost()
            }

            guard posted else {
                let nowNs = MonotonicClock.nowNs()
                return CheckedActionOutcome(
                    result: ActionResult(
                        ok: false,
                        action: "move",
                        hostTimeNs: nowNs,
                        hostTimeNsStr: String(nowNs),
                        point: target,
                        detail: "failed to allocate/post mouseMoved CGEvent at step \(idx + 1)/\(points.count)",
                        actionEffect: postedCount > 0 ? ActionEffect.partial : ActionEffect.none
                    ),
                    failureCode: "INPUT_FAILED",
                    shouldTriggerFatalIfUnresolved: false
                )
            }

            postedCount += 1
            if stepSleepSec > 0 && idx + 1 < points.count {
                Thread.sleep(forTimeInterval: stepSleepSec)
            }
        }

        let nowNs = MonotonicClock.nowNs()
        return CheckedActionOutcome(
            result: ActionResult(
                ok: true,
                action: "move",
                hostTimeNs: nowNs,
                hostTimeNsStr: String(nowNs),
                point: target,
                detail: "moved in \(clampedDuration)ms",
                actionEffect: .applied
            )
        )
    }

    static func moveCursor(to target: Point2D, durationMs: Int = 280) -> ActionResult {
        return moveCursorChecked(to: target, durationMs: durationMs).result
    }

    static func click(at target: Point2D, rightButton: Bool = false) -> ActionResult {
        let pt = CGPoint(x: target.x, y: target.y)
        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = rightButton ? .right : .left

        if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn),
           let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn) {
            down.post(tap: .cghidEventTap)
            let commitNs = MonotonicClock.nowNs()
            Thread.sleep(forTimeInterval: 0.035)
            up.post(tap: .cghidEventTap)
            return ActionResult(
                ok: true,
                action: rightButton ? "right_click" : "click",
                hostTimeNs: commitNs,
                hostTimeNsStr: String(commitNs),
                point: target,
                detail: nil,
                actionEffect: .applied
            )
        }

        let nowNs = MonotonicClock.nowNs()
        return ActionResult(
            ok: false,
            action: rightButton ? "right_click" : "click",
            hostTimeNs: nowNs,
            hostTimeNsStr: String(nowNs),
            point: target,
            detail: "failed to allocate CGEvent",
            actionEffect: ActionEffect.none
        )
    }

    static func typeTextChecked(
        _ text: String,
        beforeChunk: ((_ chunkIndex: Int) -> (code: String, message: String)?)? = nil,
        stepGate: ((_ chunkIndex: Int, _ postChunk: () -> Bool) -> Result<Bool, CaptureEngineError>)? = nil,
        afterChunk: ((_ chunkIndex: Int) -> Void)? = nil,
        chunkPoster: ((_ chunkIndex: Int, _ chunk: [UniChar]) -> Bool)? = nil
    ) -> TypeTextOutcome {
        let utf16 = Array(text.utf16)
        if utf16.isEmpty {
            let nowNs = MonotonicClock.nowNs()
            return TypeTextOutcome(
                result: ActionResult(
                    ok: false,
                    action: "type",
                    hostTimeNs: nowNs,
                    hostTimeNsStr: String(nowNs),
                    point: nil,
                    detail: "text is empty",
                    actionEffect: ActionEffect.none
                ),
                failureCode: "INVALID_ARGUMENT"
            )
        }

        let postChunk = chunkPoster ?? { _, chunk in
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }

        // CGEvent keyboardSetUnicodeString reliably supports short chunks (<= 16 UTF-16 code units)
        var index = 0
        var chunkIndex = 0
        var postedChunks = 0
        while index < utf16.count {
            var end = min(utf16.count, index + 16)
            if end < utf16.count && UTF16.isLeadSurrogate(utf16[end - 1]) {
                end -= 1
            }
            if end == index {
                end = min(utf16.count, index + 2)
            }
            let chunk = Array(utf16[index..<end])

            if let aborted = beforeChunk?(chunkIndex) {
                let nowNs = MonotonicClock.nowNs()
                let effect: ActionEffect = postedChunks > 0 ? ActionEffect.partial : ActionEffect.none
                let detail = postedChunks > 0
                    ? "\(aborted.message) (aborted before chunk \(chunkIndex) after posting \(postedChunks) chunk(s))"
                    : aborted.message
                return TypeTextOutcome(
                    result: ActionResult(
                        ok: false,
                        action: "type",
                        hostTimeNs: nowNs,
                        hostTimeNsStr: String(nowNs),
                        point: nil,
                        detail: detail,
                        actionEffect: effect
                    ),
                    failureCode: aborted.code
                )
            }

            let doPost = { postChunk(chunkIndex, chunk) }
            let posted: Bool
            if let stepGate {
                switch stepGate(chunkIndex, doPost) {
                case .success(let ok):
                    posted = ok
                case .failure(let capErr):
                    let nowNs = MonotonicClock.nowNs()
                    let effect: ActionEffect = postedChunks > 0 ? ActionEffect.partial : ActionEffect.none
                    let detail = postedChunks > 0
                        ? "\(capErr.localizedDescription) (aborted at atomic gate before chunk \(chunkIndex) after posting \(postedChunks) chunk(s))"
                        : capErr.localizedDescription
                    return TypeTextOutcome(
                        result: ActionResult(
                            ok: false,
                            action: "type",
                            hostTimeNs: nowNs,
                            hostTimeNsStr: String(nowNs),
                            point: nil,
                            detail: detail,
                            actionEffect: effect
                        ),
                        failureCode: capErr.errorCode,
                        shouldTriggerFatalIfUnresolved: capErr.isFatalSessionError
                    )
                }
            } else {
                posted = doPost()
            }

            guard posted else {
                let nowNs = MonotonicClock.nowNs()
                let effect: ActionEffect = postedChunks > 0 ? ActionEffect.partial : ActionEffect.none
                return TypeTextOutcome(
                    result: ActionResult(
                        ok: false,
                        action: "type",
                        hostTimeNs: nowNs,
                        hostTimeNsStr: String(nowNs),
                        point: nil,
                        detail: "failed to allocate/post keyboard CGEvent at chunk \(chunkIndex) (\(postedChunks) chunk(s) already posted)",
                        actionEffect: effect
                    ),
                    failureCode: "INPUT_FAILED"
                )
            }
            postedChunks += 1
            afterChunk?(chunkIndex)
            chunkIndex += 1
            index = end
        }

        let nowNs = MonotonicClock.nowNs()
        return TypeTextOutcome(
            result: ActionResult(
                ok: true,
                action: "type",
                hostTimeNs: nowNs,
                hostTimeNsStr: String(nowNs),
                point: nil,
                detail: "typed \(text.count) chars",
                actionEffect: ActionEffect.applied
            ),
            failureCode: nil
        )
    }

    static func typeText(
        _ text: String,
        chunkPoster: ((_ chunkIndex: Int, _ chunk: [UniChar]) -> Bool)? = nil
    ) -> ActionResult {
        return typeTextChecked(text, beforeChunk: nil, chunkPoster: chunkPoster).result
    }

    static func scrollWheelOnly(deltaY: Int32, reportedPoint: Point2D? = nil) -> ActionResult {
        if let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: deltaY,
            wheel2: 0,
            wheel3: 0
        ) {
            ev.post(tap: .cghidEventTap)
            let nowNs = MonotonicClock.nowNs()
            return ActionResult(
                ok: true,
                action: "scroll",
                hostTimeNs: nowNs,
                hostTimeNsStr: String(nowNs),
                point: reportedPoint,
                detail: "deltaY=\(deltaY)",
                actionEffect: ActionEffect.applied
            )
        }
        let nowNs = MonotonicClock.nowNs()
        return ActionResult(
            ok: false,
            action: "scroll",
            hostTimeNs: nowNs,
            hostTimeNsStr: String(nowNs),
            point: reportedPoint,
            detail: "failed to create scroll CGEvent",
            actionEffect: ActionEffect.none
        )
    }

    static func scroll(at target: Point2D?, deltaY: Int32, durationMs: Int = 120) -> ActionResult {
        var movedCursor = false
        if let target {
            let moveRes = moveCursor(to: target, durationMs: durationMs)
            if !moveRes.ok {
                return ActionResult(
                    ok: false,
                    action: "scroll",
                    hostTimeNs: moveRes.hostTimeNs,
                    hostTimeNsStr: moveRes.hostTimeNsStr,
                    point: target,
                    detail: moveRes.detail ?? "failed to move cursor before scroll",
                    actionEffect: moveRes.actionEffect ?? .unknown
                )
            }
            movedCursor = true
        }
        let wheelRes = scrollWheelOnly(deltaY: deltaY, reportedPoint: target)
        if !wheelRes.ok && movedCursor && wheelRes.actionEffect == ActionEffect.none {
            return ActionResult(
                ok: false,
                action: "scroll",
                hostTimeNs: wheelRes.hostTimeNs,
                hostTimeNsStr: wheelRes.hostTimeNsStr,
                point: target,
                detail: wheelRes.detail,
                actionEffect: ActionEffect.partial
            )
        }
        return wheelRes
    }
}
