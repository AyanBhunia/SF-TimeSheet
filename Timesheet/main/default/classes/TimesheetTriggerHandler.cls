public with sharing class TimesheetTriggerHandler extends TriggerHandler {

     @TestVisible private static Boolean isCascading = false;


    protected override void beforeInsert() {
        beforeInsert((List<Timesheet__c>)Trigger.new);
    }
    protected override void beforeUpdate() {
        beforeUpdate((List<Timesheet__c>)Trigger.new, (Map<Id, Timesheet__c>)Trigger.oldMap);
    }
    protected override void afterInsert() {
        afterInsert((List<Timesheet__c>)Trigger.new);
    }
    protected override void afterUpdate() {
        afterUpdate((List<Timesheet__c>)Trigger.new, (Map<Id, Timesheet__c>)Trigger.oldMap);
    }
    protected override void afterDelete() {
        afterDelete((List<Timesheet__c>)Trigger.old);
    }
    protected override void afterUndelete() {
        afterUndelete((List<Timesheet__c>)Trigger.new);
    }

    public static void beforeInsert(List<Timesheet__c> newTimesheets) {
        populateManagerFromEmployee(newTimesheets, null);
        calculateAccruedHours(newTimesheets, null);
    }

    public static void beforeUpdate(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        populateManagerFromEmployee(newTimesheets, oldMap);
        calculateAccruedHours(newTimesheets, oldMap);
        syncStatusFromLineItems(newTimesheets, oldMap);
    }

    public static void afterInsert(List<Timesheet__c> newTimesheets) {
        updateEmployeeTotals(newTimesheets, null);
    }

    public static void afterUpdate(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        updateEmployeeTotals(newTimesheets, oldMap);
        cascadeStatusToLineItems(newTimesheets, oldMap);
    }

    public static void afterDelete(List<Timesheet__c> oldTimesheets) {
        updateEmployeeTotals(oldTimesheets, null);
    }

    public static void afterUndelete(List<Timesheet__c> newTimesheets) {
        updateEmployeeTotals(newTimesheets, null);
    }

    /**
     * @description Copies the Employee's manager onto the timesheet when the timesheet has none,
     *              or when the timesheet is moved to a different Employee. The approval screen finds
     *              timesheets by Manager__c, so a blank manager hides the timesheet from approvers.
     */
    public static void populateManagerFromEmployee(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        List<Timesheet__c> toFill = new List<Timesheet__c>();
        Set<Id> employeeIds = new Set<Id>();
        for (Timesheet__c ts : newTimesheets) {
            if (ts.Employee__c == null) {
                continue;
            }
            Boolean employeeChanged = oldMap != null && oldMap.get(ts.Id).Employee__c != ts.Employee__c;
            if (ts.Manager__c == null || employeeChanged) {
                toFill.add(ts);
                employeeIds.add(ts.Employee__c);
            }
        }
        if (toFill.isEmpty()) {
            return;
        }

        Map<Id, Employee__c> employees = new Map<Id, Employee__c>([
            SELECT Id, Manager__c FROM Employee__c WHERE Id IN :employeeIds
        ]);
        for (Timesheet__c ts : toFill) {
            Employee__c emp = employees.get(ts.Employee__c);
            if (emp != null && emp.Manager__c != null) {
                ts.Manager__c = emp.Manager__c;
            }
        }
    }

    /**
     * @description Timesheet__c is Private and Employee__c is a Lookup, so a timesheet someone else creates
     *              (e.g. HR) is hidden from its employee. After insert, and when Employee__c changes, the
     *              employee's user gets an Edit share (sharing reason Employee__c); the owner stays as is.
     *              Edit (not Read) because the employee's grid saves line items through with-sharing Apex,
     *              which needs Edit on the parent, the same access an owned timesheet gives. Object
     *              permissions still decide what the user can do in the standard UI.
     *              A share that can't be made (user is the owner, or inactive) is skipped.
     */
    public static void shareWithEmployee(List<Timesheet__c> timesheets, Map<Id, Timesheet__c> oldMap) {
        List<Timesheet__c> toShare = new List<Timesheet__c>();
        Set<Id> employeeIds = new Set<Id>();
        Set<Id> changed = new Set<Id>();
        for (Timesheet__c ts : timesheets) {
            Timesheet__c old = oldMap == null ? null : oldMap.get(ts.Id);
            if (old != null && old.Employee__c == ts.Employee__c) {
                continue;
            }
            if (old != null && old.Employee__c != null) {
                changed.add(ts.Id);
            }
            if (ts.Employee__c != null) {
                toShare.add(ts);
                employeeIds.add(ts.Employee__c);
            }
        }
        if (toShare.isEmpty() && changed.isEmpty()) {
            return;
        }
        new EmployeeShareWriter().write(toShare, employeeIds, changed);
    }

    // Shares are written in system mode: the creator may not own the timesheet or see the Employee.
    private without sharing class EmployeeShareWriter {
        public void write(List<Timesheet__c> toShare, Set<Id> employeeIds, Set<Id> changed) {
            if (!changed.isEmpty()) {
                delete [
                    SELECT Id FROM Timesheet__Share
                    WHERE ParentId IN :changed AND RowCause = :Schema.Timesheet__Share.RowCause.Employee__c
                ];
            }
            if (toShare.isEmpty()) {
                return;
            }
            Map<Id, Employee__c> employees = new Map<Id, Employee__c>([
                SELECT Id, User__c FROM Employee__c WHERE Id IN :employeeIds
            ]);
            List<Timesheet__Share> shares = new List<Timesheet__Share>();
            for (Timesheet__c ts : toShare) {
                Employee__c emp = employees.get(ts.Employee__c);
                if (emp == null || emp.User__c == null || emp.User__c == ts.OwnerId) {
                    continue;
                }
                shares.add(new Timesheet__Share(
                    ParentId = ts.Id,
                    UserOrGroupId = emp.User__c,
                    AccessLevel = 'Edit',
                    RowCause = Schema.Timesheet__Share.RowCause.Employee__c
                ));
            }
            if (!shares.isEmpty()) {
                Database.insert(shares, false);
            }
        }
    }

    private static void calculateAccruedHours(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        AccrualCalculationService.calculateTimesheetAccruals(newTimesheets);
    }

    private static Boolean isAccrualEligible(Timesheet__c ts) {
        if (ts == null) return false;
        return ts.Status__c == 'Approved';
    }

    private static void updateEmployeeTotals(List<Timesheet__c> timesheets, Map<Id, Timesheet__c> oldMap) {
        Set<Id> empIdsToUpdate = new Set<Id>();

        for (Timesheet__c ts : timesheets) {
            boolean isRelevantChange = false;
            
            if (Trigger.isInsert || Trigger.isUndelete) {
                if (isAccrualEligible(ts)) {
                    isRelevantChange = true;
                }
            } else if (Trigger.isUpdate) {
                Timesheet__c oldTs = oldMap.get(ts.Id);
                
                boolean statusChanged = (ts.Status__c != oldTs.Status__c) && 
                                        (isAccrualEligible(ts) || isAccrualEligible(oldTs));
                
                boolean absenceChanged = (ts.Absence_Hours__c != oldTs.Absence_Hours__c) &&
                                         (isAccrualEligible(ts));

                if (statusChanged || absenceChanged) {
                    isRelevantChange = true;
                }
            } else if (Trigger.isDelete) {
                if (isAccrualEligible(ts)) {
                    isRelevantChange = true;
                }
            }
            
            if (isRelevantChange && ts.Employee__c != null) {
                empIdsToUpdate.add(ts.Employee__c);
            }
        }

        if (!empIdsToUpdate.isEmpty()) {
            AccrualCalculationService.recalculateEmployeeTotals(empIdsToUpdate);
        }
    }

    public static void cascadeStatusToLineItems(
        List<Timesheet__c> newTimesheets,
        Map<Id, Timesheet__c> oldMap
    ) {
        if (isCascading) {
            return;
        }
        Map<Id, String> timesheetStatusMap = new Map<Id, String>();

        // Collect Timesheets whose status changed
        for (Timesheet__c ts : newTimesheets) {
            Timesheet__c oldTs = oldMap.get(ts.Id);

            if (ts.Status__c != oldTs.Status__c) {
                timesheetStatusMap.put(ts.Id, ts.Status__c);
            }
        }

        if (timesheetStatusMap.isEmpty()) {
            return;
        }

        // Query all related line items in one SOQL
        List<Timesheet_Line_Item__c> lineItems = [
            SELECT Id, Timesheet__c, Line_Item_Status__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c IN :timesheetStatusMap.keySet()
        ];

        List<Timesheet_Line_Item__c> lineItemsToUpdate =
            new List<Timesheet_Line_Item__c>();

        for (Timesheet_Line_Item__c li : lineItems) {
            String timesheetStatus = timesheetStatusMap.get(li.Timesheet__c);

            // Timesheet New → all Line Items New
            if (timesheetStatus == 'New') {
                if (li.Line_Item_Status__c != 'New') {
                    li.Line_Item_Status__c = 'New';
                    lineItemsToUpdate.add(li);
                }
            }

            // Timesheet Submitted -> all except Approved become Submitted
            else if (timesheetStatus == 'Submitted') {
                if (li.Line_Item_Status__c != 'Approved' &&
                    li.Line_Item_Status__c != 'Submitted') {
                    li.Line_Item_Status__c = 'Submitted';
                    lineItemsToUpdate.add(li);
                }
            }

            // Timesheet Approved -> all Line Items Approved
            else if (timesheetStatus == 'Approved') {
                if (li.Line_Item_Status__c != 'Approved') {
                    li.Line_Item_Status__c = 'Approved';
                    lineItemsToUpdate.add(li);
                }
            }
        }

        // Single bulk update
        if (!lineItemsToUpdate.isEmpty()) {
            isCascading = true;
            try {
                update lineItemsToUpdate;
            } finally {
                isCascading = false;
            }
        }
    }
    public static void syncStatusFromLineItems(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
Map<Id, Timesheet__c> timesheetsToSync = new Map<Id, Timesheet__c>();
        
        for (Timesheet__c ts : newTimesheets) {
            Timesheet__c oldTs = oldMap.get(ts.Id);
            // Only sync if the status was not explicitly modified
            if (ts.Status__c == oldTs.Status__c) {
                timesheetsToSync.put(ts.Id, ts);
            }
        }

        if (timesheetsToSync.isEmpty()) return;

        List<Timesheet_Line_Item__c> allItems = [
            SELECT Id, Timesheet__c, Line_Item_Status__c 
            FROM Timesheet_Line_Item__c 
            WHERE Timesheet__c IN :timesheetsToSync.keySet()
        ];

        Map<Id, Integer> totalCount = new Map<Id, Integer>();
        Map<Id, Integer> newCount = new Map<Id, Integer>();
        Map<Id, Integer> approvedCount = new Map<Id, Integer>();

        for (Timesheet_Line_Item__c li : allItems) {
            if (!totalCount.containsKey(li.Timesheet__c)) {
                totalCount.put(li.Timesheet__c, 0);
                newCount.put(li.Timesheet__c, 0);
                approvedCount.put(li.Timesheet__c, 0);
            }
            totalCount.put(li.Timesheet__c, totalCount.get(li.Timesheet__c) + 1);

            if (li.Line_Item_Status__c == 'New') {
                newCount.put(li.Timesheet__c, newCount.get(li.Timesheet__c) + 1);
            } else if (li.Line_Item_Status__c == 'Approved') {
                approvedCount.put(li.Timesheet__c, approvedCount.get(li.Timesheet__c) + 1);
            }
        }

        for (Timesheet__c ts : timesheetsToSync.values()) {
            if (totalCount.containsKey(ts.Id)) {
                Integer total = totalCount.get(ts.Id);
                Integer newItems = newCount.get(ts.Id);
                Integer approved = approvedCount.get(ts.Id);

                if (total == 0) {
                    continue;
                } else if (newItems == total) {
                    ts.Status__c = 'New';
                } else if (approved == total) {
                    ts.Status__c = 'Approved';
                } else {
                    ts.Status__c = 'Submitted';
                }
            }
        }
    }

    /**
     * @description Sends in-app bell notifications to employees when timesheet status changes (Approved / Rejected).
     *              Submission notifications to managers are triggered exclusively by custom submit (submitTimesheet)
     *              or native Salesforce approval process to prevent duplicate alerts.
     */
    public static void notifyStatusChanges(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        if (newTimesheets == null || oldMap == null) {
            return;
        }
        Set<Id> approvedIds = new Set<Id>();
        Set<Id> rejectedIds = new Set<Id>();

        for (Timesheet__c ts : newTimesheets) {
            Timesheet__c oldTs = oldMap.get(ts.Id);
            if (oldTs == null) {
                continue;
            }
            if (ts.Status__c != oldTs.Status__c) {
                if (ts.Status__c == 'Approved') {
                    approvedIds.add(ts.Id);
                } else if (ts.Status__c == 'New' && oldTs.Status__c == 'Submitted') {
                    rejectedIds.add(ts.Id);
                }
            }
        }

        if (!approvedIds.isEmpty()) {
            TimesheetNotifier.decided(approvedIds, 'Approved', null);
        }
        if (!rejectedIds.isEmpty()) {
            Map<Id, String> notesByTs = getLatestRejectionNotes(rejectedIds);
            for (Id tsId : rejectedIds) {
                TimesheetNotifier.decided(new Set<Id>{ tsId }, 'Rejected', notesByTs.get(tsId));
            }
        }
    }

    private static Map<Id, String> getLatestRejectionNotes(Set<Id> tsIds) {
        Map<Id, String> notes = new Map<Id, String>();
        for (Timesheet_Line_Item__c li : [
            SELECT Timesheet__c, Rejection_Notes__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c IN :tsIds AND Rejection_Notes__c != null
            ORDER BY LastModifiedDate DESC
        ]) {
            if (!notes.containsKey(li.Timesheet__c)) {
                notes.put(li.Timesheet__c, li.Rejection_Notes__c);
            }
        }
        return notes;
    }
}