import XCTest
@testable import DifKit

final class FileFilterListTests: XCTestCase {

    func testSampleExcludeTestsSingleRegexAccuracy() {
        let sample = FileFilterList.sampleExcludeTests(isChinese: true)
        XCTAssertEqual(sample.mode, .exclude)
        XCTAssertTrue(sample.isSample)
        XCTAssertEqual(sample.parsedRuleLines.count, 1, "Sample list should have exactly one regex rule")
        XCTAssertTrue(sample.invalidRuleLines.isEmpty)

        let compiled = CompiledFileFilter(lists: [sample])
        XCTAssertTrue(compiled.isActive)

        // Should exclude multi-language test files and test directories.
        let excludedPaths = [
            "gamecore/net/msgchat_test.go",
            "gamecore/playertransfer/audit_test.go",
            "test.go",
            "a/b/UPPER_TEST.GO",
            "Tests/DifTests/AIHunkGrouperTests.swift",
            "Sources/FooTests.swift",
            "src/UserServiceTest.java",
            "web/button.test.ts",
            "web/card.spec.tsx",
            "scripts/test_migration.py",
            "src/__tests__/modal.js",
            "testdata/fixture.json",
            "spec/models/user_spec.rb",
        ]
        for path in excludedPaths {
            XCTAssertFalse(compiled.matches(path: path), "Expected test file to be excluded: \(path)")
        }

        // Should NOT exclude production files containing "test" substrings.
        let keptPaths = [
            "gamecore/net/common.go",
            "appprivate/testclient/msg.go",
            "gamecore/player/contest.go",
            "gamecore/player/latest.go",
            "pkg/manifest.go",
            "pkg/testing.go",
            "Config/gamedata/eventmoltenwarfront.xlsx",
            "datastruct/league.go",
        ]
        for path in keptPaths {
            XCTAssertTrue(compiled.matches(path: path), "Expected production file to be kept: \(path)")
        }
    }

