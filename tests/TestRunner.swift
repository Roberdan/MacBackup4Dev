import Foundation

typealias TestClosure = () throws -> Void

@main
struct TestRunner {
    static func main() throws {
        if CommandLine.arguments.count > 3, CommandLine.arguments[1] == "--worktree-cli-worker" {
            let home = CommandLine.arguments[2]
            Log.logURL = URL(fileURLWithPath: home).appendingPathComponent("cleanup.log")
            EncryptedStore.stateDirectory = URL(fileURLWithPath: home).appendingPathComponent("store-state").path
            CLIHandler.run(args: Array(CommandLine.arguments.dropFirst(3)), home: home)
            return
        }
        if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--postgres-cli-worker" {
            Log.logURL = FileManager.default.temporaryDirectory.appendingPathComponent("mbpg-cli-test-\(UUID().uuidString).log")
            CLIHandler.run(args: Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--environment-worker" {
            let args = CommandLine.arguments
            try RecoveryCopyTests.runWorker(configPath: args[2], home: args[3], state: args[4])
            return
        }
        Log.logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rmb-tests-\(ProcessInfo.processInfo.processIdentifier).log")
        let storeState = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb4d-store-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: storeState, withIntermediateDirectories: true)
        EncryptedStore.stateDirectory = storeState.path
        defer {
            do { try FileManager.default.removeItem(at: storeState) }
            catch {
                print("Encrypted-store test cleanup failed: \(error)")
                exit(1)
            }
        }
        var passed = 0
        var failed = 0
        var failedNames: [String] = []

        let exclude = ExcludeFilterTests()
        let retention = RetentionTests()
        let config = ConfigParserTests()
        let automatic = AutomaticCoverageTests()
        let engineDatabases = EngineDatabaseTests()
        let preparation = PreparationSpeedTests()
        let worktrees = WorktreePolicyTests()
        let worktreeContents = WorktreeContentsTests()
        let backup = BackupEngineTests()
        let hardLinker = HardLinkerTests()
        let protection = RightsManagementTests()
        let scanner = FileScannerTests()
        let hidden = HiddenDiscoveryTests()
        let tree = TreeSelectionTests()
        let cleanup = SnapshotCleanupTests()
        let cleanupJob = CleanupJobTests()
        let spaceBudget = SpaceBudgetTests()
        let staleRemoval = StaleRemovalTests()
        let safety = SafetyTests()
        let restore = RestoreTests()
        let protectionSummary = ProtectionSummaryTests()
        let guards = RestoreGuardTests()
        let browser = SnapshotBrowserTests()
        let review = ReviewFixTests()
        let review2 = ReviewRound2Tests()
        let realRun = RealRunTests()
        let coverageNoise = CoverageNoiseTests()
        let picker = PickerTests()
        let updater = UpdaterTests()
        let power = PowerGateTests()
        let stages = NewMacStageTests()
        let onboarding = OnboardingTests()
        let encryption = EncryptionTests()
        let nas = NASTests()
        let website = WebsiteArchiveTests()
        let crawler = WebsiteCrawlerTests()
        let squarespace = WebsiteSquarespaceTests()
        let websiteCLI = WebsiteCLITests()
        let screenshots = WebsiteScreenshotTests()
        let rebuild = WebsiteRebuildTests()
        let websiteUI = WebsiteUITests()
        let panel = WebsitePanelTests()
        let export = WebsiteExportTests()
        let homeRewrite = HomeRewriteTests()
        let optimization = BackupOptimizationTests()
        let ejection = EjectionTests()
        let recovery = RecoveryCopyTests()
        let loginItem = LoginItemTests()
        let appBundles = AppBundleTests()
        let appDataCount = AppDataCountTests()
        let appRecovery = AppRecoveryTests()
        let postgres = PostgresBackupTests()
        let databaseSaving = DatabaseSavingTests()
        let backupEnd = BackupEndTests()
        let compression = CompressionTests()
        let perf = PerfTests()

