import Foundation
import StereoStudioCore

/// レシピ Undo/Redo 状態の不変スナップショット（ViewModel の @Published 同期用）
struct RecipeUndoState: Equatable, Sendable {
    let canUndo: Bool
    let canRedo: Bool
    let undoActionName: String?
    let redoActionName: String?
}

/// メイン画面レシピ編集（FolderItemSettings）の Undo/Redo およびスライダードラッグ1手まとめトランザクションを管理する
/// 非 ObservableObject コントローラ（UI 通知は親 ViewStereoViewModel の @Published へ明示同期する）
@MainActor
final class StereoRecipeUndoController {
    private let history: StudioSnapshotUndoStack<FolderItemSettings>
    private var pendingSliderSnapshot: FolderItemSettings? = nil
    private var pendingSliderActionName: String? = nil
    private(set) var isApplyingUndoRedo: Bool = false

    init(maxDepth: Int = 50) {
        self.history = StudioSnapshotUndoStack<FolderItemSettings>(maxDepth: maxDepth)
    }

    var currentState: RecipeUndoState {
        RecipeUndoState(
            canUndo: history.canUndo,
            canRedo: history.canRedo,
            undoActionName: history.undoActionName,
            redoActionName: history.redoActionName
        )
    }

    @discardableResult
    func clear() -> RecipeUndoState {
        history.clear()
        pendingSliderSnapshot = nil
        pendingSliderActionName = nil
        return currentState
    }

    @discardableResult
    func push(_ snapshot: FolderItemSettings, actionName: String? = nil) -> RecipeUndoState {
        guard !isApplyingUndoRedo else { return currentState }
        history.push(snapshot, actionName: actionName) { $0.isSameValues(as: $1) }
        return currentState
    }

    func beginSliderTransaction(snapshotProvider: () -> FolderItemSettings, actionName: String? = nil) {
        guard !isApplyingUndoRedo else { return }
        if pendingSliderSnapshot == nil {
            pendingSliderSnapshot = snapshotProvider()
            pendingSliderActionName = actionName
        }
    }

    @discardableResult
    func endSliderTransaction(currentSnapshot: FolderItemSettings) -> RecipeUndoState? {
        guard let startSnap = pendingSliderSnapshot else { return nil }
        let actionName = pendingSliderActionName
        pendingSliderSnapshot = nil
        pendingSliderActionName = nil
        guard !startSnap.isSameValues(as: currentSnapshot) else {
            return nil
        }
        return push(startSnap, actionName: actionName)
    }

    @discardableResult
    func performUndo(
        currentSnapshot: FolderItemSettings,
        apply: (FolderItemSettings) -> Void
    ) -> RecipeUndoState? {
        guard let prev = history.undo(currentSnapshot: currentSnapshot) else { return nil }
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }
        apply(prev)
        return currentState
    }

    @discardableResult
    func performRedo(
        currentSnapshot: FolderItemSettings,
        apply: (FolderItemSettings) -> Void
    ) -> RecipeUndoState? {
        guard let next = history.redo(currentSnapshot: currentSnapshot) else { return nil }
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }
        apply(next)
        return currentState
    }
}