    func testCombiningMultipleExcludeAndIncludeLists() {
        let excludeTests = FileFilterList.sampleExcludeTests(isChinese: false)
        let excludeData = FileFilterList(
            name: "Exclude Data",
            mode: .exclude,
            patternsText: """
            # Ignore binary spreadsheets and CSVs
            \\.xlsx$
            ^csv/data/
            """
        )
        let onlyGo = FileFilterList(name: "Go Only", mode: .include, patternsText: #"\.go$"#)
        let onlySQL = FileFilterList(name: "SQL Only", mode: .include, patternsText: #"\.sql$"#)
        let emptyInclude = FileFilterList(name: "Empty", mode: .include, patternsText: "# comment only\n   \n")

        // 1. Multiple exclude lists: union of exclusions.
        let multiExclude = CompiledFileFilter(lists: [excludeTests, excludeData])
        XCTAssertFalse(multiExclude.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(multiExclude.matches(path: "Config/gamedata/eventmoltenwarfront.xlsx"))
        XCTAssertFalse(multiExclude.matches(path: "csv/data/items.csv"))
        XCTAssertTrue(multiExclude.matches(path: "gamecore/net/common.go"))
        XCTAssertTrue(multiExclude.matches(path: "db/init.sql"))

        // 2. Multiple include lists: union of inclusions.
        let multiInclude = CompiledFileFilter(lists: [onlyGo, onlySQL])
        XCTAssertTrue(multiInclude.matches(path: "gamecore/net/common.go"))
        XCTAssertTrue(multiInclude.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertTrue(multiInclude.matches(path: "db/init.sql"))
        XCTAssertFalse(multiInclude.matches(path: "README.md"))
        XCTAssertFalse(multiInclude.matches(path: "Config/gamedata/eventmoltenwarfront.xlsx"))

        // 3. Combined include + exclude lists: must match any include AND match no exclude.
        let combined = CompiledFileFilter(lists: [onlyGo, onlySQL, excludeTests, excludeData])
        XCTAssertTrue(combined.matches(path: "gamecore/net/common.go"))
        XCTAssertTrue(combined.matches(path: "db/init.sql"))
        XCTAssertFalse(combined.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(combined.matches(path: "README.md"))
        XCTAssertFalse(combined.matches(path: "Config/gamedata/eventmoltenwarfront.xlsx"))

        // 4. Empty list is treated as a no-op and does not hide everything.
        let emptyCompiled = CompiledFileFilter(lists: [emptyInclude])
        XCTAssertFalse(emptyCompiled.isActive)
        XCTAssertTrue(emptyCompiled.matches(path: "anything.txt"))
    }

    func testInvalidRegexValidationAndExactPathHelpers() {
        let list = FileFilterList(
            name: "Mixed",
            mode: .exclude,
            patternsText: """
            # comment
            [unclosed
            \\.pb\\.go$
            """
        )
        XCTAssertEqual(list.parsedRuleLines.count, 2)
        XCTAssertEqual(list.validRuleCount, 1)
        XCTAssertEqual(list.invalidRuleLines.count, 1)
        XCTAssertEqual(list.invalidRuleLines[0].lineNumber, 2)

        // Valid rules still work even when another line is invalid.
        let summary = list.validateRules()
        XCTAssertEqual(summary.validRuleCount, 1)
        XCTAssertEqual(summary.invalidRuleLines.count, 1)
        XCTAssertEqual(summary.invalidRuleLines[0].lineNumber, 2)

        let compiled = CompiledFileFilter(lists: [list])
        XCTAssertFalse(compiled.matches(path: "proto/msg.pb.go"))
        XCTAssertTrue(compiled.matches(path: "proto/msg.go"))

        // Leading `/./`, `///././`, and backslash path normalization.
        XCTAssertEqual(FileFilterList.normalizePath("/./pkg/a.go"), "pkg/a.go")
        XCTAssertEqual(FileFilterList.normalizePath("///././a/b.go"), "a/b.go")
        XCTAssertEqual(FileFilterList.normalizePath("\\.\\/pkg\\c.go"), "pkg/c.go")

        // Exact path add / contains / remove with regex metacharacters.
        let path = "Config/gamedata/event(1)+[v2].xlsx"
        let added = list.addingExactPath("./" + path)
        XCTAssertTrue(added.containsExactPath(path))
        XCTAssertTrue(added.matchesAnyRule(path: path))
        XCTAssertFalse(added.matchesAnyRule(path: "Config/gamedata/other.xlsx"))
        let removed = added.removingExactPath(path)
        XCTAssertFalse(removed.containsExactPath(path))
    }

    @MainActor
    func testFreshSettingsCheckingSampleListOnlyPersistsAcrossReload() {
        let suiteName = "FileFilterListTests.FreshSampleToggle.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.fileFilterLists.count, 1)
        let sampleID = settings.fileFilterLists[0].id

        // Without adding or editing any list, only check the built-in sample list.
        settings.toggleFileFilterList(sampleID, for: .changes)
        settings.toggleFileFilterList(sampleID, for: .findInPath)

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes), [sampleID])
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .findInPath), [sampleID])
        XCTAssertFalse(reloaded.compiledFileFilter(for: .changes).matches(path: "gamecore/net/msgchat_test.go"))
    }

    @MainActor
    func testResidualLegacyKeysMigratedAndClearedEvenWhenFileFilterListsJSONExists() {
        let suiteName = "FileFilterListTests.ResidualLegacy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simulate existing `fileFilterListsJSON` alongside residual legacy filter keys.
        let custom = FileFilterList(name: "Custom", mode: .exclude, patternsText: #"\.log$"#)
        if let data = try? JSONEncoder().encode([custom]), let json = String(data: data, encoding: .utf8) {
            defaults.set(json, forKey: "fileFilterListsJSON")
        }
        defaults.set("*.go", forKey: "aiGroupingIncludePatterns")
        defaults.set(true, forKey: "aiGroupingExcludeTestFiles")
        defaults.set(["/repo": ["secret.txt"]], forKey: "aiGroupingBlacklists")
        PopupFileFilter(excludeTestGo: true, onlyGoFiles: true).save(scope: .findInPath, defaults: defaults)
        PopupFileFilter(excludeTestGo: true, onlyGoFiles: false).save(scope: .references, defaults: defaults)

        let settings = Settings(defaults: defaults)

        // Residual legacy keys must be cleared in memory and UserDefaults.
        XCTAssertEqual(settings.aiGroupingIncludePatterns, "")
        XCTAssertFalse(settings.aiGroupingExcludeTestFiles)
        XCTAssertTrue(settings.aiGroupingBlacklists.isEmpty)
        XCTAssertEqual(PopupFileFilter.load(scope: .findInPath, defaults: defaults), PopupFileFilter())
        XCTAssertEqual(PopupFileFilter.load(scope: .references, defaults: defaults), PopupFileFilter())

        // Migrated rules work through unified lists, and clearing unified selections completely disables filtering.
        let groupFilter = settings.aiGroupingFilter(for: URL(fileURLWithPath: "/repo"))
        XCTAssertTrue(groupFilter.matches(path: "main.go"))
        XCTAssertFalse(groupFilter.matches(path: "main_test.go"))
        XCTAssertFalse(groupFilter.matches(path: "secret.txt"))
        XCTAssertFalse(groupFilter.matches(path: "README.md"))

        let repoURL = URL(fileURLWithPath: "/repo")
        settings.clearSelectedFileFilterLists(for: .aiGrouping, projectURL: repoURL)
        XCTAssertFalse(settings.aiGroupingFilter(for: repoURL).isActive)

        let findModel = FindInPathModel(defaults: defaults)
        XCTAssertFalse(findModel.fileFilter.isActive)
        let refModel = ReferencesPickerModel(defaults: defaults)
        XCTAssertFalse(refModel.fileFilter.isActive)
    }

    @MainActor
    func testMutateFileFilterListPreservesSiblingFieldsAndFindPrepareRefilters() {
        let suiteName = "FileFilterListTests.MutateAndPrepare.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let list = settings.addFileFilterList(name: "Initial", mode: .exclude, patternsText: #"\.tmp$"#)
        settings.mutateFileFilterList(id: list.id) { $0.name = "Renamed" }
        settings.mutateFileFilterList(id: list.id) { $0.mode = .include }
        settings.mutateFileFilterList(id: list.id) { $0.patternsText = #"\.go$"# }

        let updated = settings.fileFilterLists.first(where: { $0.id == list.id })
        XCTAssertEqual(updated?.name, "Renamed")
        XCTAssertEqual(updated?.mode, .include)
        XCTAssertEqual(updated?.patternsText, #"\.go$"#)

        // FindInPathModel.prepare(seed: nil) refilters existing cached hits when filter lists changed while closed.
        let projectID = UUID()
        let findModel = FindInPathModel(defaults: defaults)
        findModel.setHitsForTesting([
            FindInPathModel.Hit(id: 0, projectID: projectID, path: "a.go", line: 1, text: "foo", match: nil),
            FindInPathModel.Hit(id: 1, projectID: projectID, path: "a_test.go", line: 2, text: "foo", match: nil),
            FindInPathModel.Hit(id: 2, projectID: projectID, path: "README.md", line: 3, text: "foo", match: nil),
        ])
        XCTAssertEqual(findModel.hits.count, 3)

        // Filter down to 0 hits, then switch to Exclude Tests and reopen via prepare(seed: nil).
        findModel.compiledFileFilterOverrideForTesting = CompiledFileFilter(lists: [
            FileFilterList(name: "Rust Only", mode: .include, patternsText: #"\.rs$"#)
        ])
        findModel.prepare(seed: nil)
        XCTAssertEqual(findModel.hits.count, 0)

        findModel.compiledFileFilterOverrideForTesting = CompiledFileFilter(lists: [
            FileFilterList.sampleExcludeTests(isChinese: true)
        ])
        findModel.prepare(seed: nil)
        XCTAssertEqual(findModel.hits.map(\.path), ["a.go", "README.md"])
    }

    @MainActor
    func testShortcutGroupCreationApplyPersistenceAndDeletePolicies() {
        let suiteName = "FileFilterListTests.ShortcutGroups.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let listA = settings.fileFilterLists[0] // sample exclude tests
        let listB = settings.addFileFilterList(name: "排除配置表", mode: .exclude, patternsText: #"\.xlsx$"#)
        let listC = settings.addFileFilterList(name: "排除生成代码", mode: .exclude, patternsText: #"\.pb\.go$"#)
        let listD = settings.addFileFilterList(name: "仅 Go 文件", mode: .include, patternsText: #"\.go$"#)

        // Bundle 3 of 4 lists into a named shortcut group.
        let dailyGroup = settings.addFileFilterGroup(name: "日常开发", listIDs: [listA.id, listB.id, listC.id])
        let goGroup = settings.addFileFilterGroup(name: "后端核心", listIDs: [listA.id, listD.id])
        let emptyGroup = settings.addFileFilterGroup(name: "空组合", listIDs: [])

        // Empty group must not match an empty selection and applying it is a safe no-op.
        XCTAssertNil(settings.matchingFileFilterGroup(for: .changes))
        settings.applyFileFilterGroup(emptyGroup.id, for: .changes)
        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .changes).isEmpty)

        // One-click apply of dailyGroup selects all 3 lists.
        settings.applyFileFilterGroup(dailyGroup.id, for: .changes)
        XCTAssertEqual(Set(settings.selectedFileFilterListIDs(for: .changes)), Set([listA.id, listB.id, listC.id]))
        XCTAssertEqual(settings.matchingFileFilterGroup(for: .changes)?.id, dailyGroup.id)
        let compiled = settings.compiledFileFilter(for: .changes)
        XCTAssertFalse(compiled.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(compiled.matches(path: "Config/gamedata/event.xlsx"))
        XCTAssertFalse(compiled.matches(path: "message/proto.pb.go"))
        XCTAssertTrue(compiled.matches(path: "gamecore/net/common.go"))

        // Switching directly to goGroup replaces selection with goGroup's lists.
        settings.applyFileFilterGroup(goGroup.id, for: .changes)
        XCTAssertEqual(Set(settings.selectedFileFilterListIDs(for: .changes)), Set([listA.id, listD.id]))
        XCTAssertEqual(settings.matchingFileFilterGroup(for: .changes)?.id, goGroup.id)

        // Clicking an already active group toggles it off.
        settings.applyFileFilterGroup(goGroup.id, for: .changes)
        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .changes).isEmpty)

        // Persist and reload shortcut groups across restarts.
        settings.applyFileFilterGroup(dailyGroup.id, for: .changes)
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.fileFilterGroups.count, 3)
        XCTAssertEqual(reloaded.matchingFileFilterGroup(for: .changes)?.id, dailyGroup.id)
        XCTAssertEqual(Set(reloaded.fileFilterGroups(containing: listA.id).map(\.id)), Set([dailyGroup.id, goGroup.id]))

        // Policy 1: Delete listB with `.removeFromGroups` -> dailyGroup stays with [listA, listC].
        reloaded.deleteFileFilterList(id: listB.id, groupPolicy: .removeFromGroups)
        let keptDaily = reloaded.fileFilterGroups.first(where: { $0.id == dailyGroup.id })
        XCTAssertNotNil(keptDaily)
        XCTAssertEqual(keptDaily?.listIDs, [listA.id, listC.id])
        XCTAssertEqual(Set(reloaded.selectedFileFilterListIDs(for: .changes)), Set([listA.id, listC.id]))

        // Policy 2: Delete listA with `.deleteAffectedGroups` -> deletes dailyGroup and goGroup,
        // keeps emptyGroup and keeps other lists (listC, listD) intact!
        reloaded.deleteFileFilterList(id: listA.id, groupPolicy: .deleteAffectedGroups)
        XCTAssertEqual(reloaded.fileFilterGroups.map(\.id), [emptyGroup.id])
        XCTAssertEqual(Set(reloaded.fileFilterLists.map(\.id)), Set([listC.id, listD.id]))

        // Reload after deletion to confirm persistence.
        let finalReload = Settings(defaults: defaults)
        XCTAssertEqual(finalReload.fileFilterGroups.map(\.id), [emptyGroup.id])
        XCTAssertEqual(Set(finalReload.fileFilterLists.map(\.id)), Set([listC.id, listD.id]))
    }

    @MainActor
    func testIdenticalMemberGroupsActiveStateAndGroupMutationsPreserveFilterRevision() {
        let suiteName = "FileFilterListTests.GroupReviewFixes.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let listA = settings.fileFilterLists[0]
        let listB = settings.addFileFilterList(name: "仅 Go", mode: .include, patternsText: #"\.go$"#)

        // Group CRUD mutations must NOT bump `fileFilterRevision`.
        let revBefore = settings.fileFilterRevision
        let group1 = settings.addFileFilterGroup(name: "组合一", listIDs: [listA.id, listB.id])
        let group2 = settings.addFileFilterGroup(name: "组合二", listIDs: [listB.id, listA.id])
        settings.mutateFileFilterGroup(id: group1.id) { $0.name = "组合一（改名）" }
        let tempGroup = settings.addFileFilterGroup(name: "临时组合", listIDs: [listA.id])
        settings.toggleList(listB.id, inFileFilterGroupID: tempGroup.id)
        settings.deleteFileFilterGroup(id: tempGroup.id)
        XCTAssertEqual(settings.fileFilterRevision, revBefore, "Group CRUD must not invalidate compiled filter cache")

        // Applying a group DOES bump `fileFilterRevision` and activates both identical-member groups consistently.
        settings.applyFileFilterGroup(group1.id, for: .changes)
        XCTAssertEqual(settings.fileFilterRevision, revBefore + 1)
        XCTAssertTrue(settings.isFileFilterGroupActive(group1.id, for: .changes))
        XCTAssertTrue(settings.isFileFilterGroupActive(group2.id, for: .changes))

        // Clicking the second identical-member group toggles off consistently with its active highlight.
        settings.applyFileFilterGroup(group2.id, for: .changes)
        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .changes).isEmpty)
        XCTAssertFalse(settings.isFileFilterGroupActive(group1.id, for: .changes))
        XCTAssertFalse(settings.isFileFilterGroupActive(group2.id, for: .changes))
    }

    @MainActor
    func testSettingsPersistenceMultiScopeSelectionAndEmptyListRetention() {
        let suiteName = "FileFilterListTests.Settings.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.fileFilterLists.count, 1)
        XCTAssertTrue(settings.fileFilterLists[0].isSample)

        let sampleID = settings.fileFilterLists[0].id
        let onlyGo = settings.addFileFilterList(name: "仅 Go", mode: .include, patternsText: #"\.go$"#)
        settings.toggleFileFilterList(sampleID, for: .changes)
        settings.toggleFileFilterList(onlyGo.id, for: .changes)
        settings.toggleFileFilterList(sampleID, for: .findInPath)

        // Reload from UserDefaults and confirm multi-scope selections survive.
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.fileFilterLists.count, 2)
        XCTAssertEqual(Set(reloaded.selectedFileFilterListIDs(for: .changes)), Set([sampleID, onlyGo.id]))
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .findInPath), [sampleID])
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .references).isEmpty)

