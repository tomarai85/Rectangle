/// WindowManager.swift

import Cocoa

class WindowManager {

    private let screenDetection: ScreenDetection
    private let standardWindowMoverChain: [WindowMover]
    private let fixedSizeWindowMoverChain: [WindowMover]
    private let screenSelector: ScreenSelector
    private let targetAdjusterChain: [WindowTargetAdjuster]
    private let delegateProviders: [WindowManagerDelegateProvider]
    private let windowAnimator: WindowAnimator
    private let windowHistory: WindowHistory
    private let sizeConstraint: WindowSizeConstraint
    private var executionID = 0

    init(screenDetection: ScreenDetection = ScreenDetection(),
         windowAnimator: WindowAnimator = WindowAnimator.shared,
         windowHistory: WindowHistory = AppDelegate.windowHistory,
         delegateProviders: [WindowManagerDelegateProvider]? = nil,
         sizeConstraint: WindowSizeConstraint = WindowSizeConstraint()) {

        self.screenDetection = screenDetection
        self.sizeConstraint = sizeConstraint
        self.windowAnimator = windowAnimator
        self.windowHistory = windowHistory
        standardWindowMoverChain = [
            StandardWindowMover(),
            EdgeAlignmentWindowMover(),
            BestEffortWindowMover()
        ]
        
        fixedSizeWindowMoverChain = [
            FixedSizeWindowMover(),
            BestEffortWindowMover()
        ]

        screenSelector = ScreenSelector(screenDetection: screenDetection)

        // Gaps come first: the overlap offset is measured from the gapped frame.
        targetAdjusterChain = [
            GapTargetAdjuster(),
            OverlapOffsetTargetAdjuster()
        ]

        self.delegateProviders = delegateProviders ?? [
            CooperativeResizeDelegateProvider(windowHistory: windowHistory)
        ]
    }

    /// The delegate for a move, or nil when no feature customizes it.
    func moveDelegate(for request: WindowMoveRequest) -> WindowManagerDelegate? {
        for provider in delegateProviders {
            if let delegate = provider.delegate(for: request) { return delegate }
        }
        return nil
    }

    func recordAction(windowId: CGWindowID?,
                      resultingRect: CGRect,
                      action: WindowAction,
                      subAction: SubWindowAction?,
                      incrementCount: Bool = true) {
        windowHistory.recordAction(windowId: windowId, resultingRect: resultingRect, action: action, subAction: subAction, incrementCount: incrementCount)
    }
    
    func execute(_ parameters: ExecutionParameters) {
        // Completion fires exactly once: here, unless a placement or restore took it over.
        var handedOff = false
        defer { if !handedOff { parameters.completion?() } }
        sizeConstraint.hideWarning()

        guard let windowElement = parameters.windowElement ?? AccessibilityElement.getFrontWindowElement()
        else { return reject(parameters) }

        // The window id can be unavailable when macOS stops vending window info
        // after a session transition (#640). Actions still execute; only
        // window-id-keyed history is skipped.
        let windowId = parameters.windowId ?? windowElement.getWindowId()

        if parameters.action == .restore {
            handedOff = restore(windowElement, windowId: windowId, parameters: parameters)
            return
        }

        if Defaults.moveDividerOnSides.enabled, parameters.source == .keyboardShortcut,
           DividerStep.handle(pressed: parameters.action, focused: windowElement, focusedId: windowId) {
            return
        }

        guard let move = planMove(windowElement, windowId: windowId, parameters: parameters),
              !finishIfAlreadyAchieved(move)
        else { return }

        handedOff = true
        perform(move)
    }

    /// Tells the user an action can't be carried out.
    private func reject(_ parameters: ExecutionParameters, reason: String? = nil) {
        NSSound.beep()
        if let reason { Logger.log(reason) }
    }

    // MARK: - Planning

