import AppKit
import Foundation

extension AppStore {
    /// Filters and deduplicates `.gitignore` targets by their formatted rule while preserving order.
    static func validGitignoreTargets(_ targets: [GitIgnore.Target]) -> [GitIgnore.Target] {
        var seen = Set<String>()
        var valid: [GitIgnore.Target] = []
        for target in targets {
            guard let clean = GitIgnore.cleanRelativePath(target.path),
                  let rule = GitIgnore.formattedRule(for: GitIgnore.Target(path: clean, isDirectory: target.isDirectory)),
                  seen.insert(rule).inserted else {
                continue
            }
            valid.append(GitIgnore.Target(path: clean, isDirectory: target.isDirectory))
        }
        return valid
    }

    /// Localized menu title for adding `targets` to `.gitignore`, or `nil` when no target is valid.
    static func gitignoreMenuTitle(for targets: [GitIgnore.Target]) -> String? {
        let valid = validGitignoreTargets(targets)
        guard !valid.isEmpty else { return nil }
        if valid.count == 1 {
            return valid[0].isDirectory
                ? L("Add Folder to .gitignore", "将文件夹加入 .gitignore")
                : L("Add to .gitignore", "将文件加入 .gitignore")
        }
        if valid.allSatisfy({ !$0.isDirectory }) {
            return L("Add to .gitignore", "将所选文件加入 .gitignore")
        }
        return L("Add to .gitignore", "将所选项加入 .gitignore")
    }

    /// Resolves `.gitignore` targets for a right-clicked row in a change list.
    func gitignoreTargets(for row: ChangeRow, in project: Project, allowMultiSelection: Bool) -> [GitIgnore.Target] {
        if allowMultiSelection,
           project.selectedChangeIDs.count > 1,
           project.selectedChangeIDs.contains(row.id) {
            let files = editTargets(for: row, in: project)
            return Self.validGitignoreTargets(files.map { GitIgnore.Target(path: $0.path, isDirectory: false) })
        }
        if let file = row.file {
            return Self.validGitignoreTargets([GitIgnore.Target(path: file.path, isDirectory: false)])
        }
        if let directoryPath = Self.directoryPath(fromChangeRowID: row.id) {
            return Self.validGitignoreTargets([GitIgnore.Target(path: directoryPath, isDirectory: true)])
        }
        return []
    }

    @discardableResult
    func addGitignoreMenuItem(for targets: [GitIgnore.Target], in project: Project, to menu: NSMenu) -> Bool {
        let valid = Self.validGitignoreTargets(targets)
        guard let title = Self.gitignoreMenuTitle(for: valid) else { return false }
        menu.addItem(ClosureMenuItem(title) { [weak self, weak project] in
            guard let self, let project else { return }
            self.addToGitignore(valid, in: project)
        })
        return true
    }

    func addToGitignore(_ targets: [GitIgnore.Target], in project: Project) {
        let valid = Self.validGitignoreTargets(targets)
        guard !valid.isEmpty else { return }

        let rootURL = project.url
        let projectID = project.id
        let gitignoreURL = GitIgnore.gitignoreURL(in: rootURL).standardizedFileURL
        if viewer.isDirty, viewer.request?.fileURL.standardizedFileURL == gitignoreURL {
            guard viewer.saveEdits() else { return }
        }

        Task { @MainActor [weak self, weak project] in
            let writeResult: Result<GitIgnore.UpdateResult, Error> = await Task.detached(priority: .userInitiated) {
                Result { try GitIgnore.add(valid, in: rootURL) }
            }.value

            guard let self else { return }

            let result: GitIgnore.UpdateResult
            switch writeResult {
            case .success(let updated):
                result = updated
            case .failure(let error):
                if self.selectedProjectID == projectID {
                    self.showFailure(L("Could not update .gitignore", "无法更新 .gitignore"), error)
                }
                return
            }

            guard result.didModifyFile else {
                guard self.selectedProjectID == projectID else { return }
                let label = Self.gitignoreDisplayLabel(for: valid[0])
                self.showToast(
                    valid.count == 1
                        ? L("\(label) is already in .gitignore", "\(label) 已在 .gitignore 中")
                        : L("All selected items are already in .gitignore", "所选项均已在 .gitignore 中")
                )
                return
            }

            if self.viewer.request?.root == rootURL,
               self.viewer.request?.fileURL.standardizedFileURL == gitignoreURL {
                self.viewer.reload()
            }
            if let project, self.projects.contains(where: { $0.id == projectID }) {
                project.invalidateFiles()
                project.refresh()
                if project.tab == .files {
                    project.loadTree()
                }
            }

            let addedSet = Set(result.addedRules)
            let addedTargets = valid.filter { target in
                GitIgnore.formattedRule(for: target).map(addedSet.contains) ?? false
            }
            let count = result.addedRules.count
            let label = addedTargets.first.map(Self.gitignoreDisplayLabel(for:)) ?? result.addedRules[0]
            let queryPaths = addedTargets.map { $0.isDirectory ? "\($0.path)/" : $0.path }

            let hasTracked = await Git.containsTrackedPath(queryPaths, in: rootURL)
            guard self.selectedProjectID == projectID else { return }
            if hasTracked {
                self.showToast(
                    count == 1
                        ? L("Added \(label) to .gitignore (already tracked by Git — untrack to stop tracking changes)",
                            "已将 \(label) 加入 .gitignore（已被 Git 跟踪，需取消跟踪才会停止追踪改动）")
                        : L("Added \(count) items to .gitignore (some are already tracked by Git — untrack to stop tracking changes)",
                            "已将 \(count) 项加入 .gitignore（其中包含已被 Git 跟踪的文件，需取消跟踪才会停止追踪改动）")
                )
            } else {
                self.showToast(
                    count == 1
                        ? L("Added \(label) to .gitignore", "已将 \(label) 加入 .gitignore")
                        : L("Added \(count) items to .gitignore", "已将 \(count) 项加入 .gitignore")
                )
            }
        }
    }

    private static func directoryPath(fromChangeRowID id: String) -> String? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "d" else { return nil }
        return String(parts[2])
    }

    private static func gitignoreDisplayLabel(for target: GitIgnore.Target) -> String {
        let name = (target.path as NSString).lastPathComponent
        let base = name.isEmpty ? target.path : name
        return target.isDirectory ? "\(base)/" : base
    }
}