        let changesFilter = reloaded.compiledFileFilter(for: .changes)
        XCTAssertTrue(changesFilter.matches(path: "gamecore/net/common.go"))
        XCTAssertFalse(changesFilter.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(changesFilter.matches(path: "README.md"))

        // Deleting a list cleans up all scope selections.
        reloaded.deleteFileFilterList(id: onlyGo.id)
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes), [sampleID])

        // Deleting ALL lists persists empty array and does not re-seed on reload.
        reloaded.deleteFileFilterList(id: sampleID)
        XCTAssertTrue(reloaded.fileFilterLists.isEmpty)
        let afterAllDeleted = Settings(defaults: defaults)
        XCTAssertTrue(afterAllDeleted.fileFilterLists.isEmpty)
    }

    @MainActor
    func testLegacyFilterSettingsOneTimeMigration() {
        let suiteName = "FileFilterListTests.Migration.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("*.go !*.pb.go", forKey: "aiGroupingIncludePatterns")
        defaults.set(true, forKey: "aiGroupingExcludeTestFiles")
        defaults.set(["/repo": ["Config/gamedata/event.xlsx"]], forKey: "aiGroupingBlacklists")
        PopupFileFilter(excludeTestGo: true, onlyGoFiles: true).save(scope: .findInPath, defaults: defaults)
        PopupFileFilter(excludeTestGo: true, onlyGoFiles: false).save(scope: .references, defaults: defaults)

        let settings = Settings(defaults: defaults)

        // AI grouping migrated filter excludes tests, *.pb.go, and event.xlsx while keeping regular .go files.
        let groupFilter = settings.aiGroupingFilter(for: URL(fileURLWithPath: "/repo"))
        XCTAssertTrue(groupFilter.isActive)
        XCTAssertTrue(groupFilter.matches(path: "gamecore/net/common.go"))
        XCTAssertFalse(groupFilter.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(groupFilter.matches(path: "message/proto.pb.go"))
        XCTAssertFalse(groupFilter.matches(path: "Config/gamedata/event.xlsx"))
        XCTAssertFalse(groupFilter.matches(path: "README.md"))

        // Find in Files migrated to Exclude Tests + Go Files Only.
        let findFilter = settings.compiledFileFilter(for: .findInPath)
        XCTAssertTrue(findFilter.matches(path: "gamecore/net/common.go"))
        XCTAssertFalse(findFilter.matches(path: "gamecore/net/msgchat_test.go"))
        XCTAssertFalse(findFilter.matches(path: "README.md"))

        // References migrated to Exclude Tests only.
        let refFilter = settings.compiledFileFilter(for: .references)
        XCTAssertTrue(refFilter.matches(path: "README.md"))
        XCTAssertFalse(refFilter.matches(path: "gamecore/net/msgchat_test.go"))

        // Legacy flags are cleared so unchecking in the new UI cleanly disables filtering.
        let repoURL = URL(fileURLWithPath: "/repo")
        settings.clearSelectedFileFilterLists(for: .aiGrouping, projectURL: repoURL)
        XCTAssertFalse(settings.aiGroupingFilter(for: repoURL).isActive)
    }

    @MainActor
    func testChangeTreeAndPopupModelsWithCompiledFileFilter() {
        let changes = [
            FileChange(path: "gamecore/net/common.go", kind: .modified),
            FileChange(path: "gamecore/net/msgchat_test.go", kind: .modified),
            FileChange(path: "Config/gamedata/event.xlsx", kind: .modified),
            FileChange(path: "appprivate/testclient/msg.go", kind: .modified),
        ]
        let sample = FileFilterList.sampleExcludeTests(isChinese: true)
        let onlyGo = FileFilterList(name: "Go Only", mode: .include, patternsText: #"\.go$"#)
        let combined = CompiledFileFilter(lists: [sample, onlyGo])

        let ordered = ChangeTree.orderedFiles(
            changes: changes,
            flat: true,
            filter: "",
            splitUnversioned: true,
            fileFilter: combined
        )
        XCTAssertEqual(ordered.map(\.path), ["gamecore/net/common.go", "appprivate/testclient/msg.go"])

        // Combine compiled filter lists with text query.
        let withText = ChangeTree.orderedFiles(
            changes: changes,
            flat: true,
            filter: "testclient",
            splitUnversioned: true,
            fileFilter: combined
        )
        XCTAssertEqual(withText.map(\.path), ["appprivate/testclient/msg.go"])

        // FindInPathModel with compiled filter override.
        let suiteName = "FileFilterListTests.Popups.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let projectID = UUID()
        let findModel = FindInPathModel(defaults: defaults)
        findModel.compiledFileFilterOverrideForTesting = combined
        findModel.setHitsForTesting([
            FindInPathModel.Hit(id: 0, projectID: projectID, path: "gamecore/net/common.go", line: 1, text: "a", match: nil),
            FindInPathModel.Hit(id: 1, projectID: projectID, path: "gamecore/net/msgchat_test.go", line: 2, text: "b", match: nil),
            FindInPathModel.Hit(id: 2, projectID: projectID, path: "Config/gamedata/event.xlsx", line: 3, text: "c", match: nil),
        ])
        XCTAssertEqual(findModel.hits.map(\.path), ["gamecore/net/common.go"])
        XCTAssertTrue(findModel.hasActiveFileFilter)

        // ReferencesPickerModel with compiled filter override.
        let refModel = ReferencesPickerModel(defaults: defaults)
        refModel.compiledFileFilterOverrideForTesting = combined
        let makeRef: (Int, String) -> ReferenceItem = { id, path in
            let url = URL(fileURLWithPath: "/tmp/repo/\(path)")
            let loc = LSPLocation(uri: url.absoluteString, range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 3)))
            return ReferenceItem(id: id, location: loc, fileURL: url, displayPath: path, lineNumber: 1, column: 0, endColumn: 3, linePreview: "foo", matchRangeInPreview: nil, isDeclaration: false)
        }
        refModel.setItemsForTesting(
            symbolName: "foo",
            title: "foo",
            items: [
                makeRef(0, "gamecore/net/common.go"),
                makeRef(1, "gamecore/net/msgchat_test.go"),
                makeRef(2, "README.md"),
            ]
        )
        XCTAssertEqual(refModel.filteredItems.map(\.displayPath), ["gamecore/net/common.go"])
        XCTAssertTrue(refModel.hasActiveFileFilter)
    }

    @MainActor
    func testPerProjectFilterSelectionsPersistIndependently() {
        let suiteName = "FileFilterListTests.PerProject.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let excludeTests = settings.fileFilterLists[0]
        let onlyGo = settings.addFileFilterList(name: "仅 Go", mode: .include, patternsText: #"\.go$"#)
        let onlySQL = settings.addFileFilterList(name: "仅 SQL", mode: .include, patternsText: #"\.sql$"#)
        let goGroup = settings.addFileFilterGroup(name: "Go 审查", listIDs: [excludeTests.id, onlyGo.id])

        let projectA = URL(fileURLWithPath: "/tmp/dif-filter-project-a")
        let projectB = URL(fileURLWithPath: "/tmp/dif-filter-project-b")
        let projectC = URL(fileURLWithPath: "/tmp/dif-filter-project-c")

        // Project A selects shortcut group (excludeTests + onlyGo) for changes, and onlyGo for findInPath.
        settings.applyFileFilterGroup(goGroup.id, for: .changes, projectURL: projectA)
        settings.toggleFileFilterList(onlyGo.id, for: .findInPath, projectURL: projectA)

        // Project B selects onlySQL for changes, and excludeTests for aiGrouping.
        settings.toggleFileFilterList(onlySQL.id, for: .changes, projectURL: projectB)
        settings.toggleFileFilterList(excludeTests.id, for: .aiGrouping, projectURL: projectB)

        // Selections are isolated across projects and do not leak to an untouched project C.
        XCTAssertEqual(Set(settings.selectedFileFilterListIDs(for: .changes, projectURL: projectA)), Set([excludeTests.id, onlyGo.id]))
        XCTAssertTrue(settings.isFileFilterGroupActive(goGroup.id, for: .changes, projectURL: projectA))
        XCTAssertEqual(settings.selectedFileFilterListIDs(for: .changes, projectURL: projectB), [onlySQL.id])
        XCTAssertFalse(settings.isFileFilterGroupActive(goGroup.id, for: .changes, projectURL: projectB))
        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .changes, projectURL: projectC).isEmpty)

        // Compiled filters are cached independently per project.
        let filterA = settings.compiledFileFilter(for: .changes, projectURL: projectA)
        let filterB = settings.compiledFileFilter(for: .changes, projectURL: projectB)
        let filterC = settings.compiledFileFilter(for: .changes, projectURL: projectC)
        XCTAssertTrue(filterA.matches(path: "main.go"))
        XCTAssertFalse(filterA.matches(path: "schema.sql"))
        XCTAssertFalse(filterB.matches(path: "main.go"))
        XCTAssertTrue(filterB.matches(path: "schema.sql"))
        XCTAssertFalse(filterC.isActive)

        // Persist and reload from UserDefaults.
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(Set(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectA)), Set([excludeTests.id, onlyGo.id]))
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .findInPath, projectURL: projectA), [onlyGo.id])
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectB), [onlySQL.id])
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .aiGrouping, projectURL: projectB), [excludeTests.id])
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectC).isEmpty)

        // Deleting a list prunes it from per-project selections too.
        reloaded.deleteFileFilterList(id: onlyGo.id, groupPolicy: .removeFromGroups)
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectA), [excludeTests.id])
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .findInPath, projectURL: projectA).isEmpty)
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectB), [onlySQL.id])

        // Clearing one project's selection does not affect another project.
        reloaded.clearSelectedFileFilterLists(for: .changes, projectURL: projectA)
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectA).isEmpty)
        XCTAssertEqual(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: projectB), [onlySQL.id])
    }

    @MainActor
    func testLegacyGlobalSelectionOneTimeMigrationAndConsistency() {
        let suiteName = "FileFilterListTests.LegacyGlobalMigration.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let existingProject = URL(fileURLWithPath: "/tmp/dif-legacy-existing")
        let freshProject = URL(fileURLWithPath: "/tmp/dif-legacy-fresh")

        let excludeTests = FileFilterList.sampleExcludeTests(isChinese: true)
        let onlyGo = FileFilterList(name: "仅 Go", mode: .include, patternsText: #"\.go$"#)
        let unrelated = FileFilterList(name: "仅 SQL", mode: .include, patternsText: #"\.sql$"#)
        if let encoded = try? JSONEncoder().encode([excludeTests, onlyGo, unrelated]),
           let json = String(data: encoded, encoding: .utf8) {
            defaults.set(json, forKey: "fileFilterListsJSON")
        }
        // Simulate pre-per-project global selections & known projects list.
        defaults.set([existingProject.path], forKey: "projects")
        defaults.set([
            FileFilterScope.changes.rawValue: [onlyGo.id.uuidString],
            FileFilterScope.aiGrouping.rawValue: [excludeTests.id.uuidString],
        ], forKey: "fileFilterSelections")

        let settings = Settings(defaults: defaults)

        // (a) Existing project inherits legacy global selections once, matching UI and aiGroupingFilter consistently;
        //     brand-new untouched project does NOT inherit legacy global selections.
        XCTAssertEqual(settings.selectedFileFilterListIDs(for: .changes, projectURL: existingProject), [onlyGo.id])
        XCTAssertEqual(settings.selectedFileFilterListIDs(for: .aiGrouping, projectURL: existingProject), [excludeTests.id])
        XCTAssertTrue(settings.aiGroupingFilter(for: existingProject).isActive)
        XCTAssertFalse(settings.aiGroupingFilter(for: existingProject).matches(path: "foo_test.go"))

        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .changes, projectURL: freshProject).isEmpty)
        XCTAssertTrue(settings.selectedFileFilterListIDs(for: .aiGrouping, projectURL: freshProject).isEmpty)
        XCTAssertFalse(settings.aiGroupingFilter(for: freshProject).isActive)

        // (b) Clearing all project selections and reloading must NOT re-import legacy global selections.
        settings.clearSelectedFileFilterLists(for: .changes, projectURL: existingProject)
        settings.clearSelectedFileFilterLists(for: .aiGrouping, projectURL: existingProject)
        let reloaded = Settings(defaults: defaults)
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .changes, projectURL: existingProject).isEmpty)
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .aiGrouping, projectURL: existingProject).isEmpty)
        XCTAssertFalse(reloaded.aiGroupingFilter(for: existingProject).isActive)

        // (c) Deleting any unrelated filter list must NOT resurrect legacy global selections on any project.
        reloaded.deleteFileFilterList(id: unrelated.id, groupPolicy: .removeFromGroups)
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .aiGrouping, projectURL: existingProject).isEmpty)
        XCTAssertFalse(reloaded.aiGroupingFilter(for: existingProject).isActive)
        XCTAssertTrue(reloaded.selectedFileFilterListIDs(for: .aiGrouping, projectURL: freshProject).isEmpty)
        XCTAssertFalse(reloaded.aiGroupingFilter(for: freshProject).isActive)
    }
}