    /// Everything about a move that is settled before any frame is written.
    private struct PlannedMove {
        let parameters: ExecutionParameters
        let windowElement: AccessibilityElement
        let windowId: CGWindowID?
        /// The window's logical frame in AX coordinates: a pending animation's destination, or its frame.
        let currentWindowRect: CGRect
        let currentNormalizedRect: CGRect
        let pendingDestination: CGRect?
        let sourceScreens: UsableScreens
        let ignoreTodo: Bool
        let calcResult: WindowCalculationResult
        let visibleFrameOfDestinationScreen: CGRect
        let isFixedSize: Bool
        let isMovedAcrossDisplays: Bool
        let delegate: WindowManagerDelegate?
        let result: ResultParameters

        var action: WindowAction { parameters.action }

        func complete() { parameters.completion?() }
    }

    /// Returns nil, after beeping, when the action can't be applied to this window.
    private func planMove(_ windowElement: AccessibilityElement, windowId: CGWindowID?,
                          parameters: ExecutionParameters) -> PlannedMove? {
        let action = parameters.action

        guard let screens = screenSelector.screens(for: windowElement, windowId: windowId, parameters: parameters) else {
            reject(parameters, reason: "Unable to obtain usable screens")
            return nil
        }
        let usableScreens = screens.usable
        let sourceScreens = screens.source

        let pendingDestination = windowAnimator.destination(for: windowElement)
        let currentWindowRect = pendingDestination ?? windowElement.frame

        var lastRectangleAction = reconcileHistory(windowId: windowId, currentWindowRect: currentWindowRect,
                                                   updateRestoreRect: parameters.updateRestoreRect)
        if screens.forgetsLastAction, let windowId {
            lastRectangleAction = nil
            windowHistory.lastRectangleActions.removeValue(forKey: windowId)
        }

        let ignoreTodo = windowId.map { TodoManager.isTodoWindow($0) } ?? false

        if windowElement.isSheet == true
            || currentWindowRect.isNull
            || usableScreens.frameOfCurrentScreen.isNull
            || usableScreens.currentScreen.adjustedVisibleFrame(ignoreTodo).isNull {
            reject(parameters, reason: "Window is not snappable or usable screen is not valid")
            return nil
        }

        let currentNormalizedRect = currentWindowRect.screenFlipped
        let currentWindow = Window(id: windowId, rect: currentNormalizedRect)

        let windowCalculation = WindowCalculationFactory.calculationsByAction[action]

        let calculationParams = WindowCalculationParameters(window: currentWindow, usableScreens: usableScreens, action: action, lastAction: lastRectangleAction, ignoreTodo: ignoreTodo)
        guard var calcResult = windowCalculation?.calculate(calculationParams) else {
            reject(parameters, reason: "Nil calculation result")
            return nil
        }

        for adjuster in targetAdjusterChain {
            adjuster.adjust(&calcResult, action: action, windowId: windowId)
        }

        // Derived from the adjusted target, and deliberately not recomputed after a delegate revises it.
        let willResize = action.resizes || calcResult.rect.size != currentNormalizedRect.size
        let isFixedSize = (!windowElement.isResizable() && willResize) || windowElement.isSystemDialog == true
        let visibleFrameOfDestinationScreen = calcResult.resultingScreenFrame ?? calcResult.screen.adjustedVisibleFrame(ignoreTodo)
        let isMovedAcrossDisplays = sourceScreens.currentScreen != calcResult.screen

        let delegate = moveDelegate(for: WindowMoveRequest(calcResult: calcResult,
                                                                 windowId: windowId,
                                                                 isFixedSize: isFixedSize,
                                                                 windowElement: windowElement,
                                                                 action: action,
                                                                 source: parameters.source,
                                                                 currentFrame: currentNormalizedRect,
                                                                 screenFrame: visibleFrameOfDestinationScreen,
                                                                 sourceScreens: sourceScreens,
                                                                 destinationScreenIsCurrentScreen: !isMovedAcrossDisplays,
                                                                 lastRectangleAction: lastRectangleAction))

        if let delegate {
            calcResult = delegate.calcResult
        }

        let result = ResultParameters(windowId: windowId,
                                      action: action,
                                      windowElement: windowElement,
                                      calcResult: calcResult,
                                      usableScreens: sourceScreens,
                                      visibleFrameOfScreen: visibleFrameOfDestinationScreen,
                                      source: parameters.source,
                                      isFixedSize: isFixedSize)

        return PlannedMove(parameters: parameters,
                           windowElement: windowElement,
                           windowId: windowId,
                           currentWindowRect: currentWindowRect,
                           currentNormalizedRect: currentNormalizedRect,
                           pendingDestination: pendingDestination,
                           sourceScreens: sourceScreens,
                           ignoreTodo: ignoreTodo,
                           calcResult: calcResult,
                           visibleFrameOfDestinationScreen: visibleFrameOfDestinationScreen,
                           isFixedSize: isFixedSize,
                           isMovedAcrossDisplays: isMovedAcrossDisplays,
                           delegate: delegate,
                           result: result)
    }

