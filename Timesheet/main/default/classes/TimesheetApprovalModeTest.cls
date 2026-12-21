/**
 * Timesheet__c.Approval_Mode__c is write-once (TimesheetTriggerHandler.enforceApprovalMode):
 *   Custom Submit (WeeklyTimesheetController.submitTimesheet)  -> Partial
 *   Submit for Approval (Timesheet_Approval_Process)           -> Full
 * and never changes afterwards, whoever or whatever updates the record.
 *
 * "API / Flow / Data Loader / unrelated automation" cases are Apex SIMULATIONS (plain DML as each user, user and
 * system mode, allOrNone=false). They run the same trigger, but they are not a real Flow, REST/Bulk API or Data Loader.
 *
 * The Submit for Approval tests need the active Timesheet_Approval_Process in the org (it is not part of this
 * package's source): when the org has no active approval process on Timesheet__c, those tests return without
 * asserting, and say so in the debug log.
 *
 * Status protection, the Approved lock and the approval rule are switched ON for every test (like the status
 * protection tests), so the submission paths run under the real permits.
 */
@isTest
public class TimesheetApprovalModeTest {

    private static User mgr;
    private static User empUser;
    private static User hrUser;
    private static User plainAdmin;

    // ------------------------------------------------------------------ data

    private static User newUser(String last, String key, Id profileId) {
        return new User(
            FirstName = 'Test', LastName = last, Email = key + '@example.com', Username = key + '@example.com',
            Alias = key.left(8), ProfileId = profileId, EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles');
    }

    private static Map<String, Id> permissionSetIds() {
        String ns = TimesheetTriggerHandler.packageNamespace();
        Map<String, Id> ids = new Map<String, Id>();
        for (PermissionSet ps : [
            SELECT Id, Name FROM PermissionSet
            WHERE Name IN ('Timesheet_User', 'TimeSheet_Manager', 'Timesheet_HR_Admin') AND IsOwnedByProfile = false
              AND NamespacePrefix = :ns
        ]) {
            ids.put(ps.Name, ps.Id);
        }
        return ids;
    }

    private static void data() {
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        Profile adm = [SELECT Id FROM Profile WHERE Name = 'System Administrator' LIMIT 1];
        String stamp = String.valueOf(Datetime.now().getTime());

        System.runAs(new User(Id = UserInfo.getUserId())) {
            mgr = newUser('Manager', 'mgr' + stamp, std.Id);
            empUser = newUser('Employee', 'emp' + stamp, std.Id);
            hrUser = newUser('HrAdmin', 'hr' + stamp, std.Id);
            plainAdmin = newUser('PlainAdmin', 'adm' + stamp, adm.Id);
            insert new List<User>{ mgr, empUser, hrUser, plainAdmin };
            Map<String, Id> ps = permissionSetIds();
            insert new List<PermissionSetAssignment>{
                new PermissionSetAssignment(AssigneeId = mgr.Id, PermissionSetId = ps.get('TimeSheet_Manager')),
                new PermissionSetAssignment(AssigneeId = empUser.Id, PermissionSetId = ps.get('Timesheet_User')),
                new PermissionSetAssignment(AssigneeId = hrUser.Id, PermissionSetId = ps.get('Timesheet_HR_Admin'))
            };
        }

        System.runAs(new User(Id = UserInfo.getUserId())) {
            Employee__c emp = new Employee__c(
                Name = 'Mode Employee', First_Name__c = 'Mode', Last_Name__c = 'Employee',
                User__c = empUser.Id, Email__c = 'emp' + stamp + '@example.com',
                Employment_Type__c = 'Full Time', Manager__c = mgr.Id, Active__c = true,
                Accrual_Start_Date__c = Date.today().addDays(-90), Accrual_Divisor__c = 40);
            insert emp;
            insert new Project__c(Name = 'Mode Project', Active__c = true, Billable__c = 'Yes');

            List<Timesheet__c> sheets = new List<Timesheet__c>();
            for (Integer i = 0; i < 6; i++) {
                sheets.add(new Timesheet__c(
                    Name = 'Week ' + i, Employee__c = emp.Id, Manager__c = mgr.Id,
                    Start_Date__c = Date.today().addDays(-7 * (i + 1)),
                    End_Date__c = Date.today().addDays(-7 * (i + 1) + 6),
                    Status__c = 'New', OwnerId = empUser.Id));
            }
            insert sheets;

            // HR and the manager get Edit through a manual share, so their updates reach the trigger.
            List<Timesheet__Share> shares = new List<Timesheet__Share>();
            for (Timesheet__c ts : sheets) {
                for (User u : new List<User>{ hrUser, mgr }) {
                    shares.add(new Timesheet__Share(
                        ParentId = ts.Id, UserOrGroupId = u.Id, AccessLevel = 'Edit', RowCause = 'Manual'));
                }
            }
            Database.insert(shares, false);
        }
        // The running administrator and the plain administrator are NOT HR (but have status field edit access).
        System.runAs(new User(Id = UserInfo.getUserId())) {
            TimesheetStatusProtectionTest.makeNonHrWithStatusEdit(UserInfo.getUserId());
            TimesheetStatusProtectionTest.makeNonHrWithStatusEdit(plainAdmin.Id);
        }
        TimesheetTriggerHandler.enforceStatusInTests = true;
        TimesheetTriggerHandler.enforceLockInTests = true;
        TimesheetTriggerHandler.enforceApprovalRuleInTests = true;
        TimesheetNotifier.reset();
    }

    private static Timesheet__c sheet(Integer i) {
        return [
            SELECT Id, Name, Status__c, Approval_Mode__c, Met_Weekly_Hours__c, Start_Date__c, Is_Partial_Allowed__c,
                   Employee__c, OwnerId
            FROM Timesheet__c
            WHERE Employee__r.First_Name__c = 'Mode' AND Start_Date__c = :Date.today().addDays(-7 * (i + 1))
        ];
    }

    private static List<Timesheet_Line_Item__c> linesOf(Id tsId) {
        return [
            SELECT Id, Line_Item_Status__c, Duration__c, Timer_Data__c
            FROM Timesheet_Line_Item__c WHERE Timesheet__c = :tsId ORDER BY Date__c
        ];
    }

    // Two New lines on the first two days: hoursEach 20 = week met (40h), 8 = short week.
    private static void addNewLines(Id tsId, Decimal hoursEach) {
        Timesheet__c ts = [SELECT Start_Date__c FROM Timesheet__c WHERE Id = :tsId];
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Mode Project'];
        List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
        for (Integer d = 0; d < 2; d++) {
            items.add(new Timesheet_Line_Item__c(
                Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
                Date__c = ts.Start_Date__c.addDays(d), Duration__c = hoursEach, Type__c = 'Attendance',
                Line_Item_Status__c = 'New', Billable__c = 'Yes'));
        }
        insert items;
    }

    private static String customSubmit(Id tsId) {
        return customSubmitAs(empUser, tsId);
    }

    private static String customSubmitAs(User submitter, Id tsId) {
        String result;
        System.runAs(submitter) {
            result = WeeklyTimesheetController.submitTimesheet(tsId);
        }
        return result;
    }

    private static Boolean approvalProcessActive() {
        return [
            SELECT COUNT() FROM ProcessDefinition
            WHERE Type = 'Approval' AND State = 'Active'
              AND TableEnumOrId = :Timesheet__c.SObjectType.getDescribe().getName()
        ] > 0;
    }

    private static List<Approval.ProcessResult> submitForApproval(List<Id> tsIds, User submitter) {
        List<Approval.ProcessResult> results;
        System.runAs(submitter) {
            List<Approval.ProcessSubmitRequest> requests = new List<Approval.ProcessSubmitRequest>();
            for (Id tsId : tsIds) {
                Approval.ProcessSubmitRequest req = new Approval.ProcessSubmitRequest();
                req.setObjectId(tsId);
                requests.add(req);
            }
            results = Approval.process(requests, false);
        }
        return results;
    }

    private static String errors(Approval.ProcessResult r) {
        List<String> messages = new List<String>();
        if (r.getErrors() != null) {
            for (Database.Error e : r.getErrors()) {
                messages.add(e.getMessage());
            }
        }
        return String.join(messages, ' | ');
    }

    // 40 hours of New lines on each of these timesheets, in one insert (keeps the SOQL count of a test low).
    private static void addNewLinesFor(List<Id> tsIds) {
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Mode Project'];
        Map<Id, Timesheet__c> byId = new Map<Id, Timesheet__c>([SELECT Id, Start_Date__c FROM Timesheet__c WHERE Id IN :tsIds]);
        List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
        for (Id tsId : tsIds) {
            for (Integer d = 0; d < 2; d++) {
                items.add(new Timesheet_Line_Item__c(
                    Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
                    Date__c = byId.get(tsId).Start_Date__c.addDays(d), Duration__c = 20, Type__c = 'Attendance',
                    Line_Item_Status__c = 'New', Billable__c = 'Yes'));
            }
        }
        insert items;
    }

    // Submit for Approval as an HR Admin who owns the timesheets. The status protection (an existing rule this change
    // keeps) lets only the application's own Submit and HR Admin move a Status to Submitted, so an HR-owned submission
    // is the one Submit for Approval that is allowed to save; see employeeSubmitForApprovalIsRefusedByStatusProtection.
    // Returns false (and logs) when the org has no active approval process.
    private static Boolean standardSubmit(List<Integer> indexes) {
        if (!approvalProcessActive()) {
            System.debug(LoggingLevel.WARN, 'No active Timesheet approval process in this org: Submit for Approval test skipped.');
            return false;
        }
        List<Id> ids = new List<Id>();
        List<Timesheet__c> owned = new List<Timesheet__c>();
        for (Integer i : indexes) {
            ids.add(sheet(i).Id);
            owned.add(new Timesheet__c(Id = sheet(i).Id, OwnerId = hrUser.Id));
        }
        update owned;
        addNewLinesFor(ids);
        List<Approval.ProcessResult> results = submitForApproval(ids, hrUser);
        for (Approval.ProcessResult r : results) {
            System.assert(r.isSuccess(), 'Submit for Approval: ' + errors(r));
        }
        for (Integer i : indexes) {
            System.assertEquals('Submitted', sheet(i).Status__c, 'Submit for Approval moves the timesheet to Submitted');
        }
        return true;
    }

    private static Boolean standardSubmit(Integer i) {
        return standardSubmit(new List<Integer>{ i });
    }

    private static Database.SaveResult tryMode(Id tsId, String mode, Boolean systemMode) {
        Timesheet__c change = new Timesheet__c(Id = tsId, Approval_Mode__c = mode);
        return systemMode
            ? Database.update(change, false, AccessLevel.SYSTEM_MODE)
            : Database.update(change, false);
    }

    private static void assertRefused(Database.SaveResult r, String fragment, String context) {
        System.assert(!r.isSuccess(), context + ': the update must be refused');
        List<String> messages = new List<String>();
        Boolean found = false;
        for (Database.Error e : r.getErrors()) {
            messages.add(e.getMessage());
            found = found || e.getMessage().contains(fragment);
        }
        System.assert(found, context + ': unexpected messages ' + messages);
    }

    private static final String LOCKED = 'cannot be changed';
    private static final String MANUAL = 'cannot be set manually';

    private static void assertMode(Integer i, String expected, String context) {
        System.assertEquals(expected, sheet(i).Approval_Mode__c, context);
    }

    private static void assertStateEmpty() {
        System.assert(TimesheetTriggerHandler.statusStateEmpty(), 'No permit, HR marker or cascade state may be left');
    }

    // Tries every way of changing a populated mode and checks the value never moves.
    private static void assertImmutable(Integer i, String current) {
        Id tsId = sheet(i).Id;
        String other = current == 'Partial' ? 'Full' : 'Partial';

        System.runAs(plainAdmin) {
            assertRefused(tryMode(tsId, other, false), LOCKED, 'Admin: ' + current + ' to ' + other);
            assertRefused(tryMode(tsId, null, false), LOCKED, 'Admin: ' + current + ' cleared');
            assertRefused(tryMode(tsId, other, true), LOCKED, 'Admin, system mode: ' + current + ' to ' + other);
            assertRefused(tryMode(tsId, null, true), LOCKED, 'Admin, system mode: ' + current + ' cleared');
        }
        System.runAs(hrUser) {
            assertRefused(tryMode(tsId, other, false), LOCKED, 'HR Admin: ' + current + ' to ' + other);
        }
        System.runAs(mgr) {
            // On a timesheet in a pending approval the platform's own record lock may refuse the edit before the trigger
            // runs, with its own message; either refusal is a refusal.
            System.assert(!tryMode(tsId, other, false).isSuccess(), 'Manager: ' + current + ' to ' + other + ' is refused');
        }
        // The Custom Submit permit (open here with no submission) and every application status permit do not help.
        TimesheetTriggerHandler.PartialSubmitPermit mode = TimesheetTriggerHandler.openPartialSubmitPermit(tsId);
        TimesheetTriggerHandler.StatusPermit parent = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ tsId }, 'Submitted');
        try {
            assertRefused(tryMode(tsId, other, true), LOCKED, 'With permits open: ' + current + ' to ' + other);
            assertRefused(tryMode(tsId, null, true), LOCKED, 'With permits open: ' + current + ' cleared');
        } finally {
            parent.close();
            mode.close();
        }
        assertMode(i, current, 'The value is unchanged after every attempt');
    }

    // ================================================================== 1-2. First submission

    @isTest
    static void firstCustomSubmitStoresPartial() {
        data();
        Test.startTest();
        addNewLines(sheet(0).Id, 20);
        System.assertEquals(null, sheet(0).Approval_Mode__c, 'Blank before the first submission');
        String result = customSubmit(sheet(0).Id);
        Test.stopTest();

        System.assertEquals('Success', result, result);
        System.assertEquals('Submitted', sheet(0).Status__c, 'Submitted');
        assertMode(0, 'Partial', 'The Custom Submit records Partial');
        assertStateEmpty();
    }

    @isTest
    static void firstStandardSubmitStoresFull() {
        data();
        Test.startTest();
        Boolean ran = standardSubmit(0);
        Test.stopTest();
        if (!ran) {
            return;
        }
        assertMode(0, 'Full', 'Submit for Approval records Full');
        assertStateEmpty();
    }

    // ================================================================== 3-6. Immutability

    @isTest
    static void partialCannotBeChangedOrCleared() {
        data();
        addNewLines(sheet(0).Id, 20);
        System.assertEquals('Success', customSubmit(sheet(0).Id));
        Test.startTest();
        assertImmutable(0, 'Partial');
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void fullCannotBeChangedOrCleared() {
        data();
        if (!standardSubmit(0)) {
            return;
        }
        Test.startTest();
        assertImmutable(0, 'Full');
        Test.stopTest();
        assertStateEmpty();
    }

    // ================================================================== 7-9. Every other writer

    @isTest
    static void directAndSystemModeUpdatesCannotSetABlankMode() {
        data();
        Id tsId = sheet(0).Id;
        Test.startTest();
        System.runAs(plainAdmin) {
            assertRefused(tryMode(tsId, 'Partial', false), MANUAL, 'Admin sets Partial on a New timesheet');
            assertRefused(tryMode(tsId, 'Full', true), MANUAL, 'Admin, system mode, sets Full on a New timesheet');
        }
        System.runAs(empUser) {
            assertRefused(tryMode(tsId, 'Partial', false), MANUAL, 'Employee sets Partial');
        }
        // A partial-submit permit with no submission behind it does not allow a value either.
        TimesheetTriggerHandler.PartialSubmitPermit mode = TimesheetTriggerHandler.openPartialSubmitPermit(tsId);
        try {
            assertRefused(tryMode(tsId, 'Partial', true), MANUAL, 'Permit without a submission');
        } finally {
            mode.close();
        }
        // A status change by itself (HR submits by hand) leaves the mode blank, and the value cannot ride along.
        System.runAs(hrUser) {
            assertRefused(Database.update(new Timesheet__c(Id = tsId, Status__c = 'Submitted', Approval_Mode__c = 'Full'), false),
                MANUAL, 'HR submits by hand and supplies a mode');
            Database.SaveResult hr = Database.update(new Timesheet__c(Id = tsId, Status__c = 'Submitted'), false);
            System.assert(hr.isSuccess(), 'HR may still change the status by hand');
        }
        Test.stopTest();
        assertMode(0, null, 'No path outside the two submissions fills the mode');
        assertStateEmpty();
    }

    @isTest
    static void modeCannotBeSuppliedOnInsert() {
        data();
        Timesheet__c ts = new Timesheet__c(
            Name = 'Inserted', Employee__c = sheet(0).Employee__c, Manager__c = mgr.Id, Status__c = 'New',
            Start_Date__c = Date.today().addDays(-70), End_Date__c = Date.today().addDays(-64), Approval_Mode__c = 'Partial');
        Test.startTest();
        assertRefused(Database.insert(ts, false), MANUAL, 'Insert with a mode');
        Test.stopTest();
    }

    @isTest
    static void unrelatedUpdatesLeaveTheModeAlone() {
        data();
        addNewLines(sheet(0).Id, 20);
        System.assertEquals('Success', customSubmit(sheet(0).Id));
        Test.startTest();
        System.runAs(plainAdmin) {
            Database.SaveResult r = Database.update(new Timesheet__c(Id = sheet(0).Id, Name = 'Renamed'), false);
            System.assert(r.isSuccess(), 'An unrelated edit still saves');
        }
        Test.stopTest();
        assertMode(0, 'Partial', 'An unrelated edit keeps the mode');
    }

    // ================================================================== 10. Failed submission

    @isTest
    static void failedSubmissionDoesNotPopulateTheMode() {
        data();
        Id tsId = sheet(0).Id;
        addNewLines(tsId, 20);
        // A running timer makes the parent update refuse the week, after the lines have been updated.
        List<Timesheet_Line_Item__c> items = linesOf(tsId);
        update new Timesheet_Line_Item__c(Id = items[0].Id, Timer_Data__c = '{"startMs":1,"pausedMs":0}');

        Test.startTest();
        String result = customSubmit(tsId);
        Test.stopTest();

        System.assert(result.startsWith('Error'), 'The submission fails: ' + result);
        System.assertEquals('New', sheet(0).Status__c, 'The timesheet is not left Submitted');
        assertMode(0, null, 'A failed submission leaves no Approval Mode');
        for (Timesheet_Line_Item__c li : linesOf(tsId)) {
            System.assertEquals('New', li.Line_Item_Status__c, 'The lines are not left Submitted');
        }
        assertStateEmpty();
    }

    @isTest
    static void submissionByAnotherUserLeavesNoMode() {
        data();
        addNewLines(sheet(0).Id, 20);
        String result;
        Test.startTest();
        System.runAs(plainAdmin) {
            result = WeeklyTimesheetController.submitTimesheet(sheet(0).Id);
        }
        Test.stopTest();
        System.assert(result.startsWith('Error'), 'Only the employee can submit: ' + result);
        assertMode(0, null, 'Refused submission leaves no mode');
    }

    // ================================================================== 11. Later submissions

    @isTest
    static void laterSubmissionsKeepTheFirstMode() {
        data();
        Id tsId = sheet(0).Id;
        addNewLines(tsId, 20);
        System.assertEquals('Success', customSubmit(tsId));
        assertMode(0, 'Partial', 'First submission');

        Test.startTest();
        // More days submitted while the timesheet is still Submitted.
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Mode Project'];
        insert new Timesheet_Line_Item__c(
            Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
            Date__c = sheet(0).Start_Date__c.addDays(2), Duration__c = 8, Type__c = 'Attendance',
            Line_Item_Status__c = 'New', Billable__c = 'Yes');
        System.assertEquals('Success', customSubmit(tsId), 'Second Custom Submit');
        assertMode(0, 'Partial', 'Second submission keeps Partial');

        // HR sends the timesheet back to New by hand; the next submission still keeps the first mode.
        System.runAs(hrUser) {
            Database.SaveResult r = Database.update(new Timesheet__c(Id = tsId, Status__c = 'New'), false);
            System.assert(r.isSuccess(), 'HR reopens the timesheet');
        }
        assertMode(0, 'Partial', 'Reopening keeps Partial');
        insert new Timesheet_Line_Item__c(
            Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
            Date__c = sheet(0).Start_Date__c.addDays(3), Duration__c = 8, Type__c = 'Attendance',
            Line_Item_Status__c = 'New', Billable__c = 'Yes');
        System.assertEquals('Success', customSubmit(tsId), 'Submission after reopening');
        Test.stopTest();
        assertMode(0, 'Partial', 'Resubmission keeps Partial');
        assertStateEmpty();
    }

    @isTest
    static void customSubmitAfterFullKeepsFull() {
        data();
        if (!standardSubmit(0)) {
            return;
        }
        Test.startTest();
        System.runAs(hrUser) {
            System.assert(Database.update(new Timesheet__c(Id = sheet(0).Id, Status__c = 'New'), false).isSuccess(), 'HR reopens');
        }
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Mode Project'];
        insert new Timesheet_Line_Item__c(
            Timesheet__c = sheet(0).Id, Project__c = proj.Id, Activity__c = 'Testing',
            Date__c = sheet(0).Start_Date__c.addDays(3), Duration__c = 8, Type__c = 'Attendance',
            Line_Item_Status__c = 'New', Billable__c = 'Yes');
        System.assertEquals('Success', customSubmitAs(hrUser, sheet(0).Id), 'Custom Submit on a Full timesheet');
        Test.stopTest();
        assertMode(0, 'Full', 'The Custom Submit does not turn Full into Partial');
        assertStateEmpty();
    }

    // ================================================================== 12. Manager decisions

    @isTest
    static void managerApprovalAndRejectionKeepTheMode() {
        data();
        Id tsId = sheet(0).Id;
        addNewLines(tsId, 20);
        System.assertEquals('Success', customSubmit(tsId));
        if (sheet(0).Is_Partial_Allowed__c != true) {
            return; // line-level approval only applies when partial approval is on in this org
        }
        List<Timesheet_Line_Item__c> items = linesOf(tsId);

        Test.startTest();
        System.runAs(mgr) {
            System.assertEquals('Success', TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ items[1].Id }, 'Fix'));
            assertMode(0, 'Partial', 'After a rejection');
            System.assertEquals('Success', TimesheetApprovalController.approveLineItems(new List<Id>{ items[0].Id }));
            assertMode(0, 'Partial', 'After an approval');
        }
        // Resubmit the rejected day, then approve it: the timesheet becomes Approved with the mode intact.
        System.assertEquals('Success', customSubmit(tsId), 'Resubmission of the rejected day');
        System.runAs(mgr) {
            System.assertEquals('Success', TimesheetApprovalController.approveLineItems(new List<Id>{ items[1].Id }));
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c, 'All lines approved and hours met');
        assertMode(0, 'Partial', 'Approved timesheet keeps the mode');
        assertStateEmpty();
    }

    @isTest
    static void fullModeSurvivesManagerRejection() {
        data();
        if (!standardSubmit(0)) {
            return;
        }
        Id tsId = sheet(0).Id;
        Test.startTest();
        TimesheetApprovalController.partialAllowedOverride = false; // reject the timesheet as a whole
        System.runAs(mgr) {
            System.assertEquals('Success', TimesheetApprovalController.rejectTimesheets(new List<Id>{ tsId }, 'Redo'));
        }
        Test.stopTest();
        System.assertEquals('New', sheet(0).Status__c, 'Rejected timesheet is back to New');
        assertMode(0, 'Full', 'Rejection keeps Full');
        assertStateEmpty();
    }

    // ================================================================== Submit for Approval by an employee (existing limitation)

    // Documents the existing status protection, which this change does not weaken: the approval process's submit action
    // sets Status = Submitted with no application permit, so for an employee it is refused. Nothing is saved and no
    // mode is recorded. (HR Admin is the one user the protection lets make that transition; see standardSubmit.)
    @isTest
    static void employeeSubmitForApprovalIsRefusedByStatusProtection() {
        data();
        if (!approvalProcessActive()) {
            return;
        }
        Id tsId = sheet(0).Id;
        addNewLinesFor(new List<Id>{ tsId });
        Test.startTest();
        List<Approval.ProcessResult> results = submitForApproval(new List<Id>{ tsId }, empUser);
        Test.stopTest();
        System.assert(!results[0].isSuccess(), 'The employee Submit for Approval is refused by the status protection');
        System.assert(errors(results[0]).contains('cannot be changed manually'), errors(results[0]));
        System.assertEquals('New', sheet(0).Status__c, 'Nothing was saved');
        assertMode(0, null, 'A refused submission records no mode');
        assertStateEmpty();
    }

    // ================================================================== 13. Bulk

    @isTest
    static void bulkSubmissionsRecordTheirOwnMode() {
        data();
        addNewLines(sheet(0).Id, 20);
        System.assertEquals('Success', customSubmit(sheet(0).Id), 'Custom Submit');
        Test.startTest();
        // Three Submit for Approval requests in ONE call (HR-owned), next to the Partial one above.
        Boolean ran = standardSubmit(new List<Integer>{ 3, 4, 5 });
        Test.stopTest();
        assertMode(0, 'Partial', 'Timesheet 0');
        if (ran) {
            for (Integer i = 3; i < 6; i++) {
                assertMode(i, 'Full', 'Timesheet ' + i);
            }
        }
        assertMode(1, null, 'A timesheet nobody submitted stays blank');
        assertStateEmpty();
    }

    @isTest
    static void bulkUpdateRefusesOnlyTheChangedRecords() {
        data();
        addNewLines(sheet(0).Id, 20);
        System.assertEquals('Success', customSubmit(sheet(0).Id));
        Id employeeId = sheet(0).Employee__c;
        Id ts0 = sheet(0).Id;
        Id ts1 = sheet(1).Id;
        Id ts2 = sheet(2).Id;

        // 50 more blank timesheets, all of which get a mode typed in one update.
        List<Timesheet__c> many = new List<Timesheet__c>();
        for (Integer i = 0; i < 50; i++) {
            many.add(new Timesheet__c(
                Name = 'Bulk ' + i, Employee__c = employeeId, Manager__c = mgr.Id, Status__c = 'New', OwnerId = empUser.Id,
                Start_Date__c = Date.today().addDays(-400 - 7 * i), End_Date__c = Date.today().addDays(-394 - 7 * i)));
        }
        insert many;
        List<Timesheet__c> typed = new List<Timesheet__c>();
        for (Timesheet__c ts : many) {
            typed.add(new Timesheet__c(Id = ts.Id, Approval_Mode__c = 'Full'));
        }
        typed.add(new Timesheet__c(Id = ts0, Approval_Mode__c = 'Full'));    // populated: change refused
        typed.add(new Timesheet__c(Id = ts1, Approval_Mode__c = 'Partial')); // blank, not submitted: refused
        typed.add(new Timesheet__c(Id = ts2, Name = 'Only a name'));         // no mode change: saves

        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        List<Database.SaveResult> results = Database.update(typed, false, AccessLevel.SYSTEM_MODE);
        Integer queriesUsed = Limits.getQueries() - queriesBefore;
        Test.stopTest();

        for (Integer i = 0; i < typed.size() - 1; i++) {
            System.assert(!results[i].isSuccess(), 'Record ' + i + ' is refused');
        }
        System.assert(results[typed.size() - 1].isSuccess(), 'The name-only edit saves');
        System.assert(queriesUsed < 25, 'The guard adds no query per record (' + queriesUsed + ' queries for ' + typed.size() + ' records)');
        assertMode(0, 'Partial', 'Timesheet 0');
        assertMode(1, null, 'Timesheet 1');
        System.assertEquals(0, [SELECT COUNT() FROM Timesheet__c WHERE Name LIKE 'Bulk %' AND Approval_Mode__c != null], 'No bulk record got a mode');
    }


    // ================================================================== 14. Existing protections still work

    @isTest
    static void statusProtectionStillWorksAndSubmitStillWorks() {
        data();
        Id tsId = sheet(0).Id;
        System.runAs(plainAdmin) {
            assertRefused(Database.update(new Timesheet__c(Id = tsId, Status__c = 'Submitted'), false),
                'cannot be changed manually', 'Status typed by hand');
        }
        assertMode(0, null, 'A refused status change leaves the mode blank');
        addNewLines(tsId, 8);
        System.assertEquals('Success', customSubmit(tsId), 'A short week can still be submitted with Partial Submit');
        assertMode(0, 'Partial', 'Partial after the Submit');
        System.runAs(plainAdmin) {
            assertRefused(Database.update(new Timesheet__c(Id = tsId, Status__c = 'Approved'), false),
                'cannot be changed manually', 'Approving by hand');
        }
        assertStateEmpty();
    }
}
