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

        Timesheet_Line_Item__c li = [SELECT Id, Timesheet__c FROM Timesheet_Line_Item__c WHERE Timesheet__c = :ts.Id LIMIT 1];
        setRejectionReasons(new List<Timesheet_Line_Item__c>{ li }, new List<String>{ 'Incorrect hours' });
        // Back to Submitted with the reason kept, as it was when this test only added notes to the line.
        li.Line_Item_Status__c = 'Submitted';
        update li;
        ts = getTimesheet();

        Test.startTest();
        TimesheetNotifier.reset();
        ts.Status__c = 'New';
        update ts;
        System.assertEquals(1, TimesheetNotifier.sentCount, 'Trigger should notify employee on rejection');
        Test.stopTest();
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

    // =====================================================================================================
    // Individual vs bulk manager notifications.
    // Messaging.CustomNotification cannot be read back in a test, so these tests assert what is observable:
    // the number of notifications actually sent (sentCount) per employee. Title/body wording is not asserted.
    // Is_Partial_Allowed__c is a formula on org-wide custom metadata, so tests never assume its value:
    // weekly (Partial OFF) and daily (Partial ON) wording are chosen by the notifier method, and controller
    // tests that depend on the org setting compute the expected count from the timesheet.
    // =====================================================================================================

    // Creates an extra employee user + Employee record (a second/third employee for the multi-employee tests).
    private static Employee__c makeEmployee(String tag) {
        Profile p = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        User mgr = getManagerUser();
        String stamp = tag + String.valueOf(Datetime.now().getTime());
        Employee__c emp;
        System.runAs(new User(Id = UserInfo.getUserId())) {
            User u = new User(
                FirstName = 'Notif', LastName = 'Emp' + tag,
                Email = 'n' + stamp + '@example.com',
                Username = 'n' + stamp + '@example.com',
                Alias = 'n' + tag, ProfileId = p.Id,
                EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
                LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles',
                ManagerId = mgr.Id
            );
            insert u;
            emp = new Employee__c(
                Name = 'Notif Emp ' + tag, First_Name__c = 'Notif', Last_Name__c = 'Emp' + tag,
                User__c = u.Id, Email__c = 'n' + stamp + '@example.com',
                Employment_Type__c = 'Full Time', Manager__c = mgr.Id, Active__c = true,
                Accrual_Start_Date__c = Date.today().addDays(-60), Accrual_Divisor__c = 40
            );
            insert emp;
        }
        return emp;
    }

    // One week per weeksAgo value (>= 2, so it never overlaps the setup 'Week 1').
    private static Timesheet__c makeSheet(Employee__c emp, String name, Integer weeksAgo) {
        Timesheet__c ts = new Timesheet__c(
            Name = name, Employee__c = emp.Id, Manager__c = getManagerUser().Id,
            Start_Date__c = Date.today().addDays(-7 * weeksAgo),
            End_Date__c = Date.today().addDays(-7 * weeksAgo + 6),
            Status__c = 'New', OwnerId = [SELECT User__c FROM Employee__c WHERE Id = :emp.Id].User__c
        );
        insert ts;
        return ts;
    }

    private static Timesheet_Line_Item__c makeLine(Timesheet__c ts, Integer dayOffset) {
        Timesheet_Line_Item__c li = new Timesheet_Line_Item__c(
            Timesheet__c = ts.Id, Project__c = [SELECT Id FROM Project__c LIMIT 1].Id,
            Activity__c = 'Testing', Date__c = ts.Start_Date__c.addDays(dayOffset),
            Duration__c = 8, Type__c = 'Attendance', Line_Item_Status__c = 'New', Billable__c = 'Yes'
        );
        insert li;
        return li;
    }

    // Gives lines a rejection reason the way a manager rejection does (Submitted to New under the manager
    // authorisation); direct DML is refused by TimesheetLineItemTriggerHandler. The items stay in memory
    // with the saved reason so callers can pass them on to the notifier.
    private static void setRejectionReasons(List<Timesheet_Line_Item__c> items, List<String> reasons) {
        Set<Id> sheetIds = new Set<Id>();
        for (Timesheet_Line_Item__c li : items) {
            li.Line_Item_Status__c = 'Submitted';
            sheetIds.add(li.Timesheet__c);
        }
        update items;
        for (Integer i = 0; i < items.size(); i++) {
            items[i].Line_Item_Status__c = 'New';
            items[i].Rejection_Notes__c = reasons[i];
        }
        TimesheetLineItemTriggerHandler.authorizedTimesheetIds.addAll(sheetIds);
        update items;
        TimesheetLineItemTriggerHandler.authorizedTimesheetIds.clear();
    }

    // Submits the timesheets and all their lines (before TimesheetNotifier.reset(), so setup sends are ignored).
    private static void submitSheets(List<Timesheet__c> sheets) {
        for (Timesheet__c ts : sheets) {
            ts.Status__c = 'Submitted';
        }
        update sheets;
        List<Timesheet_Line_Item__c> lines = [
            SELECT Id, Line_Item_Status__c FROM Timesheet_Line_Item__c
            WHERE Timesheet__c IN :sheets AND Line_Item_Status__c != 'Submitted'
        ];
        for (Timesheet_Line_Item__c li : lines) {
            li.Line_Item_Status__c = 'Submitted';
        }
        update lines;
    }

    private static List<Timesheet_Line_Item__c> linesOf(Set<Id> tsIds) {
        return [SELECT Id, Timesheet__c, Date__c FROM Timesheet_Line_Item__c WHERE Timesheet__c IN :tsIds ORDER BY Date__c];
    }

    // ------------------------------------------------------------------------- Weekly (Partial Submit OFF)

    @isTest
    static void weeklyIndividualApprovalSendsOnePerTimesheet() {
        Employee__c emp = makeEmployee('a');
        Timesheet__c w1 = makeSheet(emp, 'W-A1', 2);
        Timesheet__c w2 = makeSheet(emp, 'W-A2', 3);

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.decided(new Set<Id>{ w1.Id }, 'Approved', null, false);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'One individual approval = one notification');
            TimesheetNotifier.decided(new Set<Id>{ w2.Id }, 'Approved', null, false);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Each individual approval is its own notification');
            TimesheetNotifier.decided(new Set<Id>{ w1.Id }, 'Approved', null, false);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Repeating the same timesheet in one transaction is not re-sent');
        }
    }

    @isTest
    static void weeklyBulkApprovalSendsOneCombinedPerEmployee() {
        Employee__c emp = makeEmployee('a');
        Timesheet__c w1 = makeSheet(emp, 'W-A1', 2);
        Timesheet__c w2 = makeSheet(emp, 'W-A2', 3);

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            // Exactly two selected timesheets: still one combined notification (no record-count threshold).
            TimesheetNotifier.decided(new Set<Id>{ w1.Id, w2.Id }, 'Approved', null, true);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Bulk approval of 2 weeks = one combined notification');
        }
    }

    @isTest
    static void weeklyIndividualRejectionSendsOneWithReason() {
        Employee__c emp = makeEmployee('a');
        Timesheet__c w1 = makeSheet(emp, 'W-A1', 2);

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.decided(new Set<Id>{ w1.Id }, 'Rejected', 'Incorrect hours', false);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Individual rejection = one notification');
        }
    }

    @isTest
    static void weeklyBulkRejectionSendsOneCombinedPerEmployee() {
        Employee__c emp = makeEmployee('a');
        Timesheet__c w1 = makeSheet(emp, 'W-A1', 2);
        Timesheet__c w2 = makeSheet(emp, 'W-A2', 3);

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.decided(new Set<Id>{ w1.Id, w2.Id }, 'Rejected', 'Missing details', true);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Bulk rejection = one combined notification');
        }
    }

    @isTest
    static void weeklyMultipleEmployeesGetOnlyTheirOwn() {
        Employee__c empA = makeEmployee('a');
        Employee__c empB = makeEmployee('b');
        Timesheet__c a1 = makeSheet(empA, 'W-A1', 2);
        Timesheet__c a2 = makeSheet(empA, 'W-A2', 3);
        Timesheet__c b1 = makeSheet(empB, 'W-B1', 2);
        Set<Id> all = new Set<Id>{ a1.Id, a2.Id, b1.Id };

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.decided(all, 'Approved', null, true);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Bulk across 2 employees = one notification each');

            TimesheetNotifier.reset();
            TimesheetNotifier.decided(all, 'Approved', null, false);
            System.assertEquals(3, TimesheetNotifier.sentCount, 'Individual format = one per timesheet');
        }
    }

    // ------------------------------------------------------------------------- Daily (Partial Submit ON)

    @isTest
    static void lineItemIndividualApprovalSendsOnePerEntry() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        makeLine(ts, 0);
        makeLine(ts, 1);
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ ts.Id });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(new List<Timesheet_Line_Item__c>{ items[0] }, 'Approved', false);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'One individual entry approval = one notification');
            TimesheetNotifier.lineItemsDecidedBy(new List<Timesheet_Line_Item__c>{ items[1] }, 'Approved', false);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Each individual entry gets its own notification');
        }
    }

    @isTest
    static void lineItemBulkApprovalSendsOneCombinedPerEmployee() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        makeLine(ts, 0);
        makeLine(ts, 1);
        makeLine(ts, 2);
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ ts.Id });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(items, 'Approved', true);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Bulk line-item approval = one combined notification');
        }
    }

    @isTest
    static void lineItemIndividualRejectionSendsOneWithReason() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        Timesheet_Line_Item__c li = makeLine(ts, 0);
        setRejectionReasons(new List<Timesheet_Line_Item__c>{ li }, new List<String>{ 'Incorrect hours' });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(new List<Timesheet_Line_Item__c>{ li }, 'Rejected', false);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Individual entry rejection = one notification');
        }
    }

    @isTest
    static void lineItemBulkRejectionWithDifferentReasonsSendsOneCombined() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        Timesheet_Line_Item__c l1 = makeLine(ts, 0);
        Timesheet_Line_Item__c l2 = makeLine(ts, 1);
        setRejectionReasons(
            new List<Timesheet_Line_Item__c>{ l1, l2 }, new List<String>{ 'Incorrect hours', 'Missing details' });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(new List<Timesheet_Line_Item__c>{ l1, l2 }, 'Rejected', true);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Two entries with different reasons = one combined notification');
        }
    }

    @isTest
    static void lineItemMultipleEmployeesGetOnlyTheirOwn() {
        Timesheet__c tsA = makeSheet(makeEmployee('a'), 'D-A1', 2);
        Timesheet__c tsB = makeSheet(makeEmployee('b'), 'D-B1', 2);
        makeLine(tsA, 0);
        makeLine(tsA, 1);
        makeLine(tsB, 0);
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ tsA.Id, tsB.Id });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(items, 'Approved', true);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Bulk across 2 employees = one notification each');
        }
    }

    // The notifier follows the isBulk flag it is given, never the number of items. (The controller derives that flag
    // from items.size() > 1 - see the known limitation reported with these tests.)
    @isTest
    static void lineItemFormatFollowsFlagNotItemCount() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        makeLine(ts, 0);
        makeLine(ts, 1);
        makeLine(ts, 2);
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ ts.Id });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(items, 'Approved', false);
            System.assertEquals(3, TimesheetNotifier.sentCount, 'Individual flag: 3 items = 3 notifications');

            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(items, 'Approved', true);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Bulk flag: the same 3 items = 1 notification');
        }
    }

    // ------------------------------------------------------------------------- Regression: duplicates

    @isTest
    static void lineItemNotificationBlocksLaterWeeklyNotificationForSameTimesheet() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'D-A1', 2);
        makeLine(ts, 0);
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ ts.Id });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            TimesheetNotifier.lineItemsDecidedBy(items, 'Approved', false);
            // e.g. the last line item approved also moves the timesheet to Approved.
            TimesheetNotifier.decided(new Set<Id>{ ts.Id }, 'Approved', null, false);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'No additional weekly notification after the entry notification');
        }
    }

    // Controller + trigger: the trigger fires during the controller's DML but must stay silent (controllerManaged).
    @isTest
    static void controllerRejectTimesheetSendsExactlyOneNotification() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'C-A1', 2);
        makeLine(ts, 0);
        submitSheets(new List<Timesheet__c>{ ts });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            String res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ ts.Id }, 'Incorrect hours');
            System.assertEquals('Success', res, res);
            System.assertEquals(1, TimesheetNotifier.sentCount, 'Trigger and controller together must send exactly 1');
            System.assertEquals(false, TimesheetNotifier.controllerManaged, 'Flag is reset after the controller call');
        }
    }

    @isTest
    static void controllerBulkRejectSendsOnePerEmployee() {
        Employee__c empA = makeEmployee('a');
        Employee__c empB = makeEmployee('b');
        Timesheet__c a1 = makeSheet(empA, 'C-A1', 2);
        Timesheet__c a2 = makeSheet(empA, 'C-A2', 3);
        Timesheet__c b1 = makeSheet(empB, 'C-B1', 2);
        makeLine(a1, 0);
        makeLine(a2, 0);
        makeLine(b1, 0);
        submitSheets(new List<Timesheet__c>{ a1, a2, b1 });

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            Test.startTest(); // fresh governor limits after the test data setup
            String res = TimesheetApprovalController.rejectTimesheets(new List<Id>{ a1.Id, a2.Id, b1.Id }, 'Missing details');
            Test.stopTest();
            System.assertEquals('Success', res, res);
            System.assertEquals(2, TimesheetNotifier.sentCount, 'Bulk reject: one combined notification per employee');
        }
    }

    // approveLineItems only processes Partial-Allowed timesheets, so the expected count follows the org setting.
    @isTest
    static void controllerApproveSingleLineItemSendsExactlyOneNotification() {
        Timesheet__c ts = makeSheet(makeEmployee('a'), 'C-A1', 2);
        Timesheet_Line_Item__c li = makeLine(ts, 0);
        submitSheets(new List<Timesheet__c>{ ts });
        Boolean partial = [SELECT Is_Partial_Allowed__c FROM Timesheet__c WHERE Id = :ts.Id].Is_Partial_Allowed__c == true;

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            String res = TimesheetApprovalController.approveLineItems(new List<Id>{ li.Id });
            System.assertEquals('Success', res, res);
            // Approving the only (last) line item also changes the timesheet status: still just one notification.
            System.assertEquals(partial ? 1 : 0, TimesheetNotifier.sentCount, 'Entry approval: one notification, no extra weekly one');
        }
    }

    @isTest
    static void controllerApproveAndRejectLineItemsSendOnePerEmployee() {
        Employee__c empA = makeEmployee('a');
        Employee__c empB = makeEmployee('b');
        Timesheet__c tsA = makeSheet(empA, 'C-A1', 2);
        Timesheet__c tsB = makeSheet(empB, 'C-B1', 2);
        // Bulk insert (one DML) to keep the trigger's SOQL count low.
        Id projId = [SELECT Id FROM Project__c LIMIT 1].Id;
        List<Timesheet_Line_Item__c> newLines = new List<Timesheet_Line_Item__c>();
        for (Timesheet__c sheet : new List<Timesheet__c>{ tsA, tsB }) {
            for (Integer d = 0; d < 2; d++) {
                newLines.add(new Timesheet_Line_Item__c(
                    Timesheet__c = sheet.Id, Project__c = projId, Activity__c = 'Testing',
                    Date__c = sheet.Start_Date__c.addDays(d), Duration__c = 8, Type__c = 'Attendance',
                    Line_Item_Status__c = 'New', Billable__c = 'Yes'
                ));
            }
        }
        insert newLines;
        submitSheets(new List<Timesheet__c>{ tsA, tsB });
        Boolean partial = [SELECT Is_Partial_Allowed__c FROM Timesheet__c WHERE Id = :tsA.Id].Is_Partial_Allowed__c == true;
        List<Timesheet_Line_Item__c> items = linesOf(new Set<Id>{ tsA.Id, tsB.Id });
        List<Id> approveIds = new List<Id>{ items[0].Id, items[1].Id, items[2].Id };   // A, A, B
        List<Id> rejectIds = new List<Id>{ items[3].Id };                                // B

        System.runAs(getManagerUser()) {
            TimesheetNotifier.reset();
            Test.startTest(); // fresh governor limits after the test data setup
            System.assertEquals('Success', TimesheetApprovalController.approveLineItems(approveIds));
            System.assertEquals(partial ? 2 : 0, TimesheetNotifier.sentCount, 'Bulk approve: one combined notification per employee');

            TimesheetNotifier.reset();
            System.assertEquals('Success', TimesheetApprovalController.rejectLineItemsWithNotes(rejectIds, 'Missing details'));
            System.assertEquals(partial ? 1 : 0, TimesheetNotifier.sentCount, 'Single entry rejection: one notification');
            Test.stopTest();
        }
    }

    // Trigger-only path (no controller): several timesheets rejected in one update, one notification each.
    @isTest
    static void triggerRejectionOfTwoEmployeesSendsOneEach() {
        Timesheet__c a1 = makeSheet(makeEmployee('a'), 'T-A1', 2);
        Timesheet__c b1 = makeSheet(makeEmployee('b'), 'T-B1', 2);
        makeLine(a1, 0);
        makeLine(b1, 0);
        submitSheets(new List<Timesheet__c>{ a1, b1 });
        List<Timesheet__c> sheets = [SELECT Id, Status__c FROM Timesheet__c WHERE Id IN (:a1.Id, :b1.Id)];

        TimesheetNotifier.reset();
        for (Timesheet__c ts : sheets) {
            ts.Status__c = 'New';
        }
        update sheets;
        System.assertEquals(2, TimesheetNotifier.sentCount, 'Trigger path: one rejection notification per timesheet/employee');
    }
}