    /// Forgets history for a window moved since Rectangle last placed it, and saves its restore rect.
    /// - Returns: The last action, if it still describes the window
    private func reconcileHistory(windowId: CGWindowID?, currentWindowRect: CGRect,
                                  updateRestoreRect: Bool) -> RectangleAction? {
        var lastRectangleAction = windowId.flatMap { windowHistory.lastRectangleActions[$0] }

        let windowMovedExternally = currentWindowRect != lastRectangleAction?.rect

        if windowMovedExternally {
            lastRectangleAction = nil
            if let windowId {
                windowHistory.lastRectangleActions.removeValue(forKey: windowId)
            }
        }

        if updateRestoreRect, let windowId {
            if windowHistory.restoreRects[windowId] == nil
                || windowMovedExternally {
                windowHistory.restoreRects[windowId] = currentWindowRect
            }
        }

        return lastRectangleAction
    }

    /// Returns true when the window is already where the move would put it, recording that as the action.
    private func finishIfAlreadyAchieved(_ move: PlannedMove) -> Bool {
        // The delegate's check records state, so it only runs without a pending destination.
        guard move.pendingDestination == nil,
              move.delegate?.isAlreadyAchieved() ?? move.currentNormalizedRect.equalTo(move.calcResult.rect)
        else { return false }

        Logger.log("Window is already at its target frame")
        recordAction(windowId: move.windowId, resultingRect: move.currentWindowRect,
                     action: move.calcResult.resultingAction, subAction: move.calcResult.resultingSubAction)
        return true
    }

    // MARK: - Supersession

    /// Supersedes any pending placement or restore; only the newest one may still write frames.
    private func nextExecutionID() -> Int {
        executionID &+= 1
        return executionID
    }

    private func isCurrent(_ id: Int) -> Bool {
        executionID == id
    }

    // MARK: - Restore

    /// - Returns: Whether a deferred restore took over calling the completion
    private func restore(_ windowElement: AccessibilityElement, windowId: CGWindowID?,
                         parameters: ExecutionParameters) -> Bool {
        guard let windowId else {
            reject(parameters)
            return false
        }
        var handedOff = false
        if let restoreRect = windowHistory.restoreRects[windowId] {
            let currentExecutionID = nextExecutionID()
            handedOff = true
            let animation = WindowMoveAnimation.forRestore(to: restoreRect, of: windowElement, source: parameters.source)
            place(windowElement, animation: animation, cancellation: parameters.cancellation) { [weak self] animatedFrame in
                defer { parameters.completion?() }
                guard let self, self.isCurrent(currentExecutionID), animatedFrame == nil else { return }
                windowElement.setFrame(restoreRect)
            }
        }
        windowHistory.lastRectangleActions.removeValue(forKey: windowId)
        return handedOff
    }

    // MARK: - Placement

    /// A planned move that has been accepted and now owns its completion.
    private struct ActivePlacement {
        let move: PlannedMove
        let executionID: Int
        let animated: Bool
    }

    /// The cross-display retries: one straight away, then one once macOS has settled the window.
    private static let crossDisplayRetries: [(delay: DispatchTimeInterval?, message: String)] = [
        (nil, "Window size wasn't applied perfectly across displays. Trying again."),
        (.milliseconds(25), "Final attempt to adjust across displays.")
    ]

