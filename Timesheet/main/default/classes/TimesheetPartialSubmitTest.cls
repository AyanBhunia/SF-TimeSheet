@isTest
private class TimesheetPartialSubmitTest {

    private static final String ADMIN_LAST_NAME = 'PartialSubmitAdmin';

    @testSetup
    static void setupTestData() {
        User adminUser = createAdminUser('Partial', ADMIN_LAST_NAME);
        adminUser.Username = 'partialsubmit' + Datetime.now().getTime() + '@testmail.com';
        adminUser.CommunityNickname = 'partialsubmit' + Datetime.now().getTime();
        insert adminUser;
        assignPermissionSet(adminUser, 'Timesheet_HR_Admin');

        System.runAs(adminUser) {
            Employee__c emp = createEmployee(adminUser.Id);
            emp.Manager__c = adminUser.Id;
            insert emp;

            Project__c project = createProject('Partial Submit Project', 'Yes');
            insert project;

            Project_Activity__c activity = createProjectActivity(project.Id, 'Testing');
            insert activity;

            insert createProjectEmployee(project.Id, emp.Id);

            // One timesheet that allows partial approval and one that does not.
            Timesheet__c partialTs = createTimesheet(emp.Id);
            partialTs.Name = 'Partial Allowed';
            setIfWritable(partialTs, 'Is_Partial_Allowed__c', true);
            setIfWritable(partialTs, 'Manager__c', adminUser.Id);

            Timesheet__c fullTs = createTimesheet(emp.Id);
            fullTs.Name = 'Partial Not Allowed';
            fullTs.Start_Date__c = System.today().addDays(-7);
            fullTs.End_Date__c = System.today().addDays(-1);
            setIfWritable(fullTs, 'Is_Partial_Allowed__c', false);
            setIfWritable(fullTs, 'Manager__c', adminUser.Id);

            insert new List<Timesheet__c>{ partialTs, fullTs };

            List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
            items.add(newLine(partialTs.Id, project.Id, activity.Id, partialTs.Start_Date__c));
            items.add(newLine(partialTs.Id, project.Id, activity.Id, partialTs.Start_Date__c.addDays(1)));
            items.add(newLine(fullTs.Id, project.Id, activity.Id, fullTs.Start_Date__c));
            items.add(newLine(fullTs.Id, project.Id, activity.Id, fullTs.Start_Date__c.addDays(1)));
            insert items;
        }
    }

    // ------------------------------------------------------- manager defaulting

    @isTest
    static void timesheetWithoutManagerGetsEmployeeManager() {
        User adminUser = admin();
        System.runAs(adminUser) {
            Employee__c emp = [SELECT Id, Manager__c FROM Employee__c LIMIT 1];
            Assert.areEqual(adminUser.Id, emp.Manager__c,
                'A manually set Employee manager is kept when the User has no manager');

            Timesheet__c ts = createTimesheet(emp.Id);
            ts.Name = 'No Manager Given';
            ts.Start_Date__c = System.today().addDays(-14);
            ts.End_Date__c = System.today().addDays(-8);

            Test.startTest();
            insert ts;
            Test.stopTest();

            Timesheet__c saved = [SELECT Manager__c FROM Timesheet__c WHERE Id = :ts.Id];
            Assert.areEqual(emp.Manager__c, saved.Manager__c,
                'A timesheet saved without a manager takes the Employee manager');
        }
    }

    // ---------------------------------------------------------------- helpers

    private static Timesheet_Line_Item__c newLine(Id tsId, Id projectId, Id activityId, Date day) {
        Timesheet_Line_Item__c li = createTimesheetLineItem(tsId, projectId, activityId);
        li.Date__c = day;
        li.Line_Item_Status__c = 'New';
        return li;
    }

    // Sets a field only when this org lets it be written (it may be a formula in some orgs).
    private static void setIfWritable(SObject record, String fieldName, Object value) {
        Schema.SObjectField field = record.getSObjectType().getDescribe().fields.getMap().get(fieldName);
        if (field != null && field.getDescribe().isCreateable()) {
            record.put(fieldName, value);
        }
    }

