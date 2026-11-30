/**
 * Timesheet__c is Private and Employee__c is a Lookup, so a timesheet created by HR is shared with its
 * employee's user (sharing reason Employee__c). These tests check that as real Timesheet_User users.
 */
@isTest
private class TimesheetEmployeeSharingTest {

    private static final String ADMIN_LAST_NAME = 'TsShareAdmin';
    private static final String EMP_ONE_LAST_NAME = 'TsShareEmpOne';
    private static final String EMP_TWO_LAST_NAME = 'TsShareEmpTwo';
    private static final String MANAGER_LAST_NAME = 'TsShareMgr';

    @testSetup
    static void setupTestData() {
        User adminUser = newUser('System Administrator', ADMIN_LAST_NAME);
        User empOne = newUser('Standard User', EMP_ONE_LAST_NAME);
        User empTwo = newUser('Standard User', EMP_TWO_LAST_NAME);
        User manager = newUser('Standard User', MANAGER_LAST_NAME);
        insert new List<User>{ adminUser, empOne, empTwo, manager };

        Map<String, Id> permSets = new Map<String, Id>();
        for (PermissionSet ps : [
            SELECT Id, Name FROM PermissionSet
            WHERE Name IN ('Timesheet_HR_Admin', 'Timesheet_User', 'TimeSheet_Manager')
        ]) {
            permSets.put(ps.Name, ps.Id);
        }
        insert new List<PermissionSetAssignment>{
            new PermissionSetAssignment(AssigneeId = adminUser.Id, PermissionSetId = permSets.get('Timesheet_HR_Admin')),
            new PermissionSetAssignment(AssigneeId = empOne.Id, PermissionSetId = permSets.get('Timesheet_User')),
            new PermissionSetAssignment(AssigneeId = empTwo.Id, PermissionSetId = permSets.get('Timesheet_User')),
            new PermissionSetAssignment(AssigneeId = manager.Id, PermissionSetId = permSets.get('TimeSheet_Manager'))
        };

        System.runAs(adminUser) {
            insert new List<Employee__c>{
                newEmployee('One', empOne.Id, manager.Id),
                newEmployee('Two', empTwo.Id, manager.Id)
            };
        }
    }

    @isTest
    static void timesheetCreatedByHrIsVisibleToItsEmployee() {
        Employee__c emp = employeeOf(EMP_ONE_LAST_NAME);
        Timesheet__c ts;
        System.runAs(user(ADMIN_LAST_NAME)) {
            ts = newTimesheet(emp.Id, 'HR Created');
            Test.startTest();
            insert ts;
            Test.stopTest();
        }

        Timesheet__c saved = [SELECT OwnerId, Manager__c, Employee__r.Manager__c FROM Timesheet__c WHERE Id = :ts.Id];
        Assert.areEqual(user(ADMIN_LAST_NAME).Id, saved.OwnerId, 'HR stays the owner');
        Assert.areEqual(saved.Employee__r.Manager__c, saved.Manager__c, 'Blank manager is taken from the Employee');

        System.runAs(user(EMP_ONE_LAST_NAME)) {
            Assert.areEqual(1, [SELECT COUNT() FROM Timesheet__c WHERE Id = :ts.Id], 'The employee sees the timesheet');
        }
        // Record-level Edit share (what with-sharing Apex needs to save its lines). UserRecordAccess can't show
        // it: it is capped by object permissions, and Timesheet_User has no Edit on Timesheet__c.
        Assert.areEqual(1, [
            SELECT COUNT() FROM Timesheet__Share
            WHERE ParentId = :ts.Id AND UserOrGroupId = :user(EMP_ONE_LAST_NAME).Id AND AccessLevel = 'Edit'
            AND RowCause = :Schema.Timesheet__Share.RowCause.Employee__c
        ], 'The employee gets an Edit share, so its grid can save lines');

        System.runAs(user(EMP_TWO_LAST_NAME)) {
            Assert.areEqual(0, [SELECT COUNT() FROM Timesheet__c WHERE Id = :ts.Id], 'Another employee does not see it');
        }
    }

    @isTest
    static void changingTheEmployeeMovesTheShare() {
        Employee__c one = employeeOf(EMP_ONE_LAST_NAME);
        Employee__c two = employeeOf(EMP_TWO_LAST_NAME);
        Timesheet__c ts;
        System.runAs(user(ADMIN_LAST_NAME)) {
            ts = newTimesheet(one.Id, 'Moved');
            insert ts;

            Test.startTest();
            ts.Employee__c = two.Id;
            update ts;
            Test.stopTest();
        }

        System.runAs(user(EMP_ONE_LAST_NAME)) {
            Assert.areEqual(0, [SELECT COUNT() FROM Timesheet__c WHERE Id = :ts.Id], 'The old employee loses access');
        }
        System.runAs(user(EMP_TWO_LAST_NAME)) {
            Assert.areEqual(1, [SELECT COUNT() FROM Timesheet__c WHERE Id = :ts.Id], 'The new employee gets access');
        }
    }

    @isTest
    static void ownTimesheetNeedsNoExtraShare() {
        Employee__c emp = employeeOf(EMP_ONE_LAST_NAME);
        Timesheet__c ts;
        System.runAs(user(ADMIN_LAST_NAME)) {
            ts = newTimesheet(emp.Id, 'Owned By Employee');
            ts.OwnerId = user(EMP_ONE_LAST_NAME).Id;
            Test.startTest();
            insert ts;
            Test.stopTest();
        }

        Assert.areEqual(0, [
            SELECT COUNT() FROM Timesheet__Share
            WHERE ParentId = :ts.Id AND RowCause = :Schema.Timesheet__Share.RowCause.Employee__c
        ], 'The owner already has full access');
        System.runAs(user(EMP_ONE_LAST_NAME)) {
            Assert.areEqual(1, [SELECT COUNT() FROM Timesheet__c WHERE Id = :ts.Id], 'The owner sees it');
        }
    }

    // ---------------------------------------------------------------- helpers

    private static User user(String lastName) {
        return [SELECT Id FROM User WHERE LastName = :lastName LIMIT 1];
    }

    private static Employee__c employeeOf(String userLastName) {
        return [SELECT Id FROM Employee__c WHERE User__r.LastName = :userLastName LIMIT 1];
    }

    private static Employee__c newEmployee(String suffix, Id userId, Id managerId) {
        return new Employee__c(
            Name = 'Share Employee ' + suffix,
            First_Name__c = 'Share',
            Last_Name__c = 'Employee ' + suffix,
            User__c = userId,
            Email__c = 'share.' + suffix.toLowerCase() + '@example.com',
            Manager__c = managerId,
            Employment_Type__c = 'Full Time'
        );
    }

    private static Timesheet__c newTimesheet(Id employeeId, String name) {
        Date start = System.today().addDays(-14);
        return new Timesheet__c(
            Name = name,
            Employee__c = employeeId,
            Start_Date__c = start,
            End_Date__c = start.addDays(6),
            Status__c = 'New'
        );
    }

    private static User newUser(String profileName, String lastName) {
        Profile p = [SELECT Id FROM Profile WHERE Name = :profileName LIMIT 1];
        String uniq = lastName + Datetime.now().getTime() + Crypto.getRandomInteger();
        return new User(
            ProfileId = p.Id,
            LastName = lastName,
            FirstName = 'Test',
            Email = 'ts.share@example.com',
            Username = uniq.replace('-', '') + '@tsshare.test',
            Alias = lastName.left(8),
            TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US',
            EmailEncodingKey = 'UTF-8',
            LanguageLocaleKey = 'en_US'
        );
    }
}