    private func perform(_ move: PlannedMove) {
        // Only an accepted move supersedes the prior completion. A rejected or
        // already-achieved request must not discard an animation's needed fallback.
        // A matching logical target is still pending, so it continues through here.
        let calcResult = move.calcResult
        let animation = WindowMoveAnimation.forMove(of: move.windowElement, action: move.action, calcResult: calcResult,
                                                    screenFrame: move.visibleFrameOfDestinationScreen,
                                                    isFixedSize: move.isFixedSize,
                                                    isMovedAcrossDisplays: move.isMovedAcrossDisplays,
                                                    source: move.parameters.source)
        let placement = ActivePlacement(move: move, executionID: nextExecutionID(), animated: animation != nil)

        if animation != nil {
            // Recorded up front so a repeat press during the animation continues the cycle.
            // `finish` then records the achieved frame without counting the action again.
            recordAction(windowId: move.windowId, resultingRect: calcResult.rect.screenFlipped,
                         action: calcResult.resultingAction, subAction: calcResult.resultingSubAction)
        }

        place(move.windowElement, animation: animation,
              cancellation: move.parameters.cancellation) { [self] animatedFrame in
            completePlacement(placement, animatedFrame: animatedFrame)
        }
    }

    /// Runs `completion` straight away in the usual case. Only an animation, or a placement that
    /// must wait for an earlier animation to stop writing, goes through the animator.
    /// - Parameter completion: Receives the frame an animation achieved, or nil to write the frame
    private func place(_ windowElement: AccessibilityElement, animation: WindowMoveAnimation?,
                       cancellation: (() -> Void)?, completion: @escaping (CGRect?) -> Void) {
        guard animation != nil || !windowAnimator.isIdle else { return completion(nil) }
        windowAnimator.place(windowElement, animation: animation, cancellation: cancellation, completion: completion)
    }

    /// Places the window, unless an animation already did, then settles it. Every path ends in one completion.
    private func completePlacement(_ placement: ActivePlacement, animatedFrame: CGRect?) {
        let move = placement.move
        guard isCurrent(placement.executionID) else { return move.complete() }

        // The worker already verified an animated frame. A second AX read on
        // main can stall if the target becomes busy after completion.
        let resultingRect = animatedFrame
            ?? move.delegate?.place(result: move.result) { moveWindow(toRect: $0, result: $1) }
            ?? apply(result: move.result)

        if move.isMovedAcrossDisplays {
            settleAcrossDisplays(placement, resultingRect: resultingRect, retries: Self.crossDisplayRetries[...])
        } else {
            settleOnSourceScreen(placement, resultingRect: resultingRect, animatedFrame: animatedFrame)
        }
    }

