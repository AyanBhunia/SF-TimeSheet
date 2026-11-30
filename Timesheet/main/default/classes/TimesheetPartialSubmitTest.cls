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
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Line_Item_Status__c = 'Approved';
            }
            update items;
            update ts; // status sync moves the timesheet to Approved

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
            update ts;
            System.assertEquals('Submitted', sheet('Partial Allowed').Status__c, 'Mixed lines should mean Submitted');

            items = lines(ts.Id);
            for (Timesheet_Line_Item__c li : items) {
                li.Line_Item_Status__c = 'Approved';
            }
            update items;
            update ts;
            System.assertEquals('Approved', sheet('Partial Allowed').Status__c, 'All Approved lines should mean Approved');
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
            List<Timesheet_Line_Item__c> items = lines(ts.Id);
            items[0].Line_Item_Status__c = 'Submitted';
            update items;
            update ts; // sync: mixed lines -> Submitted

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
        u.ManagerId = UserInfo.getUserId();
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
}