        var suites: [(String, TestClosure)] = [
            ("EngineDatabases.sqliteCompressed", databaseSaving.test_sqliteCopiesAreCompressedAndRestorable),
            ("Compression.identicalAndReused", compression.test_copiesReadBackIdenticalAndAreReusedByTheNextBackup),
            ("Compression.restoreAndUndo", compression.test_restoreAndUndoGiveBackTheOriginals),
            ("Compression.signedApp", compression.test_signedAppStaysValidCompressedAndRestored),
            ("Compression.failureLeavesUsualCopy", compression.test_anyFailureLeavesTheUsualCopy),
            ("Compression.sourceChanged", compression.test_sourceChangedMeanwhileFallsBack),
            ("Compression.sameAttributes", compression.test_sameAttributesAsTheUsualCopy),
            ("Compression.leftToUsualCopy", compression.test_whatIsLeftToTheUsualCopy),
            ("Compression.cloudOnly", compression.test_cloudOnlyFileIsStillLinkedWithoutCompressing),
            ("Compression.encryptedStoreAndExFAT", compression.test_encryptedStoreCompressesByDefaultAndExFATNever),
            ("Compression.setting", compression.test_settingSurvivesSavingAndIsAbsentUnlessChosen),
            ("Compression.measure", compression.test_measureOnlyReadsTheFolder),
            ("Perf.phasesRecorded", perf.test_everyPhaseIsRecordedInManifestStatusAndLog),
            ("Perf.nasClosing", perf.test_nasConnectionAndClosingAreMeasured),
            ("Perf.table", perf.test_perfTableReadsOldAndNewManifests),
            ("EngineDatabases.recognised", engineDatabases.test_recognisesOnlyKnownEngineDatabasesInsideAChromiumProfile),
            ("EngineDatabases.notProposed", engineDatabases.test_discoveryNeverProposesEngineDatabases),
            ("EngineDatabases.ignoredAndCleaned", engineDatabases.test_savedEngineDatabasesAreIgnoredAndCleanedFromTheSettings),
            ("EngineDatabases.lockedUserDatabaseIsAnError", engineDatabases.test_aLockedUserDatabaseStaysAnError),
            ("Automatic.newSourcesCopied", automatic.test_newFoldersAndToolsEnterTheNextBackup),
            ("Automatic.noUnsafeSources", automatic.test_secretsExclusionsAndLinksAreNeverAutomatic),
            ("Automatic.pickerOptOut", automatic.test_pickerOptOutAndAutoIncludeSwitchPersist),
            ("Automatic.partialSelection", automatic.test_partialSelectionNeverBroadensItsParent),
            ("Automatic.pickerChildren", automatic.test_choosingFoldersOneByOneNeverRejectsTheirContainer),
            ("Automatic.pickerHealsContainer", automatic.test_pickerConfirmationHealsAContainerRejectedBefore),
            ("Automatic.rejectedFolderStaysRejected", automatic.test_aFolderWithNothingChosenStaysRejected),
            ("Automatic.previewIsReadOnly", automatic.test_nextBackupPreviewIsReadOnlyAndMatchesWhatTheBackupAdds),
            ("Automatic.previewIsQuick", automatic.test_menuPreviewReadsDatabasesFromTheLastAuditInsteadOfWalkingEverySource),
            ("Automatic.noSavedFolderWalk", preparation.test_aBackupDoesNotWalkTheSavedFoldersForDatabases),
            ("Automatic.discoveryTimeout", preparation.test_aDiscoveryThatNeverAnswersDoesNotHoldTheBackup),
            ("Automatic.pickerDatabases", preparation.test_pickerConfirmationStillAddsDatabasesInsideChosenFolders),
            ("Automatic.auditFeedsNextPreparation", preparation.test_theAuditOfAFinishedBackupFeedsTheNextPreparation),
            ("Automatic.newDatabaseSameBackup", preparation.test_aNewDatabaseInASavedFolderIsSavedByTheSameBackup),
            ("Automatic.savedByItselfAnnouncedOnce", preparation.test_whatABackupSavedByItselfIsAnnouncedOnceAndEntersTheSettingsNext),
            ("Automatic.savedByItselfSameRule", preparation.test_theBackupSavesByItselfOnlyWhatAPreparationWouldAdd),
            ("Automatic.staleAuditEntries", preparation.test_aDatabaseTheAuditListedButThatChangedIsNotAdded),
            ("Automatic.parentPartsNeverHang", preparation.test_aPathWithParentPartsNeverHangsTheSearchForLinks),
            ("Worktrees.cleanupAfterTheCopy", preparation.test_theCleanupOfOldWorktreeCopiesWaitsForTheCopy),
            ("Automatic.additionsRecorded", automatic.test_automaticAdditionsAreRecordedAfterEveryBackup),
            ("Automatic.additionsOwed", automatic.test_additionsOfARunThatCouldNotStartAreReportedByTheNextOne),
            ("Automatic.menuAnnouncements", automatic.test_menuAnnouncesWhatWasAddedAndWhatComesNext),
            ("Worktrees.scannerExclusion", worktrees.test_backupSkipsLinkedWorktreesEvenWithOldConfig),
            ("Worktrees.safeCleanup", worktrees.test_cleanupOnlyRemovesMissingLinkedCopiesAndRecordsIt),
            ("Worktrees.cleanupFailureKeepsBackingUp", worktrees.test_cleanupFailureDoesNotBlockSubsequentBackups),
            ("Worktrees.markerAnywhere", worktrees.test_cleanupFindsLinkedCopiesByMarkerWhereverTheyWereSaved),
            ("Worktrees.searchRemembered", worktrees.test_searchedSnapshotsAreRememberedAndOnlyKnownCopiesAreChecked),
            ("Worktrees.searchBounded", worktrees.test_searchTimeVersionAndCancellationBoundTheWork),
            ("Worktrees.tamperedMemo", worktrees.test_aTamperedMemoNeverLeadsOutsideTheSnapshot),
            ("Worktrees.unreachableLink", worktrees.test_aSourceBehindAnUnreachableLinkIsNotProvenAbsent),
            ("Worktrees.rootPath", worktrees.test_aCheckoutThatStillExistsAtTheRootIsKept),
            ("Worktrees.searchResumes", worktrees.test_aSearchThatRunsOutOfTimeContinuesWhereItStopped),
            ("Worktrees.tamperedProgress", worktrees.test_aTamperedSearchProgressIsCheckedLikeAnyOtherPath),
            ("Worktrees.keepsIgnoredFiles", worktreeContents.test_aCopyHoldingIgnoredFilesThatAreNotCachesIsKeptAndListed),
            ("Worktrees.removesCachesOnly", worktreeContents.test_aCopyWithOnlyCachesIsStillRemoved),
            ("Worktrees.unverifiableKept", worktreeContents.test_aCopyGitCannotExamineIsKeptAndListed),
            ("Worktrees.knownCaches", worktreeContents.test_onlyKnownCachesAreRegenerable),
            ("Applications.frameworkAndSignature", appBundles.test_frameworkLinksAndSignaturesSurvive),
            ("Applications.onceADay", appBundles.test_appsAreCapturedOnceADayAndStayRestorable),
            ("Applications.unchangedReused", appBundles.test_unchangedAppIsReusedWithoutReadingOrVerifyingIt),
            ("Applications.symlinkPermissionsUmask", appBundles.test_symlinkPermissionsDoNotDependOnUmask),
            ("Applications.discoveryDedupAndSourceSafety", appBundles.test_newAppsAndDedupNeverChangeSources),
            ("Applications.nonPortableAndLinks", appBundles.test_nonPortableAppsAreExplicitAndLinksAreNotFollowed),
            ("Applications.wrappedMobileApp", appBundles.test_wrappedMobileAppNeedsAppStoreAndKeepsSnapshotComplete),
            ("Applications.externalLauncher", appBundles.test_externalMainExecutableIsListedAsNotSelfContainedNotAnError),
            ("Applications.excludedAppData", appBundles.test_dataOfExcludedAppsIsNotARequestThePickerCannotMeet),
            ("Applications.dataToChoose", appBundles.test_onlyDataThatCanStillBeChosenIsCounted),
            ("Applications.oldCountIgnored", appDataCount.test_anOldCountOfOneWithNothingLeftToChooseIsNotShown),
            ("Applications.realCountAsked", appDataCount.test_dataThatCanReallyBeChosenIsStillAsked),
            ("Applications.signatureStaysStrict", appBundles.test_signatureChecksOfOrdinaryAppsStayStrict),
            ("Applications.failuresAndCancel", appBundles.test_copyMutationSpaceAndCancellationFailHonestly),
            ("Applications.explicitDataChoice", appBundles.test_appDataIsAnExplicitChoiceAndConfigPersists),
            ("Applications.fullRecoveryAndUndo", appRecovery.test_realEngineAndNewMacRecoverAppsAndSelectedSettings),
            ("Applications.preserveExistingApps", appRecovery.test_existingRunningAndChangedAppsAreNeverOverwritten),
            ("Applications.restoreSafety", appRecovery.test_restoreRefusesTamperingLinksAndDestinationRace),
            ("Applications.cliAndLegacy", appRecovery.test_cliUsesSameArchiveAndLegacySnapshotsStillWork),
            ("Applications.managerFallback", appRecovery.test_managerAppsAreNotInstalledTwiceAndInstallerAppsRemainListed),
            ("Applications.nativeModel", appRecovery.test_nativeModelReflectsRestoreAndUndo),
            ("Postgres.metadataAndCompatibility", postgres.test_metadataAndLegacyRecords),
            ("Postgres.symlinksAndCancellation", postgres.test_symlinkMetadataAndCancellation),
            ("Progress.terminalIsIdle", backup.test_terminalStatusNeverClaimsWorkInProgress),
            ("Progress.activityAndFinish", backup.test_backupActivityAndFinishTimeAreExplicit),
            ("Progress.lastCompleteAlwaysVisible", backup.test_lastCompleteBackupStaysVisibleWithoutInventingAFinish),
            ("Progress.lastCompleteFreshness", backup.test_lastCompleteFreshness),
            ("Actions.accessibleBackupDisk", backup.test_backupActionsRequireAccessibleDisk),
            ("Recovery.backupDoesNotCopyApp", recovery.test_backupFinishesWithoutRefreshingPhysicalDisk),
            ("Recovery.concurrentCopySkipped", recovery.test_competingCopyDoesNotWaitOrTouchStaging),
            ("Recovery.timeoutKeepsOldApp", recovery.test_timeoutPreservesExistingRecoveryApp),
            ("Recovery.failedReplacementRollsBack", recovery.test_failedReplacementRestoresPreviousApp),
            ("Ejection.plainSuccess", ejection.test_plainDiskProgressAndSuccess),
            ("Ejection.encryptedOrder", ejection.test_encryptedStoreClosesFirst),
            ("Ejection.busyStore", ejection.test_busyStoreNeverEjects),
            ("Ejection.indexerFallback", ejection.test_indexersOnlyAllowFallback),
            ("Ejection.failureIsNotSuccess", ejection.test_failureAndMountedSuccessStayUnsafe),
            ("Ejection.feedbackLifecycle", ejection.test_feedbackLifecycle),
            ("Ejection.closeReason", ejection.test_closeReportingPreservesCommandFailure),
            ("Ejection.fallbackReason", ejection.test_closeReportingKeepsFallbackErrorAndExitCode),
            ("Ejection.exactImageDevice", ejection.test_normalCloseEjectsTheExactImageDevice),
            ("Ejection.imageDeviceMapping", ejection.test_imageDeviceNeedsExactlyOneMatchingImage),
            ("Ejection.dissenterNamed", ejection.test_dissenterIsNamedFromTheSystemMessage),
            ("Ejection.defenderForcedOnlyWhenSafe", ejection.test_defenderHoldIsForcedOnlyWhenSafe),
            ("Ejection.staleFailureDropped", ejection.test_failureIsDroppedOnlyWhenTheDiskIsGone),
            ("Ejection.physicalReason", ejection.test_physicalFailurePreservesSystemError),
            ("Ejection.physicalOutput", ejection.test_physicalFailureUsesStdoutAndExitCode),
            ("Ejection.physicalFallback", ejection.test_physicalFallbackKeepsLastError),
            ("Ejection.physicalDeadline", ejection.test_physicalCommandCapturesOutputAndDeadline),
            ("Safety.noFileIsDropped", safety.test_noFileIsDropped),
            ("Optimization.backgroundPolicy", optimization.test_backgroundPolicyNeverRaisesExistingPriority),
            ("Optimization.diskPolicyRestored", optimization.test_diskPolicyUsesSDKAndRestores),
            ("Optimization.concurrentDirectories", optimization.test_directoryPreparationIsConcurrentAndRunScoped),
            ("Optimization.cloudOnlyFiles", optimization.test_cloudOnlyFilesAreSavedFromThePreviousCopyOrDownloaded),
            ("Optimization.failedDirectories", optimization.test_directoryFailuresAreNotCached),
            ("Optimization.removedDirectories", optimization.test_copyRecreatesRemovedCachedDirectory),
            ("Optimization.failedCopiesNotVanished", optimization.test_failedCopiesNeverTriggerPostSaveDisappearanceGuard),
            ("Optimization.previousMetadata", optimization.test_previousMetadataRejectsSymlinksAndKeepsTolerance),
            ("Scanner.powerChanges", scanner.test_pacingFollowsPowerBetweenWalks),
            ("Safety.copyErrorMakesIncomplete", safety.test_copyErrorMakesSnapshotIncomplete),
            ("Safety.excludedSourceNotMissing", safety.test_excludedSourceDoesNotMakeSnapshotIncomplete),
            ("Safety.automaticFileChanges", safety.test_fileChangesInsideSourcesAreAutomatic),
            ("Safety.shrinkWarning", safety.test_shrinkWarningOnEmptiedHome),
            ("Safety.cleanupArguments", safety.test_cleanupConfirmationIsExplicitAndBounded),
            ("Safety.cleanupConfirmation", safety.test_cleanupConfirmationOnlyAcceptsANewVerifiedBackup),
            ("Safety.cleanupRetention", safety.test_retentionKeepsThePreCleanupBackup),
            ("Safety.retentionProtectsComplete", safety.test_retentionProtectsLastCompleteSnapshots),
            ("Safety.retentionPausesAfterShrink", safety.test_retentionPausesAfterShrink),
            ("Safety.unpushedCommitsSurvive", safety.test_unpushedCommitsSurviveRestore),
            ("Safety.sqliteCopied", safety.test_sqliteIsCopiedConsistently),
            ("Safety.coverageFindsUncovered", safety.test_coverageFindsActiveUncoveredFolder),
            ("Safety.configRoundTrip", safety.test_configRoundTripNewSections),
            ("Config.freshBackupChoices", config.test_backupUsesFreshChoicesUnlessPickerConfirms),
            ("Restore.hiddenVolumeDeletedFile", restore.test_hiddenVolumeMakesDeletedFilesRestorable),
            ("Restore.topicWildcardsAndJunk", restore.test_topicFilesExpandWildcardsAndSkipJunk),
            ("Restore.configTopics", restore.test_configTopicsOverrideAndExtend),
            ("Restore.planApplyPerFileUndo", restore.test_planApplyAndPerFileUndo),
            ("Restore.versions", restore.test_versionsAreDistinctNewestFirst),
            ("Restore.newMacRepository", restore.test_newMacRebuildsRepository),
            ("Protection.levels", protectionSummary.test_levels),
            ("Restore.symlinksAndDotDot", guards.test_symlinksAndDotDotAreLeftAlone),
            ("Browser.timeTravelRestoresDeleted", browser.test_timeTravelKeepsFolderAndRestoresDeletedFile),
            ("Browser.folderRestoreUndo", browser.test_folderRestoreIsRecursiveAndUndoable),
            ("Browser.navigatingKeepsRestoreCounted", browser.test_navigatingDuringARestoreKeepsItCountedAsWriting),
            ("Browser.linksAndTraversal", browser.test_linksAndTraversalNeverLeaveTheSnapshot),
            ("Browser.onlyCompleteSnapshots", browser.test_onlyIncompleteHistoryOffersNothing),
            ("Review.H1.undoKeepsChanged", review.test_undoKeepsFilesChangedAfterRestore),
            ("Review.H2.unreadableRepo", review.test_unreadableRepositoryMakesSnapshotIncomplete),
            ("Review.H3.deletedSources", review.test_deletedSourcesDoNotMakeSnapshotIncomplete),
            ("Review.H3.noRemainingSources", review.test_noRemainingSourcesIsStillIncomplete),
            ("Review.H3.inaccessibleSource", review.test_inaccessibleSourceIsNotTreatedAsDeleted),
            ("Review.H3.deletionSafetyGuards", review.test_deletedSourcesKeepShrinkAndVolumeGuards),
            ("Review.H4.deletedRemoteBranch", review.test_bundleAppliesWhenRemoteBranchWasDeleted),
            ("Review.M4.typeConflict", review.test_typeConflictIsLeftAlone),
            ("Review.M5.safeRelative", review.test_safeRelativeRefusesTricks),
            ("Review.M8.slotPrefersComplete", review.test_retentionSlotPrefersComplete),
            ("Review.shrinkBaseline", review.test_shrinkAgainstUnverifiedBaseline),
            ("Review.R1.stopMidBackup", review2.test_stopMidBackupDoesNotCrash),
            ("Review.R2.longOutput", review2.test_longOutputIsComplete),
            ("Review.R3.bundleHardLinked", review2.test_unchangedBundleIsHardLinked),
            ("RealRun.objectlessGit", realRun.test_objectlessGitIsAWarning),
            ("RealRun.cloudOnlyGit", realRun.test_cloudOnlyGitObjectsAreFoundForDownload),
            ("RealRun.walDatabase", realRun.test_walDatabaseIsCopied),
            ("Coverage.noNoise", coverageNoise.test_noSecretsParkedCopiesOrToolDatabases),
            ("Picker.configuredFoldersSurvive", picker.test_configuredFoldersSurviveThePicker),
            ("Picker.selectAllSkipsCredentials", picker.test_selectAllSkipsCredentials),
            ("Updater.signatureOnlyReleaseKey", updater.test_signatureAcceptsOnlyTheReleaseKey),
            ("Updater.versionsNeverGoBack", updater.test_versionsNeverGoBack),
            ("Updater.validateRejectsWrongBuilds", updater.test_validateRejectsWrongBuilds),
            ("Updater.swapWhole", updater.test_swapReplacesTheAppWholeAndLeavesNothingBehind),
            ("Updater.failedSwapKeepsOld", updater.test_failedSwapKeepsTheOldApp),
            ("Updater.swapFromLegacyName", updater.test_swapFromLegacyNameLeavesOnlyTheNewApp),
            ("Updater.pendingInstallsWhenBackupEnds", updater.test_pendingUpdateInstallsWhenTheBackupEnds),
            ("Updater.restoresKeepDiskBusy", updater.test_restoresKeepTheDiskBusy),
            ("Rename.foldersMove", updater.test_foldersMoveAndOldPlacesStillWork),
            ("Power.acAllowed", power.test_acAllowsScheduled),
            ("Power.batteryBlocks", power.test_batteryBlocksScheduled),
            ("Power.unknownBlocks", power.test_unknownBlocksScheduled),
            ("Power.plistPassesFlag", power.test_plistsPassScheduledFlag),
            ("Schedule.wallClockIntervals", power.test_intervalUsesWallClockCalendar),
            ("Schedule.nextBackupInMenu", power.test_nextBackupIsExplainedInTheMenu),
            ("Schedule.customIntervalsPreserved", power.test_nonCalendarIntervalsArePreserved),
            ("Schedule.calendarMigration", power.test_calendarMigrationPreservesJob),
            ("Schedule.refreshExistingRegistration", power.test_existingSchedulesRefreshRegistration),
            ("Schedule.refreshDisabledAndOffline", power.test_scheduleRefreshKeepsDisabledAndDefersOffline),
            ("Schedule.jobRunningFromLaunchctl", power.test_scheduleJobRunningStateComesFromLaunchctl),
            ("Schedule.recheckBeforeBootout", power.test_installRechecksScheduledJobRightBeforeBootout),
            ("Schedule.refreshWaitsAndRetries", power.test_registrationRefreshWaitsForIdleAppAndRetries),
            ("Schedule.refreshOncePerLaunch", power.test_registrationRefreshRunsOncePerLaunch),
            ("Schedule.refreshFailureReadable", power.test_registrationRefreshFailureIsReadable),
            ("Schedule.migrationLocksBackup", power.test_calendarMigrationSerializesWithBackup),
            ("Schedule.rollbackKeepsLock", power.test_calendarMigrationRollbackHoldsLock),
            ("LoginItem.liveStateWithoutOptIn", loginItem.test_statusComesFromMacOSWithoutOptingIn),
            ("LoginItem.idempotentAndApproval", loginItem.test_enableDisableAndApprovalAreIdempotent),
            ("LoginItem.nativeErrors", loginItem.test_nativeErrorsAreNotReportedAsSuccess),
            ("LoginItem.unavailableAndUnchanged", loginItem.test_unavailableAndUnchangedStatesFailLoudly),
            ("LoginItem.activationBeforeSettings", loginItem.test_primaryActionActivatesInAppBeforeAnySettingsHandoff),
            ("LoginItem.failedLookupRecovery", loginItem.test_failedLookupCanRetryRegistrationWithoutHidingTheState),
            ("LoginItem.pendingSettingsOnly", loginItem.test_settingsOnlyOpenForAnActualPendingRegistration),
            ("Progress.unknownTotal", backup.test_progressUnknownUntilScanFinishes),
            ("Progress.hardlinksAndFinalization", backup.test_progressKnownCountsHardlinksAndFinalization),
            ("Progress.legacyEta", backup.test_oldStatusDoesNotDisplayInventedEta),
            ("Progress.restoreAndStop", backup.test_restoreAndStoppingProgressRemainAccurate),
            ("Power.liveReaderSane", power.test_liveReaderReturnsAValue),
            ("NewMac.loginItemsNeverInFilePhase", stages.test_loginItemsAreNeverInAFilePhase),
            ("NewMac.brokenShellUndoes", stages.test_brokenShellUndoesItsPhase),
            ("NewMac.realShellCheck", stages.test_realShellCheckCatchesExitAndPassesHealthy),
            ("NewMac.phaseUndoAlone", stages.test_eachPhaseUndoesOnItsOwn),
            ("NewMac.serviceHealth", stages.test_serviceHealthFromLaunchctl),
            ("NewMac.serviceMovedAside", stages.test_removedServiceIsMovedAsideNotDeleted),
            ("NewMac.ignoredApps", stages.test_ignoredAppsAreNeverListedAndSurviveSave),
            ("Onboarding.brewfileAndLists", onboarding.test_brewfileAndPackageListsAreParsed),
            ("Onboarding.baseToolsFirst", onboarding.test_newMacStartsWithBaseToolsThenPrograms),
            ("Onboarding.scanProtectsSecrets", onboarding.test_scanGroupsAndProtectsSecrets),
            ("Onboarding.projectRootsSkipCloud", onboarding.test_projectRootsSkipCloudFoldersAndLinks),
            ("Onboarding.configFromChoices", onboarding.test_configFromChoicesKeepsOnlyWhatWasChosen),
            ("Rename.scheduleKeepsWrapper", onboarding.test_legacyScheduleKeepsWrapperAndFlags),
            ("Onboarding.credentialFolder", onboarding.test_folderWithACredentialIsACredential),
            ("Recovery.appKeptCurrent", onboarding.test_recoveryAppIsKeptCurrent),
            ("NAS.addresses", nas.test_shareAddressesAreUnderstoodInEveryForm),
            ("NAS.connectOnlyWhenReachable", nas.test_nasIsConnectedOnlyWhenItAnswers),
            ("NAS.sameShareByAddress", nas.test_shareMountedByItsAddressIsStillTheShare),
            ("NAS.asksForLoginInTheApp", nas.test_nasAsksForLoginOnlyWhereAWindowCanAppear),
            ("NAS.ownLeftoverLock", nas.test_ownLeftoverLockDoesNotBlockTheNextBackup),
            ("NAS.changeDestinationGate", nas.test_destinationCanBeChangedOnlyWhenNothingElseWrites),
            ("NAS.configKeepsShare", nas.test_configKeepsTheShare),
            ("NAS.summaryWithoutNAS", nas.test_summaryWithoutTheNASStillAges),
            ("NAS.overdueCaughtUp", nas.test_overdueBackupIsCaughtUp),
            ("NAS.storeProbe", nas.test_storeProbeNeverHoldsTheCaller),
            ("NAS.historyMoves", nas.test_historyMovesToTheNewPlaceAndTheOldOneIsUntouched),
            ("Encryption.passwordRules", encryption.test_passwordRules),
            ("Encryption.keychainStatus", encryption.test_keychainStatusFailsClosed),
            ("Encryption.isolatedState", encryption.test_stateDirectoryIsolatesLocksAndMarkers),
            ("Encryption.storeBasics", encryption.test_storeEncryptsKeepsHardLinksAndRefusesWrongPassword),
            ("Encryption.realBackup", encryption.test_realBackupIntoTheEncryptedStore),
            ("Encryption.orphanRefused", encryption.test_orphanedStoreIsNeverWritten),
            ("Encryption.keychainAndEnsureOpen", encryption.test_keychainRoundTripAndEnsureOpen),
            ("Encryption.configSection", encryption.test_configKeepsTheEncryptionSection),
            ("Encryption.existingStoreAdopted", encryption.test_existingStoreIsAdoptedNotRecreated),
            ("Encryption.compaction", encryption.test_compactionGivesSpaceBack),
            ("Encryption.pulledOutChecked", encryption.test_pulledOutStoreIsCheckedOnReopen),
            ("Encryption.freedFlag", encryption.test_freedSpaceIsFlaggedOnlyForStores),
            ("Stop.sigtermStopsBackup", encryption.test_sigtermStopsARunningBackupQuickly),
            ("NewUser.wholeComponents", homeRewrite.test_onlyWholePathComponentsAreReplaced),
            ("NewUser.textAndPlist", homeRewrite.test_textAndBinaryPlistAreRewrittenOthersLeftAlone),
            ("NewUser.restoreRewrites", homeRewrite.test_newUserGetsRewrittenConfigOnRestore),
            ("NewUser.guessOldHome", homeRewrite.test_oldHomeGuessedForOlderSnapshots),
            ("Space.estimate", spaceBudget.test_estimateFromWhatEachSnapshotAdded),
            ("Space.databasesCount", spaceBudget.test_databaseCopiesCountAsAdded),
            ("Space.limitCleanup", spaceBudget.test_limitCleanupKeepsRecentDaysAndStopsUnderTheLimit),
            ("Space.config", spaceBudget.test_configKeepsTheLimit),
            ("Space.onlyEncrypted", spaceBudget.test_limitOnlyForEncryptedBackups),
            ("CleanupJob.parallelRemoval", cleanupJob.test_parallelRemovalStopsAndResumesWithoutTouchingSharedFiles),
            ("CleanupJob.pauseResume", cleanupJob.test_jobPausesResumesAndKeepsProtectedSnapshots),
            ("CleanupJob.menuControls", cleanupJob.test_menuControlsWinOverTheRunningJob),
            ("CleanupJob.merge", cleanupJob.test_newPlanJoinsTheSavedOne),
            ("Cleanup.ageBoundaries", cleanup.test_ageBoundariesAndPreview),
            ("Cleanup.onlySnapshots", cleanup.test_latestAndNonSnapshotsSurvive),
            ("Cleanup.hardLinks", cleanup.test_hardLinksAndOriginalSurvive),
            ("Cleanup.lockAndCancel", cleanup.test_lockAndCancellation),
            ("Cleanup.legacyAndDestination", cleanup.test_legacyLockAndInvalidDestination),
            ("Cleanup.failures", cleanup.test_changedPreviewAndDeletionFailure),
            ("Cleanup.emptyAndSingle", cleanup.test_emptyAndSingleBackup),
            ("Cleanup.cliOptions", cleanup.test_cliOptions),
            ("Cleanup.sevenDayBoundaryAndHardLinks", cleanup.test_sevenDayBoundaryAndHardLinks),
            ("Cleanup.selectedSnapshotsRespectProtection", cleanup.test_selectedSnapshotsRespectProtection),
            ("Cleanup.staleRunsRemoved", staleRemoval.test_lockedInterruptedRunsAreRemovedAndGoodSnapshotUntouched),
            ("Cleanup.stopEndsCleanup", staleRemoval.test_stopEndsTheCleanupBetweenRuns),
            ("Cleanup.sharedLockKept", staleRemoval.test_sharedLockedFileIsNeverUnlockedAndFailureIsReported),
            ("Cleanup.retentionProtected", staleRemoval.test_retentionRemovesProtectedSnapshot),
            ("ExcludeFilter.mandatoryCaches", exclude.test_mandatoryCachesWithOldConfig),
            ("ExcludeFilter.nestedPaths", exclude.test_nestedMultiComponentPatterns),
            ("FileScanner.explicitExclusions", scanner.test_explicitSourcesCannotBypassExclusions),
            ("ExcludeFilter.wildcardStar", exclude.test_wildcardStar),
            ("ExcludeFilter.wildcardQuestion", exclude.test_wildcardQuestion),
            ("ExcludeFilter.componentMatch", exclude.test_componentMatch),
            ("ExcludeFilter.pathPrefixMatch", exclude.test_pathPrefixMatch),
            ("ExcludeFilter.notExcluded", exclude.test_notExcluded),
            ("ExcludeFilter.directorySkip", exclude.test_directorySkip),
            ("ExcludeFilter.dotPatterns", exclude.test_dotPatterns),
            ("ExcludeFilter.globEquivalent", exclude.test_globMatchesOriginalSemantics),
            ("ExcludeFilter.compiledEquivalent", exclude.test_compiledFiltersPreserveMatchingAndPruning),
            ("ExcludeFilter.checkoutsMandatory", exclude.test_checkoutsAreMandatoryExcludedEvenWithOldConfig),
            ("ExcludeFilter.pluginCacheDirMandatory", exclude.test_pluginCacheDirIsMandatoryExcludedDistinctFromDotCache),
            ("ExcludeFilter.sitePackagesOfficeAssets", exclude.test_sitePackagesOfficeAssetsAreMandatoryExcluded),
            ("HiddenDiscovery.deniedCacheNames", hidden.test_deniedCacheNames),
            ("HiddenDiscovery.realConfigSurvives", hidden.test_realConfigSurvives),
            ("HiddenDiscovery.deniedPaths", hidden.test_deniedPaths),
            ("HiddenDiscovery.secretsStayOptIn", hidden.test_secretsStayOptIn),
            ("HiddenDiscovery.pruneRedundant", hidden.test_pruneRedundant),
            ("HiddenDiscovery.sizeIgnoresExcludedContent", hidden.test_sizeIgnoresExcludedContent),
            ("HiddenDiscovery.claudeScriptsNotForbidden", hidden.test_claudeScriptsIsBackedUpNotForbidden),
            ("HiddenDiscovery.launchAgentsDiscovered", hidden.test_launchAgentsAreDiscovered),
            ("HiddenDiscovery.checkoutsIsDenied", hidden.test_checkoutsIsADeniedName),
            ("HiddenDiscovery.cloudStorageForbiddenByDefault", hidden.test_cloudStorageForbiddenByDefault),
            ("HiddenDiscovery.cloudStorageAllowedOnlyWithOptIn", hidden.test_cloudStorageAllowedOnlyWithExplicitOptIn),
            ("Retention.parseValid", retention.test_parseBackupName_valid),
            ("Retention.parseInvalid", retention.test_parseBackupName_invalid),
            ("Retention.keepLatest", retention.test_alwaysKeepLatest),
            ("Retention.hourly", retention.test_hourlyRetention),
            ("Retention.dryRun", retention.test_dryRunNoDeletion),
            ("Retention.monthlyForever", retention.test_monthlyForever),
            ("Config.parseFull", config.test_parseFullConfig),
            ("Config.defaults", config.test_defaultRetention),
            ("Config.comments", config.test_commentsIgnored),
            ("Config.roundTrip", config.test_roundTrip),
            ("Config.legacyMigration", config.test_legacyConfigMigration),
            ("Config.protectionPreference", config.test_protectionPreferenceRoundTripAndMigration),
            ("Website.configRoundTrip", website.test_configRoundTrip),
            ("Website.configAbsent", website.test_configWithoutSitesIsUnchanged),
            ("Website.siteValidation", website.test_siteValidation),
            ("Website.pageIDs", website.test_pageIDsAreStableAndDistinct),
            ("Website.pathTraversal", website.test_pathsOutsideTheLayoutAreRejected),
            ("Website.fingerprint", website.test_volatileValuesAreIgnoredAndRealChangesAreNot),
            ("Website.duplicateAssets", website.test_duplicateAssetsAreStoredOnce),
            ("Website.identicalCrawl", website.test_identicalCrawlRewritesOnlyTheManifest),
            ("Website.resume", website.test_interruptedCrawlResumes),
            ("Website.failureKeepsCurrent", website.test_failuresLeaveCurrentUntouched),
            ("Website.pageDrop", website.test_pageDropIsRefusedUntilAccepted),
            ("Website.swapPostponed", website.test_swapWaitsForTheMacBackup),
            ("Website.backupDetection", website.test_macBackupDetection),
            ("Website.crashRecovery", website.test_crashAroundTheExchangeIsRepaired),
            ("Website.removedPages", website.test_removedPagesAreKeptWithDateAndImages),
            ("Website.unreachedPages", website.test_pagesNotReachedAreCarriedOver),
            ("Website.damagedFile", website.test_damagedFilesAreReportedAndNotCarried),
            ("Website.neverExcluded", website.test_noArchivePathIsExcluded),
            ("Website.engineHardLinks", website.test_macBackupHardLinksUnchangedFiles),
            ("Website.publicAddresses", crawler.test_onlyPublicAddressesAreAllowed),
            ("Website.robotsRules", crawler.test_robotsRules),
            ("Website.waitingTimes", crawler.test_waitingTimes),
            ("Website.htmlDiscovery", crawler.test_htmlDiscovery),
            ("Website.fetcherRefusals", crawler.test_fetcherRefusesBeforeAsking),
            ("Website.fetcherLimits", crawler.test_fetcherLimits),
            ("Website.wholeSite", crawler.test_wholeSite),
            ("Website.crawlDescriptors", crawler.test_aCrawlLeavesNothingOpen),
            ("Website.unchangedSite", crawler.test_unchangedSiteRewritesNothing),
            ("Website.pace", crawler.test_paceIsRespected),
            ("Website.tooManyRequests", crawler.test_tooManyRequests),
            ("Website.interruptedCrawl", crawler.test_interruptedCrawlGoesOn),
            ("Website.unreachableSite", crawler.test_unreachableSite),
            ("Website.nothingSaved", crawler.test_nothingSavedStartsOver),
            ("Website.onlyAPath", crawler.test_onlyAPath),
            ("Website.limits", crawler.test_pageAndSizeLimits),
            ("Website.unlinkedPages", crawler.test_pagesNoLongerLinkedAreAsked),
            ("Website.acceptDrop", crawler.test_refusedCopyCanBeAccepted),
            ("Website.adapter", crawler.test_adapterHooks),
            ("Website.detection", squarespace.test_detectionUsesOnlyPublicMarkers),
            ("Website.markdown", squarespace.test_textBecomesMarkdown),
            ("Website.imageSizes", squarespace.test_imageSizes),
            ("Website.squarespace70", squarespace.test_classicSite),
            ("Website.siteFiles", squarespace.test_siteFiles),
            ("Website.squarespaceUnchanged", squarespace.test_unchangedPagesKeepTheirBytes),
            ("Website.robotsOverride", squarespace.test_robotsRespectedAndWaivedByTheOwner),
            ("Website.squarespace71", squarespace.test_fluidSite),
            ("Website.plainSite", squarespace.test_plainSite),
            ("Website.conditional", squarespace.test_unchangedFilesAreNotSentAgain),
            ("Website.cliSettings", websiteCLI.test_addListRemove),
            ("Website.cliDeleteArchive", websiteCLI.test_deletingAnArchiveIsExplicit),
            ("Website.cliArguments", websiteCLI.test_wrongArgumentsAskNothing),
            ("Website.cliFirstCompleteCopy", websiteCLI.test_onlyTheFirstCompleteCopyEntersTheMacBackup),
            ("Website.cliScheduled", websiteCLI.test_scheduledRuns),
            ("Website.cliStopAndResume", websiteCLI.test_stopSignalAndResume),
            ("Website.cliPostponed", websiteCLI.test_stopWhileTheMacBackupRuns),
            ("Website.cliDrop", websiteCLI.test_dropIsShownAndAccepted),
            ("Website.cliSnapshots", websiteCLI.test_verifyAndDiffSnapshots),
            ("Website.cliSchedule", websiteCLI.test_scheduleHasItsOwnJob),
            ("Website.cliKeepsAwake", websiteCLI.test_theMacStaysAwakeDuringACopy),
            ("Website.uiStates", websiteUI.test_rowsSayWhatTheFilesSay),
            ("Website.uiAttention", websiteUI.test_onlySomeStatesAskForTheUser),
            ("Website.uiAdd", websiteUI.test_addChecksAndContactsNobody),
            ("Website.uiRemove", websiteUI.test_removeKeepsTheCopyUnlessAsked),
            ("Website.uiSchedule", websiteUI.test_scheduleIsWrittenOnTheSettingsOfNow),
            ("Website.uiScheduleBusy", websiteUI.test_frequencyWaitsForTheScheduledCopy),
            ("Website.uiCopies", websiteUI.test_copiesRunInTheirOwnProcess),
            ("Website.uiCatchUp", websiteUI.test_missedCopyIsCaughtUp),
            ("Website.uiCatchUpRules", websiteUI.test_catchUpRules),
            ("Website.uiAgentRefresh", websiteUI.test_jobIsRegisteredAgainAfterAnUpdate),
            ("Website.uiProcess", websiteUI.test_processReportsItsEnd),
            ("Website.panelSecrets", panel.test_everyKindOfSecretIsFound),
            ("Website.panelOrdinaryText", panel.test_ordinaryTextIsLeftAlone),
            ("Website.panelFullKit", panel.test_fullKit),
            ("Website.panelRedaction", panel.test_secretsLeaveNoTrace),
            ("Website.panelPartialAndOld", panel.test_partialAndOldKits),
            ("Website.panelResponses", panel.test_responsesAndPeopleAreRefused),
            ("Website.panelEscape", panel.test_nothingOutsideTheKitIsRead),
            ("Website.panelLimits", panel.test_sizeLimits),
            ("Website.panelEncryption", panel.test_unencryptedBackupNeedsAYes),
            ("Website.panelReimport", panel.test_importReplacesInOneStep),
            ("Website.panelFollowsCrawls", panel.test_crawlsKeepTheImport),
            ("Website.panelInTheBackup", panel.test_macBackupSavesEveryFile),
            ("Website.panelWindow", panel.test_windowShowsEachSection),
            ("Website.exportPage", export.test_onePage),
            ("Website.exportSite", export.test_wholeSite),
            ("Website.exportGaps", export.test_gapsSayEverythingAndInventNothing),
            ("Website.exportSnapshot", export.test_sectionFromASnapshot),
            ("Website.exportPanel", export.test_panelFollowsTheScope),
            ("Website.exportRefusals", export.test_refusalsLeaveNothing),
            ("Website.exportDamaged", export.test_damagedFilesAreToldNotExported),
            ("Website.exportRemoved", export.test_aPageGoneFromTheSite),
            ("Website.exportNames", export.test_readableNamesAreSafe),
            ("Website.exportWordPress", export.test_wordPressFile),
            ("Website.previewServer", export.test_previewServesTheCopyOnly),
            ("Website.previewDescriptors", export.test_previewLeavesNothingOpen),
            ("Website.previewLocal", export.test_previewIsOnlyForThisMac),
            ("Website.previewCommand", export.test_previewCommandStops),
            ("Website.previewWindow", export.test_windowExportsAndPreviews),
            ("Website.previewProcess", export.test_processSaysItsAddress),
            ("Website.regions", rebuild.test_regionsAndHiddenBlocks),
            ("Website.videos", rebuild.test_videosHaveTheirFields),
            ("Website.neighbours", rebuild.test_articlesKnowTheirNeighbours),
            ("Website.fontsOfOthers", rebuild.test_onlyFontsAreAskedToOthers),
            ("Website.layout", rebuild.test_layoutIsMeasuredAndExported),
            ("Website.noMeasures", rebuild.test_aPageWithoutMeasuresSaysSo),
            ("Website.shotCopy", screenshots.test_copyNeedsNothingElse),
            ("Website.shotLazyImages", screenshots.test_lazyImagesAreShown),
            ("Website.shotOldPNGAndCut", screenshots.test_oldPNGsAreReplacedAndCutsAreSaid),
            ("Website.shotOnlyChanged", screenshots.test_onlyChangedPagesAreTakenAgain),
            ("Website.shotFailures", screenshots.test_failuresAreWarnings),
            ("Website.shotStopAndResume", screenshots.test_stopsBetweenPagesAndGoesOn),
            ("Website.shotFullDisk", screenshots.test_fullDiskStopsPictures),
            ("Website.shotDrawn", screenshots.test_archivedPageIsDrawn),
            ("Website.shotNoNetwork", screenshots.test_pagesCannotReachTheNetwork),
            ("Website.shotDescriptors", screenshots.test_aPictureLeavesNothingOpen),
            ("Website.shotNoOtherFiles", screenshots.test_filesOutsideTheCopyAreNotRead),
            ("Website.shotStuckPage", screenshots.test_aPageThatNeverEndsIsGivenUp),
            ("TreeSelection.protectionToggle", tree.test_protectionToggleIsIndependentAndConfirmed),
            ("TreeSelection.addCustomPathRejectsForbidden", tree.test_addCustomPathRejectsForbiddenPaths),
            ("BackupEngine.naming", backup.test_snapshotNaming),
            ("BackupEngine.inProgress", backup.test_inProgressPrefix),
            ("BackupEngine.statusFormat", backup.test_statusFileFormat),
            ("BackupEnd.noOpenDescriptors", backupEnd.test_aBackupLeavesNoOpenDescriptorBehind),
            ("BackupEnd.checkNeverHolds", backupEnd.test_aCoverageCheckThatNeverAnswersDoesNotHoldTheBackup),
            ("BackupEnd.noCloudDownloads", backupEnd.test_theCoverageCheckNeverDownloadsWhatIsOnlyInTheCloud),
            ("BackupEnd.stopDuringCheck", backupEnd.test_stoppingTheBackupDuringTheCheckEndsItAtOnce),
            ("BackupEnd.failedLaunchNoPipes", backupEnd.test_aCommandThatCannotStartLeavesNoPipe),
            ("HardLinker.sameFile", hardLinker.test_sameFileSameSizeMtime),
            ("HardLinker.diffSize", hardLinker.test_differentSize),
            ("HardLinker.hardLink", hardLinker.test_hardLinkCreation),
            ("HardLinker.copyFile", hardLinker.test_copyFileCreation),
            ("Protection.containers", protection.test_protectedContainersAcrossFormats),
            ("Protection.compound", protection.test_compoundProtectionAndPasswordDistinction),
            ("Protection.pdf", protection.test_pdfProtectionAndOrdinaryText),
            ("Protection.ordinaryIncluded", protection.test_ordinaryOfficeAndOtherFilesRemainIncluded),
            ("Protection.copyAndLink", protection.test_preferenceBeforeCopyAndHardLink),
            ("Protection.inspectionFailures", protection.test_inspectionFailuresAreNotClaimedAsProtection),
            ("Protection.permissionErrors", protection.test_permissionErrorsKeepActionableCategory),
            ("Protection.reporting", protection.test_skipsAreReportedSeparately),
            ("FileScanner.excludedFileKeepsSibling", scanner.test_excludedFileDoesNotSwallowSiblingDirectory),
            ("FileScanner.excludedDirPruned", scanner.test_excludedDirectoryIsStillPruned),
            ("FileScanner.multipleExcludedFiles", scanner.test_multipleExcludedFilesBeforeDirectory),
            ("FileScanner.slowBatchNotPausedAgain", scanner.test_aBatchThatTookLongerThanThePauseIsNotPausedAgain),
            ("FileScanner.missingChildren", scanner.test_onlyMissingChildrenAreTolerated)
        ]