    /// Reapplies the target while macOS hasn't given the window its size on the new display.
    private func settleAcrossDisplays(_ placement: ActivePlacement, resultingRect: CGRect,
                                      retries: ArraySlice<(delay: DispatchTimeInterval?, message: String)>) {
        let move = placement.move
        guard move.calcResult.rect.size != resultingRect.size, let retry = retries.first else {
            windowMovedAcrossDisplays(windowElement: move.windowElement, windowId: move.windowId,
                                      resultingRect: resultingRect, destination: move.calcResult.screen,
                                      preservesFocus: move.parameters.preservesFocus)
            return finish(placement, resultingRect: resultingRect)
        }

        Logger.log(retry.message)
        let reapply = { [weak self] in
            guard let self, self.isCurrent(placement.executionID) else { return move.complete() }
            self.settleAcrossDisplays(placement, resultingRect: self.apply(result: move.result),
                                      retries: retries.dropFirst())
        }
        if let delay = retry.delay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: reapply)
        } else {
            reapply()
        }
    }

    private func settleOnSourceScreen(_ placement: ActivePlacement, resultingRect: CGRect, animatedFrame: CGRect?) {
        let move = placement.move
        move.delegate?.moveDidSettle(resultingRect: resultingRect,
                                      screenFrame: move.sourceScreens.currentScreen.adjustedVisibleFrame(move.ignoreTodo))
        // A delegate's cleanup can move the focused window too, so read where it ended up.
        // Otherwise the placement's own read, or the animation's verified frame, still holds.
        let settledRect = move.delegate != nil && animatedFrame == nil ? move.windowElement.frame : resultingRect
        finish(placement, resultingRect: settledRect)
    }

    private func finish(_ placement: ActivePlacement, resultingRect: CGRect) {
        postProcess(result: placement.move.result, resultingRect: resultingRect, incrementCount: !placement.animated)
        placement.move.complete()
    }

    
    /// Move/resize a window based on the calculation results.
    /// - Returns: The rect of the window after applying the window action
    func apply(result: ResultParameters) -> CGRect {
        let newRect = result.calcResult.rect
        if !result.windowElement.frame.screenFlipped.equalTo(newRect) {
            moveWindow(toRect: newRect, result: result)
        }
        return result.windowElement.frame
    }

    func moveWindow(toRect rect: CGRect, result: ResultParameters) {
        let windowMoverChain = result.isFixedSize
        ? fixedSizeWindowMoverChain
        : standardWindowMoverChain
        for windowMover in windowMoverChain {
            windowMover.moveWindow(toRect: rect, resultParameters: result)
        }
    }
    
    func windowMovedAcrossDisplays(windowElement: AccessibilityElement, windowId: CGWindowID?,
                                   resultingRect: CGRect, destination: NSScreen, preservesFocus: Bool) {
        if !preservesFocus {
            windowElement.bringToFront(force: true)
        }
        
        if Defaults.moveCursorAcrossDisplays.userEnabled,
           screenSelector.shouldMoveCursorAcrossDisplays(onto: destination) {
            moveCursor(to: resultingRect.centerPoint, onto: destination, windowId: windowId)
        }
    }

    private func moveCursor(to point: CGPoint, onto screen: NSScreen, windowId: CGWindowID?) {
        warpCursor(to: point)
        screenSelector.didMoveCursor(onto: screen, windowId: windowId)
    }

    func warpCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
    }

    func postProcess(result: ResultParameters, resultingRect: CGRect, incrementCount: Bool = true) {
        let calcResult = result.calcResult

        sizeConstraint.warnIfExceeded(result, resultingRect: resultingRect)
        
        if Defaults.moveCursor.userEnabled, result.source == .keyboardShortcut {
            moveCursor(to: resultingRect.centerPoint, onto: calcResult.screen, windowId: result.windowId)
        }
        
        recordAction(windowId: result.windowId, resultingRect: resultingRect, action: calcResult.resultingAction, subAction: calcResult.resultingSubAction, incrementCount: incrementCount)

        let requestedRect = calcResult.rect.screenFlipped
        var evidence: [String: Any] = ["action": calcResult.resultingAction.name,
                                      "achieved": [resultingRect.minX, resultingRect.minY, resultingRect.width, resultingRect.height],
                                      "requested": [requestedRect.minX, requestedRect.minY, requestedRect.width, requestedRect.height]]
        if let windowId = result.windowId {
            evidence["windowID"] = windowId
            if let restore = windowHistory.restoreRects[windowId] {
                evidence["restore"] = [restore.minX, restore.minY, restore.width, restore.height]
            }
        }
        DiagnosticTrace.event("window-action-achieved", fields: evidence)
        Notification.Name.windowActionCompleted.post()
        
        if Logger.logging {
            var logItems = ["\(result.action.name)",
                            "display: \(result.visibleFrameOfScreen.debugDescription)",
                            "calculatedRect: \(result.calcResult.rect.screenFlipped.debugDescription)",
                            "resultRect: \(resultingRect.debugDescription)",
                            "srcScreen: \(result.usableScreens.currentScreen.localizedName)",
                            "destScreen: \(calcResult.screen.localizedName)"]
            if let resultScreens = screenDetection.detectScreens(using: result.windowElement) {
                logItems.append("resultScreen: \(resultScreens.currentScreen.localizedName)")
            }
            Logger.log(logItems.joined(separator: ", "))
        }
    }
}

struct ResultParameters {
    let windowId: CGWindowID?
    let action: WindowAction
    let windowElement: AccessibilityElement
    let calcResult: WindowCalculationResult
    let usableScreens: UsableScreens
    let visibleFrameOfScreen: CGRect
    let source: ExecutionSource
    let isFixedSize: Bool
}

