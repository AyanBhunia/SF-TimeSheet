/**
 * Tests for the automatic recalculation of an employee's accrual totals when Extra Accrued Hours, Extra Absence Hours
 * or Accrual Start Date change (EmployeeTriggerHandler.refreshAccrualTotals, EmployeeAccrualRecalculator,
 * EmployeeAccrualRecalcBatch). The calculation itself (AccrualCalculationService) is covered by its own tests; here
 * the results are compared with it.
 */
@isTest
private class EmployeeAccrualRecalcTest {

    private static User hrAdmin;

    private static User makeUser(String last, Id profileId, String key) {
        return new User(Email = key + '@testmail.com', ProfileId = profileId, Username = key + '@testmail.com',
            Alias = key.right(8), CommunityNickname = key, TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US', EmailEncodingKey = 'ISO-8859-1', LanguageLocaleKey = 'en_US',
            FirstName = 'Accrual', LastName = last);
    }

    /** n employees (one user each) created by an HR Admin, accrual set up when withStart. */
    private static List<Employee__c> setup(Integer n, Boolean withStart) {
        Profile sysAdmin = [SELECT Id FROM Profile WHERE Name = 'System Administrator' LIMIT 1];
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        String stamp = String.valueOf(Math.abs(Crypto.getRandomLong()));
        hrAdmin = makeUser('AccrualHr', sysAdmin.Id, 'acch' + stamp);
        List<User> users = new List<User>();
        for (Integer i = 0; i < n; i++) {
            users.add(makeUser('AccrualEmp' + i, std.Id, 'acce' + i + stamp));
        }
        PermissionSet ps = [SELECT Id FROM PermissionSet WHERE Name = 'Timesheet_HR_Admin' LIMIT 1];
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert hrAdmin;
            insert users;
            insert new PermissionSetAssignment(PermissionSetId = ps.Id, AssigneeId = hrAdmin.Id);
        }
        List<Employee__c> emps = new List<Employee__c>();
        System.runAs(hrAdmin) {
            for (Integer i = 0; i < n; i++) {
                emps.add(new Employee__c(Name = 'AccrualEmp' + i, First_Name__c = 'Accrual', Last_Name__c = 'Emp' + i,
                    User__c = users[i].Id, Email__c = 'accr' + i + stamp + '@testmail.com', Manager__c = hrAdmin.Id,
                    Employment_Type__c = 'Full Time', Accrual_Divisor__c = 9,
                    Accrual_Start_Date__c = withStart ? System.today().addDays(-200) : null));
            }
            insert emps;
        }
        return emps;
    }

    /** The set-up itself runs recalculations (employee insert, timesheet approval): count only what a test does. */
    private static void resetCounters() {
        EmployeeAccrualRecalculator.inlineRuns = 0;
        EmployeeAccrualRecalculator.pendingRuns = 0;
    }

    private static Employee__c reload(Id empId) {
        return [SELECT Id, Extra_Accrued_Hours__c, Extra_Absence_Hours__c, Accrual_Start_Date__c, Total_Accrued_Hours__c,
                       Total_Absence_Hours__c, Total_Absence_Hours_Available__c, Accrual_Recalc_Pending__c
                FROM Employee__c WHERE Id = :empId];
    }

    private static void assertTotals(Id empId, Decimal accrued, Decimal absence, String context) {
        Employee__c e = reload(empId);
        System.assertEquals(accrued, e.Total_Accrued_Hours__c, context + ': Total Accrued Hours');
        System.assertEquals(absence, e.Total_Absence_Hours__c, context + ': Total Absence Hours');
        System.assertEquals(accrued - absence, e.Total_Absence_Hours_Available__c, context + ': available balance');
    }

    /** An Approved timesheet with 18 billable Attendance hours (2 accrued hours) and 4 Absence hours. */
    private static Timesheet__c approvedSheet(Employee__c emp) {
        Timesheet__c ts;
        System.runAs(hrAdmin) {
            Project__c project = new Project__c(Name = 'Accrual Project', Start_Date__c = System.today().addDays(-300),
                End_Date__c = System.today() + 365, Active__c = true, Billable__c = 'Yes');
            insert project;
            Project_Activity__c activity = new Project_Activity__c(Name = 'Testing', Project__c = project.Id);
            insert activity;
            insert new Project_Employee__c(Project__c = project.Id, Employee__c = emp.Id);
            ts = new Timesheet__c(Name = 'Accrual Sheet', Employee__c = emp.Id, Start_Date__c = System.today().addDays(-10),
                End_Date__c = System.today().addDays(-4), Status__c = 'New', Manager__c = hrAdmin.Id);
            insert ts;
            String category = Timesheet_Line_Item__c.Absence_Category__c.getDescribe().getPicklistValues()[0].getValue();
            insert new List<Timesheet_Line_Item__c>{
                new Timesheet_Line_Item__c(Type__c = 'Attendance', Timesheet__c = ts.Id, Date__c = System.today().addDays(-10),
                    Project__c = project.Id, Activity__c = activity.Id, Duration__c = 18, Billable__c = 'Yes',
                    Description__c = 'Work', Line_Item_Status__c = 'New'),
                new Timesheet_Line_Item__c(Type__c = 'Absence', Timesheet__c = ts.Id, Absence_Category__c = category,
                    Date__c = System.today().addDays(-9), Duration__c = 4, Billable__c = 'No', Line_Item_Status__c = 'New')
            };
            ts.Status__c = 'Approved';
            update ts;
        }
        return [SELECT Id, Accrued_Hours__c, Absence_Hours__c FROM Timesheet__c WHERE Id = :ts.Id];
    }

    // 1-3. Extra Accrued Hours 0 -> 82 refreshes the totals and the available balance by itself.
    @isTest static void extraAccruedChangeRecalculatesTotalsAndBalance() {
        Employee__c emp = setup(1, true)[0];
        assertTotals(emp.Id, 0, 0, 'Before');
        resetCounters();

        System.runAs(hrAdmin) {
            Test.startTest();
            emp.Extra_Accrued_Hours__c = 82;
            update emp;
            Test.stopTest();
        }

        assertTotals(emp.Id, 82, 0, 'After 0 -> 82');
        System.assertEquals(false, reload(emp.Id).Accrual_Recalc_Pending__c, 'Done in the same transaction');
        System.assertEquals(1, EmployeeAccrualRecalculator.inlineRuns, 'One recalculation, not recursion');
        System.assertEquals(0, EmployeeAccrualRecalculator.pendingRuns);
    }

    // 4. Several edits in a row, each one refreshes (no guard blocks a repeated update of the same employee).
    @isTest static void repeatedEditsEachRecalculate() {
        Employee__c emp = setup(1, true)[0];
        resetCounters();
        System.runAs(hrAdmin) {
            emp.Extra_Accrued_Hours__c = 82;
            update emp;
            assertTotals(emp.Id, 82, 0, 'First edit');
            emp.Extra_Accrued_Hours__c = 90;
            update emp;
            assertTotals(emp.Id, 90, 0, 'Second edit');
            emp.Extra_Accrued_Hours__c = 10;
            emp.Extra_Absence_Hours__c = 3;
            update emp;
            assertTotals(emp.Id, 10, 3, 'Third edit (both extras)');
        }
        System.assertEquals(3, EmployeeAccrualRecalculator.inlineRuns, 'One run per real change');
    }

    // 5 + 9 + governor counts. Several employees in one save: only the changed ones are recalculated, in bulk.
    @isTest static void bulkUpdateRecalculatesOnlyChangedEmployeesWithoutPerEmployeeQueries() {
        List<Employee__c> emps = setup(6, true);
        System.runAs(hrAdmin) {
            // Seed a marker on employee 5 that only a recalculation would overwrite (totals change only: no recalculation).
            emps[5].Total_Accrued_Hours__c = 7;
            update emps[5];
            assertTotals(emps[5].Id, 7, 0, 'Seeded marker');

            // One changed employee: measure the cost.
            Integer q0 = Limits.getQueries(); Integer d0 = Limits.getDmlStatements();
            emps[0].Extra_Accrued_Hours__c = 82;
            update emps[0];
            Integer oneQueries = Limits.getQueries() - q0; Integer oneDml = Limits.getDmlStatements() - d0;

            // Four changed employees in one save: the cost must not grow per employee.
            List<Employee__c> batch = new List<Employee__c>();
            for (Integer i = 1; i <= 4; i++) {
                emps[i].Extra_Accrued_Hours__c = 10 * i;
                emps[i].Extra_Absence_Hours__c = i;
                batch.add(emps[i]);
            }
            q0 = Limits.getQueries(); d0 = Limits.getDmlStatements();
            update batch;
            Integer fourQueries = Limits.getQueries() - q0; Integer fourDml = Limits.getDmlStatements() - d0;

            System.assert(fourQueries <= oneQueries + 2, 'Queries must not grow per employee: ' + oneQueries + ' vs ' + fourQueries);
            System.assert(fourDml <= oneDml + 1, 'DML statements must not grow per employee: ' + oneDml + ' vs ' + fourDml);
            System.assert(oneQueries <= 30, 'One employee uses ' + oneQueries + ' queries');
        }
        assertTotals(emps[0].Id, 82, 0, 'Employee 0');
        for (Integer i = 1; i <= 4; i++) {
            assertTotals(emps[i].Id, 10 * i, i, 'Employee ' + i);
        }
        assertTotals(emps[5].Id, 7, 0, 'The unchanged employee was not recalculated');
    }

    // 6. A blank Extra Accrued Hours counts as 0.
    @isTest static void blankExtraAccruedHoursCountsAsZero() {
        Employee__c emp = setup(1, true)[0];
        System.runAs(hrAdmin) {
            emp.Extra_Accrued_Hours__c = 82;
            update emp;
            assertTotals(emp.Id, 82, 0, 'With 82');
            emp.Extra_Accrued_Hours__c = null;
            update emp;
        }
        assertTotals(emp.Id, 0, 0, 'Blank Extra Accrued Hours');
    }

    // 7 + 8 + 11. Approved timesheets and their absence hours stay in the totals, and the extras are counted once.
    @isTest static void approvedTimesheetsAreKeptAndExtrasAreNotDoubleCounted() {
        Employee__c emp = setup(1, true)[0];
        Timesheet__c ts = approvedSheet(emp);
        System.assert(ts.Accrued_Hours__c > 0, 'Precondition: the approved timesheet accrued hours');
        System.assertEquals(4, ts.Absence_Hours__c, 'Precondition: absence hours');
        assertTotals(emp.Id, ts.Accrued_Hours__c, 4, 'Approval path (existing behaviour)');

        System.runAs(hrAdmin) {
            emp.Extra_Accrued_Hours__c = 82;
            emp.Extra_Absence_Hours__c = 10;
            update emp;
            assertTotals(emp.Id, 82 + ts.Accrued_Hours__c, 10 + 4, 'After the extras');
            // Saving the same values again, and refreshing again, changes nothing.
            update emp;
            EmployeeAccrualRecalculator.refreshNow(new Set<Id>{ emp.Id });
            EmployeeAccrualRecalculator.refreshNow(new Set<Id>{ emp.Id });
        }
        assertTotals(emp.Id, 82 + ts.Accrued_Hours__c, 14, 'No double counting');
    }

    // 4 (start date). Clearing the start date resets the totals; setting it again recalculates them.
    @isTest static void clearedAndRestoredStartDateKeepTotalsCorrect() {
        Employee__c emp = setup(1, true)[0];
        System.runAs(hrAdmin) {
            emp.Extra_Accrued_Hours__c = 82;
            emp.Extra_Absence_Hours__c = 5;
            update emp;
            assertTotals(emp.Id, 82, 5, 'Accrual on');

            emp.Accrual_Start_Date__c = null;
            update emp;
            assertTotals(emp.Id, 0, 0, 'Start date cleared: accrual is not tracked, totals are reset');

            emp.Accrual_Start_Date__c = System.today().addDays(-100);
            update emp;
            assertTotals(emp.Id, 82, 5, 'Start date set again');
        }
    }

    // A new employee created with accrual set up and extra hours gets its totals at once.
    @isTest static void newEmployeeWithExtraHoursGetsTotals() {
        Profile std = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        List<Employee__c> first = setup(1, true); // creates the HR admin
        User u = makeUser('AccrualNew', std.Id, 'accn' + String.valueOf(Math.abs(Crypto.getRandomLong())));
        System.runAs(new User(Id = UserInfo.getUserId())) { insert u; }
        Employee__c created;
        System.runAs(hrAdmin) {
            created = new Employee__c(Name = 'AccrualNew', First_Name__c = 'Accrual', Last_Name__c = 'New', User__c = u.Id,
                Email__c = 'accnew' + String.valueOf(Math.abs(Crypto.getRandomLong())) + '@testmail.com', Manager__c = hrAdmin.Id,
                Employment_Type__c = 'Full Time', Accrual_Divisor__c = 9, Accrual_Start_Date__c = System.today().addDays(-30),
                Extra_Accrued_Hours__c = 40, Extra_Absence_Hours__c = 6);
            insert created;
        }
        assertTotals(created.Id, 40, 6, 'Insert with extras');
    }

    // Large case: too many rows for the same transaction. The employee is flagged and recalculated by the batch.
    @isTest static void largeChangeIsRecalculatedInTheBackgroundAndFlagged() {
        Employee__c emp = setup(1, true)[0];
        Timesheet__c ts = approvedSheet(emp);
        EmployeeAccrualRecalculator.inlineRowBudget = 0; // any approved timesheet is "too many"
        resetCounters();

        System.runAs(hrAdmin) {
            Test.startTest();
            emp.Extra_Accrued_Hours__c = 82;
            update emp;
            System.assertEquals(true, reload(emp.Id).Accrual_Recalc_Pending__c, 'Flagged until the batch has run');
            System.assertEquals(0, EmployeeAccrualRecalculator.inlineRuns);
            System.assertEquals(1, EmployeeAccrualRecalculator.pendingRuns);
            Test.stopTest();
        }

        assertTotals(emp.Id, 82 + ts.Accrued_Hours__c, 4, 'After the batch');
        System.assertEquals(false, reload(emp.Id).Accrual_Recalc_Pending__c, 'Flag cleared by the batch');
    }

    // 10. The existing accrual batch keeps working and does not change totals that are already right.
    @isTest static void existingAccrualBatchStillWorks() {
        Employee__c emp = setup(1, true)[0];
        Timesheet__c ts = approvedSheet(emp);
        System.runAs(hrAdmin) {
            emp.Extra_Accrued_Hours__c = 5;
            update emp;
            Test.startTest();
            Database.executeBatch(new TimesheetAccrualBatch());
            Test.stopTest();
        }
        assertTotals(emp.Id, 5 + ts.Accrued_Hours__c, 4, 'After the accrual batch');
    }
}
