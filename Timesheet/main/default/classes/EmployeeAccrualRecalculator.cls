/**
 * @description Keeps an employee's stored accrual totals (Total_Accrued_Hours__c, Total_Absence_Hours__c; the
 * available balance is their formula) in step with the manual fields they are built from: Extra_Accrued_Hours__c,
 * Extra_Absence_Hours__c and Accrual_Start_Date__c. The calculation itself stays in
 * AccrualCalculationService.recalculateEmployeeTotals; this class only decides how to run it.
 *
 *  - Normal case (one or a few employees): run it in the same transaction, so the balance is right when the save
 *    returns.
 *  - Large case (many employees, many approved timesheets, or a transaction already close to a governor limit):
 *    flag the employees (Accrual_Recalc_Pending__c) and let EmployeeAccrualRecalcBatch do it. Absence validation at
 *    Submit refreshes a flagged employee first (refreshNow), so it never reads a stale balance.
 *  - Accrual start date cleared: accrual is not tracked for the employee any more, so both totals are reset to 0 (the
 *    value of an employee that never had accrual set up). The service ignores employees without a start date.
 * Totals are assigned, never added to, so running this twice gives the same result (no double counting).
 */
public without sharing class EmployeeAccrualRecalculator {

    /** Most approved-timesheet rows one inline recalculation may load (heap and the 50,000 row limit share the rest). */
    @TestVisible private static Integer inlineRowBudget = 5000;
    /** Employees per batch scope: each is recalculated on its own, so one scope stays far below every limit. */
    public static final Integer BATCH_SCOPE = 5;

    @TestVisible private static Integer inlineRuns = 0;
    @TestVisible private static Integer pendingRuns = 0;

    /** Entry point from the Employee trigger: Ids of employees whose manual accrual inputs changed. */
    public static void recalculate(Map<Id, Date> startDateByEmployee) {
        if (startDateByEmployee == null || startDateByEmployee.isEmpty()) {
            return;
        }
        if (fitsInline(startDateByEmployee)) {
            inlineRuns++;
            refreshNow(startDateByEmployee.keySet());
        } else {
            pendingRuns++;
            markPending(startDateByEmployee.keySet());
        }
    }

    /**
     * Can these employees be recalculated here? Looks at what is left of the governor limits and counts the approved
     * timesheets the service would load (a COUNT stopped at the budget, so the check itself stays cheap).
     */
    @TestVisible
    private static Boolean fitsInline(Map<Id, Date> startDateByEmployee) {
        Integer employees = startDateByEmployee.size();
        if (Limits.getLimitQueries() - Limits.getQueries() < 25
            || Limits.getLimitDmlStatements() - Limits.getDmlStatements() < 5
            || Limits.getLimitDmlRows() - Limits.getDmlRows() < employees * 2 + 50
            || Limits.getLimitQueryRows() - Limits.getQueryRows() < 2 * inlineRowBudget + 500
            || Limits.getCpuTime() > Limits.getLimitCpuTime() / 2
            || Limits.getHeapSize() > Limits.getLimitHeapSize() / 2) {
            return false;
        }
        Set<Id> tracked = new Set<Id>();
        Date earliest = null;
        for (Id empId : startDateByEmployee.keySet()) {
            Date start = startDateByEmployee.get(empId);
            if (start != null) {
                tracked.add(empId);
                if (earliest == null || start < earliest) {
                    earliest = start;
                }
            }
        }
        if (tracked.isEmpty()) {
            return true; // only resets: no timesheet is read
        }
        Integer cap = inlineRowBudget + 1;
        Integer rows = [
            SELECT COUNT() FROM Timesheet__c
            WHERE Employee__c IN :tracked AND Status__c = 'Approved' AND End_Date__c >= :earliest
            LIMIT :cap
        ];
        return rows <= inlineRowBudget;
    }

    /**
     * Recalculates now, for these employees only, and clears their pending flag. Safe to call for any employee: one
     * without a start date is reset, the others go through the existing service. Callers must have checked fitsInline
     * (or be a single employee, as Submit and the batch are).
     */
    public static void refreshNow(Set<Id> empIds) {
        if (empIds == null || empIds.isEmpty()) {
            return;
        }
        Set<Id> tracked = new Set<Id>();
        List<Employee__c> toReset = new List<Employee__c>();
        List<Employee__c> toUnflag = new List<Employee__c>();
        for (Employee__c emp : [
            SELECT Id, Accrual_Start_Date__c, Accrual_Recalc_Pending__c FROM Employee__c WHERE Id IN :empIds
        ]) {
            if (emp.Accrual_Start_Date__c != null && emp.Accrual_Recalc_Pending__c == true) {
                toUnflag.add(new Employee__c(Id = emp.Id, Accrual_Recalc_Pending__c = false));
            }
            if (emp.Accrual_Start_Date__c == null) {
                toReset.add(new Employee__c(Id = emp.Id, Total_Accrued_Hours__c = 0, Total_Absence_Hours__c = 0,
                    Accrual_Recalc_Pending__c = false));
            } else {
                tracked.add(emp.Id);
            }
        }
        if (!tracked.isEmpty()) {
            AccrualCalculationService.recalculateEmployeeTotals(tracked);
        }
        if (!toReset.isEmpty()) {
            Database.update(toReset, false);
        }
        if (!toUnflag.isEmpty()) {
            Database.update(toUnflag, false);
        }
    }

    /** Flags the employees and starts one background job that works through every flagged employee. */
    public static void markPending(Set<Id> empIds) {
        List<Employee__c> flagged = new List<Employee__c>();
        for (Id empId : empIds) {
            flagged.add(new Employee__c(Id = empId, Accrual_Recalc_Pending__c = true));
        }
        Database.update(flagged, false);
        try {
            Database.executeBatch(new EmployeeAccrualRecalcBatch(), BATCH_SCOPE);
        } catch (Exception e) {
            // Not allowed from this context (for example inside another batch): the flag stays set and Submit
            // refreshes a flagged employee before it reads the balance, so nothing stale is ever used.
            System.debug(LoggingLevel.WARN, 'Accrual recalculation batch not started: ' + e.getMessage());
        }
    }

}