struct RectangleAction {
    let action: WindowAction
    let subAction: SubWindowAction?
    let rect: CGRect
    let count: Int
    
    init(action: WindowAction, subAction: SubWindowAction? = nil, rect: CGRect, count: Int = 0) {
        self.action = action
        self.subAction = subAction
        self.rect = rect
        self.count = count
    }
}

struct ExecutionParameters {
    let action: WindowAction
    let updateRestoreRect: Bool
    let screen: NSScreen?
    let windowElement: AccessibilityElement?
    let windowId: CGWindowID?
    let source: ExecutionSource
    /// For a window that needn't be the focused one, which acting on it
    /// mustn't bring forward.
    let preservesFocus: Bool
    let completion: (() -> Void)?
    // Cancellation cleanup must not run placement completion or fallback work.
    let cancellation: (() -> Void)?

    init(_ action: WindowAction, updateRestoreRect: Bool = true, screen: NSScreen? = nil, windowElement: AccessibilityElement? = nil, windowId: CGWindowID? = nil, source: ExecutionSource = .keyboardShortcut, preservesFocus: Bool = false, completion: (() -> Void)? = nil, cancellation: (() -> Void)? = nil) {
        self.action = action
        self.updateRestoreRect = updateRestoreRect
        self.screen = screen
        self.windowElement = windowElement
        self.windowId = windowId
        self.source = source
        self.preservesFocus = preservesFocus
        self.completion = completion
        self.cancellation = cancellation
    }
}

enum ExecutionSource {
    case keyboardShortcut, dragToSnap, menuItem, url, titleBar, newWindow

}

/// Moves the divider between the focused window and the window beside it one step toward the
/// pressed arrow. Left/Right move the divider of a side-by-side pair, Up/Down the divider of a stacked
/// pair: 1:4, 1:3, 1:2, 1:1, 2:1, 3:1, 4:1, stopping at either end, or earlier where a window will not
/// get any smaller. Which of the two is focused does not matter. The pair is judged by ratio, not by
/// exact pixels. Presses that come faster than `settle` are added up and applied as one resize.
enum DividerStep {
    static let shares: [CGFloat] = [1.0 / 5, 1.0 / 4, 1.0 / 3, 1.0 / 2, 2.0 / 3, 3.0 / 4, 4.0 / 5]
    static let settle: TimeInterval = 0.15

    enum Axis { case horizontal, vertical }

    /// In Rectangle's flipped frames y grows upward, so the "low" window of a stacked pair is the bottom one.
    struct Press {
        let axis: Axis
        let towardLow: Bool

        init?(_ action: WindowAction) {
            switch action {
            case .leftHalf: self.init(axis: .horizontal, towardLow: true)
            case .rightHalf: self.init(axis: .horizontal, towardLow: false)
            case .bottomHalf: self.init(axis: .vertical, towardLow: true)
            case .topHalf: self.init(axis: .vertical, towardLow: false)
            default: return nil
            }
        }

        private init(axis: Axis, towardLow: Bool) {
            self.axis = axis
            self.towardLow = towardLow
        }
    }

    struct Other {
        let element: AccessibilityElement
        let frame: CGRect
    }

    private struct Pending {
        let axis: Axis
        let focused: AccessibilityElement
        let focusedId: CGWindowID
        let neighbor: AccessibilityElement
        let neighborId: CGWindowID
        let focusedIsLow: Bool
        let screen: CGRect
        var share: CGFloat
    }

    private static var pending: Pending?
    /// The last applied split, trusted for a second while slow apps are still catching up to it.
    private static var lastState: Pending?
    private static var lastApplied = Date.distantPast
    private static var scheduled: DispatchWorkItem?
    /// Sizes a window refused to go below along an axis, learned when it pushed back.
    private static var learnedMin = [String: CGFloat]()

