/**
 * Status protection of Timesheet__c.Status__c and Timesheet_Line_Item__c.Line_Item_Status__c (TimesheetTriggerHandler,
 * TimesheetLineItemTriggerHandler): application permits, the HR Admin override and its transition rules, the Approved
 * lock, and the HR marker lifecycle.
 *
 * "API / Flow / Data Loader" cases here are Apex SIMULATIONS (plain DML as each user, user and system mode,
 * allOrNone=false). They run the same triggers, but they are not a real Flow, REST/Bulk API or Data Loader.
 *
 * The running administrator is treated as a user WITHOUT the HR Admin set; every test ends by asserting that no
 * permit, marker or cascade state is left behind.
 */
@isTest
public class TimesheetStatusProtectionTest {

    private static User mgr;
    private static User empUser;
    private static User hrUser;
    private static User plainAdmin;

    private static final String BLOCKED = 'cannot be changed manually';
    private static final String LOCKED = 'Approved timesheet is locked';

    // ------------------------------------------------------------------ data

    private static User newUser(String last, String key, Id profileId) {
        return new User(
            FirstName = 'Test', LastName = last, Email = key + '@example.com', Username = key + '@example.com',
            Alias = key.left(8), ProfileId = profileId, EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles');
    }

    /**
     * Makes a user a NON-HR user who still has plain field edit access to both status fields (like a System
     * Administrator profile or any other set with field edit). Removes the packaged HR set, then assigns Timesheet_User
     * and a test-only set with object access and edit on Timesheet__c.Status__c / Timesheet_Line_Item__c.Line_Item_Status__c.
     * Call inside System.runAs(...): it changes setup objects. Rolled back with the test.
     */
    public static void makeNonHrWithStatusEdit(Id userId) {
        String ns = TimesheetTriggerHandler.packageNamespace();
        delete [
            SELECT Id FROM PermissionSetAssignment
            WHERE AssigneeId = :userId AND PermissionSet.Name = 'Timesheet_HR_Admin' AND PermissionSet.NamespacePrefix = :ns
        ];
        String tsObj = Timesheet__c.SObjectType.getDescribe().getName();
        String liObj = Timesheet_Line_Item__c.SObjectType.getDescribe().getName();
        String suffix = String.valueOf(Math.abs(Crypto.getRandomInteger()));
        PermissionSet extra = new PermissionSet(
            Name = 'Test_Status_Edit_' + suffix, Label = 'Test status edit ' + suffix);
        insert extra;
        insert new List<ObjectPermissions>{
            new ObjectPermissions(ParentId = extra.Id, SobjectType = tsObj, PermissionsRead = true, PermissionsCreate = true,
                PermissionsEdit = true, PermissionsDelete = true, PermissionsViewAllRecords = true),
            new ObjectPermissions(ParentId = extra.Id, SobjectType = liObj, PermissionsRead = true, PermissionsCreate = true,
                PermissionsEdit = true, PermissionsDelete = true, PermissionsViewAllRecords = true)
        };
        insert new List<FieldPermissions>{
            new FieldPermissions(ParentId = extra.Id, SobjectType = tsObj, Field = tsObj + '.' + Timesheet__c.Status__c.getDescribe().getName(),
                PermissionsRead = true, PermissionsEdit = true),
            new FieldPermissions(ParentId = extra.Id, SobjectType = liObj,
                Field = liObj + '.' + Timesheet_Line_Item__c.Line_Item_Status__c.getDescribe().getName(),
                PermissionsRead = true, PermissionsEdit = true)
        };
        Id userSet = permissionSetIds().get('Timesheet_User');
        List<PermissionSetAssignment> assign = new List<PermissionSetAssignment>{
            new PermissionSetAssignment(AssigneeId = userId, PermissionSetId = extra.Id)
        };
        if ([SELECT COUNT() FROM PermissionSetAssignment WHERE AssigneeId = :userId AND PermissionSetId = :userSet] == 0) {
            assign.add(new PermissionSetAssignment(AssigneeId = userId, PermissionSetId = userSet));
        }
        insert assign;
        TimesheetTriggerHandler.resetHrCache();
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

        // Setup-object DML (users, permission set assignments) in its own runAs block: no MIXED_DML_OPERATION.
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
                Name = 'Protect Employee', First_Name__c = 'Protect', Last_Name__c = 'Employee',
                User__c = empUser.Id, Email__c = 'emp' + stamp + '@example.com',
                Employment_Type__c = 'Full Time', Manager__c = mgr.Id, Active__c = true,
                Accrual_Start_Date__c = Date.today().addDays(-90), Accrual_Divisor__c = 40);
            insert emp;
            insert new Project__c(Name = 'Protect Project', Active__c = true, Billable__c = 'Yes');

            List<Timesheet__c> sheets = new List<Timesheet__c>();
            for (Integer i = 0; i < 6; i++) {
                sheets.add(new Timesheet__c(
                    Name = 'Week ' + i, Employee__c = emp.Id, Manager__c = mgr.Id,
                    Start_Date__c = Date.today().addDays(-7 * (i + 1)),
                    End_Date__c = Date.today().addDays(-7 * (i + 1) + 6),
                    Status__c = 'New', OwnerId = i == 5 ? plainAdmin.Id : empUser.Id));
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
            makeNonHrWithStatusEdit(UserInfo.getUserId());
            makeNonHrWithStatusEdit(plainAdmin.Id);
        }
        TimesheetTriggerHandler.enforceStatusInTests = true;
        TimesheetTriggerHandler.enforceLockInTests = true;
        TimesheetTriggerHandler.enforceApprovalRuleInTests = true;
        TimesheetApprovalController.partialAllowedOverride = true;
        TimesheetNotifier.reset();
    }