        if ProcessInfo.processInfo.environment["MACBACKUP_POSTGRES_TESTS"] == "1" {
            suites += [
                ("Postgres.unchangedDumpReused", postgres.test_unchangedDumpIsHardLinkedAndChangeIsDumpedAgain),
                ("Postgres.noReuseWithoutStatistics", postgres.test_noReuseWhenStatisticsAreOffOrCannotBeTrusted),
                ("Postgres.integratedRoundtrip", postgres.test_integratedRoundtripRetentionAndCLI),
                ("Postgres.preflightAndCancel", postgres.test_preflightAndCancellationAreSafe),
                ("Postgres.corruptionAndFallback", postgres.test_corruptionRefusedAndFullFallback)
            ]
        } else {
            print("  SKIP native PostgreSQL integration (set MACBACKUP_POSTGRES_TESTS=1; requires local PostgreSQL 17 tools)")
        }
        let arguments = Array(CommandLine.arguments.dropFirst())
        let filters: [String]
        if arguments.first == "--filter" {
            guard arguments.count == 2 else { throw TestFailure.failed("--filter needs test prefixes") }
            filters = arguments[1].split(separator: ",").map(String.init)
            guard !filters.isEmpty else { throw TestFailure.failed("--filter needs test prefixes") }
        } else {
            filters = arguments
        }
        let selected = suites.filter { name, _ in filters.isEmpty || filters.contains { name.hasPrefix($0) } }
        guard !selected.isEmpty else { throw TestFailure.failed("No tests match: \(filters.joined(separator: ", "))") }
        print("🧪 Running MacBackup4Dev tests (\(selected.count) selected, \(suites.count) total)...")
        for (name, test) in selected {
            do {
                try test()
                passed += 1
                print("  ✅ \(name)")
            } catch {
                failed += 1
                failedNames.append(name)
                print("  ❌ \(name): \(error)")
            }
        }

        print("\n\(passed + failed) tests, \(passed) passed, \(failed) failed")
        if !failedNames.isEmpty {
            print("Failed: \(failedNames.joined(separator: ", "))")
            // exit() skips the defer: remove the store state here; the log stays for the failure.
            try? FileManager.default.removeItem(at: storeState)
            print("Log: \(Log.logURL.path)")
            exit(1)
        }
        // A passing run leaves nothing behind in the temporary folder (2026-12-10: 45 old logs).
        try? FileManager.default.removeItem(at: Log.logURL)
    }
}
