import UIKit
import MozcFlickShared

/// No free text and no keyboard/proxy actions. Both entry points use the same
/// seven groups and the exact same 24 leaf codes as the existing activity check.
@MainActor
enum TaskCategoryMenu {
    typealias Load = (@escaping ([TaskCategoryTarget]?) -> Void) -> Void
    typealias Save = (TaskCategoryTarget, String) -> Bool

    /// Keep the distinguishing code and the previous date visible in narrow
    /// native menus. This is formatting only; actions always retain the real ID.
    static func caption(_ label: String, key: String) -> (title: String, subtitle: String?) {
        guard key.hasPrefix("task_"), label.contains("（#") else { return (label, nil) }
        let tag = TaskCategoryTarget.displayTag(for: key)
        guard let separator = label.range(of: "（\(tag)）・") else { return (label, nil) }
        let kind = String(label[..<separator.lowerBound])
        guard ResearchActivityCatalog.categories.contains(where: {
            $0.activities.contains(where: { $0.label == kind })
        }) else { return (label, nil) }
        let detail = String(label[separator.upperBound...]).replacingOccurrences(
            of: #"^前回(\d{1,2}月\d{1,2}日)の(\d{1,2}時)に確認した作業"#,
            with: "前回 $1 $2", options: .regularExpression)
        return ("\(kind) \(tag)", detail)
    }

    static func choices(for target: TaskCategoryTarget, pick: @escaping (String) -> Void) -> [UIMenuElement] {
        var items: [UIMenuElement] = ResearchActivityCatalog.categories.map { group in
            UIMenu(title: group.label, children: group.activities.map { item in
                UIAction(title: item.label, state: target.activity == item.value ? .on : .off) { _ in
                    pick(item.value)
                }
            })
        }
        if target.activity != nil {
            items.append(UIAction(title: "未分類に戻す", image: UIImage(systemName: "tag.slash")) { _ in
                pick(TaskCategoryTarget.clear)
            })
        }
        return items
    }

    static func history(_ targets: [TaskCategoryTarget]?, readOnly: Bool = false,
                        pick: @escaping (TaskCategoryTarget, String) -> Void) -> [UIMenuElement] {
        guard let targets, !targets.isEmpty else {
            let title = targets == nil ? "作業の一覧を取得できませんでした" : "確認済みの作業はまだありません"
            return [UIAction(title: title, attributes: .disabled) { _ in }]
        }
        if readOnly {
            let notice = UIAction(title: "確認が表示されている間は閲覧のみ", attributes: .disabled) { _ in }
            let rows = targets.map { task in
                let text = caption(task.title, key: task.classID)
                return UIAction(title: text.title, subtitle: text.subtitle, attributes: .disabled) { _ in }
            }
            return [notice] + rows
        }
        // A long history should not allocate 24 buttons per ID up front.
        return targets.map { task in
            let text = caption(task.title, key: task.classID)
            return UIMenu(title: text.title, subtitle: text.subtitle, children: [UIDeferredMenuElement.uncached { done in
                done(choices(for: task) { pick(task, $0) })
            }])
        }
    }
}
