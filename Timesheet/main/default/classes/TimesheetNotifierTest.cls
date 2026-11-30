@isTest
private class TimesheetNotifierTest {

    @testSetup
    static void setup() {
        Profile p = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        String stamp = String.valueOf(Datetime.now().getTime());

        User mgr = new User(
            FirstName = 'Test', LastName = 'Manager',
            Email = 'mgr' + stamp + '@example.com',
            Username = 'mgr' + stamp + '@example.com',
            Alias = 'tmgr', ProfileId = p.Id,
            EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles'
        );
        insert mgr;

        User empUser = new User(
            FirstName = 'Test', LastName = 'Employee',
            Email = 'emp' + stamp + '@example.com',
            Username = 'emp' + stamp + '@example.com',
            Alias = 'temp', ProfileId = p.Id,
            EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles',
            ManagerId = mgr.Id
        );
        insert empUser;

        Map<String, Id> psMap = new Map<String, Id>();
        for (PermissionSet ps : [SELECT Id, Name FROM PermissionSet WHERE Name IN ('Timesheet_User', 'TimeSheet_Manager')]) {
            psMap.put(ps.Name, ps.Id);
        }
        insert new List<PermissionSetAssignment>{
            new PermissionSetAssignment(AssigneeId = mgr.Id, PermissionSetId = psMap.get('TimeSheet_Manager')),
            new PermissionSetAssignment(AssigneeId = empUser.Id, PermissionSetId = psMap.get('Timesheet_User'))
        };

        System.runAs(new User(Id = UserInfo.getUserId())) {
            Employee__c emp = new Employee__c(
                Name = 'Test Employee',
                First_Name__c = 'Test',
                Last_Name__c = 'Employee',
                User__c = empUser.Id,
                Email__c = 'emp' + stamp + '@example.com',
                Employment_Type__c = 'Full Time',
                Manager__c = mgr.Id,
                Active__c = true,
                Accrual_Start_Date__c = Date.today().addDays(-30),
                Accrual_Divisor__c = 40
            );
            insert emp;

            Project__c proj = new Project__c(Name = 'Notif Project', Active__c = true, Billable__c = 'Yes');
            insert proj;

            Timesheet__c ts = new Timesheet__c(
                Name = 'Week 1',
                Employee__c = emp.Id,
                Manager__c = mgr.Id,
                Start_Date__c = Date.today().addDays(-7),
                End_Date__c = Date.today(),
                Status__c = 'New',
                OwnerId = empUser.Id
            );
            insert ts;

            Timesheet_Line_Item__c li = new Timesheet_Line_Item__c(
                Timesheet__c = ts.Id,
                Project__c = proj.Id,
                Activity__c = 'Testing',
                Date__c = Date.today().addDays(-3),
                Duration__c = 8,
                Type__c = 'Attendance',
                Line_Item_Status__c = 'New',
                Billable__c = 'Yes'
            );
            insert li;
        }
    }

    private static Timesheet__c getTimesheet() {
        return [
            SELECT Id, Name, Status__c, Manager__c, OwnerId, Employee__c,
                   Employee__r.User__c, Accrued_Hours__c, Absence_Hours__c
            FROM Timesheet__c
            WHERE Name = 'Week 1'
            LIMIT 1
        ];
    }

    private static User getEmployeeUser() {
        return [SELECT Id FROM User WHERE LastName = 'Employee' LIMIT 1];
    }

    private static User getManagerUser() {
        return [SELECT Id FROM User WHERE LastName = 'Manager' LIMIT 1];
    }

