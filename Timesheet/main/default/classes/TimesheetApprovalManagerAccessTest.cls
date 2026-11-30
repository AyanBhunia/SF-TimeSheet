/**
 * Approve / Reject as a real manager: Standard User profile + TimeSheet_Manager only.
 * That permission set has Read + View All on Timesheet__c but no Edit, so these tests
 * prove the approval screen works without object Edit and stays limited to the
 * manager's own team.
 * Is_Partial_Allowed__c comes from org-wide custom metadata, so each test checks
 * whichever path (line item or whole timesheet) this org uses.
 */
@isTest
private class TimesheetApprovalManagerAccessTest {

    private static final String MANAGER_LAST_NAME = 'ApprovalMgrAccess';
    private static final String OTHER_MANAGER_LAST_NAME = 'ApprovalOtherMgr';
    private static final String ADMIN_LAST_NAME = 'ApprovalAccessAdmin';

    @testSetup
    static void setupTestData() {
        User adminUser = newUser('System Administrator', ADMIN_LAST_NAME);
        User manager = newUser('Standard User', MANAGER_LAST_NAME);
        User otherManager = newUser('Standard User', OTHER_MANAGER_LAST_NAME);
        insert new List<User>{ adminUser, manager, otherManager };

        Map<String, Id> permSets = new Map<String, Id>();
        for (PermissionSet ps : [
            SELECT Id, Name FROM PermissionSet
            WHERE Name IN ('Timesheet_HR_Admin', 'TimeSheet_Manager')
        ]) {
            permSets.put(ps.Name, ps.Id);
        }
        insert new List<PermissionSetAssignment>{
            new PermissionSetAssignment(AssigneeId = adminUser.Id, PermissionSetId = permSets.get('Timesheet_HR_Admin')),
            new PermissionSetAssignment(AssigneeId = manager.Id, PermissionSetId = permSets.get('TimeSheet_Manager')),
            new PermissionSetAssignment(AssigneeId = otherManager.Id, PermissionSetId = permSets.get('TimeSheet_Manager'))
        };

        System.runAs(adminUser) {
            Employee__c emp = new Employee__c(
                Name = 'Approval Access Employee',
                First_Name__c = 'Approval',
                Last_Name__c = 'Employee',
                User__c = adminUser.Id,
                Email__c = 'approval.access@example.com',
                Manager__c = manager.Id,
                Employment_Type__c = 'Full Time'
            );
            insert emp;

            Project__c project = new Project__c(
                Name = 'Approval Access Project',
                Start_Date__c = System.today().addDays(-60),
                End_Date__c = System.today().addDays(365),
                Active__c = true,
                Billable__c = 'Yes'
            );
            insert project;
            insert new Project_Employee__c(Project__c = project.Id, Employee__c = emp.Id);

            // Full week (5 x 8h = 40h) so approving every line can close the week.
            Timesheet__c fullWeek = newTimesheet(emp.Id, manager.Id, 'Mgr Full Week', System.today().addDays(-35));
            Timesheet__c shortWeek = newTimesheet(emp.Id, manager.Id, 'Mgr Short Week', System.today().addDays(-28));
            Timesheet__c otherTeam = newTimesheet(emp.Id, otherManager.Id, 'Other Team Week', System.today().addDays(-21));
            insert new List<Timesheet__c>{ fullWeek, shortWeek, otherTeam };

            List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
            for (Integer d = 0; d < 5; d++) {
                items.add(newLine(fullWeek, project.Id, d));
            }
            for (Integer d = 0; d < 2; d++) {
                items.add(newLine(shortWeek, project.Id, d));
                items.add(newLine(otherTeam, project.Id, d));
            }
            insert items;

            for (Timesheet_Line_Item__c li : items) {
                li.Line_Item_Status__c = 'Submitted';
            }
            update items;

            List<Timesheet__c> sheets = [SELECT Id, Status__c FROM Timesheet__c];
            for (Timesheet__c ts : sheets) {
                ts.Status__c = 'Submitted';
            }
            update sheets;
        }
    }

    // ---------------------------------------------------------------- line items