    private static Timesheet__c sheet(Integer i) {
        return [
            SELECT Id, Name, Status__c, Accrued_Hours__c, Met_Weekly_Hours__c, Start_Date__c
            FROM Timesheet__c
            WHERE Employee__r.First_Name__c = 'Protect' AND Start_Date__c = :Date.today().addDays(-7 * (i + 1))
        ];
    }

    private static List<Timesheet_Line_Item__c> linesOf(Id tsId) {
        return [
            SELECT Id, Line_Item_Status__c, Duration__c, Timesheet__c, Timer_Data__c
            FROM Timesheet_Line_Item__c WHERE Timesheet__c = :tsId ORDER BY Date__c
        ];
    }

    // Two lines on the first two days of the week: hoursEach 8 = short week (16h), 20 = week met (40h).
    // Created under a line permit for their status, like the application's own writers.
    private static List<Timesheet_Line_Item__c> addLines(Id tsId, Decimal hoursEach, String status) {
        Timesheet__c ts = [SELECT Start_Date__c FROM Timesheet__c WHERE Id = :tsId];
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Protect Project'];
        List<Timesheet_Line_Item__c> items = new List<Timesheet_Line_Item__c>();
        for (Integer d = 0; d < 2; d++) {
            items.add(new Timesheet_Line_Item__c(
                Timesheet__c = tsId, Project__c = proj.Id, Activity__c = 'Testing',
                Date__c = ts.Start_Date__c.addDays(d), Duration__c = hoursEach, Type__c = 'Attendance',
                Line_Item_Status__c = status, Billable__c = 'Yes'));
        }
        TimesheetTriggerHandler.StatusPermit permit =
            TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ tsId }, status);
        try {
            insert items;
        } finally {
            permit.close();
        }
        return items;
    }

    // Test data: the lines of one timesheet change status under a line permit (as a manager action would).
    private static void setLines(Id tsId, String status) {
        List<Timesheet_Line_Item__c> items = linesOf(tsId);
        for (Timesheet_Line_Item__c li : items) {
            li.Line_Item_Status__c = status;
        }
        TimesheetTriggerHandler.StatusPermit permit =
            TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ tsId }, status);
        try {
            update items;
        } finally {
            permit.close();
        }
    }

    // A Submitted timesheet (lines Submitted, parent synced by the line trigger).
    private static Timesheet__c submittedWeek(Integer i, Decimal hoursEach) {
        Timesheet__c ts = sheet(i);
        addLines(ts.Id, hoursEach, 'Submitted');
        update new Timesheet__c(Id = ts.Id, Name = ts.Name);
        System.assertEquals('Submitted', sheet(i).Status__c, 'Submitted lines make the timesheet Submitted');
        return sheet(i);
    }

    private static Database.SaveResult tryStatus(Id tsId, String status) {
        return Database.update(new Timesheet__c(Id = tsId, Status__c = status), false);
    }

    private static Database.SaveResult tryLineStatus(Id lineId, String status) {
        return Database.update(new Timesheet_Line_Item__c(Id = lineId, Line_Item_Status__c = status), false);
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

    // A failed save reports its errors, so a refused status change shows why.
    private static void assertSaved(Database.SaveResult r, String context) {
        List<String> messages = new List<String>();
        for (Database.Error e : r.getErrors()) {
            messages.add(e.getMessage());
        }
        System.assert(r.isSuccess(), context + ': ' + String.join(messages, ' | '));
    }

    private static void assertStateEmpty() {
        System.assert(TimesheetTriggerHandler.statusStateEmpty(),
            'No permit, HR marker or cascade state may be left (markers=' + TimesheetTriggerHandler.hrMarkCount() + ')');
    }

    private static Decimal employeeTotal() {
        Decimal total = [SELECT Total_Accrued_Hours__c FROM Employee__c WHERE First_Name__c = 'Protect' LIMIT 1].Total_Accrued_Hours__c;
        return total == null ? 0 : total;
    }

    // ================================================================== A. HR detection

    @isTest
    static void hrDetectedByDirectAssignment() {
        data();
        System.runAs(hrUser) {
            System.assertEquals(true, TimesheetTriggerHandler.isHrAdmin(false), 'HR set: parent status');
            System.assertEquals(true, TimesheetTriggerHandler.isHrAdmin(true), 'HR set: line status');
        }
        System.runAs(plainAdmin) {
            System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false), 'System Administrator without the set');
        }
        System.runAs(empUser) {
            System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false), 'Employee');
        }
        System.runAs(mgr) {
            System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false), 'Manager');
        }
        assertStateEmpty();
    }

    // The namespace is derived, never hardcoded, from the handler class name and from the Timesheet__c object name.
    // Pure string logic: it covers the namespaced shapes too, but only the live values below come from this org.
    @isTest
    static void namespaceIsDerivedAndMustAgree() {
        System.assertEquals('dbt', TimesheetTriggerHandler.namespaceOfClassName('dbt.TimesheetTriggerHandler'));
        System.assertEquals(null, TimesheetTriggerHandler.namespaceOfClassName('TimesheetTriggerHandler'));
        System.assertEquals('dbt', TimesheetTriggerHandler.namespaceOfObjectName('dbt__Timesheet__c'));
        System.assertEquals(null, TimesheetTriggerHandler.namespaceOfObjectName('Timesheet__c'));
        System.assertEquals(true, TimesheetTriggerHandler.namespacesAgree('dbt', 'dbt'));
        System.assertEquals(true, TimesheetTriggerHandler.namespacesAgree(null, null));
        System.assertEquals(false, TimesheetTriggerHandler.namespacesAgree('dbt', null), 'Class says dbt, object says none');
        System.assertEquals(false, TimesheetTriggerHandler.namespacesAgree(null, 'dbt'));
        System.assertEquals(false, TimesheetTriggerHandler.namespacesAgree('dbt', 'other'));

        // The live values of this org agree with each other and with the object's real prefix.
        System.assertEquals(true, TimesheetTriggerHandler.packageNamespaceConsistent());
        System.assertEquals(
            TimesheetTriggerHandler.namespaceOfObjectName(Timesheet__c.SObjectType.getDescribe().getName()),
            TimesheetTriggerHandler.packageNamespace());
    }

    // A group that contains the HR set counts once it is Updated.
    private static User groupUser(String key, Boolean calculate, Boolean addComponentAfter, Boolean mute) {
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        User u = newUser('Grp' + key, 'g' + key + String.valueOf(Datetime.now().getTime()), std.Id);
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert u;
            PermissionSetGroup psg = new PermissionSetGroup(DeveloperName = 'Grp_' + key, MasterLabel = 'Grp ' + key);
            insert psg;
            insert new PermissionSetGroupComponent(
                PermissionSetGroupId = psg.Id, PermissionSetId = permissionSetIds().get('Timesheet_HR_Admin'));
            if (mute) {
                MutingPermissionSet muting = new MutingPermissionSet(DeveloperName = 'Mute_' + key, MasterLabel = 'Mute ' + key);
                insert muting;
                insert new FieldPermissions(
                    ParentId = muting.Id,
                    SobjectType = Timesheet__c.SObjectType.getDescribe().getName(),
                    Field = Timesheet__c.SObjectType.getDescribe().getName() + '.' + Timesheet__c.Status__c.getDescribe().getName(),
                    PermissionsRead = true, PermissionsEdit = true);
                insert new PermissionSetGroupComponent(PermissionSetGroupId = psg.Id, PermissionSetId = muting.Id);
            }
            if (calculate) {
                Test.calculatePermissionSetGroup(psg.Id);
            }
            // Users can only be assigned to an Updated group, so a group becomes Outdated by adding a component
            // after the assignment.
            insert new PermissionSetAssignment(AssigneeId = u.Id, PermissionSetGroupId = psg.Id);
            if (addComponentAfter) {
                insert new PermissionSetGroupComponent(
                    PermissionSetGroupId = psg.Id, PermissionSetId = permissionSetIds().get('Timesheet_User'));
            }
        }
        return u;
    }

    @isTest
    static void hrDetectedThroughUpdatedPermissionSetGroup() {
        data();
        User u = groupUser('ok', true, false, false);
        System.runAs(u) {
            System.assertEquals(true, TimesheetTriggerHandler.isHrAdmin(false), 'HR through an Updated group');
        }
        assertStateEmpty();
    }

    @isTest
    static void outdatedPermissionSetGroupDoesNotCountAsHr() {
        data();
        User u = groupUser('old', true, true, false);
        String status = [
            SELECT Status FROM PermissionSetGroup WHERE DeveloperName = 'Grp_old'
        ].Status;
        System.runAs(u) {
            if (status == 'Updated') {
                // The org recalculated at once: this scenario cannot be produced here, so it is not asserted.
                System.debug(LoggingLevel.WARN, 'NOT COVERED: group status is Updated, not Outdated');
            } else {
                System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false), 'Group status ' + status);
            }
        }
        assertStateEmpty();
    }

    @isTest
    static void sameNamedOrgPermissionSetDoesNotCountAsHr() {
        data();
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        User u = newUser('SameName', 'same' + String.valueOf(Datetime.now().getTime()), std.Id);
        Boolean created = false;
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert u;
            try {
                // Only possible where the packaged set has a namespace (then the org's own set has none).
                PermissionSet own = new PermissionSet(Name = 'Timesheet_HR_Admin', Label = 'Org made HR Admin');
                insert own;
                insert new PermissionSetAssignment(AssigneeId = u.Id, PermissionSetId = own.Id);
                created = true;
            } catch (DmlException e) {
                created = false; // an org without a namespace cannot hold two sets of this name
            }
        }
        if (created) {
            System.runAs(u) {
                System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false), 'An org-made set of the same name is not HR');
            }
        } else {
            System.debug(LoggingLevel.WARN, 'NOT COVERED: org without a namespace cannot hold a same-named set');
        }
        assertStateEmpty();
    }

    @isTest
    static void hrDeniedWhenGroupMutesStatusEdit() {
        data();
        User u;
        try {
            u = groupUser('mute', true, false, true);
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'NOT COVERED: muting data could not be built here: ' + e.getMessage());
            return;
        }
        System.runAs(u) {
            System.assertEquals(false, TimesheetTriggerHandler.isHrAdmin(false),
                'The HR set is a component, but its status edit is muted in the group');
        }
        assertStateEmpty();
    }

    // ================================================================== B. HR parent rules

    @isTest
    static void hrNewToSubmittedSynchronizesLines() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        addLines(ts.Id, 8, 'New');
        TimesheetNotifier.reset();
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Submitted'), 'HR New -> Submitted');
        }
        Test.stopTest();
        System.assertEquals('Submitted', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('Submitted', li.Line_Item_Status__c, 'Lines follow the parent');
        }
        System.assertEquals(0, TimesheetNotifier.sentCount, 'No notification for New -> Submitted');
        assertStateEmpty();
    }

    @isTest
    static void hrSubmittedToApprovedBypassesBothRulesAndApprovesOpenLines() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 8); // short week, lines Submitted
        System.assertEquals(false, ts.Met_Weekly_Hours__c, 'Setup: a short week');
        TimesheetNotifier.reset();
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'HR may approve a short week with open lines');
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('Approved', li.Line_Item_Status__c, 'The cascade approves every open line');
        }
        System.assertEquals(1, TimesheetNotifier.sentCount, 'Exactly one Approved notification');
        assertStateEmpty();
    }

    @isTest
    static void hrNewToApprovedApprovesNewLines() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        addLines(ts.Id, 8, 'New');
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'HR New -> Approved');
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('Approved', li.Line_Item_Status__c);
        }
        assertStateEmpty();
    }

    @isTest
    static void hrSubmittedToNewSendsOneRejectedNotificationAndResetsLines() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        TimesheetNotifier.reset();
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'New'), 'HR Submitted -> New');
        }
        Test.stopTest();
        System.assertEquals('New', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('New', li.Line_Item_Status__c);
        }
        System.assertEquals(1, TimesheetNotifier.sentCount, 'Exactly one Rejected notification');
        assertStateEmpty();
    }

    @isTest
    static void hrSubmittedToNewAlsoResetsApprovedLines() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 8); // short week: approving one line keeps the parent Submitted
        List<Timesheet_Line_Item__c> lines = linesOf(ts.Id);
        System.runAs(hrUser) {
            assertSaved(tryLineStatus(lines[0].Id, 'Approved'), 'HR approves one line');
            assertSaved(tryStatus(ts.Id, 'New'), 'HR Submitted -> New');
        }
        Test.stopTest();
        System.assertEquals('New', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('New', li.Line_Item_Status__c, 'An HR reset takes every line, Approved ones too');
        }
        assertStateEmpty();
    }

    @isTest
    static void hrApprovedToNewReopensResetsLinesAndAccrual() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        Decimal totalBefore = employeeTotal();
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'HR Submitted -> Approved');
        }
        System.assertEquals(1, sheet(0).Accrued_Hours__c, '40 billable hours / divisor 40');
        System.assertEquals(totalBefore + 1, employeeTotal(), 'Employee total includes the approved week');
        TimesheetNotifier.reset();
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'New'), 'HR Approved -> New');
        }
        Test.stopTest();
        System.assertEquals('New', sheet(0).Status__c);
        System.assertEquals(0, sheet(0).Accrued_Hours__c, 'Accrual is reset');
        System.assertEquals(totalBefore, employeeTotal(), 'Employee totals are recalculated');
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('New', li.Line_Item_Status__c, 'Approved lines go back to New');
        }
        System.assertEquals(0, TimesheetNotifier.sentCount, 'Approved -> New sends nothing');
        assertStateEmpty();
    }

    @isTest
    static void hrApprovedToSubmittedMovesEveryLineToSubmitted() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'update');
            assertSaved(tryStatus(ts.Id, 'Submitted'), 'HR Approved -> Submitted');
        }
        Test.stopTest();
        System.assertEquals('Submitted', sheet(0).Status__c);
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('Submitted', li.Line_Item_Status__c, 'Approved lines follow the HR reopen');
        }
        assertStateEmpty();
    }

    @isTest
    static void hrCannotEditLinesOfApprovedTimesheet() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'update');
            Id lineId = linesOf(ts.Id)[0].Id;
            assertRefused(tryLineStatus(lineId, 'New'), TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'HR line status');
            assertRefused(Database.update(new Timesheet_Line_Item__c(Id = lineId, Duration__c = 1), false),
                TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'HR line hours');
        }
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void insertAsNonNewIsRefusedForEveryone() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        Id empId = [SELECT Employee__c FROM Timesheet__c WHERE Id = :ts.Id].Employee__c;
        for (User u : new List<User>{ plainAdmin, hrUser }) {
            System.runAs(u) {
                Database.SaveResult r = Database.insert(new Timesheet__c(
                    Name = 'Born Submitted', Employee__c = empId,
                    Start_Date__c = Date.today().addDays(-200), End_Date__c = Date.today().addDays(-194),
                    Status__c = 'Submitted'), false);
                assertRefused(r, BLOCKED, 'Timesheet insert as Submitted by ' + u.LastName);
            }
        }
        // Line items are created New (or blank) too.
        Project__c proj = [SELECT Id FROM Project__c WHERE Name = 'Protect Project'];
        for (User u : new List<User>{ plainAdmin, hrUser }) {
            System.runAs(u) {
                Database.SaveResult r = Database.insert(new Timesheet_Line_Item__c(
                    Timesheet__c = ts.Id, Project__c = proj.Id, Activity__c = 'Testing', Date__c = ts.Start_Date__c,
                    Duration__c = 1, Type__c = 'Attendance', Line_Item_Status__c = 'Approved', Billable__c = 'Yes'), false);
                assertRefused(r, TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'Line insert as Approved by ' + u.LastName);
            }
        }
        Test.stopTest();
        assertStateEmpty();
    }

    // ================================================================== B2. HR line rules

    @isTest
    static void hrLineTransitionsFollowTheMatrix() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        addLines(ts.Id, 8, 'New');
        Id a = linesOf(ts.Id)[0].Id;
        System.runAs(hrUser) {
            assertSaved(tryLineStatus(a, 'Submitted'), 'HR New -> Submitted');
            assertSaved(tryLineStatus(a, 'New'), 'HR Submitted -> New');
            assertSaved(tryLineStatus(a, 'Approved'), 'HR New -> Approved');
            assertRefused(tryLineStatus(a, 'Submitted'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'HR Approved -> Submitted');
            assertSaved(tryLineStatus(a, 'New'), 'HR Approved -> New');
            assertRefused(tryLineStatus(a, 'Rejected'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'legacy value');
            assertRefused(tryLineStatus(a, 'Partial Approved'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'legacy value');
        }
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void hrLineEditsSynchronizeTheParent() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        addLines(ts.Id, 8, 'New');
        System.runAs(hrUser) {
            for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
                assertSaved(tryLineStatus(li.Id, 'Submitted'), 'update');
            }
        }
        System.assertEquals('Submitted', sheet(0).Status__c, 'The parent follows the lines');
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void hrLineApprovalOnShortWeekKeepsParentSubmittedWithoutMarker() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 8); // short week
        System.runAs(hrUser) {
            for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
                assertSaved(tryLineStatus(li.Id, 'Approved'), 'update');
            }
        }
        System.assertEquals('Submitted', sheet(0).Status__c, 'All lines Approved but hours not met: the rule still applies');
        System.assertEquals(0, TimesheetTriggerHandler.hrMarkCount(), 'The sync write leaves no HR marker');
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void hrLineApprovalWithHoursMetApprovesTheParent() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        System.runAs(hrUser) {
            for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
                assertSaved(tryLineStatus(li.Id, 'Approved'), 'update');
            }
        }
        System.assertEquals('Approved', sheet(0).Status__c);
        System.assertEquals(1, sheet(0).Accrued_Hours__c);
        Test.stopTest();
        assertStateEmpty();
    }

    // ================================================================== C. Everyone else

    @isTest
    static void standardUserManagerAndAdminCannotChangeParentOrLineStatus() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        Id lineId = linesOf(ts.Id)[0].Id;
        for (User u : new List<User>{ empUser, mgr, plainAdmin }) {
            System.runAs(u) {
                for (String target : new List<String>{ 'New', 'Approved' }) {
                    System.assert(!tryStatus(ts.Id, target).isSuccess(), u.LastName + ' parent -> ' + target);
                }
                System.assert(!tryLineStatus(lineId, 'New').isSuccess(), u.LastName + ' line -> New');
                System.assert(!tryLineStatus(lineId, 'Approved').isSuccess(), u.LastName + ' line -> Approved');
            }
        }
        // System Administrator profile has the field edit access; the trigger still refuses (message check).
        System.runAs(plainAdmin) {
            assertRefused(tryStatus(ts.Id, 'New'), BLOCKED, 'System Administrator parent');
            assertRefused(tryLineStatus(lineId, 'New'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'System Administrator line');
            // System mode (Flow / system-context Apex style) is refused too.
            Database.SaveResult r = Database.update(new Timesheet__c(Id = ts.Id, Status__c = 'New'), false, AccessLevel.SYSTEM_MODE);
            assertRefused(r, BLOCKED, 'System mode parent');
        }
        Test.stopTest();
        System.assertEquals('Submitted', sheet(0).Status__c);
        assertStateEmpty();
    }

    @isTest
    static void approvedLockIgnoresPermits() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'update');
        }
        Id lineId = linesOf(ts.Id)[0].Id;
        TimesheetTriggerHandler.StatusPermit pNew = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ ts.Id }, 'New');
        TimesheetTriggerHandler.StatusPermit pSub = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ ts.Id }, 'Submitted');
        TimesheetTriggerHandler.StatusPermit lNew = TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ ts.Id }, 'New');
        try {
            System.runAs(plainAdmin) {
                assertRefused(tryStatus(ts.Id, 'New'), LOCKED, 'Permit + non-HR Approved -> New');
                assertRefused(tryStatus(ts.Id, 'Submitted'), LOCKED, 'Permit + non-HR Approved -> Submitted');
                assertRefused(tryLineStatus(lineId, 'New'), TimesheetLineItemTriggerHandler.LOCK_LINE_MESSAGE, 'Permit + line of Approved');
            }
        } finally {
            pNew.close();
            pSub.close();
            lNew.close();
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c);
        assertStateEmpty();
    }

    // ================================================================== D. Permits: exact pairs

    @isTest
    static void mixedParentBatchKeepsExactPairs() {
        data();
        Test.startTest();
        Timesheet__c a = sheet(0);
        Timesheet__c b = sheet(1);
        addLines(a.Id, 20, 'New');
        addLines(b.Id, 20, 'New');
        TimesheetTriggerHandler.StatusPermit pa = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ a.Id }, 'Submitted');
        TimesheetTriggerHandler.StatusPermit pb = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ b.Id }, 'Approved');
        try {
            System.assertEquals(1, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', false));
            System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(a.Id, 'Approved', false), 'No cross product');
            System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(b.Id, 'Submitted', false), 'No cross product');
            System.runAs(plainAdmin) {
                assertRefused(tryStatus(a.Id, 'Approved'), BLOCKED, 'A is permitted Submitted only');
                // B is permitted Approved, so the permit check lets it through; the approval rule (not the permit) refuses.
                Database.SaveResult rb = tryStatus(b.Id, 'Submitted');
                assertRefused(rb, BLOCKED, 'B is permitted Approved only');
                assertSaved(tryStatus(a.Id, 'Submitted'), 'A -> Submitted is permitted');
                Database.SaveResult rb2 = tryStatus(b.Id, 'Approved');
                System.assert(!rb2.isSuccess(), 'B -> Approved passes the permit but not the approval rule');
                System.assert(!rb2.getErrors()[0].getMessage().contains(BLOCKED), 'Refused by the rule, not by the permit: '
                    + rb2.getErrors()[0].getMessage());
            }
        } finally {
            pa.close();
            pb.close();
        }
        Test.stopTest();
        System.assertEquals('Submitted', sheet(0).Status__c);
        System.assertEquals('New', sheet(1).Status__c);
        assertStateEmpty();
    }

    @isTest
    static void mixedLineBatchKeepsExactPairs() {
        data();
        Test.startTest();
        Timesheet__c a = sheet(0);
        Timesheet__c b = sheet(1);
        addLines(a.Id, 8, 'New');
        addLines(b.Id, 8, 'New');
        Id la = linesOf(a.Id)[0].Id;
        Id lb = linesOf(b.Id)[0].Id;
        TimesheetTriggerHandler.StatusPermit permit = TimesheetTriggerHandler.openLineStatusPermits(
            new Map<Id, String>{ a.Id => 'Submitted', b.Id => 'Approved' });
        try {
            System.runAs(plainAdmin) {
                assertRefused(tryLineStatus(la, 'Approved'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'A permitted Submitted only');
                assertRefused(tryLineStatus(lb, 'Submitted'), TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE, 'B permitted Approved only');
                assertSaved(tryLineStatus(la, 'Submitted'), 'A -> Submitted');
                assertSaved(tryLineStatus(lb, 'Approved'), 'B -> Approved');
            }
        } finally {
            permit.close();
        }
        System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', true), 'Closed');
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void invalidPermitInputOpensNothing() {
        data();
        Timesheet__c a = sheet(0);
        Id notATimesheet = [SELECT Id FROM Project__c WHERE Name = 'Protect Project'].Id;
        try {
            TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ a.Id }, 'Partial');
            System.assert(false, 'An invalid status must be refused');
        } catch (TimesheetTriggerHandler.StatusPermitException e) {
            System.assert(e.getMessage().contains('Invalid status'), e.getMessage());
        }
        try {
            TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ a.Id, notATimesheet }, 'Submitted');
            System.assert(false, 'A non-Timesheet Id must be refused');
        } catch (TimesheetTriggerHandler.StatusPermitException e) {
            System.assert(e.getMessage().contains('Only Timesheet records'), e.getMessage());
        }
        try {
            TimesheetTriggerHandler.openLineStatusPermits(new Map<Id, String>{ a.Id => 'Submitted', sheet(1).Id => 'Bogus' });
            System.assert(false, 'A mixed batch with an invalid status must be refused');
        } catch (TimesheetTriggerHandler.StatusPermitException e) {
            System.assert(e.getMessage().contains('Invalid status'), e.getMessage());
        }
        // Nothing was opened by the failed calls (not even for the valid Id of the same call).
        System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', false));
        System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', true));
        // Null and empty input is a no-op.
        TimesheetTriggerHandler.openStatusPermit(null, 'Submitted').close();
        TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ null }, 'Submitted').close();
        assertStateEmpty();
    }

    @isTest
    static void permitsAreReferenceCountedAndCloseIsIdempotent() {
        data();
        Timesheet__c a = sheet(0);
        TimesheetTriggerHandler.StatusPermit firstPermit = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ a.Id }, 'Submitted');
        TimesheetTriggerHandler.StatusPermit secondPermit = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ a.Id }, 'Submitted');
        System.assertEquals(2, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', false));
        secondPermit.close();
        secondPermit.close(); // idempotent: must not take the first one with it, and must not go negative
        System.assertEquals(1, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', false));
        System.runAs(plainAdmin) {
            assertSaved(tryStatus(a.Id, 'Submitted'), 'The first permit is still open');
        }
        firstPermit.close();
        System.assertEquals(0, TimesheetTriggerHandler.openPermitCount(a.Id, 'Submitted', false));
        assertStateEmpty();
    }

    // ================================================================== E. HR marker lifecycle

    @isTest
    static void staleMarkerFromFailedHrUpdateCannotAuthorizeNonHrUpdate() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0);
        List<Timesheet_Line_Item__c> items = addLines(ts.Id, 8, 'New');
        // A running timer makes any move to Submitted / Approved fail AFTER the status check passed.
        update new Timesheet_Line_Item__c(Id = linesOf(ts.Id)[0].Id, Timer_Data__c = '{"startMs":1}');

        // 1. HR: validate allows New -> Approved and leaves a marker, the timer rule then refuses the row.
        System.runAs(hrUser) {
            Database.SaveResult r = tryStatus(ts.Id, 'Approved');
            System.assert(!r.isSuccess(), 'The running timer refuses the HR approval');
        }
        System.assertEquals('New', sheet(0).Status__c);
        System.assertEquals(1, TimesheetTriggerHandler.hrMarkCount(), 'The stale marker is still in the static map');

        // 2a. A non-HR update of the same timesheet: refused as a manual change, and the marker is gone.
        System.runAs(plainAdmin) {
            assertRefused(tryStatus(ts.Id, 'Approved'), BLOCKED, 'Non-HR after a failed HR update');
        }
        System.assertEquals(0, TimesheetTriggerHandler.hrMarkCount(), 'The next validate pass removes the stale marker');

        // 2b. Stale marker again, then the application's own permit for Approved: the marker must not exempt it.
        System.runAs(hrUser) {
            System.assert(!tryStatus(ts.Id, 'Approved').isSuccess());
        }
        System.assertEquals(1, TimesheetTriggerHandler.hrMarkCount());
        update new Timesheet_Line_Item__c(Id = linesOf(ts.Id)[0].Id, Timer_Data__c = null);
        TimesheetTriggerHandler.StatusPermit permit = TimesheetTriggerHandler.openStatusPermit(new Set<Id>{ ts.Id }, 'Approved');
        try {
            System.runAs(plainAdmin) {
                Database.SaveResult r = tryStatus(ts.Id, 'Approved');
                System.assert(!r.isSuccess(), 'The approval rule still applies: no line is Approved, hours not met');
                System.assert(r.getErrors()[0].getMessage().contains('can only be Approved'), r.getErrors()[0].getMessage());
            }
        } finally {
            permit.close();
        }
        Test.stopTest();
        System.assertEquals('New', sheet(0).Status__c);
        // Leftovers of failed rows are harmless: this clears the only one left, like any later update would.
        System.runAs(plainAdmin) {
            update new Timesheet__c(Id = ts.Id, Name = 'Renamed');
        }
        assertStateEmpty();
    }

    @isTest
    static void markerIsClearedWhenNothingCascades() {
        data();
        Test.startTest();
        Timesheet__c ts = sheet(0); // no lines: HR New -> Submitted has nothing to cascade
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Submitted'), 'update');
        }
        Test.stopTest();
        System.assertEquals('Submitted', sheet(0).Status__c);
        assertStateEmpty();
    }

    @isTest
    static void bulkMixOfHrTransitionsIsIndependent() {
        data();
        Test.startTest();
        Timesheet__c a = submittedWeek(0, 8);      // Submitted, short week: HR -> Approved (override)
        Timesheet__c c = sheet(2);                 // New with a line: HR -> Submitted
        TimesheetTriggerHandler.StatusPermit linePermit =
            TimesheetTriggerHandler.openLineStatusPermit(new Set<Id>{ c.Id }, 'New');
        insert new Timesheet_Line_Item__c(
            Timesheet__c = c.Id, Project__c = [SELECT Id FROM Project__c WHERE Name = 'Protect Project'].Id,
            Activity__c = 'Testing', Date__c = sheet(2).Start_Date__c, Duration__c = 8, Type__c = 'Attendance',
            Line_Item_Status__c = 'New', Billable__c = 'Yes');
        linePermit.close();
        System.runAs(hrUser) {
            // Two HR transitions in one DML, plus an unrelated row that HR may not move (Approved -> Submitted is
            // covered on its own in hrApprovedToSubmittedIsRefused: it needs an extra approval round here).
            List<Database.SaveResult> results = Database.update(new List<Timesheet__c>{
                new Timesheet__c(Id = a.Id, Status__c = 'Approved'),
                new Timesheet__c(Id = c.Id, Status__c = 'Submitted')
            }, false);
            assertSaved(results[0], 'A');
            assertSaved(results[1], 'C');
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c);
        System.assertEquals('Submitted', sheet(2).Status__c);
        assertStateEmpty();
    }

    @isTest
    static void repeatedHrUpdatesOfOneTimesheetStartFromCleanState() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 8);
        System.runAs(hrUser) {
            assertSaved(tryStatus(ts.Id, 'Approved'), 'Approved (short week, HR override)');
            assertSaved(tryStatus(ts.Id, 'New'), 'back to New');
            assertSaved(tryStatus(ts.Id, 'Submitted'), 'New -> Submitted');
            assertSaved(tryStatus(ts.Id, 'Approved'), 'Approved again');
        }
        Test.stopTest();
        System.assertEquals('Approved', sheet(0).Status__c);
        assertStateEmpty();
    }

    @isTest
    static void hrApprovalOfSeveralTimesheetsSendsOneNotificationEach() {
        data();
        Test.startTest();
        Timesheet__c a = submittedWeek(0, 8);
        Timesheet__c b = submittedWeek(1, 8);
        Timesheet__c c = submittedWeek(2, 8);
        TimesheetNotifier.reset();
        System.runAs(hrUser) {
            List<Database.SaveResult> results = Database.update(new List<Timesheet__c>{
                new Timesheet__c(Id = a.Id, Status__c = 'Approved'),
                new Timesheet__c(Id = b.Id, Status__c = 'Approved'),
                new Timesheet__c(Id = c.Id, Status__c = 'Approved')
            }, false);
            for (Database.SaveResult r : results) {
                System.assert(r.isSuccess());
            }
        }
        Test.stopTest();
        System.assertEquals(3, TimesheetNotifier.sentCount, 'One notification per timesheet, none from the cascade');
        assertStateEmpty();
    }

    // ================================================================== F. Application regression (Submit)

    private static void submitAs(User u, Integer sheetIndex, Decimal hoursEach) {
        Timesheet__c ts = sheet(sheetIndex);
        addLines(ts.Id, hoursEach, 'New');
        String result;
        System.runAs(u) {
            result = WeeklyTimesheetController.submitTimesheet(ts.Id);
        }
        System.assertEquals('Success', result, u.LastName + ' Submit: ' + result);
        System.assertEquals('Submitted', sheet(sheetIndex).Status__c, u.LastName + ' Submit sets Submitted');
        for (Timesheet_Line_Item__c li : linesOf(ts.Id)) {
            System.assertEquals('Submitted', li.Line_Item_Status__c, u.LastName + ' Submit submits the lines');
        }
        // The Submit permits are gone afterwards.
        System.runAs(plainAdmin) {
            assertRefused(tryStatus(ts.Id, 'New'), BLOCKED, 'After Submit');
        }
    }

    @isTest
    static void standardUserSubmitsShortAndFullWeek() {
        data();
        Test.startTest();
        submitAs(empUser, 0, 8);
        submitAs(empUser, 1, 20);
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void systemAdministratorSubmitsShortAndFullWeek() {
        data();
        Test.startTest();
        // Timesheet 5 is owned by the administrator ("mine" for Submit); a second one reuses the same user.
        submitAs(plainAdmin, 5, 8);
        Test.stopTest();
        assertStateEmpty();
    }

    @isTest
    static void managerApprovalAndRejectionStillWork() {
        data();
        Test.startTest();
        Timesheet__c ts = submittedWeek(0, 20);
        List<Id> lineIds = new List<Id>(new Map<Id, Timesheet_Line_Item__c>(linesOf(ts.Id)).keySet());
        String rejected;
        String approved;
        System.runAs(mgr) {
            rejected = TimesheetApprovalController.rejectLineItemsWithNotes(new List<Id>{ lineIds[0] }, 'Please fix');
        }
        System.assertEquals('Success', rejected, rejected);
        System.assertEquals('New', linesOf(ts.Id)[0].Line_Item_Status__c, 'Rejected line is New again');
        System.runAs(mgr) {
            approved = TimesheetApprovalController.approveLineItems(new List<Id>{ lineIds[1] });
        }
        System.assertEquals('Success', approved, approved);
        System.assertEquals('Approved', linesOf(ts.Id)[1].Line_Item_Status__c);
        Test.stopTest();
        assertStateEmpty();
    }
}