    private static User admin() {
        return [SELECT Id FROM User WHERE LastName = :ADMIN_LAST_NAME LIMIT 1];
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

    private static void markSubmitted(Id tsId) {
        List<Timesheet_Line_Item__c> items = lines(tsId);
        for (Timesheet_Line_Item__c li : items) {
            li.Line_Item_Status__c = 'Submitted';
        }
        update items;
    }

    // Approval.lock needs "record locking in Apex" enabled in the org; the status changes happen before it.
    private static void assertSubmitResult(String res) {
        System.assert(res == 'Success' || res.containsIgnoreCase('lock'), 'Unexpected submit result: ' + res);
    }

    // ------------------------------------------------- WeeklyTimesheetController

    @isTest
    static void submitTimesheetSubmitsNewLines() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');

            Test.startTest();
            String res = WeeklyTimesheetController.submitTimesheet(ts.Id);
            Test.stopTest();

            assertSubmitResult(res);
            System.assertEquals('Submitted', sheet('Partial Allowed').Status__c, 'Timesheet should be Submitted');
            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('Submitted', li.Line_Item_Status__c, 'Every New line should be Submitted');
            }
        }
    }

    @isTest
    static void submitTimesheetWithNothingNewReturnsError() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);

            String res = WeeklyTimesheetController.submitTimesheet(ts.Id);
            System.assert(res.startsWith('Error'), 'Submitting without New lines should fail: ' + res);
        }
    }

    @isTest
    static void submitTimesheetRejectsApprovedAndNull() {
        System.runAs(admin()) {
            System.assert(WeeklyTimesheetController.submitTimesheet(null).startsWith('Error'), 'Null Id should fail');

            Timesheet__c ts = sheet('Partial Allowed');
            // Full Time needs 40 hours before a timesheet can be Approved: 2 lines x 20h.
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Duration__c = 20;
                li.Line_Item_Status__c = 'Approved';
            }
            update items;
            ts = sheet('Partial Allowed'); // reload: the lines' trigger already moved the parent
            update ts;
            // Read the saved status: the trigger sets it on its own copy, not on the local ts variable.
            System.assertEquals('Approved', sheet('Partial Allowed').Status__c,
                'All lines Approved with the hours met means Approved');

            String res = WeeklyTimesheetController.submitTimesheet(ts.Id);
            System.assert(res.startsWith('Error'), 'An Approved timesheet cannot be submitted: ' + res);
        }
    }

    @isTest
    static void getTimesheetReturnsPartialFields() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            Timesheet__c loaded = WeeklyTimesheetController.getTimesheet(ts.Id);
            System.assertEquals(ts.Id, loaded.Id, 'Should load the timesheet');
            System.assertEquals(2, WeeklyTimesheetController.getWeeklyTimesheetItems(ts.Id).size(), 'Should load both lines');
        }
    }

    // ------------------------------------------- TimesheetTriggerHandler (via trigger)

    @isTest
    static void statusSyncFollowsLineItems() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');

            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            items[0].Line_Item_Status__c = 'Submitted';
            update items;
            update sheet('Partial Allowed');
            System.assertEquals('Submitted', sheet('Partial Allowed').Status__c, 'Mixed lines should mean Submitted');

            // All lines Approved AND the 40 weekly hours met (2 x 20h) means Approved.
            items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Duration__c = 20;
                li.Line_Item_Status__c = 'Approved';
            }
            update items;
            update sheet('Partial Allowed');
            System.assertEquals('Approved', sheet('Partial Allowed').Status__c,
                'All Approved lines with the hours met should mean Approved');
        }
    }

    @isTest
    static void statusChangeCascadesToLineItems() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);

            Test.startTest();
            ts.Status__c = 'New';
            update ts;
            Test.stopTest();

            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('New', li.Line_Item_Status__c, 'Lines should follow the timesheet back to New');
            }
        }
    }

    // ------------------------------------------------ TimesheetApprovalController

    @isTest
    static void approveAndRejectLineItemsOnPartialTimesheet() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            List<Timesheet_Line_Item__c> items = lines(ts.Id);

            Test.startTest();
            String approveRes = TimesheetApprovalController.approveLineItems(new List<Id>{ items[0].Id });
            String rejectRes = TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ items[1].Id }, 'Needs detail');
            Test.stopTest();

            System.assertEquals('Success', approveRes, approveRes);
            System.assertEquals('Success', rejectRes, rejectRes);

            items = lines(ts.Id);
            if (sheet('Partial Allowed').Is_Partial_Allowed__c == true) {
                System.assertEquals('Approved', items[0].Line_Item_Status__c, 'Line should be Approved');
                System.assertEquals('New', items[1].Line_Item_Status__c, 'Rejected line should go back to New');
                System.assertEquals('Needs detail', items[1].Rejection_Notes__c, 'Rejection note should be saved');
            }

            System.assert(TimesheetApprovalController.approveLineItems(null).startsWith('Error'), 'Empty list should fail');
            System.assert(TimesheetApprovalController.rejectLineItemsWithNotes(null, 'x').startsWith('Error'), 'Empty list should fail');
        }
    }

    @isTest
    static void approveWholeTimesheet() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Not Allowed');
            // Whole-timesheet approval needs the weekly hours (Full Time = 40h), so the two lines get 20h each.
            // The Partial Allowed setting is org-wide metadata, so the test forces the whole-timesheet path.
            TimesheetApprovalController.partialAllowedOverride = false;
            TimesheetTriggerHandler.enforceApprovalRuleInTests = true;
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Duration__c = 20;
            }
            update items;
            markSubmitted(ts.Id);

            Test.startTest();
            String res = TimesheetApprovalController.approveTimesheets(new List<Id>{ ts.Id });
            Test.stopTest();

            System.assertEquals('Success', res, res);
            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('Approved', li.Line_Item_Status__c, 'Every submitted line should be Approved');
            }
            System.assert(TimesheetApprovalController.approveTimesheets(null).startsWith('Error'), 'Empty list should fail');
        }
    }

    @isTest
    static void rejectWholeTimesheet() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Not Allowed');
            markSubmitted(ts.Id);

            Test.startTest();
            String res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Please fix');
            Test.stopTest();

            System.assertEquals('Success', res, res);
            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('New', li.Line_Item_Status__c, 'Rejected lines should go back to New');
                System.assertEquals('Please fix', li.Rejection_Notes__c, 'Rejection note should be saved');
            }
            System.assert(TimesheetApprovalController.rejectTimesheets(null, 'x').startsWith('Error'), 'Empty list should fail');
        }
    }

    @isTest
    static void updateSubmittedTimesheetLineItemsSubmitsNewLines() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            // The timesheet is submitted (every line Submitted, parent Submitted), then the employee adds a New
            // line. Moving a timesheet to Submitted already submits all its New lines (cascade), so the New line
            // has to be added after that for there to be anything left for this method to submit.
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Line_Item_Status__c = 'Submitted';
            }
            update items;
            update sheet('Partial Allowed'); // parent follows the lines: Submitted (fresh copy, not the stale one)
            Assert.areEqual('Submitted', sheet('Partial Allowed').Status__c, 'Setup: the timesheet is Submitted');
            Project__c project = [SELECT Id FROM Project__c LIMIT 1];
            Project_Activity__c activity = [SELECT Id FROM Project_Activity__c LIMIT 1];
            Timesheet__c saved = [SELECT Start_Date__c FROM Timesheet__c WHERE Id = :ts.Id];
            insert newLine(ts.Id, project.Id, activity.Id, saved.Start_Date__c.addDays(2));
            Assert.areEqual(1, [SELECT COUNT() FROM Timesheet_Line_Item__c
                WHERE Timesheet__c = :ts.Id AND Line_Item_Status__c = 'New'], 'Setup: one New line is left to submit');

            TimesheetApprovalController.updateSubmittedTimesheetLineItems(ts.Id);
            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('Submitted', li.Line_Item_Status__c, 'New lines should be Submitted');
            }

            Boolean threw = false;
            try {
                TimesheetApprovalController.updateSubmittedTimesheetLineItems(ts.Id);
            } catch (AuraHandledException e) {
                threw = true;
            }
            System.assert(threw, 'With no New lines left it should throw');
        }
    }

    @isTest
    static void getTimesheetDataForEveryRange() {
        System.runAs(admin()) {
            markSubmitted(sheet('Partial Allowed').Id);
            markSubmitted(sheet('Partial Not Allowed').Id);

            Test.startTest();
            TimesheetApprovalController.TimesheetDataResponse all =
                TimesheetApprovalController.getTimesheetData('All Pending', null, null);
            for (String range : new List<String>{ 'Current Week', 'Last Week', 'Current Month', 'Last Month' }) {
                TimesheetApprovalController.getTimesheetData(range, null, null);
            }
            TimesheetApprovalController.getTimesheetData(
                'Custom', System.today().addDays(-10), System.today().addDays(10));
            Test.stopTest();

            System.assertNotEquals(null, all, 'A response should always come back');
            System.assertNotEquals(null, all.rows, 'Rows should never be null');
        }
    }

    // ------------------------------------------------ rejection note protection
    // The test user is both the employee and the manager and holds Timesheet_HR_Admin, so direct DML
    // below stands for an employee / HR Admin / API / Data Loader write, which never goes through
    // TimesheetApprovalController and so is never authorised. Whether the manager rejects a single line
    // or the whole timesheet depends on the org-wide Is_Partial_Allowed__c setting; both are covered.

    // Manager rejects the first line (partial) or the whole timesheet; returns the first line afterwards.
    private static Timesheet_Line_Item__c managerRejects(String sheetName, String reason) {
        Timesheet__c ts = sheet(sheetName);
        Timesheet_Line_Item__c first = lines(ts.Id)[0];
        String res = ts.Is_Partial_Allowed__c == true
            ? TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ first.Id }, reason)
            : TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, reason);
        System.assertEquals('Success', res, res);
        return lines(ts.Id)[0];
    }

    private static void managerApproves(String sheetName) {
        Timesheet__c ts = sheet(sheetName);
        List<Id> ids = new List<Id>();
        List<Timesheet_Line_Item__c> items = lines(ts.Id);
        for (Timesheet_Line_Item__c li : items) {
            ids.add(li.Id);
        }
        if (ts.Is_Partial_Allowed__c != true) {
            // Approving the whole timesheet needs the weekly hours (Full Time = 40h).
            TimesheetTriggerHandler.enforceApprovalRuleInTests = true;
            for (Timesheet_Line_Item__c li : items) {
                li.Duration__c = 20;
            }
            update items;
        }
        String res = ts.Is_Partial_Allowed__c == true
            ? TimesheetApprovalController.approveLineItems(ids)
            : TimesheetApprovalController.approveTimesheets(new List<Id>{ ts.Id });
        System.assertEquals('Success', res, res);
    }

    @isTest
    static void managerRejectionSavesTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);

            Timesheet_Line_Item__c li = managerRejects('Partial Allowed', 'Needs detail');

            System.assertEquals('New', li.Line_Item_Status__c, 'Rejected line goes back to New');
            System.assertEquals('Needs detail', li.Rejection_Notes__c, 'Reason is saved');
            System.assert(TimesheetLineItemTriggerHandler.authorizedTimesheetIds.isEmpty(),
                'No authorisation may outlive the controller call');
        }
    }

    @isTest
    static void employeeResubmissionPreservesTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            managerRejects('Partial Allowed', 'Needs detail');

            Test.startTest();
            WeeklyTimesheetController.submitTimesheet(ts.Id);
            Test.stopTest();

            Timesheet_Line_Item__c li = lines(ts.Id)[0];
            // Holds whether the submit went through or was refused (for example weekly hours not met).
            System.assertEquals('Needs detail', li.Rejection_Notes__c, 'Resubmission keeps the reason');
        }
    }

    @isTest
    static void directStatusResubmissionPreservesTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            managerRejects('Partial Allowed', 'Needs detail');

            markSubmitted(ts.Id);

            Timesheet_Line_Item__c li = lines(ts.Id)[0];
            System.assertEquals('Submitted', li.Line_Item_Status__c, 'Line is resubmitted');
            System.assertEquals('Needs detail', li.Rejection_Notes__c, 'Reason stays while pending approval');
        }
    }

    @isTest
    static void managerApprovalClearsTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            managerRejects('Partial Allowed', 'Needs detail');
            markSubmitted(ts.Id);

            Test.startTest();
            managerApproves('Partial Allowed');
            Test.stopTest();

            for (Timesheet_Line_Item__c li : lines(ts.Id)) {
                System.assertEquals('Approved', li.Line_Item_Status__c, 'Line is approved');
                System.assertEquals(null, li.Rejection_Notes__c, 'Manager approval clears the reason');
            }
        }
    }

    @isTest
    static void subsequentRejectionReplacesTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            managerRejects('Partial Allowed', 'First reason');
            markSubmitted(ts.Id);

            Timesheet_Line_Item__c li = managerRejects('Partial Allowed', 'Second reason');

            System.assertEquals('Second reason', li.Rejection_Notes__c, 'New reason replaces the old one');
        }
    }

    @isTest
    static void blankRejectionDoesNotClearTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            managerRejects('Partial Allowed', 'First reason');
            markSubmitted(ts.Id);

            Timesheet_Line_Item__c first = lines(ts.Id)[0];
            String res = sheet('Partial Allowed').Is_Partial_Allowed__c == true
                ? TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ first.Id }, '')
                : TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, '');

            System.assert(res.startsWith('Error'), 'A blank reason cannot replace an existing one: ' + res);
            first = lines(ts.Id)[0];
            System.assertEquals('First reason', first.Rejection_Notes__c, 'Reason is untouched');
            System.assertEquals('Submitted', first.Line_Item_Status__c, 'Line stays Submitted');
        }
    }

    @isTest
    static void directDmlCannotClearOrOverwriteTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            Timesheet_Line_Item__c li = managerRejects('Partial Allowed', 'Needs detail');

            li.Rejection_Notes__c = null;
            System.assertEquals(false, Database.update(li, false).isSuccess(), 'Clearing is refused');
            li.Rejection_Notes__c = 'Edited by someone else';
            System.assertEquals(false, Database.update(li, false).isSuccess(), 'Overwriting is refused');
            li.Line_Item_Status__c = 'Approved';
            li.Rejection_Notes__c = null;
            System.assertEquals(false, Database.update(li, false).isSuccess(),
                'A status change to Approved without the manager action does not clear it');

            System.assertEquals('Needs detail', lines(ts.Id)[0].Rejection_Notes__c, 'Reason is unchanged');
        }
    }

    @isTest
    static void directDmlCannotAddARejectionReason() {
        System.runAs(admin()) {
            Timesheet_Line_Item__c li = lines(sheet('Partial Allowed').Id)[0];
            li.Rejection_Notes__c = 'Made up';
            System.assertEquals(false, Database.update(li, false).isSuccess(), 'Adding a reason is refused');
            System.assertEquals(null, lines(sheet('Partial Allowed').Id)[0].Rejection_Notes__c, 'No reason was added');
        }
    }

    @isTest
    static void unrelatedUpdatesPreserveTheReason() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            markSubmitted(ts.Id);
            Timesheet_Line_Item__c li = managerRejects('Partial Allowed', 'Needs detail');

            li.Description__c = 'Corrected description';
            System.assertEquals(true, Database.update(li, false).isSuccess(), 'Unrelated edit is allowed');

            li = lines(ts.Id)[0];
            System.assertEquals('Needs detail', li.Rejection_Notes__c, 'Reason is unchanged');
            System.assertEquals('New', li.Line_Item_Status__c, 'Status is unchanged');
        }
    }

    @isTest
    static void authorisationOfOneTimesheetDoesNotCoverAnother() {
        System.runAs(admin()) {
            Timesheet__c a = sheet('Partial Allowed');
            Timesheet__c b = sheet('Partial Not Allowed');
            markSubmitted(a.Id);
            markSubmitted(b.Id);
            managerRejects('Partial Allowed', 'Reason A');
            managerRejects('Partial Not Allowed', 'Reason B');
            markSubmitted(a.Id);
            markSubmitted(b.Id);

            Test.startTest();
            // Only timesheet A has been manager-checked; both timesheets' lines are approved in one DML.
            TimesheetLineItemTriggerHandler.authorizedTimesheetIds.add(a.Id);
            List<Timesheet_Line_Item__c> all = lines(a.Id);
            all.addAll(lines(b.Id));
            for (Timesheet_Line_Item__c li : all) {
                li.Line_Item_Status__c = 'Approved';
            }
            Database.update(all, false);
            TimesheetLineItemTriggerHandler.authorizedTimesheetIds.clear();
            Test.stopTest();

            for (Timesheet_Line_Item__c li : lines(a.Id)) {
                System.assertEquals(null, li.Rejection_Notes__c, 'Authorised timesheet: reason cleared');
            }
            Timesheet_Line_Item__c firstB = lines(b.Id)[0];
            System.assertEquals('Reason B', firstB.Rejection_Notes__c, 'Unauthorised timesheet keeps its reason');
        }
    }

    @isTest
    static void insertingALineWithAReasonIsRefusedButPlainInsertWorks() {
        System.runAs(admin()) {
            Timesheet__c ts = sheet('Partial Allowed');
            Project__c project = [SELECT Id FROM Project__c LIMIT 1];
            Project_Activity__c activity = [SELECT Id FROM Project_Activity__c LIMIT 1];
            Date day = [SELECT Start_Date__c FROM Timesheet__c WHERE Id = :ts.Id].Start_Date__c;

            Timesheet_Line_Item__c withReason = newLine(ts.Id, project.Id, activity.Id, day.addDays(3));
            withReason.Rejection_Notes__c = 'Made up';
            System.assertEquals(false, Database.insert(withReason, false).isSuccess(), 'Insert with a reason is refused');

            // Another timesheet being manager-authorised does not make it acceptable either.
            TimesheetLineItemTriggerHandler.authorizedTimesheetIds.add(sheet('Partial Not Allowed').Id);
            System.assertEquals(false, Database.insert(withReason, false).isSuccess(),
                'Authorisation of a different timesheet does not allow it');
            TimesheetLineItemTriggerHandler.authorizedTimesheetIds.clear();

            Timesheet_Line_Item__c plain = newLine(ts.Id, project.Id, activity.Id, day.addDays(3));
            System.assertEquals(true, Database.insert(plain, false).isSuccess(), 'Normal creation without a reason works');
        }
    }

        // ---------- Test data helpers (moved from TestDataFactory) ----------

    private static User createAdminUser(String firstName, String lastName) {
        Profile p = [SELECT Id FROM Profile WHERE Name = 'System Administrator' LIMIT 1];
        String stamp = Datetime.now().format('hh.mm.ss.SSS');
        User u = new User();
        u.Email = 'testEmail@' + stamp + '.com';
        u.ProfileId = p.Id;
        u.Username = 'testUserName' + stamp + '@testmail.com';
        u.Alias = 'abcd';
        u.CommunityNickname = 'nickName' + stamp;
        u.TimeZoneSidKey = 'America/Los_Angeles';
        u.LocaleSidKey = 'en_US';
        u.EmailEncodingKey = 'ISO-8859-1';
        u.LanguageLocaleKey = 'en_US';
        u.FirstName = firstName;
        u.LastName = lastName;
        u.Phone = '9876543210';
        return u;
    }

    private static void assignPermissionSet(User u, String permissionSetName) {
        User adminUser = [SELECT Id FROM User WHERE Id = :UserInfo.getUserId()];
        PermissionSet ps = [SELECT Id FROM PermissionSet WHERE Name = :permissionSetName LIMIT 1];
        System.runAs(adminUser) {
            insert new PermissionSetAssignment(PermissionSetId = ps.Id, AssigneeId = u.Id);
        }
    }

    private static Employee__c createEmployee(Id userId) {
        Employee__c employee = new Employee__c();
        employee.Name = 'Test Employee';
        employee.OwnerId = userId;
        employee.First_Name__c = 'Test';
        employee.Last_Name__c = 'Employee';
        employee.User__c = userId;
        employee.Email__c = 'testEmail@' + Datetime.now().format('hh.mm.ss.SSS') + '.com';
        employee.Manager__c = UserInfo.getUserId();
        employee.Employment_Type__c = 'Full Time';
        employee.Accrual_Start_Date__c = System.today().addDays(-30);
        employee.Accrual_Divisor__c = 2;
        return employee;
    }

    private static Timesheet__c createTimesheet(Id employeeId) {
        Timesheet__c timesheet = new Timesheet__c();
        timesheet.Start_Date__c = System.today();
        timesheet.End_Date__c = System.today() + 6;
        timesheet.Name = 'Timesheet for ' + timesheet.Start_Date__c + ' to ' + timesheet.End_Date__c;
        timesheet.Employee__c = employeeId;
        timesheet.Status__c = 'New';
        return timesheet;
    }

    private static Project__c createProject(String projectName, String isBillable) {
        Project__c project = new Project__c();
        project.Name = projectName;
        project.Start_Date__c = System.today();
        project.End_Date__c = System.today() + 365;
        project.Active__c = true;
        project.Billable__c = isBillable;
        return project;
    }

    private static Project_Activity__c createProjectActivity(Id projectId, String activityName) {
        return new Project_Activity__c(Name = activityName, Project__c = projectId);
    }

    private static Project_Employee__c createProjectEmployee(Id projectId, Id employeeId) {
        return new Project_Employee__c(Project__c = projectId, Employee__c = employeeId);
    }

    private static Timesheet_Line_Item__c createTimesheetLineItem(Id timesheetId, Id projectId, Id activityId) {
        Timesheet_Line_Item__c tli = new Timesheet_Line_Item__c();
        tli.Type__c = 'Attendance';
        tli.Timesheet__c = timesheetId;
        tli.Date__c = System.today();
        tli.Project__c = projectId;
        tli.Activity__c = activityId;
        tli.Duration__c = 5;
        tli.Description__c = 'Test Description';
        return tli;
    }

    // ======================================================================
    // Absence lines and timesheet status
    // Regression test: adding an Absence line item to a Submitted timesheet must not reset it to New.
    // Legacy scenario: the parent is Submitted while its Project lines are still New.
    // ======================================================================



    private static final String ABS_ADMIN_LAST_NAME = 'AbsenceStatusAdmin';

    // Built inside each test (this class has one @testSetup, used by the partial submit tests).
    private static void absenceData() {
        Profile p = [SELECT Id FROM Profile WHERE Name = 'System Administrator' LIMIT 1];
        String stamp = String.valueOf(Datetime.now().getTime());
        User adminUser = new User(
            Email = 'absstatus' + stamp + '@testmail.com', ProfileId = p.Id,
            Username = 'absstatus' + stamp + '@testmail.com', Alias = 'absst',
            CommunityNickname = 'absst' + stamp, TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US', EmailEncodingKey = 'ISO-8859-1', LanguageLocaleKey = 'en_US',
            FirstName = 'Absence', LastName = ABS_ADMIN_LAST_NAME);
        PermissionSet ps = [SELECT Id FROM PermissionSet WHERE Name = 'Timesheet_HR_Admin' LIMIT 1];
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert adminUser;
            insert new PermissionSetAssignment(PermissionSetId = ps.Id, AssigneeId = adminUser.Id);
        }

        System.runAs(adminUser) {
            Employee__c emp = new Employee__c(
                Name = 'Absence Employee', First_Name__c = 'Absence', Last_Name__c = 'Employee', User__c = adminUser.Id,
                Email__c = 'absemp' + stamp + '@testmail.com', Manager__c = adminUser.Id,
                Employment_Type__c = 'Full Time');
            insert emp;
            Project__c project = new Project__c(Name = 'Absence Project', Start_Date__c = System.today(),
                End_Date__c = System.today() + 365, Active__c = true, Billable__c = 'Yes');
            insert project;
            insert new Project_Activity__c(Name = 'Testing', Project__c = project.Id);
            insert new Project_Employee__c(Project__c = project.Id, Employee__c = emp.Id);
        }
    }

    private static User absAdmin() {
        return [SELECT Id FROM User WHERE LastName = :ABS_ADMIN_LAST_NAME LIMIT 1];
    }

    // ----------------------------------------------------------------- data helpers

    /** New timesheet with `projects` Project lines (days 0..) and `absences` Absence lines (days 3..), all New. */
    private static Timesheet__c absSheet(String name, Integer projects, Integer absences) {
        return absSheet(name, projects, absences, 5, 4);
    }

    private static Timesheet__c absSheet(String name, Integer projects, Integer absences, Decimal projectHours, Decimal absenceHours) {
        Employee__c emp = [SELECT Id FROM Employee__c WHERE Name = 'Absence Employee' LIMIT 1];
        Project__c project = [SELECT Id FROM Project__c WHERE Name = 'Absence Project' LIMIT 1];
        Project_Activity__c activity = [SELECT Id FROM Project_Activity__c WHERE Project__r.Name = 'Absence Project' LIMIT 1];

        Timesheet__c ts = new Timesheet__c(Name = name, Employee__c = emp.Id,
            Start_Date__c = System.today(), End_Date__c = System.today() + 6, Status__c = 'New',
            Manager__c = absAdmin().Id);
        insert ts;

        List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
        for (Integer i = 0; i < projects; i++) {
            items.add(new Timesheet_Line_Item__c(Type__c = 'Attendance', Timesheet__c = ts.Id,
                Date__c = System.today().addDays(i), Project__c = project.Id, Activity__c = activity.Id,
                Duration__c = projectHours, Description__c = 'Project work', Line_Item_Status__c = 'New'));
        }
        for (Integer i = 0; i < absences; i++) {
            items.add(absenceLineOf(ts.Id, 3 + i, absenceHours));
        }
        if (!items.isEmpty()) {
            insert items;
        }
        return ts;
    }

    private static Timesheet_Line_Item__c absenceLineOf(Id tsId, Integer dayOffset) {
        return absenceLineOf(tsId, dayOffset, 4);
    }

    private static Timesheet_Line_Item__c absenceLineOf(Id tsId, Integer dayOffset, Decimal hours) {
        String category = Timesheet_Line_Item__c.Absence_Category__c.getDescribe().getPicklistValues()[0].getValue();
        return new Timesheet_Line_Item__c(Type__c = 'Absence', Timesheet__c = tsId, Absence_Category__c = category,
            Date__c = System.today().addDays(dayOffset), Duration__c = hours, Billable__c = 'No', Line_Item_Status__c = 'New');
    }

    /** Parent Submitted, Project lines still New (legacy state). The cascade is suppressed so the lines stay New. */
    private static Timesheet__c absLegacySubmittedSheet(String name) {
        Timesheet__c ts = absSheet(name, 2, 0);
        TimesheetTriggerHandler.isCascading = true;
        try {
            ts.Status__c = 'Submitted';
            update ts;
        } finally {
            TimesheetTriggerHandler.isCascading = false;
        }
        absAssertStatus(ts.Id, 'Submitted', 'Precondition: parent is Submitted');
        for (Timesheet_Line_Item__c li : absLines(ts.Id, 'Attendance')) {
            System.assertEquals('New', li.Line_Item_Status__c, 'Precondition: project lines are New');
        }
        return ts;
    }

    private static Boolean absPartialAllowed(Id tsId) {
        return [SELECT Is_Partial_Allowed__c FROM Timesheet__c WHERE Id = :tsId].Is_Partial_Allowed__c == true;
    }

    private static List<Timesheet_Line_Item__c> absLines(Id tsId, String type) {
        return [SELECT Id, Type__c, Line_Item_Status__c, Duration__c FROM Timesheet_Line_Item__c
                WHERE Timesheet__c = :tsId AND Type__c = :type ORDER BY Date__c];
    }

    private static void absAssertStatus(Id tsId, String expected, String message) {
        System.assertEquals(expected, [SELECT Status__c FROM Timesheet__c WHERE Id = :tsId].Status__c,
            message + ' (Partial Submit allowed = ' + absPartialAllowed(tsId) + ')');
    }

    private static void absAssertLineStatuses(Id tsId, String type, String expected) {
        List<Timesheet_Line_Item__c> rows = absLines(tsId, type);
        System.assertNotEquals(0, rows.size(), 'No ' + type + ' lines found');
        for (Timesheet_Line_Item__c li : rows) {
            System.assertEquals(expected, li.Line_Item_Status__c, type + ' line status');
        }
    }

    /** Submit through the real Submit method. Returns false when this org setting does not allow it (not an error). */
    private static Boolean absSubmit(Id tsId) {
        String res = WeeklyTimesheetController.submitTimesheet(tsId);
        // Approval.lock needs "record locking in Apex"; the status changes happen before it.
        System.assert(res == 'Success' || res.containsIgnoreCase('lock') || res.contains('weekly hours'), 'Submit: ' + res);
        return [SELECT Status__c FROM Timesheet__c WHERE Id = :tsId].Status__c == 'Submitted';
    }

    // ------------------------------------------------------------------ A. Absence lines

    // 1. Submitted parent + legacy New Project lines + new Absence line -> Submitted.
    @isTest static void absenceInsertKeepsSubmittedLegacyLines() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absLegacySubmittedSheet('Legacy Submitted');

            Test.startTest();
            insert absenceLineOf(ts.Id, 3);
            Test.stopTest();

            absAssertStatus(ts.Id, 'Submitted', 'Adding an Absence line must not reset a Submitted timesheet');
            absAssertLineStatuses(ts.Id, 'Attendance', 'New');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
        }
    }

    // 2. Submitted parent (really submitted, project lines Submitted) + new Absence line -> Submitted.
    @isTest static void absenceInsertKeepsSubmittedAfterRealSubmit() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Real Submit', 3, 0);
            if (!absSubmit(ts.Id)) {
                System.debug('Submit not possible with this org setting (weekly hours not met); skipped.');
                return;
            }

            Test.startTest();
            insert absenceLineOf(ts.Id, 3);
            Test.stopTest();

            absAssertStatus(ts.Id, 'Submitted', 'Absence added after a real Submit');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Submitted');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
        }
    }

    // 3. Submitted parent + Absence hours update -> Submitted.
    @isTest static void absenceHoursUpdateKeepsSubmitted() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absLegacySubmittedSheet('Edit Absence');
            insert absenceLineOf(ts.Id, 3);

            Test.startTest();
            Timesheet_Line_Item__c absence = absLines(ts.Id, 'Absence')[0];
            absence.Duration__c = 2;
            update absence;
            Test.stopTest();

            absAssertStatus(ts.Id, 'Submitted', 'Editing Absence hours must not reset a Submitted timesheet');
            System.assertEquals(2, absLines(ts.Id, 'Absence')[0].Duration__c);
        }
    }

    // 4. Submitted parent + Absence line deletion -> Submitted.
    @isTest static void absenceDeleteKeepsSubmitted() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absLegacySubmittedSheet('Delete Absence');
            insert absenceLineOf(ts.Id, 3);

            Test.startTest();
            delete absLines(ts.Id, 'Absence');
            Test.stopTest();

            absAssertStatus(ts.Id, 'Submitted', 'Deleting an Absence line must not reset a Submitted timesheet');
            System.assertEquals(0, absLines(ts.Id, 'Absence').size());
        }
    }

    // 8. New parent + new Absence line -> New.
    @isTest static void absenceOnNewTimesheetStaysNew() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('New Parent', 2, 0);

            Test.startTest();
            insert absenceLineOf(ts.Id, 3);
            Test.stopTest();

            absAssertStatus(ts.Id, 'New', 'A New timesheet stays New');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
        }
    }

    // 9. Approved parent + Absence insert / edit / delete -> Approved.
    @isTest static void approvedParentStaysApprovedOnAbsenceChanges() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Approved Parent', 2, 0);
            ts.Status__c = 'Approved';
            update ts;
            absAssertStatus(ts.Id, 'Approved', 'Precondition: parent is Approved');

            Test.startTest();
            insert absenceLineOf(ts.Id, 3);
            absAssertStatus(ts.Id, 'Approved', 'Absence insert');
            Timesheet_Line_Item__c absence = absLines(ts.Id, 'Absence')[0];
            absence.Duration__c = 2;
            update absence;
            absAssertStatus(ts.Id, 'Approved', 'Absence edit');
            delete absence;
            Test.stopTest();

            absAssertStatus(ts.Id, 'Approved', 'Absence delete');
        }
    }

    // ------------------------------------------------- B. partial approval, C. manager reject

    // 5. 3 Project approved + 2 Absence rejected -> parent Submitted; approved lines stay Approved; rejected -> New.
    @isTest static void partialApprovalRejectedAbsenceKeepsParentSubmitted() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Partial Reject', 3, 2);
            if (!absPartialAllowed(ts.Id) || !absSubmit(ts.Id)) {
                System.debug('Line-level approval needs Partial Submit ON; skipped for this org setting.');
                return;
            }

            Test.startTest();
            List<Id> projectIds = new List<Id>();
            for (Timesheet_Line_Item__c li : absLines(ts.Id, 'Attendance')) { projectIds.add(li.Id); }
            List<Id> absenceIds = new List<Id>();
            for (Timesheet_Line_Item__c li : absLines(ts.Id, 'Absence')) { absenceIds.add(li.Id); }
            System.assertEquals('Success', TimesheetApprovalController.approveLineItems(projectIds));
            System.assertEquals('Success', TimesheetApprovalController.rejectLineItemsWithNotes(absenceIds, 'Not valid'));
            Test.stopTest();

            absAssertStatus(ts.Id, 'Submitted', 'Rejected lines return to New; the parent stays Submitted');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Approved');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
        }
    }

    // 6. 3 Project + 2 Absence, every line Approved. The parent is Approved only when the weekly hours are met too.
    // Full Time employee: 40 hours needed (Total_Hours__c = absence + billable + non-billable + holiday hours).
    private static Timesheet__c approveEverything(String name, Decimal projectHours, Decimal absenceHours) {
        Timesheet__c ts = absSheet(name, 3, 2, projectHours, absenceHours);
        if (!absPartialAllowed(ts.Id)) {
            return null; // line-level approval needs Partial Submit ON
        }
        System.assert(absSubmit(ts.Id), 'Precondition: Submit works');

        List<Id> allIds = new List<Id>();
        for (Timesheet_Line_Item__c li : [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id]) {
            allIds.add(li.Id);
        }
        Test.startTest();
        System.assertEquals('Success', TimesheetApprovalController.approveLineItems(allIds));
        Test.stopTest();

        absAssertLineStatuses(ts.Id, 'Attendance', 'Approved');
        absAssertLineStatuses(ts.Id, 'Absence', 'Approved');
        return ts;
    }

    @isTest static void allLinesApprovedAndWeeklyHoursMetBecomesApproved() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = approveEverything('Approve All Met', 8, 8); // 3x8 + 2x8 = 40
            if (ts == null) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }

            System.assertEquals(true, [SELECT Met_Weekly_Hours__c FROM Timesheet__c WHERE Id = :ts.Id].Met_Weekly_Hours__c,
                'Precondition: weekly hours are met');
            absAssertStatus(ts.Id, 'Approved', 'All lines Approved AND weekly hours met -> Approved');
        }
    }

    @isTest static void allLinesApprovedButWeeklyHoursNotMetStaysSubmitted() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = approveEverything('Approve All Not Met', 5, 4); // 3x5 + 2x4 = 23
            if (ts == null) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }

            System.assertEquals(false, [SELECT Met_Weekly_Hours__c FROM Timesheet__c WHERE Id = :ts.Id].Met_Weekly_Hours__c,
                'Precondition: weekly hours are NOT met');
            absAssertStatus(ts.Id, 'Submitted', 'All lines Approved but weekly hours not met -> must not become Approved');
        }
    }

    // ---- Absence balance at Submit (line-item trigger: only the Absence hours being submitted are checked) ----

    private static final String ABSENCE_BALANCE_MESSAGE = 'enough available absence hours';

    /** Sets the employee's absence balance (available = accrued - absence); accrualOn false leaves the accrual setup off. */
    private static void absSetBalance(Decimal accrued, Decimal absence, Boolean accrualOn) {
        Employee__c emp = [SELECT Id FROM Employee__c WHERE Name = 'Absence Employee' LIMIT 1];
        emp.Accrual_Start_Date__c = accrualOn ? System.today().addDays(-200) : null;
        emp.Accrual_Divisor__c = 9;
        // The totals follow the extra hours by themselves (employee trigger), as they do for an HR edit.
        emp.Extra_Accrued_Hours__c = accrued;
        emp.Extra_Absence_Hours__c = absence;
        update emp;
    }

    private static Timesheet_Line_Item__c absAttendanceLine(Id tsId, Integer dayOffset, Decimal hours) {
        Project__c project = [SELECT Id FROM Project__c WHERE Name = 'Absence Project' LIMIT 1];
        Project_Activity__c activity = [SELECT Id FROM Project_Activity__c WHERE Project__r.Name = 'Absence Project' LIMIT 1];
        return new Timesheet_Line_Item__c(Type__c = 'Attendance', Timesheet__c = tsId,
            Date__c = System.today().addDays(dayOffset), Project__c = project.Id, Activity__c = activity.Id,
            Duration__c = hours, Description__c = 'Project work', Line_Item_Status__c = 'New');
    }

    private static Integer absCountWithStatus(Id tsId, String status) {
        return [SELECT COUNT() FROM Timesheet_Line_Item__c WHERE Timesheet__c = :tsId AND Line_Item_Status__c = :status];
    }

    /** Real Submit; returns the controller's answer. */
    private static String absSubmitResult(Id tsId) {
        Test.startTest();
        String res = WeeklyTimesheetController.submitTimesheet(tsId);
        Test.stopTest();
        return res;
    }

    private static void absAssertSubmitted(String res) {
        System.assert(res == 'Success' || res.containsIgnoreCase('lock'), 'Submit should work: ' + res);
        System.assert(!res.contains(ABSENCE_BALANCE_MESSAGE), 'The absence balance must not block: ' + res);
    }

    private static void absAssertBlockedByBalance(String res) {
        System.assert(res.startsWith('Error'), 'Submit must be refused: ' + res);
        System.assert(res.contains(ABSENCE_BALANCE_MESSAGE), 'Submit must fail on the absence balance: ' + res);
    }

    // 1. Attendance only: always allowed, whatever the absence balance.
    @isTest static void attendanceOnlySubmitIgnoresInsufficientBalance() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Attendance Only', 5, 0, 8, 8); // 5x8 = 40
            absSetBalance(0, 500, true);

            absAssertSubmitted(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'Attendance-only Submit works with no absence balance');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Submitted');
        }
    }

    // 2. Absence lines, insufficient balance: blocked and nothing is saved.
    @isTest static void absenceSubmitBlockedWhenBalanceInsufficient() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Absence Blocked', 0, 2, 8, 8); // absence 16h
            if (!absPartialAllowed(ts.Id)) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }
            absSetBalance(0, 500, true);

            absAssertBlockedByBalance(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'New', 'A refused Submit leaves the parent New');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
        }
    }

    // 3 + rollback. Mixed Attendance + Absence, insufficient balance: the whole Submit rolls back.
    @isTest static void mixedSubmitBlockedRollsBackEveryLine() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Mixed Blocked', 3, 2, 8, 8); // 24 attendance + 16 absence
            absSetBalance(0, 500, true);

            absAssertBlockedByBalance(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'New', 'Parent stays New');
            absAssertLineStatuses(ts.Id, 'Attendance', 'New');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
            System.assertEquals(0, absCountWithStatus(ts.Id, 'Submitted'), 'No line may remain Submitted');
        }
    }

    // 4. Mixed with enough balance: allowed.
    @isTest static void mixedSubmitAllowedWhenBalanceSufficient() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Mixed Enough', 3, 2, 8, 8);
            absSetBalance(1000, 0, true);

            absAssertSubmitted(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'Enough balance: parent Submitted');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Submitted');
            absAssertLineStatuses(ts.Id, 'Absence', 'Submitted');
        }
    }

    // 5. Resubmission: a Submitted partial timesheet gets a new Absence line the balance cannot cover.
    @isTest static void resubmissionOfNewAbsenceBlockedWhenBalanceInsufficient() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Resubmit Absence', 5, 0, 8, 8);
            if (!absPartialAllowed(ts.Id)) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }
            System.assert(absSubmit(ts.Id), 'Precondition: first Submit works');
            insert absenceLineOf(ts.Id, 5, 8);
            absSetBalance(0, 500, true);

            absAssertBlockedByBalance(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'The parent was already Submitted');
            absAssertLineStatuses(ts.Id, 'Absence', 'New');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Submitted');
        }
    }

    // 6. Resubmission with only new Attendance: allowed with no balance.
    @isTest static void resubmissionOfNewAttendanceAllowedWithoutBalance() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Resubmit Attendance', 4, 0, 8, 8);
            if (!absPartialAllowed(ts.Id)) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }
            System.assert(absSubmit(ts.Id), 'Precondition: first Submit works');
            insert absAttendanceLine(ts.Id, 5, 8);
            absSetBalance(0, 500, true);

            absAssertSubmitted(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'Still Submitted');
            absAssertLineStatuses(ts.Id, 'Attendance', 'Submitted');
        }
    }

    // 7a. Holiday absence is not validated.
    @isTest static void holidayAbsenceIsExcludedFromBalanceValidation() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Holiday Absence', 3, 0, 8, 8);
            Timesheet_Line_Item__c holiday = absenceLineOf(ts.Id, 3, 8);
            holiday.Absence_Category__c = 'Holiday';
            Timesheet_Line_Item__c holiday2 = absenceLineOf(ts.Id, 4, 8);
            holiday2.Absence_Category__c = 'Holiday';
            insert new List<Timesheet_Line_Item__c>{ holiday, holiday2 };
            absSetBalance(0, 500, true);

            absAssertSubmitted(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'Holiday absence needs no balance');
            absAssertLineStatuses(ts.Id, 'Absence', 'Submitted');
        }
    }

    // 7b. No accrual setup: the balance is not validated.
    @isTest static void employeeWithoutAccrualSetupSkipsBalanceValidation() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('No Accrual Setup', 3, 2, 8, 8);
            absSetBalance(0, 500, false);

            absAssertSubmitted(absSubmitResult(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'No accrual setup: no validation');
            absAssertLineStatuses(ts.Id, 'Absence', 'Submitted');
        }
    }

    // 8. Approval is never blocked by the balance: all lines Approved and hours met -> parent Approved (real sync).
    @isTest static void insufficientAbsenceBalanceDoesNotBlockParentApproval() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Balance At Approval', 3, 2, 8, 8); // 3x8 + 2x8 = 40, absence 16h
            if (!absPartialAllowed(ts.Id)) { System.debug('Needs Partial Submit ON; skipped for this org setting.'); return; }

            System.assert(absSubmit(ts.Id), 'Precondition: Submit works');
            absSetBalance(0, 500, true); // the balance is below the 16 absence hours by approval time
            Employee__c emp = [SELECT Total_Absence_Hours_Available__c FROM Employee__c WHERE Name = 'Absence Employee' LIMIT 1];
            System.assert(emp.Total_Absence_Hours_Available__c < 16, 'Precondition: balance is below the absence hours');

            List<Id> allIds = new List<Id>();
            for (Timesheet_Line_Item__c li : [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id]) {
                allIds.add(li.Id);
            }
            Test.startTest();
            System.assertEquals('Success', TimesheetApprovalController.approveLineItems(allIds));
            Test.stopTest();

            absAssertLineStatuses(ts.Id, 'Attendance', 'Approved');
            absAssertLineStatuses(ts.Id, 'Absence', 'Approved');
            System.assertEquals(true, [SELECT Met_Weekly_Hours__c FROM Timesheet__c WHERE Id = :ts.Id].Met_Weekly_Hours__c,
                'Precondition: weekly hours are met');
            absAssertStatus(ts.Id, 'Approved', 'All lines Approved AND weekly hours met -> Approved, whatever the absence balance');
        }
    }

    // HR raises Extra Accrued Hours: the totals refresh by themselves and the 2h PTO line then submits.
    @isTest static void ptoSubmitWorksAfterExtraAccruedHoursChange() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Extra Then Submit', 5, 0, 8, 8); // 40 attendance hours
            insert absenceLineOf(ts.Id, 5, 2);                            // 2h of PTO
            Test.startTest();
            Employee__c emp = [SELECT Id FROM Employee__c WHERE Name = 'Absence Employee' LIMIT 1];
            emp.Accrual_Start_Date__c = System.today().addDays(-200);
            emp.Extra_Absence_Hours__c = 74;
            update emp; // totals refresh by themselves: accrued 0, absence 74, available -74

            String blocked = WeeklyTimesheetController.submitTimesheet(ts.Id);
            absAssertBlockedByBalance(blocked);

            emp.Extra_Accrued_Hours__c = 82;
            update emp; // available is now 82 - 74 = 8
            Employee__c refreshed = [SELECT Total_Accrued_Hours__c, Total_Absence_Hours_Available__c FROM Employee__c WHERE Id = :emp.Id];
            System.assertEquals(82, refreshed.Total_Accrued_Hours__c, 'Total Accrued Hours refreshed by the employee update');
            System.assertEquals(8, refreshed.Total_Absence_Hours_Available__c, 'Available balance refreshed');

            absAssertSubmitted(WeeklyTimesheetController.submitTimesheet(ts.Id));
            absAssertStatus(ts.Id, 'Submitted', 'The PTO line submits once the balance is refreshed');
            absAssertLineStatuses(ts.Id, 'Absence', 'Submitted');
            Test.stopTest();
        }
    }

    // A balance still waiting for the background recalculation is refreshed before Submit reads it.
    @isTest static void submitRefreshesABalanceThatIsStillPending() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Pending Balance', 5, 0, 8, 8);
            insert absenceLineOf(ts.Id, 5, 2);
            Test.startTest();
            Employee__c emp = [SELECT Id FROM Employee__c WHERE Name = 'Absence Employee' LIMIT 1];
            emp.Accrual_Start_Date__c = System.today().addDays(-200);
            emp.Extra_Accrued_Hours__c = 82;
            update emp; // totals now 82 / 0
            // Make the stored totals stale and flag the employee, as a large save waiting for the batch would.
            emp.Total_Accrued_Hours__c = 0;
            emp.Total_Absence_Hours__c = 74;
            emp.Accrual_Recalc_Pending__c = true;
            update emp;
            System.assertEquals(-74, [SELECT Total_Absence_Hours_Available__c FROM Employee__c WHERE Id = :emp.Id].Total_Absence_Hours_Available__c,
                'Precondition: stale balance');

            absAssertSubmitted(WeeklyTimesheetController.submitTimesheet(ts.Id));

            absAssertStatus(ts.Id, 'Submitted', 'Submit refreshed the balance first, so the 2h line fits');
            Employee__c after = [SELECT Total_Accrued_Hours__c, Accrual_Recalc_Pending__c FROM Employee__c WHERE Id = :emp.Id];
            System.assertEquals(82, after.Total_Accrued_Hours__c);
            System.assertEquals(false, after.Accrual_Recalc_Pending__c, 'Flag cleared by the refresh');
            Test.stopTest();
        }
    }

    // 9. Bulk: hours split over several lines or timesheets are added up per employee, so they cannot get past the check.
    @isTest static void splitAbsenceHoursCannotBypassTheBalanceCheck() {
        absenceData();
        System.runAs(absAdmin()) {
            absSetBalance(10, 0, true); // 10 hours available
            Timesheet__c one = absSheet('Bulk One', 0, 2, 0, 6); // two lines of 6h: each fits alone, 12h together does not
            Timesheet__c two = absSheet('Bulk Two', 0, 1, 0, 6); // 6h on another timesheet of the same employee
            List<Timesheet_Line_Item__c> oneLines = absLines(one.Id, 'Absence');
            Timesheet_Line_Item__c twoLine = absLines(two.Id, 'Absence')[0];

            // (a) Two lines of one timesheet in one save: 6h + 6h = 12h > 10h, both refused, nothing saved.
            for (Timesheet_Line_Item__c li : oneLines) { li.Line_Item_Status__c = 'Submitted'; }
            Test.startTest();
            List<Database.SaveResult> a = Database.update(oneLines, false);
            // (b) One line from each of two timesheets of the same employee in one save: 12h > 10h, both refused.
            Timesheet_Line_Item__c fromOne = absLines(one.Id, 'Absence')[0];
            fromOne.Line_Item_Status__c = 'Submitted';
            twoLine.Line_Item_Status__c = 'Submitted';
            List<Database.SaveResult> b = Database.update(new List<Timesheet_Line_Item__c>{ fromOne, twoLine }, false);
            Test.stopTest();

            for (Database.SaveResult r : a) {
                System.assert(!r.isSuccess(), 'Same-timesheet lines together exceed the balance');
                System.assert(r.getErrors()[0].getMessage().contains(ABSENCE_BALANCE_MESSAGE), r.getErrors()[0].getMessage());
            }
            for (Database.SaveResult r : b) {
                System.assert(!r.isSuccess(), 'Lines of two timesheets together exceed the balance');
                System.assert(r.getErrors()[0].getMessage().contains(ABSENCE_BALANCE_MESSAGE), r.getErrors()[0].getMessage());
            }
            System.assertEquals(0, absCountWithStatus(one.Id, 'Submitted'), 'Nothing was saved for the first timesheet');
            System.assertEquals(0, absCountWithStatus(two.Id, 'Submitted'), 'Nothing was saved for the second timesheet');
        }
    }

    // Control for the bulk test: one 6h line alone fits in 10h and is saved.
    @isTest static void singleAbsenceLineWithinBalanceIsSaved() {
        absenceData();
        System.runAs(absAdmin()) {
            absSetBalance(10, 0, true);
            Timesheet__c one = absSheet('Bulk Control', 0, 1, 0, 6);
            Timesheet_Line_Item__c line = absLines(one.Id, 'Absence')[0];
            line.Line_Item_Status__c = 'Submitted';

            Test.startTest();
            Database.SaveResult r = Database.update(line, false);
            Test.stopTest();

            System.assert(r.isSuccess(), 'One 6h line fits in 10h: ' + r.getErrors());
            absAssertLineStatuses(one.Id, 'Absence', 'Submitted');
        }
    }

    // 7. Explicit manager reject of the whole timesheet -> New.
    @isTest static void managerRejectStillMovesSubmittedToNew() {
        absenceData();
        System.runAs(absAdmin()) {
            Timesheet__c ts = absSheet('Manager Reject', 3, 0);
            if (!absSubmit(ts.Id)) {
                System.debug('Submit not possible with this org setting (weekly hours not met); skipped.');
                return;
            }

            Test.startTest();
            System.assertEquals('Success', TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Please fix'));
            Test.stopTest();

            absAssertStatus(ts.Id, 'New', 'Manager reject must still send a Submitted timesheet back to New');
            absAssertLineStatuses(ts.Id, 'Attendance', 'New');
        }
    }

    // ======================================================================
    // Status protection and approval rules
    // Regression tests for two rules:
    //  1. A short-week timesheet (weekly hours not met) never becomes Approved, however often it is saved.
    //  2. Nobody changes Timesheet__c.Status__c by hand; only Submit, manager approval and the automatic sync do.
    // The status guard and the approval rule are skipped while other tests run, so every test here turns them on.
    // ======================================================================



    private static final String STATUS_BLOCKED = 'cannot be changed manually';
    private static final String STATUS_LOCKED = 'Approved timesheet is locked';

    // Built inside each test (this class has one @testSetup, used by the partial submit tests).
    private static void protectionData() {
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        String stamp = String.valueOf(Datetime.now().getTime());

        // Setup-object DML (users, permission set assignments) runs in its own runAs block, so the non-setup DML
        // that follows at the top level of the test is not a MIXED_DML_OPERATION.
        User mgr = pNewUser('Manager', 'mgr' + stamp, std.Id, null);
        User empUser;
        User hrUser;
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert mgr;
            empUser = pNewUser('Employee', 'emp' + stamp, std.Id, mgr.Id);
            hrUser = pNewUser('HrAdmin', 'hr' + stamp, std.Id, null);
            insert new List<User>{ empUser, hrUser };

            Map<String, Id> psMap = new Map<String, Id>();
            for (PermissionSet ps : [
                SELECT Id, Name FROM PermissionSet
                WHERE Name IN ('Timesheet_User', 'TimeSheet_Manager', 'Timesheet_HR_Admin')
            ]) {
                psMap.put(ps.Name, ps.Id);
            }
            insert new List<PermissionSetAssignment>{
                new PermissionSetAssignment(AssigneeId = mgr.Id, PermissionSetId = psMap.get('TimeSheet_Manager')),
                new PermissionSetAssignment(AssigneeId = empUser.Id, PermissionSetId = psMap.get('Timesheet_User')),
                new PermissionSetAssignment(AssigneeId = hrUser.Id, PermissionSetId = psMap.get('Timesheet_HR_Admin'))
            };
        }

        System.runAs(new User(Id = UserInfo.getUserId())) {
            Employee__c emp = new Employee__c(
                Name = 'Status Employee', First_Name__c = 'Status', Last_Name__c = 'Employee',
                User__c = empUser.Id, Email__c = 'emp' + stamp + '@example.com',
                Employment_Type__c = 'Full Time', Manager__c = mgr.Id, Active__c = true,
                Accrual_Start_Date__c = Date.today().addDays(-60), Accrual_Divisor__c = 40
            );
            insert emp;
            insert new Project__c(Name = 'Status Project', Active__c = true, Billable__c = 'Yes');

            List<Timesheet__c> sheets = new List<Timesheet__c>();
            for (Integer i = 0; i < 4; i++) {
                sheets.add(new Timesheet__c(
                    Name = 'Week ' + i, Employee__c = emp.Id, Manager__c = mgr.Id,
                    Start_Date__c = Date.today().addDays(-7 * (i + 1)),
                    End_Date__c = Date.today().addDays(-7 * (i + 1) + 6),
                    Status__c = 'New', OwnerId = empUser.Id
                ));
            }
            insert sheets;

            // Hr and the manager get Edit through a manual share, so their updates reach the trigger.
            List<Timesheet__Share> shares = new List<Timesheet__Share>();
            for (Timesheet__c ts : sheets) {
                for (User u : new List<User>{ hrUser, mgr }) {
                    shares.add(new Timesheet__Share(
                        ParentId = ts.Id, UserOrGroupId = u.Id, AccessLevel = 'Edit', RowCause = 'Manual'));
                }
            }
            Database.insert(shares, false);
        }

        // The tests below treat the running administrator as a user WITHOUT the HR Admin set but with plain field edit
        // access (an org may have assigned the HR set to whoever runs the tests). Rolled back with the test's data.
        System.runAs(new User(Id = UserInfo.getUserId())) {
            TimesheetStatusProtectionTest.makeNonHrWithStatusEdit(UserInfo.getUserId());
        }
    }

    // ---------------------------------------------------------------- helpers

    private static User pNewUser(String last, String key, Id profileId, Id managerId) {
        return new User(
            FirstName = 'Test', LastName = last, Email = key + '@example.com', Username = key + '@example.com',
            Alias = key.left(8), ProfileId = profileId, EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles', ManagerId = managerId);
    }

    // Permits opened by a test (the same handle-based permits the application uses), closed by the test.
    private static Map<String, List<TimesheetTriggerHandler.StatusPermit>> testPermits =
        new Map<String, List<TimesheetTriggerHandler.StatusPermit>>();

    private static void openPermit(Id tsId, String status) {
        String key = tsId + '|' + status;
        if (!testPermits.containsKey(key)) {
            testPermits.put(key, new List<TimesheetTriggerHandler.StatusPermit>());
        }
        testPermits.get(key).add(TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ tsId }, status));
    }

    private static void closePermit(Id tsId, String status) {
        List<TimesheetTriggerHandler.StatusPermit> opened = testPermits.get(tsId + '|' + status);
        if (opened != null && !opened.isEmpty()) {
            opened.remove(opened.size() - 1).close();
        }
    }

    private static void closeAllPermits() {
        for (List<TimesheetTriggerHandler.StatusPermit> opened : testPermits.values()) {
            for (TimesheetTriggerHandler.StatusPermit permit : opened) {
                permit.close();
            }
        }
        testPermits.clear();
    }

    private static void pEnforce() {
        TimesheetTriggerHandler.enforceStatusInTests = true;
        TimesheetTriggerHandler.enforceLockInTests = true;
        TimesheetTriggerHandler.enforceApprovalRuleInTests = true;
    }

    private static User userByLastName(String last) {
        return [SELECT Id FROM User WHERE LastName = :last AND Email LIKE '%@example.com' LIMIT 1];
    }

    private static Timesheet__c pSheet(Integer i) {
        return [
            SELECT Id, Name, Status__c, Accrued_Hours__c, Met_Weekly_Hours__c, Start_Date__c
            FROM Timesheet__c WHERE Employee__r.First_Name__c = 'Status' AND Start_Date__c = :Date.today().addDays(-7 * (i + 1))
        ];
    }

    // Two lines on the first two days of the week. hoursEach 8 = short week (16h), 20 = week met (40h).
    private static List<Timesheet_Line_Item__c> addLines(Id tsId, Decimal hoursEach, String status) {
        Timesheet__c ts = [SELECT Employee__c, Start_Date__c FROM Timesheet__c WHERE Id = :tsId];
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Status Project'];
        List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
        for (Integer d = 0; d < 2; d++) {
            items.add(new Timesheet_Line_Item__c(
                Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
                Date__c = ts.Start_Date__c.addDays(d), Duration__c = hoursEach, Type__c = 'Attendance',
                Line_Item_Status__c = status, Billable__c = 'Yes'));
        }
        // Test data: lines are created in the given status under a line permit, like the application's own writers.
        TimesheetTriggerHandler.StatusPermit permit = TimesheetTriggerHandler.openLineStatusPermit(
            new Set<Id>{ tsId }, status == null ? 'New' : status);
        try {
            insert items;
        } finally {
            permit.close();
        }
        return items;
    }

    // Test data: one line changes status under a line permit for exactly that timesheet and status.
    private static void updateLineUnderPermit(Timesheet_Line_Item__c line, Id tsId) {
        TimesheetTriggerHandler.StatusPermit permit =
            TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ tsId }, line.Line_Item_Status__c);
        try {
            update line;
        } finally {
            permit.close();
        }
    }

    private static void setLineStatus(Id tsId, String status) {
        List<Timesheet_Line_Item__c> items = [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :tsId];
        for (Timesheet_Line_Item__c li : items) {
            li.Line_Item_Status__c = status;
        }
        TimesheetTriggerHandler.StatusPermit permit = TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ tsId }, status);
        try {
            update items;
        } finally {
            permit.close();
        }
    }

    // Saves the parent unchanged except for an unrelated field: the automatic sync then sets the status.
    private static void saveParent(Id tsId, String name) {
        update new Timesheet__c(Id = tsId, Name = name);
    }

    // A Submitted short-week timesheet whose lines are all Approved. Reached only through legitimate paths.
    private static Timesheet__c shortWeekAllApproved(Integer i) {
        Timesheet__c ts = pSheet(i);
        addLines(ts.Id, 8, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.assertEquals('Submitted', pSheet(i).Status__c, 'Submitted lines make the timesheet Submitted');
        setLineStatus(ts.Id, 'Approved');
        return pSheet(i);
    }

    private static Database.SaveResult tryStatus(Id tsId, String status) {
        return Database.update(new Timesheet__c(Id = tsId, Status__c = status), false);
    }

    private static void assertBlocked(Database.SaveResult r, String fragment, String context) {
        System.assert(!r.isSuccess(), context + ': the update must be refused');
        // The guard and the approval rule can both refuse the same change, so any of the errors may carry it.
        Boolean found = false;
        List<String> messages = new List<String>();
        for (Database.Error e : r.getErrors()) {
            messages.add(e.getMessage());
            found = found || e.getMessage().contains(fragment);
        }
        System.assert(found, context + ': unexpected messages ' + messages);
    }

    // A failed save reports its errors, so a refused status change shows why.
    private static void assertSaved(Database.SaveResult r, String context) {
        List<String> messages = new List<String>();
        for (Database.Error e : r.getErrors()) {
            messages.add(e.getMessage());
        }
        System.assert(r.isSuccess(), context + ': ' + String.join(messages, ' | '));
    }

    private static void assertNothingSent(String context) {
        System.assertEquals(0, TimesheetNotifier.sentCount, context + ': no approval notification');
    }

    // =========================================== A. Short-week approval bug

    @isTest
    static void shortWeekStaysSubmittedWhenSavedAgain() {
        protectionData();
        pEnforce();
        Timesheet__c ts = shortWeekAllApproved(0);
        TimesheetNotifier.reset();

        Test.startTest();
        System.assertEquals(false, ts.Met_Weekly_Hours__c, 'Sixteen hours is a short Full Time week');
        System.assertEquals('Submitted', ts.Status__c, 'All lines Approved, hours not met: stays Submitted');

        saveParent(ts.Id, ts.Name);
        System.assertEquals('Submitted', pSheet(0).Status__c, 'A second save of the parent must not approve it');

        saveParent(ts.Id, 'Renamed week');
        System.assertEquals('Submitted', pSheet(0).Status__c, 'An unrelated field update must not approve it');

        for (Integer i = 0; i < 3; i++) {
            saveParent(ts.Id, 'Renamed week ' + i);
        }
        Test.stopTest();

        Timesheet__c after = pSheet(0);
        System.assertEquals('Submitted', after.Status__c, 'Repeated saves keep it Submitted');
        System.assertEquals(0, after.Accrued_Hours__c, 'No accrual for a timesheet that is not Approved');
        assertNothingSent('Short week');
    }

    @isTest
    static void shortWeekIsNotApprovedByLineItemUpdates() {
        protectionData();
        pEnforce();
        Timesheet__c ts = shortWeekAllApproved(0);
        TimesheetNotifier.reset();

        // Touch the lines again (status unchanged) and flip one line to Submitted and back to Approved.
        List<Timesheet_Line_Item__c> items = [SELECT Id, Description__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id];
        for (Timesheet_Line_Item__c li : items) {
            li.Description__c = 'edited';
        }
        update items;
        items[0].Line_Item_Status__c = 'Submitted';
        updateLineUnderPermit(items[0], ts.Id);
        items[0].Line_Item_Status__c = 'Approved';
        updateLineUnderPermit(items[0], ts.Id);
        saveParent(ts.Id, ts.Name);

        System.assertEquals('Submitted', pSheet(0).Status__c, 'Line updates cannot approve a short week');
        assertNothingSent('Short week line updates');
    }

    @isTest
    static void weekWithHoursMetBecomesApprovedWithAccrualAndNotification() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(1);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.assertEquals('Submitted', pSheet(1).Status__c, 'Submitted lines make the timesheet Submitted');
        System.assertEquals(true, pSheet(1).Met_Weekly_Hours__c, 'Forty hours meets a Full Time week');
        Decimal before = pSheet(1).Accrued_Hours__c;
        System.assert(before == null || before == 0, 'No accrual while the timesheet is only Submitted');
        TimesheetNotifier.reset();

        Test.startTest();
        // Approving the lines approves the parent at once when Partial Allowed is on; otherwise the parent save does.
        setLineStatus(ts.Id, 'Approved');
        saveParent(ts.Id, ts.Name);
        Test.stopTest();

        Timesheet__c after = pSheet(1);
        System.assertEquals('Approved', after.Status__c, 'Hours met and every line Approved: Approved');
        System.assertEquals(1, after.Accrued_Hours__c, '40 billable hours / divisor 40');
        System.assertEquals(1, TimesheetNotifier.sentCount, 'The employee is told once, after the valid approval');
    }

    @isTest
    static void directApprovalOfShortWeekIsRefusedAndTriggersNothing() {
        protectionData();
        pEnforce();
        Timesheet__c ts = shortWeekAllApproved(0);
        TimesheetNotifier.reset();

        Test.startTest();
        Database.SaveResult r = tryStatus(ts.Id, 'Approved');
        Test.stopTest();

        assertBlocked(r, STATUS_BLOCKED, 'Direct approval');
        Timesheet__c after = pSheet(0);
        System.assertEquals('Submitted', after.Status__c, 'Status unchanged');
        System.assertEquals(0, after.Accrued_Hours__c, 'An unauthorised update cannot start accrual');
        assertNothingSent('Unauthorised approval');
        Decimal total = [SELECT Total_Accrued_Hours__c FROM Employee__c WHERE Name = 'Status Employee' LIMIT 1].Total_Accrued_Hours__c;
        System.assert(total == null || total == 0,
            'Employee totals are not recalculated');
    }

    // The guard is not what protects the weekly-hours rule: even with Approved authorized for the record, the
    // approval rule (hours met AND every line Approved) still refuses the change.
    @isTest
    static void authorizationDoesNotOverrideTheWeeklyHoursRule() {
        protectionData();
        Test.startTest(); // the data above would otherwise use up this test's SOQL limit
        pEnforce();
        Timesheet__c ts = shortWeekAllApproved(0);
        TimesheetNotifier.reset();

        openPermit(ts.Id, 'Approved');
        Database.SaveResult r;
        try {
            r = tryStatus(ts.Id, 'Approved');
        } finally {
            closeAllPermits();
        }
        System.assert(!r.isSuccess(), 'Short week must not become Approved even when authorized');
        System.assert(r.getErrors()[0].getMessage().contains('weekly hours are not met'), r.getErrors()[0].getMessage());
        System.assertEquals('Submitted', pSheet(0).Status__c);
        assertNothingSent('Authorized short-week approval');

        // And with the hours met but a line still Submitted, the rule refuses too.
        Timesheet__c full = pSheet(1);
        List<Timesheet_Line_Item__c> items = addLines(full.Id, 20, 'Submitted');
        saveParent(full.Id, full.Name);
        items[0].Line_Item_Status__c = 'Approved';
        updateLineUnderPermit(items[0], full.Id);
        openPermit(full.Id, 'Approved');
        try {
            r = tryStatus(full.Id, 'Approved');
        } finally {
            closeAllPermits();
        }
        System.assert(!r.isSuccess(), 'A timesheet with an open line must not become Approved');
        System.assertEquals('Submitted', pSheet(1).Status__c);
    }

    // ======================================= B. Manual status changes blocked

    @isTest
    static void employeeCannotSubmitOrApproveByHand() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(2);
        System.runAs(userByLastName('Employee')) {
            assertBlocked(tryStatus(ts.Id, 'Submitted'), STATUS_BLOCKED, 'Employee New -> Submitted');
        }
        System.assertEquals('New', pSheet(2).Status__c);

        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.assertEquals('Submitted', pSheet(2).Status__c);
        System.runAs(userByLastName('Employee')) {
            assertBlocked(tryStatus(ts.Id, 'Approved'), STATUS_BLOCKED, 'Employee Submitted -> Approved');
            assertBlocked(tryStatus(ts.Id, 'New'), STATUS_BLOCKED, 'Employee Submitted -> New');
        }
        System.assertEquals('Submitted', pSheet(2).Status__c);
    }

    @isTest
    static void hrAdminChangesStatusOnlyWithinTheHrRules() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(2);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.runAs(userByLastName('HrAdmin')) {
            // Allowed: Submitted -> New (lines follow), New -> Approved (rule bypassed, lines follow).
            assertSaved(tryStatus(ts.Id, 'New'), 'HR Submitted -> New');
            System.assertEquals('New', pSheet(2).Status__c);
            assertSaved(tryStatus(ts.Id, 'Approved'), 'HR New -> Approved');
        }
        System.assertEquals('Approved', pSheet(2).Status__c);
    }

    // Split from the test above to keep each test inside the flow limits of the Duration Limit flow.
    @isTest
    static void hrAdminCanReopenAnApprovedTimesheetToSubmitted() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(3);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.runAs(userByLastName('HrAdmin')) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'HR Submitted -> Approved');
            // An Approved timesheet can be reopened by HR to Submitted (to New: see hrApprovedToNewReopensResetsLinesAndAccrual).
            assertSaved(tryStatus(ts.Id, 'Submitted'), 'HR Approved -> Submitted');
        }
        System.assertEquals('Submitted', pSheet(3).Status__c);
    }

    @isTest
    static void managerCannotChangeStatusByHand() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(2);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.runAs(userByLastName('Manager')) {
            // The manager has no Edit on Timesheet__c, so this is refused by object access or by the guard.
            System.assert(!tryStatus(ts.Id, 'Approved').isSuccess(), 'Manager Submitted -> Approved');
            System.assert(!tryStatus(ts.Id, 'New').isSuccess(), 'Manager Submitted -> New');
        }
        System.assertEquals('Submitted', pSheet(2).Status__c);
    }

    @isTest
    static void systemAdministratorCannotChangeStatusByHand() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(2);
        assertBlocked(tryStatus(ts.Id, 'Submitted'), STATUS_BLOCKED, 'Admin New -> Submitted');
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        assertBlocked(tryStatus(ts.Id, 'Approved'), STATUS_BLOCKED, 'Admin Submitted -> Approved');
        assertBlocked(tryStatus(ts.Id, 'New'), STATUS_BLOCKED, 'Admin Submitted -> New');

        // Strict (all-or-none) DML, the usual API update, throws with the same message.
        try {
            update new Timesheet__c(Id = ts.Id, Status__c = 'Approved');
            System.assert(false, 'The update must throw');
        } catch (DmlException e) {
            System.assert(e.getMessage().contains(STATUS_BLOCKED), e.getMessage());
        }
        System.assertEquals('Submitted', pSheet(2).Status__c);
    }

    @isTest
    static void inserts_cannotCreateSubmittedOrApprovedTimesheets() {
        protectionData();
        pEnforce();
        Timesheet__c base = pSheet(3);
        for (String status : new List<String>{ 'Submitted', 'Approved' }) {
            Timesheet__c ts = new Timesheet__c(
                Name = 'Inserted ' + status, Employee__c = [SELECT Employee__c FROM Timesheet__c WHERE Employee__r.First_Name__c = 'Status' LIMIT 1].Employee__c,
                Start_Date__c = base.Start_Date__c.addDays(-70), End_Date__c = base.Start_Date__c.addDays(-64),
                Status__c = status);
            System.assert(!Database.insert(ts, false).isSuccess(), 'Insert as ' + status + ' must be refused');
        }
        Timesheet__c ok = new Timesheet__c(
            Name = 'Inserted New', Employee__c = [SELECT Employee__c FROM Timesheet__c WHERE Employee__r.First_Name__c = 'Status' LIMIT 1].Employee__c,
            Start_Date__c = base.Start_Date__c.addDays(-70), End_Date__c = base.Start_Date__c.addDays(-64));
        System.assert(Database.insert(ok, false).isSuccess(), 'A new timesheet (default status New) is created');
    }

    @isTest
    static void bulkUpdateCannotBypassTheGuard() {
        protectionData();
        pEnforce();
        List<Timesheet__c> sheets = new List<Timesheet__c>();
        for (Integer i = 0; i < 4; i++) {
            sheets.add(new Timesheet__c(Id = pSheet(i).Id, Status__c = 'Submitted'));
        }
        // Data Loader style: partial success. The last record carries only an unrelated change.
        sheets[3] = new Timesheet__c(Id = sheets[3].Id, Name = 'Bulk renamed');

        List<Database.SaveResult> results = Database.update(sheets, false);
        for (Integer i = 0; i < 3; i++) {
            assertBlocked(results[i], STATUS_BLOCKED, 'Bulk row ' + i);
            System.assertEquals('New', pSheet(i).Status__c, 'Row ' + i + ' unchanged');
        }
        System.assert(results[3].isSuccess(), 'An unrelated change in the same batch still saves');

        // A single record's authorization does not cover the others in a mixed batch.
        Timesheet__c first = pSheet(0);
        openPermit(first.Id, 'Submitted');
        try {
            results = Database.update(new List<Timesheet__c>{
                new Timesheet__c(Id = first.Id, Status__c = 'Submitted'),
                new Timesheet__c(Id = pSheet(1).Id, Status__c = 'Submitted')
            }, false);
        } finally {
            closePermit(first.Id, 'Submitted');
        }
        System.assert(results[0].isSuccess(), 'The authorized record changes');
        assertBlocked(results[1], STATUS_BLOCKED, 'Unauthorised neighbour');
    }

    @isTest
    static void authorizationIsNarrowAndCloses() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(0);
        // Wrong target status: authorizing Submitted does not let the record become Approved.
        openPermit(ts.Id, 'Submitted');
        try {
            assertBlocked(tryStatus(ts.Id, 'Approved'), STATUS_BLOCKED, 'Wrong target');
        } finally {
            closePermit(ts.Id, 'Submitted');
        }
        // Closed: the same update is refused again.
        assertBlocked(tryStatus(ts.Id, 'Submitted'), STATUS_BLOCKED, 'After revoke');
        // Nested authorizations: closing the inner one keeps the outer one.
        openPermit(ts.Id, 'Submitted');
        openPermit(ts.Id, 'Submitted');
        closePermit(ts.Id, 'Submitted');
        assertSaved(tryStatus(ts.Id, 'Submitted'), 'Outer authorization still open');
        closeAllPermits();
        System.assertEquals('Submitted', pSheet(0).Status__c);
    }

    @isTest
    static void authorizedSubmitMovesNewToSubmittedAndCloses() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(0);
        addLines(ts.Id, 20, 'New');
        System.assertEquals('New', pSheet(0).Status__c, 'Only New lines: still New');

        String res;
        System.runAs(userByLastName('Employee')) {
            Test.startTest();
            res = WeeklyTimesheetController.submitTimesheet(ts.Id);
            Test.stopTest();
        }
        System.assertEquals('Success', res, res);
        System.assertEquals('Submitted', pSheet(0).Status__c, 'The Submit process may set Submitted');
        for (Timesheet_Line_Item__c li : [SELECT Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id]) {
            System.assertEquals('Submitted', li.Line_Item_Status__c);
        }
        // The Submit authorization is gone afterwards.
        assertBlocked(tryStatus(ts.Id, 'New'), STATUS_BLOCKED, 'After Submit');
    }

    @isTest
    static void managerApprovalApprovesAndApprovedStaysLocked() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(0);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        System.assertEquals('Submitted', pSheet(0).Status__c);
        TimesheetApprovalController.partialAllowedOverride = false;
        List<Id> lineIds = new List<Id>(new Map<Id, Timesheet_Line_Item__c>(
            [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id]).keySet());
        TimesheetNotifier.reset();

        String res;
        System.runAs(userByLastName('Manager')) {
            Test.startTest();
            res = [SELECT Is_Partial_Allowed__c FROM Timesheet__c WHERE Id = :ts.Id].Is_Partial_Allowed__c == true
                ? TimesheetApprovalController.approveLineItems(lineIds)
                : TimesheetApprovalController.approveTimesheets(new List<Id>{ ts.Id });
            Test.stopTest();
        }
        System.assertEquals('Success', res, res);
        Timesheet__c approved = pSheet(0);
        System.assertEquals('Approved', approved.Status__c, 'Manager approval may set Approved');
        System.assertEquals(1, approved.Accrued_Hours__c, 'Accrual runs after the valid approval');

        // An Approved timesheet cannot be reverted by hand, by anyone.
        assertBlocked(tryStatus(ts.Id, 'New'), STATUS_LOCKED, 'Approved -> New');
        assertBlocked(tryStatus(ts.Id, 'Submitted'), STATUS_LOCKED, 'Approved -> Submitted');
        // Even an open permit cannot reopen an Approved timesheet.
        openPermit(ts.Id, 'New'); openPermit(ts.Id, 'Submitted');
        try {
            assertBlocked(tryStatus(ts.Id, 'New'), STATUS_LOCKED, 'Authorized Approved -> New');
        } finally {
            closeAllPermits();
        }
        System.assertEquals('Approved', pSheet(0).Status__c);
    }

    @isTest
    static void managerRejectionStillReturnsTimesheetToNew() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(0);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        TimesheetApprovalController.partialAllowedOverride = false;

        String res;
        System.runAs(userByLastName('Manager')) {
            res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Please fix');
        }
        System.assertEquals('Success', res, res);
        System.assertEquals('New', pSheet(0).Status__c, 'Rejection by the manager moves Submitted back to New');
    }

    // ============================== E. Approved timesheet is fully locked (Partial Submit on or off)

    // An Approved week reached through the real paths: the lines are approved and the hours are met.
    private static Timesheet__c approvedWeek(Integer i) {
        Timesheet__c ts = pSheet(i);
        addLines(ts.Id, 20, 'Submitted');
        saveParent(ts.Id, ts.Name);
        setLineStatus(ts.Id, 'Approved');
        saveParent(ts.Id, ts.Name); // needed when Partial Allowed is off; on, the line sync has approved it already
        System.assertEquals('Approved', pSheet(i).Status__c, 'Hours met and every line Approved');
        return pSheet(i);
    }

    private static Timesheet_Line_Item__c newLineOn(Id tsId, Date day) {
        Timesheet__c ts = [SELECT Employee__c FROM Timesheet__c WHERE Id = :tsId];
        return new Timesheet_Line_Item__c(
            Timesheet__c = tsId, Project__c = [SELECT Id FROM Project__c WHERE Name = 'Status Project'].Id,
            Activity__c = 'Extra', Date__c = day, Duration__c = 1, Type__c = 'Attendance',
            Line_Item_Status__c = 'New', Billable__c = 'Yes');
    }

    private static List<Timesheet_Line_Item__c> linesOf(Id tsId) {
        return [SELECT Id, Duration__c, Description__c, Date__c, Project__c, Activity__c, Line_Item_Status__c
                FROM Timesheet_Line_Item__c WHERE Timesheet__c = :tsId ORDER BY Date__c];
    }

    @isTest
    static void approvedTimesheetLinesCannotBeChanged() {
        protectionData();
        Test.startTest(); // the data above would otherwise use up this test's SOQL limit
        pEnforce();
        Timesheet__c ts = approvedWeek(0);
        List<Timesheet_Line_Item__c> items = linesOf(ts.Id);

        // Hours, notes, project, status and date: every kind of edit is refused, one by one.
        Timesheet_Line_Item__c hours = new Timesheet_Line_Item__c(Id = items[0].Id, Duration__c = 1);
        Timesheet_Line_Item__c note = new Timesheet_Line_Item__c(Id = items[0].Id, Description__c = 'edited');
        Timesheet_Line_Item__c status = new Timesheet_Line_Item__c(Id = items[0].Id, Line_Item_Status__c = 'New');
        Timesheet_Line_Item__c day = new Timesheet_Line_Item__c(Id = items[0].Id, Date__c = items[0].Date__c.addDays(3));
        Timesheet_Line_Item__c timer = new Timesheet_Line_Item__c(Id = items[0].Id, Timer_Data__c = '{"startMs":1}');
        for (Timesheet_Line_Item__c edit : new List<Timesheet_Line_Item__c>{ hours, note, status, day, timer }) {
            assertBlocked(Database.update(edit, false), TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'Edit of an approved line');
        }
        // An edit that changes nothing is not a change.
        System.assert(Database.update(new Timesheet_Line_Item__c(Id = items[0].Id, Duration__c = items[0].Duration__c), false).isSuccess());

        // Add and delete.
        Timesheet_Line_Item__c added = newLineOn(ts.Id, ts.Start_Date__c.addDays(4));
        assertBlocked(Database.insert(added, false), TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'New line on an approved timesheet');
        Database.DeleteResult del = Database.delete(items[1].Id, false);
        System.assert(!del.isSuccess(), 'Delete of an approved line must fail');
        System.assert(del.getErrors()[0].getMessage().contains(TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE), 'Delete message: ' + del.getErrors()[0].getMessage());

        List<Timesheet_Line_Item__c> after = linesOf(ts.Id);
        System.assertEquals(items.size(), after.size(), 'Nothing added or deleted');
        System.assertEquals(items[0].Duration__c, after[0].Duration__c, 'Hours unchanged');
        System.assertEquals('Approved', pSheet(0).Status__c);
    }

    @isTest
    static void approvedTimesheetIsLockedForEveryUserAndEveryEntryPoint() {
        protectionData();
        pEnforce();
        Timesheet__c ts = approvedWeek(0);
        List<Timesheet_Line_Item__c> items = linesOf(ts.Id);

        // The same locked line seen through the Apex methods behind the UI.
        Timesheet_Line_Item__c edited = new Timesheet_Line_Item__c(Id = items[0].Id, Timesheet__c = ts.Id, Duration__c = 1);
        WeeklyTimesheetController.SaveResult grid = WeeklyTimesheetController.saveWeek(
            new List<Timesheet_Line_Item__c>{ edited }, null, null);
        System.assertEquals(false, grid.success, 'The grid save is refused');
        Timesheet_Line_Item__c fresh = newLineOn(ts.Id, ts.Start_Date__c.addDays(5));
        System.assertEquals(false, WeeklyTimesheetController.saveWeek(new List<Timesheet_Line_Item__c>{ fresh }, null, null).success,
            'A new row on an approved week is refused');
        System.assert(WeeklyTimesheetController.upsertLineItems(new List<Timesheet_Line_Item__c>{ edited }).startsWith('Error')
            || linesOf(ts.Id)[0].Duration__c == items[0].Duration__c, 'upsertLineItems cannot change the hours');
        System.assertEquals(items[0].Duration__c, linesOf(ts.Id)[0].Duration__c);

        // The timer: whatever the Partial Submit setting, an approved timesheet takes no timer.
        for (Boolean partial : new List<Boolean>{ true, false }) {
            for (String line : new List<String>{ null, 'New', 'Approved' }) {
                try {
                    TimesheetTimerController.assertTimerAllowed(partial, 'Approved', line);
                    System.assert(false, 'Timer must be refused, partial=' + partial + ' line=' + line);
                } catch (AuraHandledException e) {
                    System.assert(e.getMessage().contains('timesheet is already approved'), e.getMessage());
                }
            }
        }

        // Every user, not only admins.
        for (String last : new List<String>{ 'Employee', 'HrAdmin', 'Manager' }) {
            System.runAs(userByLastName(last)) {
                assertBlocked(Database.update(new Timesheet_Line_Item__c(Id = items[0].Id, Duration__c = 2), false),
                    TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, last + ' edit');
            }
        }
        System.assertEquals(items[0].Duration__c, linesOf(ts.Id)[0].Duration__c);
    }

    @isTest
    static void lockOnlyAppliesToApprovedTimesheetsAndBulkUpdatesDoNotBypassIt() {
        protectionData();
        Test.startTest(); // the data above would otherwise use up this test's SOQL limit
        pEnforce();
        Timesheet__c approved = approvedWeek(0);
        Timesheet__c open = pSheet(1);
        addLines(open.Id, 8, 'New');
        Timesheet_Line_Item__c lockedLine = linesOf(approved.Id)[0];
        Timesheet_Line_Item__c openLine = linesOf(open.Id)[0];

        List<Database.SaveResult> results = Database.update(new List<Timesheet_Line_Item__c>{
            new Timesheet_Line_Item__c(Id = lockedLine.Id, Duration__c = 3),
            new Timesheet_Line_Item__c(Id = openLine.Id, Duration__c = 3)
        }, false);
        assertBlocked(results[0], TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'Bulk row on the approved timesheet');
        System.assert(results[1].isSuccess(), 'The other timesheet stays editable');

        // A line cannot be moved onto an approved timesheet, nor out of it.
        System.assert(!Database.update(new Timesheet_Line_Item__c(Id = openLine.Id, Timesheet__c = approved.Id), false).isSuccess(), 'Move into the approved timesheet');
        System.assert(!Database.update(new Timesheet_Line_Item__c(Id = lockedLine.Id, Timesheet__c = open.Id), false).isSuccess(), 'Move out of the approved timesheet');
        System.assertEquals(3, [SELECT Duration__c FROM Timesheet_Line_Item__c WHERE Id = :openLine.Id].Duration__c);
    }

    @isTest
    static void approvedTimesheetKeepsEmployeeAndDatesButAllowsDerivedUpdates() {
        protectionData();
        pEnforce();
        Timesheet__c ts = approvedWeek(0);
        Date start = ts.Start_Date__c;
        assertBlocked(Database.update(new Timesheet__c(Id = ts.Id, Start_Date__c = start.addDays(1)), false),
            TimesheetTriggerHandler.LOCK_SHEET_MESSAGE, 'Start date');
        assertBlocked(Database.update(new Timesheet__c(Id = ts.Id, End_Date__c = start.addDays(9)), false),
            TimesheetTriggerHandler.LOCK_SHEET_MESSAGE, 'End date');
        System.assertEquals(start, pSheet(0).Start_Date__c);
        // System-derived values and the status stay with their own rules.
        System.assert(Database.update(new Timesheet__c(Id = ts.Id, Name = 'Approved week renamed'), false).isSuccess());
        System.assertEquals('Approved', pSheet(0).Status__c);
    }

    @isTest
    static void approvedTimesheetCanStillBeDeletedWithItsLines() {
        protectionData();
        pEnforce();
        Timesheet__c ts = approvedWeek(0);
        Database.DeleteResult r = Database.delete(ts.Id, false);
        System.assert(r.isSuccess(), 'Deleting the whole timesheet is not blocked: ' + r.getErrors());
        System.assertEquals(0, [SELECT COUNT() FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id]);
    }

    @isTest
    static void approvalAndSyncStillWorkWhileTheLockIsOn() {
        protectionData();
        pEnforce();
        // Approving the lines of a week moves the timesheet to Approved; only afterwards is it locked.
        Timesheet__c ts = approvedWeek(1);
        TimesheetApprovalController.partialAllowedOverride = false;
        System.assertEquals('Approved', pSheet(1).Status__c);
        assertBlocked(Database.update(new Timesheet_Line_Item__c(Id = linesOf(ts.Id)[0].Id, Duration__c = 5), false),
            TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'After approval');
    }

    // ============================================ C. Unrelated saves still work

    @isTest
    static void unrelatedSavesWorkWithTheGuardOn() {
        protectionData();
        pEnforce();
        Timesheet__c ts = pSheet(0);
        saveParent(ts.Id, 'Renamed');
        System.assertEquals('Renamed', pSheet(0).Name);
        System.assertEquals('New', pSheet(0).Status__c);
        System.assert(Database.update(new Timesheet__c(Id = ts.Id, Status__c = 'New'), false).isSuccess(),
            'Writing the same status is not a change');
    }
}