    @isTest
    static void managerApprovesTeamLineItemsAndClosesTheWeek() {
        Timesheet__c ts = sheet('Mgr Full Week');
        List<Id> ids = lineIds(ts.Id);

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.approveLineItems(ids);
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        if (ts.Is_Partial_Allowed__c) {
            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                Assert.areEqual('Approved', li.Line_Item_Status__c, 'Every line should be Approved');
            }
            Assert.areEqual('Approved', sheet('Mgr Full Week').Status__c,
                'All lines Approved on a 40h week should approve the timesheet');
        }
    }

    @isTest
    static void managerRejectsTeamLineItems() {
        Timesheet__c ts = sheet('Mgr Short Week');
        List<Id> ids = lineIds(ts.Id);

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ ids[0] }, 'Add detail');
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        if (ts.Is_Partial_Allowed__c) {
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            Assert.areEqual('New', items[0].Line_Item_Status__c, 'Rejected line goes back to New');
            Assert.areEqual('Add detail', items[0].Rejection_Notes__c, 'Rejection note is saved');
            Assert.areEqual('Submitted', items[1].Line_Item_Status__c, 'Other line is untouched');
        }
    }

    @isTest
    static void managerCannotApproveOtherTeamLineItems() {
        Timesheet__c ts = sheet('Other Team Week');
        List<Id> ids = lineIds(ts.Id);
        // Mixed with the manager's own line: nothing may be written.
        List<Id> mixed = new List<Id>(ids);
        mixed.add(lineIds(sheet('Mgr Short Week').Id)[0]);

        String approveRes;
        String rejectRes;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            approveRes = TimesheetApprovalController.approveLineItems(mixed);
            rejectRes = TimesheetApprovalController.rejectLineItemsWithNotes(ids, 'nope');
            Test.stopTest();
        }

        assertNotYourTeam(approveRes);
        assertNotYourTeam(rejectRes);
        for (Timesheet_Line_Item__c li : lines(ts.Id)) {
            Assert.areEqual('Submitted', li.Line_Item_Status__c, 'Other team lines stay Submitted');
        }
        for (Timesheet_Line_Item__c li : lines(sheet('Mgr Short Week').Id)) {
            Assert.areEqual('Submitted', li.Line_Item_Status__c, 'A rejected call writes nothing');
        }
    }

    // ---------------------------------------------------------------- timesheets

    @isTest
    static void managerApprovesTeamTimesheetsInBulk() {
        Timesheet__c full = sheet('Mgr Full Week');
        Timesheet__c shortWeek = sheet('Mgr Short Week');

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.approveTimesheets(new List<Id>{ full.Id, shortWeek.Id });
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        for (Id tsId : new List<Id>{ full.Id, shortWeek.Id }) {
            for (Timesheet_Line_Item__c li : lines(tsId)) {
                Assert.areEqual('Approved', li.Line_Item_Status__c, 'Every submitted line is Approved');
            }
        }
        if (!full.Is_Partial_Allowed__c) {
            Assert.areEqual('Approved', sheet('Mgr Full Week').Status__c, 'Non-partial timesheet is Approved');
            Assert.areEqual('Approved', sheet('Mgr Short Week').Status__c, 'Non-partial timesheet is Approved');
        }
    }

    @isTest
    static void managerRejectsTeamTimesheet() {
        Timesheet__c ts = sheet('Mgr Short Week');

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Please fix');
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        for (Timesheet_Line_Item__c li : lines(ts.Id)) {
            Assert.areEqual('New', li.Line_Item_Status__c, 'Rejected lines go back to New');
            Assert.areEqual('Please fix', li.Rejection_Notes__c, 'Rejection note is saved');
        }
        if (!ts.Is_Partial_Allowed__c) {
            Assert.areEqual('New', sheet('Mgr Short Week').Status__c, 'Non-partial timesheet goes back to New');
        }
    }

    @isTest
    static void managerCannotApproveOrRejectOtherTeamTimesheet() {
        Timesheet__c other = sheet('Other Team Week');
        Timesheet__c mine = sheet('Mgr Short Week');

        String approveRes;
        String rejectRes;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            approveRes = TimesheetApprovalController.approveTimesheets(new List<Id>{ mine.Id, other.Id });
            rejectRes = TimesheetApprovalController.rejectTimesheets(new List<Id>{ other.Id }, 'nope');
            Test.stopTest();
        }

        assertNotYourTeam(approveRes);
        assertNotYourTeam(rejectRes);
        for (Id tsId : new List<Id>{ mine.Id, other.Id }) {
            for (Timesheet_Line_Item__c li : lines(tsId)) {
                Assert.areEqual('Submitted', li.Line_Item_Status__c, 'Nothing is written when any timesheet is not yours');
            }
        }
    }

    @isTest
    static void managerSeesDurationAndStatusOnScreen() {
        TimesheetApprovalController.TimesheetDataResponse resp;
        TimesheetApprovalController.TimesheetDataResponse custom;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            resp = TimesheetApprovalController.getTimesheetData('All Pending', null, null);
            custom = TimesheetApprovalController.getTimesheetData(
                'Custom', System.today().addDays(-40), System.today());
            Test.stopTest();
        }

        Assert.isNotNull(custom.rows, 'A custom range returns rows');
        Assert.isFalse(resp.rows.isEmpty(), 'The manager sees their team rows');
        for (TimesheetApprovalController.TimesheetWrapper row : resp.rows) {
            Assert.areNotEqual('Other Team Week', row.timesheetName, 'Other team rows are hidden');
            Assert.isTrue(row.duration > 0, 'Duration is filled for ' + row.timesheetName);
            for (Timesheet_Line_Item__c li : row.lineItems) {
                Assert.areEqual(8, li.Duration__c, 'Line duration is readable');
                Assert.areEqual('Submitted', li.Line_Item_Status__c, 'Line status is readable');
            }
        }
    }

    // ------------------------------------------------- standard approval process

    // A week sent with "Submit for Approval" is locked (Timesheet_Approval_Process). The manager's
    // approve / reject must still write and must close the approval request.
    // Skipped quietly in an org where that approval process is not active.
    @isTest
    static void managerApprovesTimesheetSentForApproval() {
        Timesheet__c ts = sheet('Mgr Full Week');
        if (!submitForApproval(ts.Id)) {
            return;
        }

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.approveTimesheets(new List<Id>{ ts.Id });
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        Assert.areEqual('Approved', approvalStatus(ts.Id), 'Approval request is closed as Approved');
        Assert.areEqual('Approved', sheet('Mgr Full Week').Status__c, 'Timesheet is Approved');
        for (Timesheet_Line_Item__c li : lines(ts.Id)) {
            Assert.areEqual('Approved', li.Line_Item_Status__c, 'Every line is Approved');
        }
    }

    @isTest
    static void managerRejectsTimesheetSentForApproval() {
        Timesheet__c ts = sheet('Mgr Full Week');
        if (!submitForApproval(ts.Id)) {
            return;
        }

        String res;
        System.runAs(user(MANAGER_LAST_NAME)) {
            Test.startTest();
            res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Fix it');
            Test.stopTest();
        }

        Assert.areEqual('Success', res, res);
        Assert.areEqual('Rejected', approvalStatus(ts.Id), 'Approval request is closed as Rejected');
        Assert.areEqual('New', sheet('Mgr Full Week').Status__c, 'Timesheet goes back to New');
        for (Timesheet_Line_Item__c li : lines(ts.Id)) {
            Assert.areEqual('New', li.Line_Item_Status__c, 'Every line goes back to New');
            Assert.areEqual('Fix it', li.Rejection_Notes__c, 'Rejection note is saved');
        }
    }

    @isTest
    static void submittingAWeekSubmitsItsNewLines() {
        Timesheet__c ts = sheet('Mgr Short Week');
        System.runAs(user(ADMIN_LAST_NAME)) {
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            items[0].Line_Item_Status__c = 'New';
            update items;

            Test.startTest();
            TimesheetApprovalController.updateSubmittedTimesheetLineItems(ts.Id);
            Test.stopTest();

            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                Assert.areEqual('Submitted', li.Line_Item_Status__c, 'New line is Submitted');
            }

            Boolean threw = false;
            try {
                TimesheetApprovalController.updateSubmittedTimesheetLineItems(ts.Id);
            } catch (AuraHandledException e) {
                threw = true;
            }
            Assert.isTrue(threw, 'With no New lines left it throws');
        }
    }

    @isTest
    static void emptyInputReturnsError() {
        System.runAs(user(MANAGER_LAST_NAME)) {
            Assert.isTrue(TimesheetApprovalController.approveTimesheets(null).startsWith('Error'), 'null');
            Assert.isTrue(TimesheetApprovalController.rejectTimesheets(new List<Id>(), 'x').startsWith('Error'), 'empty');
            Assert.isTrue(TimesheetApprovalController.approveLineItems(null).startsWith('Error'), 'null');
            Assert.isTrue(TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>(), 'x').startsWith('Error'), 'empty');
        }
    }

    private static String approvalStatus(Id tsId) {
        List<ProcessInstance> pis = [
            SELECT Status FROM ProcessInstance WHERE TargetObjectId = :tsId ORDER BY CreatedDate DESC LIMIT 1
        ];
        return pis.isEmpty() ? null : pis[0].Status;
    }

    // Sends the timesheet through the active approval process, as its owner (the admin).
    private static Boolean submitForApproval(Id tsId) {
        Boolean ok;
        System.runAs(user(ADMIN_LAST_NAME)) {
            Approval.ProcessSubmitRequest req = new Approval.ProcessSubmitRequest();
            req.setObjectId(tsId);
            ok = Approval.process(new List<Approval.ProcessSubmitRequest>{ req }, false)[0].isSuccess();
        }
        return ok;
    }

    // ---------------------------------------------------------------- helpers

    private static void assertNotYourTeam(String res) {
        Assert.isTrue(res != null && res.contains('own team'), 'Expected the own-team error, got: ' + res);
    }

    private static User user(String lastName) {
        return [SELECT Id FROM User WHERE LastName = :lastName LIMIT 1];
    }

    private static Timesheet__c sheet(String name) {
        return [SELECT Id, Status__c, Is_Partial_Allowed__c FROM Timesheet__c WHERE Name = :name LIMIT 1];
    }

    private static List<Timesheet_Line_Item__c> lines(Id tsId) {
        return [
            SELECT Id, Line_Item_Status__c, Rejection_Notes__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c = :tsId
            ORDER BY Date__c
        ];
    }

    private static List<Id> lineIds(Id tsId) {
        List<Id> ids = new List<Id>();
        for (Timesheet_Line_Item__c li : lines(tsId)) {
            ids.add(li.Id);
        }
        return ids;
    }

    private static Timesheet__c newTimesheet(Id employeeId, Id managerId, String name, Date startDate) {
        return new Timesheet__c(
            Name = name,
            Employee__c = employeeId,
            Manager__c = managerId,
            Start_Date__c = startDate,
            End_Date__c = startDate.addDays(6),
            Status__c = 'New'
        );
    }

    private static Timesheet_Line_Item__c newLine(Timesheet__c ts, Id projectId, Integer dayOffset) {
        return new Timesheet_Line_Item__c(
            Timesheet__c = ts.Id,
            Type__c = 'Attendance',
            Project__c = projectId,
            Activity__c = 'Testing',
            Date__c = ts.Start_Date__c.addDays(dayOffset),
            Duration__c = 8,
            Description__c = 'Approval access test',
            Line_Item_Status__c = 'New'
        );
    }

    private static User newUser(String profileName, String lastName) {
        Profile p = [SELECT Id FROM Profile WHERE Name = :profileName LIMIT 1];
        String uniq = lastName + Datetime.now().getTime() + Crypto.getRandomInteger();
        return new User(
            ProfileId = p.Id,
            LastName = lastName,
            FirstName = 'Test',
            Email = 'approval.access@example.com',
            Username = uniq.replace('-', '') + '@approvalaccess.test',
            Alias = lastName.left(8),
            TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US',
            EmailEncodingKey = 'UTF-8',
            LanguageLocaleKey = 'en_US'
        );
    }
}