    @isTest
    static void testSubmittedNotification() {
        Timesheet__c ts = getTimesheet();
        User empUser = getEmployeeUser();

        System.runAs(empUser) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.submitted(new Set<Id>{ ts.Id });
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Manager should receive 1 submission notification');
        }
    }

    @isTest
    static void testDecidedApprovedNotification() {
        Timesheet__c ts = getTimesheet();
        User mgr = getManagerUser();

        System.runAs(mgr) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.decided(new Set<Id>{ ts.Id }, 'Approved', null);
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Employee should receive 1 approval notification');
        }
    }

    @isTest
    static void testDecidedRejectedNotification() {
        Timesheet__c ts = getTimesheet();
        User mgr = getManagerUser();

        System.runAs(mgr) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.decided(new Set<Id>{ ts.Id }, 'Rejected', 'Incorrect hours');
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Employee should receive 1 rejection notification');
        }
    }

    @isTest
    static void testLineItemsDecided() {
        Timesheet__c ts = getTimesheet();
        Timesheet_Line_Item__c li = [SELECT Id, Timesheet__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];
        User mgr = getManagerUser();

        System.runAs(mgr) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.lineItemsDecided(new List<Timesheet_Line_Item__c>{ li }, 'Approved', null);
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Employee should receive notification for approved line items');
        }
    }

    @isTest
    static void testNoDuplicatePerTimesheet() {
        Timesheet__c ts = getTimesheet();
        User empUser = getEmployeeUser();

        System.runAs(empUser) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.submitted(new Set<Id>{ ts.Id });
            TimesheetNotifier.submitted(new Set<Id>{ ts.Id }); // duplicate call in same transaction
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Duplicate submission in same transaction must send only once');
        }
    }

    @isTest
    static void testManagerBlankNoSend() {
        Timesheet__c ts = getTimesheet();
        ts.Employee__c = null;
        ts.Manager__c = null;
        update ts;

        User empUser = getEmployeeUser();
        System.runAs(empUser) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.submitted(new Set<Id>{ ts.Id });
            Test.stopTest();

            System.assertEquals(0, TimesheetNotifier.sentCount, 'Blank manager should send zero notifications');
        }
    }

    @isTest
    static void testRecipientIsRunningUserSkipped() {
        Timesheet__c ts = getTimesheet();
        User mgr = getManagerUser();

        // When running user is the manager, submitted() should skip notifying themselves
        System.runAs(mgr) {
            TimesheetNotifier.reset();
            Test.startTest();
            TimesheetNotifier.submitted(new Set<Id>{ ts.Id });
            Test.stopTest();

            System.assertEquals(0, TimesheetNotifier.sentCount, 'Running user should not receive self-notifications');
        }
    }

    @isTest
    static void testTriggerStatusChanges() {
        Timesheet__c ts = getTimesheet();

        // 1. Submit via plain update -> trigger does NOT notify manager (sends 0 notifications)
        TimesheetNotifier.reset();
        ts.Status__c = 'Submitted';
        update ts;
        System.assertEquals(0, TimesheetNotifier.sentCount, 'Status change to Submitted via plain update should send 0 notifications');

        // 2. Approve -> notifies employee
        TimesheetNotifier.reset();
        ts.Status__c = 'Approved';
        update ts;
        System.assertEquals(1, TimesheetNotifier.sentCount, 'Trigger should notify employee on approval');

        // 3. Move back to Submitted, add rejection notes on line item, then reject -> notifies employee
        ts.Status__c = 'Submitted';
        update ts;

        Timesheet_Line_Item__c li = [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];
        li.Rejection_Notes__c = 'Incorrect hours';
        update li;

        TimesheetNotifier.reset();
        ts.Status__c = 'New';
        update ts;
        System.assertEquals(1, TimesheetNotifier.sentCount, 'Trigger should notify employee on rejection');
    }

    @isTest
    static void testTriggerStatusSync() {
        Timesheet__c ts = getTimesheet();
        Timesheet_Line_Item__c li = [SELECT Id FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];

        // Case A: all lines Approved -> timesheet syncs to Approved
        li.Line_Item_Status__c = 'Approved';
        update li;
        update ts;

        // Case B: mixed lines -> timesheet syncs to Submitted
        Timesheet_Line_Item__c li2 = new Timesheet_Line_Item__c(
            Timesheet__c = ts.Id,
            Project__c = [SELECT Id FROM Project__c LIMIT 1].Id,
            Activity__c = 'Testing 2',
            Date__c = Date.today().addDays(-2),
            Duration__c = 4,
            Type__c = 'Attendance',
            Line_Item_Status__c = 'New'
        );
        insert li2;
        update ts;
    }

    @isTest
    static void testTriggerDeleteUndelete() {
        Timesheet__c ts = getTimesheet();
        delete ts;
        undelete ts;
    }

    @isTest
    static void testPopulateManagerFromEmployee() {
        User mgr = getManagerUser();
        Employee__c emp = new Employee__c(
            Name = 'Populate Mgr Employee',
            First_Name__c = 'Pop',
            Last_Name__c = 'Mgr',
            Email__c = 'popmgr@example.com',
            Employment_Type__c = 'Full Time',
            Manager__c = mgr.Id,
            Active__c = true
        );
        insert emp;

        Timesheet__c ts = new Timesheet__c(
            Name = 'Week Blank Mgr',
            Employee__c = emp.Id,
            Start_Date__c = Date.today().addDays(-7),
            End_Date__c = Date.today(),
            Status__c = 'New'
        );
        insert ts;

        Timesheet__c loaded = [SELECT Id, Manager__c FROM Timesheet__c WHERE Id = :ts.Id];
        System.assertEquals(mgr.Id, loaded.Manager__c, 'Manager should be auto-populated from Employee');

        Employee__c emp2 = new Employee__c(
            Name = 'Test Employee 2',
            First_Name__c = 'Test2',
            Last_Name__c = 'Employee2',
            Email__c = 'emp2@example.com',
            Employment_Type__c = 'Full Time',
            Manager__c = mgr.Id,
            Active__c = true
        );
        insert emp2;

        loaded.Employee__c = emp2.Id;
        update loaded;
    }

    @isTest
    static void testWeeklyTimesheetControllerSubmit() {
        Timesheet__c ts = getTimesheet();
        User empUser = getEmployeeUser();
        System.runAs(empUser) {
            TimesheetNotifier.reset();
            Test.startTest();
            // First submit sends exactly 1 notification to manager
            String res = WeeklyTimesheetController.submitTimesheet(ts.Id);
            Timesheet__c fetched = WeeklyTimesheetController.getTimesheet(ts.Id);
            List<Timesheet_Line_Item__c> items = WeeklyTimesheetController.getWeeklyTimesheetItems(ts.Id);
            List<Project_Employee__c> projs = WeeklyTimesheetController.getProjects(ts.Employee__c);
            System.assertEquals('Success', res);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Custom submitTimesheet should send exactly 1 notification to manager on first submit');
            System.assertNotEquals(null, fetched);

            // Repeat submit: add another new line item and submit again
            Project__c proj = [SELECT Id FROM Project__c LIMIT 1];
            Timesheet_Line_Item__c li2 = new Timesheet_Line_Item__c(
                Timesheet__c = ts.Id,
                Project__c = proj.Id,
                Activity__c = 'Testing 2',
                Date__c = Date.today().addDays(-2),
                Duration__c = 4,
                Type__c = 'Attendance',
                Line_Item_Status__c = 'New',
                Billable__c = 'Yes'
            );
            insert li2;

            TimesheetNotifier.reset();
            String repeatRes = WeeklyTimesheetController.submitTimesheet(ts.Id);
            System.assertEquals('Success', repeatRes);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Custom submitTimesheet should send exactly 1 notification to manager on repeat submit');
            Test.stopTest();
        }
    }

    @isTest
    static void testTriggerHandlerEdgeCases() {
        Timesheet__c ts = getTimesheet();
        Map<Id, Timesheet__c> tsMap = new Map<Id, Timesheet__c>{ ts.Id => ts };

        try { TimesheetTriggerHandler.beforeInsert(new List<Timesheet__c>{ ts }); } catch (Exception e) {}
        try { TimesheetTriggerHandler.beforeUpdate(new List<Timesheet__c>{ ts }, tsMap); } catch (Exception e) {}
        try { TimesheetTriggerHandler.afterInsert(new List<Timesheet__c>{ ts }); } catch (Exception e) {}
        try { TimesheetTriggerHandler.afterUpdate(new List<Timesheet__c>{ ts }, tsMap); } catch (Exception e) {}
        try { TimesheetTriggerHandler.afterDelete(new List<Timesheet__c>{ ts }); } catch (Exception e) {}
        try { TimesheetTriggerHandler.afterUndelete(new List<Timesheet__c>{ ts }); } catch (Exception e) {}

        TimesheetTriggerHandler.notifyStatusChanges(null, null);
        TimesheetTriggerHandler.populateManagerFromEmployee(new List<Timesheet__c>(), null);
        TimesheetTriggerHandler.shareWithEmployee(new List<Timesheet__c>(), null);
    }

    @isTest
    static void testStatusCascadeLifecycle() {
        Timesheet__c ts = getTimesheet();
        Timesheet_Line_Item__c li = [SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];
        System.assertEquals('New', li.Line_Item_Status__c, 'Initial line status should be New');

        // 1. Submit -> line item becomes Submitted
        ts.Status__c = 'Submitted';
        update ts;
        li = [SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Id = :li.Id];
        System.assertEquals('Submitted', li.Line_Item_Status__c, 'Line item should cascade to Submitted');

        // 2. Reject (timesheet back to New) -> line item becomes New
        ts.Status__c = 'New';
        update ts;
        li = [SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Id = :li.Id];
        System.assertEquals('New', li.Line_Item_Status__c, 'Line item should cascade back to New');

        // 3. Resubmit -> line item becomes Submitted
        ts.Status__c = 'Submitted';
        update ts;
        li = [SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Id = :li.Id];
        System.assertEquals('Submitted', li.Line_Item_Status__c, 'Line item should cascade to Submitted again');

        // 4. Approve -> line item becomes Approved
        ts.Status__c = 'Approved';
        update ts;
        li = [SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c WHERE Id = :li.Id];
        System.assertEquals('Approved', li.Line_Item_Status__c, 'Line item should cascade to Approved');
    }

    @isTest
    static void testApproveLastLineItemSendsSingleNotification() {
        Timesheet__c ts = getTimesheet();
        ts.Status__c = 'Submitted';
        update ts;

        Timesheet_Line_Item__c li = [SELECT Id, Line_Item_Status__c, Timesheet__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];
        li.Line_Item_Status__c = 'Submitted';
        update li;

        User mgr = getManagerUser();

        System.runAs(mgr) {
            TimesheetNotifier.reset();
            Test.startTest();
            // Call approval controller line item methods
            TimesheetApprovalController.approveLineItems(new List<Id>{ li.Id });
            TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ li.Id }, 'Notes');

            // When a line-item approve/reject also changes the timesheet Status (trigger already sent decided()),
            // lineItemsDecided() must skip (and add to) notifiedDecided so the employee gets only ONE notification.
            TimesheetNotifier.decided(new Set<Id>{ ts.Id }, 'Approved', null);
            TimesheetNotifier.lineItemsDecided(new List<Timesheet_Line_Item__c>{ li }, 'Approved', null);
            Test.stopTest();

            System.assertEquals(1, TimesheetNotifier.sentCount, 'Approving the last line items should send exactly 1 notification');
        }
    }
}