    private static func lo(_ r: CGRect, _ axis: Axis) -> CGFloat { axis == .horizontal ? r.minX : r.minY }
    private static func hi(_ r: CGRect, _ axis: Axis) -> CGFloat { axis == .horizontal ? r.maxX : r.maxY }
    private static func length(_ r: CGRect, _ axis: Axis) -> CGFloat { axis == .horizontal ? r.width : r.height }
    private static func crossOverlap(_ a: CGRect, _ b: CGRect, _ axis: Axis) -> CGFloat {
        axis == .horizontal ? min(a.maxY, b.maxY) - max(a.minY, b.minY) : min(a.maxX, b.maxX) - max(a.minX, b.minX)
    }
    private static func crossLength(_ r: CGRect, _ axis: Axis) -> CGFloat { axis == .horizontal ? r.height : r.width }

    private static func minLength(_ element: AccessibilityElement, _ id: CGWindowID, _ axis: Axis) -> CGFloat {
        let reported = axis == .horizontal ? element.minimumSize?.width : element.minimumSize?.height
        return max(reported ?? 0, learnedMin["\(id)-\(axis)"] ?? 0)
    }

    /// The two frames with the divider at `share` of the screen, measured from its low edge.
    static func frames(_ share: CGFloat, screen: CGRect, axis: Axis) -> (low: CGRect, high: CGRect) {
        let cut = (length(screen, axis) * share).rounded()
        switch axis {
        case .horizontal:
            return (CGRect(x: screen.minX, y: screen.minY, width: cut, height: screen.height),
                    CGRect(x: screen.minX + cut, y: screen.minY, width: screen.width - cut, height: screen.height))
        case .vertical:
            return (CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: cut),
                    CGRect(x: screen.minX, y: screen.minY + cut, width: screen.width, height: screen.height - cut))
        }
    }

    /// Whether both windows keep their minimum sizes with the divider at `share`.
    static func fits(_ share: CGFloat, screen: CGRect, axis: Axis, lowMin: CGFloat, highMin: CGFloat) -> Bool {
        let f = frames(share, screen: screen, axis: axis)
        return length(f.low, axis) >= lowMin && length(f.high, axis) >= highMin
    }

    /// Returns false when the focused window has no window beside it on that axis, so the normal half action runs.
    static func handle(pressed action: WindowAction, focused: AccessibilityElement, focusedId: CGWindowID?) -> Bool {
        guard let press = Press(action), let focusedId else { return false }
        let axis = press.axis

        var state: Pending
        if let current = pending, current.focusedId == focusedId, current.axis == axis {
            state = current
        } else if let recent = lastState, recent.focusedId == focusedId, recent.axis == axis,
                  Date().timeIntervalSince(lastApplied) < 1.0 {
            state = recent
        } else {
            let focusedFrame = focused.frame.screenFlipped
            let center = CGPoint(x: focusedFrame.midX, y: focusedFrame.midY)
            guard let screen = (NSScreen.screens.first { $0.frame.contains(center) })?.visibleFrame else { return false }
            let others = AccessibilityElement.getAllWindowElements().compactMap { element -> Other? in
                guard let id = element.getWindowId(), id != focusedId,
                      element.isWindow == true, element.isMinimized != true, element.isResizable() else { return nil }
                return Other(element: element, frame: element.frame.screenFlipped)
            }
            guard let other = neighbor(of: focusedFrame, among: others, screen: screen, axis: axis),
                  let otherId = other.element.getWindowId() else { return false }
            let focusedIsLow = lo(focusedFrame, axis) + length(focusedFrame, axis) / 2 < lo(other.frame, axis) + length(other.frame, axis) / 2
            let low = focusedIsLow ? focusedFrame : other.frame
            let high = focusedIsLow ? other.frame : focusedFrame
            let share = ((hi(low, axis) + lo(high, axis)) / 2 - lo(screen, axis)) / length(screen, axis)
            state = Pending(axis: axis, focused: focused, focusedId: focusedId, neighbor: other.element, neighborId: otherId,
                            focusedIsLow: focusedIsLow, screen: screen, share: share)
        }

        let next = nextShare(from: state.share, towardLow: press.towardLow)
        let focusedMin = minLength(state.focused, state.focusedId, axis)
        let neighborMin = minLength(state.neighbor, state.neighborId, axis)
        guard abs(next - state.share) > 0.001,
              fits(next, screen: state.screen, axis: axis,
                   lowMin: state.focusedIsLow ? focusedMin : neighborMin,
                   highMin: state.focusedIsLow ? neighborMin : focusedMin)
        else { return true }
        state.share = next
        pending = state

        scheduled?.cancel()
        let wait = max(0, settle - Date().timeIntervalSince(lastApplied))
        let work = DispatchWorkItem { apply() }
        scheduled = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        return true
    }

    /// One clean move per window: a window that grows moves first and then grows, one that shrinks
    /// shrinks first and then moves, so it never pokes past the screen edge or over its neighbor.
    private static func place(_ element: AccessibilityElement, _ rect: CGRect) {
        let current = element.frame
        let growing = rect.width > current.width || rect.height > current.height
        element.setFrame(rect.screenFlipped, adjustSizeFirst: !growing)
    }

    private static func apply() {
        guard let state = pending else { return }
        pending = nil
        lastState = state
        scheduled = nil
        lastApplied = Date()
        let axis = state.axis
        let f = frames(state.share, screen: state.screen, axis: axis)
        let focusedRect = state.focusedIsLow ? f.low : f.high
        let neighborRect = state.focusedIsLow ? f.high : f.low
        if length(focusedRect, axis) < length(state.focused.frame, axis) {
            place(state.focused, focusedRect)
            place(state.neighbor, neighborRect)
        } else {
            place(state.neighbor, neighborRect)
            place(state.focused, focusedRect)
        }
        settleRefusal(state, low: f.low, high: f.high)
    }

    /// A window that stayed bigger than asked keeps its size; the other one takes the rest of the screen,
    /// and the refused size is remembered so the next press stops there instead of trying again.
    private static func settleRefusal(_ state: Pending, low: CGRect, high: CGRect) {
        let axis = state.axis
        let lowElement = state.focusedIsLow ? state.focused : state.neighbor
        let highElement = state.focusedIsLow ? state.neighbor : state.focused
        let lowId = state.focusedIsLow ? state.focusedId : state.neighborId
        let highId = state.focusedIsLow ? state.neighborId : state.focusedId
        let lowActual = length(lowElement.frame, axis)
        let highActual = length(highElement.frame, axis)
        let total = length(state.screen, axis)
        if lowActual > length(low, axis) + 2 {
            learnedMin["\(lowId)-\(axis)"] = lowActual
            let f = frames(lowActual / total, screen: state.screen, axis: axis)
            place(lowElement, f.low)
            place(highElement, f.high)
        } else if highActual > length(high, axis) + 2 {
            learnedMin["\(highId)-\(axis)"] = highActual
            let f = frames((total - highActual) / total, screen: state.screen, axis: axis)
            place(lowElement, f.low)
            place(highElement, f.high)
        }
    }

    /// The window beside `focused` on `axis`: facing edges within 4% of the screen, sharing at least half the other side.
    static func neighbor(of focused: CGRect, among others: [Other], screen: CGRect, axis: Axis) -> Other? {
        let reach = length(screen, axis) * 0.04
        return others
            .filter { other in
                let f = other.frame
                guard !f.isNull, f.intersection(screen).width * f.intersection(screen).height >= f.width * f.height * 0.5 else { return false }
                guard crossOverlap(f, focused, axis) >= min(crossLength(f, axis), crossLength(focused, axis)) * 0.5 else { return false }
                return abs(lo(f, axis) - hi(focused, axis)) <= reach || abs(lo(focused, axis) - hi(f, axis)) <= reach
            }
            .min { a, b in edgeGap(a.frame, focused, axis) < edgeGap(b.frame, focused, axis) }
    }

    private static func edgeGap(_ a: CGRect, _ b: CGRect, _ axis: Axis) -> CGFloat {
        min(abs(lo(a, axis) - hi(b, axis)), abs(lo(b, axis) - hi(a, axis)))
    }

    static func nextShare(from current: CGFloat, towardLow: Bool) -> CGFloat {
        let tolerance: CGFloat = 0.02
        return towardLow
            ? shares.last { $0 < current - tolerance } ?? shares[0]
            : shares.first { $0 > current + tolerance } ?? shares[shares.count - 1]
    }
}
