
public with sharing class TimesheetLineItemTriggerHandler extends TriggerHandler {

    // Timesheets whose manager TimesheetApprovalController has verified for the action in progress.
    public static Set<Id> authorizedTimesheetIds = new Set<Id>();

    private static String errorMessage = 'You do not have access, Please contact system admin';

    protected override void beforeInsert() {
        // Approved timesheet: its line items are locked (Partial Submit on or off).
        validateLockedLines((List<Timesheet_Line_Item__c>)Trigger.new, null, false);
        validateLineStatus((List<Timesheet_Line_Item__c>)Trigger.new, null);
        beforeInsert((List<Timesheet_Line_Item__c>)Trigger.new);

        // A new line has no rejection to carry: a reason can only be written by an authorised manager
        // rejection (see the update rule below), never when a line is created.
        for (Timesheet_Line_Item__c item : (List<Timesheet_Line_Item__c>)Trigger.new) {
            if (String.isNotBlank(item.Rejection_Notes__c) && !authorizedTimesheetIds.contains(item.Timesheet__c)) {
                item.addError('A rejection reason can only be written by the manager when rejecting the line item.');
            }
        }
    }

    protected override void beforeUpdate() {
        validateLockedLines((List<Timesheet_Line_Item__c>)Trigger.new, (Map<Id, Timesheet_Line_Item__c>)Trigger.oldMap, false);
        validateLineStatus((List<Timesheet_Line_Item__c>)Trigger.new, (Map<Id, Timesheet_Line_Item__c>)Trigger.oldMap);
        validateAbsenceBalance((List<Timesheet_Line_Item__c>)Trigger.new, (Map<Id, Timesheet_Line_Item__c>)Trigger.oldMap);
        beforeUpdate((List<Timesheet_Line_Item__c>)Trigger.new);

        // Rejection reason protection. A reason can only change through an authorised manager action:
        //  - approval (status to Approved) always leaves the line without a reason;
        //  - rejection (Submitted to New) may write a non-blank reason, which replaces the old one;
        //  - anything else (employee, HR/Admin, API, Data Loader, other automation) that adds, edits or
        //    clears a reason is refused. Resubmission and unrelated edits do not touch the reason.
        // Authorisation is the set above, filled by TimesheetApprovalController only after its manager
        // check succeeded and only with the timesheets that were checked; a status change alone proves
        // nothing. In memory only: no SOQL or DML.
        Map<Id, Timesheet_Line_Item__c> oldMap = (Map<Id, Timesheet_Line_Item__c>)Trigger.oldMap;
        for (Timesheet_Line_Item__c item : (List<Timesheet_Line_Item__c>)Trigger.new) {
            Timesheet_Line_Item__c oldItem = oldMap.get(item.Id);
            Boolean authorized = authorizedTimesheetIds.contains(item.Timesheet__c);
            if (authorized && item.Line_Item_Status__c == 'Approved' && oldItem.Line_Item_Status__c != 'Approved') {
                item.Rejection_Notes__c = null;
            } else if (item.Rejection_Notes__c != oldItem.Rejection_Notes__c
                && !(authorized
                    && item.Line_Item_Status__c == 'New'
                    && oldItem.Line_Item_Status__c == 'Submitted'
                    && String.isNotBlank(item.Rejection_Notes__c))) {
                item.addError('The rejection reason can only be changed by the manager when rejecting or approving the line item.');
            }
        }
    }

    protected override void beforeDelete() {
        validateLockedLines((List<Timesheet_Line_Item__c>)Trigger.old, null, true);
    }

    // ------------------------------------------------------------------ Approved timesheet lock (line items)
    // While the parent Timesheet__c is Approved, its line items cannot be created, deleted or changed (hours, date,
    // project, activity, absence, type, notes, status, timer state, or moved to another timesheet). Runs in this
    // trigger, so it covers the UI, every Apex entry point, flows, the API and Data Loader. The parent half
    // (employee and week dates) and the state shared by both halves are in TimesheetTriggerHandler.

    @TestVisible
    private static final String LOCK_LINE_MESSAGE =
        'This timesheet is Approved and locked. Its line items, hours, projects, notes and timers cannot be changed.';

    // Fields of a line item that make up the approved data. Derived fields are not listed.
    private static final List<String> LOCKED_LINE_FIELDS = new List<String>{
        'Timesheet__c', 'Date__c', 'Duration__c', 'Project__c', 'Activity__c', 'Description__c', 'Type__c',
        'Absence_Category__c', 'Line_Item_Status__c', 'Timer_Data__c', 'Rejection_Notes__c'
    };

    /** Line item before insert / update / delete. oldMap is null on insert; items is Trigger.old on delete. */
    private static void validateLockedLines(List<Timesheet_Line_Item__c> items, Map<Id, Timesheet_Line_Item__c> oldMap, Boolean isDelete) {
        if (TimesheetTriggerHandler.lockSkipped()) {
            return;
        }
        Set<Id> sheetIds = new Set<Id>();
        for (Timesheet_Line_Item__c li : items) {
            Timesheet_Line_Item__c old = oldMap == null ? null : oldMap.get(li.Id);
            if (li.Timesheet__c != null) {
                sheetIds.add(li.Timesheet__c);
            }
            if (old != null && old.Timesheet__c != null) {
                sheetIds.add(old.Timesheet__c);
            }
        }
        sheetIds = TimesheetTriggerHandler.withoutDeleting(sheetIds);
        if (sheetIds.isEmpty()) {
            return;
        }
        Set<Id> approved = new ApprovedReader().approvedAmong(sheetIds);
        if (approved.isEmpty()) {
            return;
        }
        for (Timesheet_Line_Item__c li : items) {
            Timesheet_Line_Item__c old = oldMap == null ? null : oldMap.get(li.Id);
            Boolean inApproved = approved.contains(li.Timesheet__c) || (old != null && approved.contains(old.Timesheet__c));
            if (!inApproved) {
                continue;
            }
            if (old == null || isDelete) {
                li.addError(LOCK_LINE_MESSAGE); // insert or delete
                continue;
            }
            List<String> changed = changedLockedFields(li, old);
            if (changed.isEmpty()) {
                continue;
            }
            // The Approved cascade may bring a Submitted line to Approved while the timesheet trigger runs it.
            if (TimesheetTriggerHandler.cascadingNow() && changed.size() == 1 && changed[0] == 'Line_Item_Status__c') {
                continue;
            }
            li.addError(LOCK_LINE_MESSAGE);
        }
    }

    /**
     * Line item before insert / update: the line Status is never typed by hand. A change is allowed only while the
     * parent cascade runs, under a line permit that names the parent timesheet and that exact status, or by an HR
     * Admin within TimesheetTriggerHandler.hrLineTransitionAllowed. (The Approved lock above runs first and refuses
     * every change to the lines of an Approved timesheet, HR included.) A line is created New or blank.
     */
    private static void validateLineStatus(List<Timesheet_Line_Item__c> items, Map<Id, Timesheet_Line_Item__c> oldMap) {
        if (TimesheetTriggerHandler.statusSkipped()) {
            return;
        }
        Boolean hr = null;
        for (Timesheet_Line_Item__c li : items) {
            if (li.hasErrors()) {
                continue; // already refused (for example by the Approved lock): keep that clearer message
            }
            if (oldMap == null) {
                if (li.Line_Item_Status__c != null && li.Line_Item_Status__c != 'New'
                    && !TimesheetTriggerHandler.linePermitOpen(li.Timesheet__c, li.Line_Item_Status__c)) {
                    li.addError(TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE);
                }
                continue;
            }
            Timesheet_Line_Item__c old = oldMap.get(li.Id);
            String oldStatus = old == null || old.Line_Item_Status__c == null ? 'New' : old.Line_Item_Status__c;
            String newStatus = li.Line_Item_Status__c == null ? 'New' : li.Line_Item_Status__c;
            if (old == null || oldStatus == newStatus
                || TimesheetTriggerHandler.cascadingNow()
                || TimesheetTriggerHandler.linePermitOpen(li.Timesheet__c, newStatus)) {
                continue;
            }
            if (hr == null) {
                hr = TimesheetTriggerHandler.isHrAdmin(true);
            }
            if (!hr || !TimesheetTriggerHandler.hrLineTransitionAllowed(oldStatus, newStatus)) {
                li.addError(TimesheetTriggerHandler.LINE_BLOCKED_MESSAGE);
            }
        }
    }

    // ------------------------------------------------------------------ Absence balance at Submit
    // Only the Absence hours being submitted are checked, never Attendance. A line is "being submitted" when its
    // status goes from New to Submitted; Holiday absences and employees without an accrual setup are skipped;
    // lines already Submitted (not yet approved) are not counted. The hours of every such line are added up per
    // employee across the whole save, so splitting them over several lines or timesheets cannot get past the
    // check. A refusal is an error on the Absence lines: the Submit update is all-or-none, so nothing is saved.
    // Approval never runs this (the status goes to Approved, not Submitted). The cascade of an HR Admin's own parent status edit is exempt.

    @TestVisible
    private static final String ABSENCE_BALANCE_MESSAGE =
        'The employee does not have enough available absence hours to submit this timesheet.';

    private static void validateAbsenceBalance(List<Timesheet_Line_Item__c> items, Map<Id, Timesheet_Line_Item__c> oldMap) {
        List<Timesheet_Line_Item__c> submitting = new List<Timesheet_Line_Item__c>();
        Set<Id> sheetIds = new Set<Id>();
        for (Timesheet_Line_Item__c li : items) {
            Timesheet_Line_Item__c old = oldMap == null ? null : oldMap.get(li.Id);
            if (old == null || li.hasErrors() || li.Timesheet__c == null) {
                continue;
            }
            // Only an HR Admin's own parent status edit (and its cascade) is exempt; any other cascade, such as the
            // one after a checked line submission, is still checked so it cannot be used to get past the balance.
            if (TimesheetTriggerHandler.hrCascadeRunning(li.Timesheet__c)) {
                continue;
            }
            String oldStatus = old.Line_Item_Status__c == null ? 'New' : old.Line_Item_Status__c;
            if (li.Type__c == 'Absence'
                && li.Absence_Category__c != 'Holiday'
                && oldStatus == 'New'
                && li.Line_Item_Status__c == 'Submitted'
                && li.Duration__c != null && li.Duration__c > 0) {
                submitting.add(li);
                sheetIds.add(li.Timesheet__c);
            }
        }
        if (submitting.isEmpty()) {
            return;
        }

        Map<Id, Timesheet__c> sheets = new BalanceReader().sheets(sheetIds);
        // An employee whose accrual inputs changed in a large save is recalculated in the background and flagged until
        // then: refresh those now, so the balance read below is never stale.
        Set<Id> pendingEmployees = new Set<Id>();
        for (Timesheet__c ts : sheets.values()) {
            if (ts.Employee__r != null && ts.Employee__r.Accrual_Recalc_Pending__c == true) {
                pendingEmployees.add(ts.Employee__c);
            }
        }
        if (!pendingEmployees.isEmpty()) {
            EmployeeAccrualRecalculator.refreshNow(pendingEmployees);
            sheets = new BalanceReader().sheets(sheetIds);
        }
        Map<Id, Decimal> requiredByEmployee = new Map<Id, Decimal>();
        Map<Id, Decimal> allowedByEmployee = new Map<Id, Decimal>();
        Map<Id, List<Timesheet_Line_Item__c>> linesByEmployee = new Map<Id, List<Timesheet_Line_Item__c>>();
        Set<Id> creditedSheets = new Set<Id>();

        for (Timesheet_Line_Item__c li : submitting) {
            Timesheet__c ts = sheets.get(li.Timesheet__c);
            if (ts == null || ts.Employee__c == null || ts.Employee__r == null
                || ts.Employee__r.Accrual_Start_Date__c == null
                || ts.Employee__r.Accrual_Divisor__c == null || ts.Employee__r.Accrual_Divisor__c <= 0) {
                continue; // no accrual setup: nothing to validate
            }
            Id empId = ts.Employee__c;
            if (!requiredByEmployee.containsKey(empId)) {
                requiredByEmployee.put(empId, 0);
                allowedByEmployee.put(empId, ts.Employee__r.Total_Absence_Hours_Available__c == null
                    ? 0 : ts.Employee__r.Total_Absence_Hours_Available__c);
                linesByEmployee.put(empId, new List<Timesheet_Line_Item__c>());
            }
            requiredByEmployee.put(empId, requiredByEmployee.get(empId) + li.Duration__c);
            linesByEmployee.get(empId).add(li);
            // This week's billable hours accrue leave, as in the former timesheet rule: credit each timesheet once.
            if (creditedSheets.add(ts.Id) && ts.Billable_Hours__c != null) {
                allowedByEmployee.put(empId, allowedByEmployee.get(empId) + ts.Billable_Hours__c / ts.Employee__r.Accrual_Divisor__c);
            }
        }

        for (Id empId : requiredByEmployee.keySet()) {
            if (requiredByEmployee.get(empId) > allowedByEmployee.get(empId)) {
                for (Timesheet_Line_Item__c li : linesByEmployee.get(empId)) {
                    li.addError(ABSENCE_BALANCE_MESSAGE);
                }
            }
        }
    }

    // System mode on purpose: the check must see the real employee balance whatever the submitter can read.
    private without sharing class BalanceReader {
        public Map<Id, Timesheet__c> sheets(Set<Id> timesheetIds) {
            return new Map<Id, Timesheet__c>([
                SELECT Id, Employee__c, Billable_Hours__c,
                       Employee__r.Accrual_Start_Date__c, Employee__r.Accrual_Divisor__c,
                       Employee__r.Total_Absence_Hours_Available__c, Employee__r.Accrual_Recalc_Pending__c
                FROM Timesheet__c
                WHERE Id IN :timesheetIds
            ]);
        }
    }

    private static List<String> changedLockedFields(SObject now, SObject old) {
        List<String> changed = new List<String>();
        for (String field : LOCKED_LINE_FIELDS) {
            if (now.get(field) != old.get(field)) {
                changed.add(field);
            }
        }
        return changed;
    }

    // System mode on purpose: the lock must see the real status whatever the user can read.
    private without sharing class ApprovedReader {
        public Set<Id> approvedAmong(Set<Id> timesheetIds) {
            return new Map<Id, Timesheet__c>([
                SELECT Id FROM Timesheet__c WHERE Id IN :timesheetIds AND Status__c = 'Approved'
            ]).keySet();
        }
    }

    protected override void afterInsert() {
        updateTimesheetAccruals((List<Timesheet_Line_Item__c>)Trigger.new);
        touchParentTimesheetIfStatusChanged(
            (List<Timesheet_Line_Item__c>)Trigger.new,
            null
        );
    }

    protected override void afterUpdate() {
        updateTimesheetAccruals((List<Timesheet_Line_Item__c>)Trigger.new);
        touchParentTimesheetIfStatusChanged(
            (List<Timesheet_Line_Item__c>)Trigger.new,
            (Map<Id, Timesheet_Line_Item__c>)Trigger.oldMap
        );
    }

    protected override void afterDelete() {
        updateTimesheetAccruals((List<Timesheet_Line_Item__c>)Trigger.old);
    }

    protected override void afterUndelete() {
        updateTimesheetAccruals((List<Timesheet_Line_Item__c>)Trigger.new);
    }

    public static void beforeInsert(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        checkForDuplicateTimesheetLineItem(timesheetLineItems);
        updateEmployeeId(timesheetLineItems);
        updateBillableField(timesheetLineItems);
        LeaveValidator.checkLineItems(timesheetLineItems);
        checkDayTotals(timesheetLineItems);
    }

    public static void beforeUpdate(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        checkForDuplicateTimesheetLineItem(timesheetLineItems);
        updateBillableField(timesheetLineItems);
        LeaveValidator.checkLineItems(timesheetLineItems);
        checkDayTotals(timesheetLineItems);
    }

    /**
     * @description The Duration_Limit_RTF flow only sees rows already saved, so several rows of one employee and day
     *              saved together (the weekly grid saves a whole week at once) can pass one by one and still exceed
     *              the daily maximum. For days with two or more rows in this save, the rows of the save plus the
     *              rows already saved are added up; above the maximum every row of that day is flagged, and the
     *              Duration_Validation rule shows its usual message. A single row per day is left to the flow.
     */
    public static void checkDayTotals(List<Timesheet_Line_Item__c> timesheetLineItems){
        Map<String, List<Timesheet_Line_Item__c>> byDay = new Map<String, List<Timesheet_Line_Item__c>>();

        for(Timesheet_Line_Item__c item : timesheetLineItems){
            if(item.Employee__c == null || item.Date__c == null){
                continue;
            }

            String key = dayKey(item.Employee__c, item.Date__c);

            if(!byDay.containsKey(key)){
                byDay.put(key, new List<Timesheet_Line_Item__c>());
            }

            byDay.get(key).add(item);
        }

        Set<Id> employeeIds = new Set<Id>();
        Set<Date> dates = new Set<Date>();

        for(List<Timesheet_Line_Item__c> rows : byDay.values()){
            if(rows.size() > 1){
                employeeIds.add(rows[0].Employee__c);
                dates.add(rows[0].Date__c);
            }
        }

        if(employeeIds.isEmpty()){
            return;
        }

        Set<Id> savingIds = new Set<Id>();

        for(Timesheet_Line_Item__c item : timesheetLineItems){
            if(item.Id != null){
                savingIds.add(item.Id);
            }
        }

        Map<String, Decimal> saved = new Map<String, Decimal>();

        for(AggregateResult ar : [
            SELECT Employee__c employeeId, Date__c day, SUM(Duration__c) hours
            FROM Timesheet_Line_Item__c
            WHERE Employee__c IN :employeeIds
            AND Date__c IN :dates
            AND Id NOT IN :savingIds
            GROUP BY Employee__c, Date__c
        ]){
            saved.put(
                dayKey((Id) ar.get('employeeId'), (Date) ar.get('day')),
                (Decimal) ar.get('hours')
            );
        }

        Decimal max = LeaveValidator.dailyMax();

        for(String key : byDay.keySet()){
            List<Timesheet_Line_Item__c> rows = byDay.get(key);

            if(rows.size() < 2){
                continue;
            }

            Decimal total = saved.get(key) == null ? 0 : saved.get(key);

            for(Timesheet_Line_Item__c row : rows){
                total += row.Duration__c == null ? 0 : row.Duration__c;
            }

            if(total > max){
                for(Timesheet_Line_Item__c row : rows){
                    row.Hours_Limit_Exceeded__c = true;
                }
            }
        }
    }

    private static String dayKey(Id employeeId, Date day){
        return employeeId + '|' + String.valueOf(day);
    }

    public static void updateTimesheetAccruals(
        List<Timesheet_Line_Item__c> lineItems
    ) {
        if (lineItems == null || lineItems.isEmpty()) {
            return;
        }

        Set<Id> tsIds = new Set<Id>();

        for (Timesheet_Line_Item__c li : lineItems) {
            if (li.Timesheet__c != null) {
                tsIds.add(li.Timesheet__c);
            }
        }

        if (tsIds.isEmpty()) {
            return;
        }

        List<Timesheet__c> timesheets = [
            SELECT Id,
                   Status__c,
                   Employee__c,
                   Accrued_Hours__c
            FROM Timesheet__c
            WHERE Id IN :tsIds
            WITH SECURITY_ENFORCED
        ];

        List<Timesheet__c> eligible = new List<Timesheet__c>();
        Set<Id> empIds = new Set<Id>();

        for (Timesheet__c ts : timesheets) {
            if (AccrualCalculationService.isAccrualEligible(ts)) {
                eligible.add(ts);

                if (ts.Employee__c != null) {
                    empIds.add(ts.Employee__c);
                }
            }
        }

        if (!eligible.isEmpty()) {
            AccrualCalculationService.calculateTimesheetAccruals(eligible);

            new ParentTimesheetWriter().updateRecords(eligible);

            if (!empIds.isEmpty()) {
                AccrualCalculationService.recalculateEmployeeTotals(empIds);
            }
        }
    }

    public static void updateEmployeeId(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        if (
            Timesheet__c.SObjectType.getDescribe().isAccessible()
            && Schema.SObjectType.Timesheet__c.fields.Employee__c.isAccessible()
            && Timesheet_Line_Item__c.SObjectType.getDescribe().isCreateable()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Employee__c.isCreateable()
        ) {
            Set<Id> masterIds = new Set<Id>();

            for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
                if (timesheetLineItem.Timesheet__c != null) {
                    masterIds.add(timesheetLineItem.Timesheet__c);
                }
            }

            if (masterIds.isEmpty()) {
                return;
            }

            Map<Id, Timesheet__c> timesheetMap =
                new Map<Id, Timesheet__c>([
                    SELECT Id,
                           Employee__c
                    FROM Timesheet__c
                    WHERE Id IN :masterIds
                    WITH SECURITY_ENFORCED
                ]);

            if (timesheetMap.size() > 0) {
                for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
                    if (timesheetMap.containsKey(timesheetLineItem.Timesheet__c)) {
                        timesheetLineItem.Employee__c =
                            timesheetMap.get(
                                timesheetLineItem.Timesheet__c
                            ).Employee__c;
                    }
                }
            }
        } else {
            for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
                timesheetLineItem.addError(errorMessage);
            }
        }
    }

    public static void updateBillableField(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        if (
            Project__c.SObjectType.getDescribe().isAccessible()
            && Schema.SObjectType.Project__c.fields.Id.isAccessible()
            && Schema.SObjectType.Project__c.fields.Billable__c.isAccessible()
            && Timesheet_Line_Item__c.SObjectType.getDescribe().isCreateable()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Billable__c.isCreateable()
        ) {
            assignBillableField(timesheetLineItems);
        } else {
            for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
                timesheetLineItem.addError(errorMessage);
            }
        }
    }

    public static void checkForDuplicateTimesheetLineItem(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        if (
            Timesheet_Line_Item__c.SObjectType.getDescribe().isAccessible()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Id.isAccessible()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Project__c.isAccessible()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Date__c.isAccessible()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Activity__c.isAccessible()
            && Schema.SObjectType.Timesheet_Line_Item__c.fields.Timesheet__c.isAccessible()
        ) {
            validateDuplicationforTimesheetLineItem(timesheetLineItems);
        } else {
            for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
                timesheetLineItem.addError(errorMessage);
            }
        }
    }

    private static void assignBillableField(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        List<Timesheet_Line_Item__c> newTimesheetLineItems =
            new List<Timesheet_Line_Item__c>();

        Set<Id> projectIds = new Set<Id>();

        for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
            if (timesheetLineItem.Project__c != null) {
                newTimesheetLineItems.add(timesheetLineItem);
                projectIds.add(timesheetLineItem.Project__c);
            }
        }

        if (projectIds.isEmpty()) {
            return;
        }

        Map<Id, Project__c> projectMap =
            new Map<Id, Project__c>([
                SELECT Id,
                       Billable__c
                FROM Project__c
                WHERE Id IN :projectIds
                WITH SECURITY_ENFORCED
            ]);

        if (projectMap.size() > 0) {
            for (Timesheet_Line_Item__c timesheetLineItem : newTimesheetLineItems) {
                if (projectMap.containsKey(timesheetLineItem.Project__c)) {
                    timesheetLineItem.Billable__c =
                        projectMap.get(timesheetLineItem.Project__c).Billable__c;
                }
            }
        }
    }

    private static void validateDuplicationforTimesheetLineItem(
        List<Timesheet_Line_Item__c> timesheetLineItems
    ) {
        Set<Id> projectIds = new Set<Id>();
        Set<Date> dates = new Set<Date>();
        Set<Id> timesheetIds = new Set<Id>();

        for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
            if (timesheetLineItem.Project__c != null) {
                projectIds.add(timesheetLineItem.Project__c);
            }

            if (timesheetLineItem.Date__c != null) {
                dates.add(timesheetLineItem.Date__c);
            }

            if (timesheetLineItem.Timesheet__c != null) {
                timesheetIds.add(timesheetLineItem.Timesheet__c);
            }
        }

        if (
            projectIds.isEmpty()
            || dates.isEmpty()
            || timesheetIds.isEmpty()
        ) {
            return;
        }

        List<Timesheet_Line_Item__c> existingItems = [
            SELECT Id,
                   Project__c,
                   Date__c,
                   Activity__c,
                   Absence_Category__c,
                   Timesheet__c
            FROM Timesheet_Line_Item__c
            WHERE Project__c IN :projectIds
            AND Date__c IN :dates
            AND Timesheet__c IN :timesheetIds
            WITH SECURITY_ENFORCED
        ];

        for (Timesheet_Line_Item__c timesheetLineItem : timesheetLineItems) {
            for (Timesheet_Line_Item__c existingItem : existingItems) {

                if (
                    timesheetLineItem.Id != existingItem.Id
                    && timesheetLineItem.Date__c == existingItem.Date__c
                    && timesheetLineItem.Project__c == existingItem.Project__c
                    && timesheetLineItem.Timesheet__c == existingItem.Timesheet__c
                    && timesheetLineItem.Activity__c == existingItem.Activity__c
                    && timesheetLineItem.Absence_Category__c == existingItem.Absence_Category__c
                ) {
                    timesheetLineItem.addError(
                        'LineItem with the same project and activity or same absense category already exists for the same date, please update the existing record'
                    );
                }
            }
        }
    }

    public static void touchParentTimesheetIfStatusChanged(
        List<Timesheet_Line_Item__c> newItems,
        Map<Id, Timesheet_Line_Item__c> oldMap
    ) {
        Set<Id> tsIds = new Set<Id>();

        for (Timesheet_Line_Item__c li : newItems) {
            if (li.Timesheet__c == null) {
                continue;
            }

            if (oldMap == null) {
                tsIds.add(li.Timesheet__c);
            } else {
                Timesheet_Line_Item__c oldLi = oldMap.get(li.Id);

                if (
                    oldLi != null
                    && oldLi.Line_Item_Status__c != li.Line_Item_Status__c
                ) {
                    tsIds.add(li.Timesheet__c);
                }
            }
        }

        if (tsIds.isEmpty()) {
            return;
        }

        List<Timesheet__c> parents = [
            SELECT Id,
                   Status__c,
                   Start_Date__c,
                   End_Date__c,
                   Is_Partial_Allowed__c,
                   Met_Weekly_Hours__c
            FROM Timesheet__c
            WHERE Id IN :tsIds
            WITH SECURITY_ENFORCED
        ];

        List<Timesheet_Line_Item__c> allItems = [
            SELECT Id,
                   Timesheet__c,
                   Date__c,
                   Line_Item_Status__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c IN :tsIds
            WITH SECURITY_ENFORCED
        ];

        Map<Id, List<Timesheet_Line_Item__c>> itemsByTimesheet =
            new Map<Id, List<Timesheet_Line_Item__c>>();

        for (Timesheet_Line_Item__c li : allItems) {
            if (!itemsByTimesheet.containsKey(li.Timesheet__c)) {
                itemsByTimesheet.put(
                    li.Timesheet__c,
                    new List<Timesheet_Line_Item__c>()
                );
            }

            itemsByTimesheet.get(li.Timesheet__c).add(li);
        }

        List<Timesheet__c> parentsToUpdate =
            new List<Timesheet__c>();

        // An HR edit of a line of a non-partial timesheet also moves the parent (HR only, never during a manager
        // action, the parent cascade or the status protection being off for other features' tests).
        Boolean hrSync = oldMap != null
            && !TimesheetTriggerHandler.statusSkipped()
            && !TimesheetTriggerHandler.cascadingNow()
            && !TimesheetNotifier.controllerManaged
            && TimesheetTriggerHandler.isHrAdmin(true);

        for (Timesheet__c parent : parents) {

            // The parent of an HR status change is being cascaded onto its lines: the lines must not flip it back.
            if (TimesheetTriggerHandler.hrCascadeRunning(parent.Id)) {
                continue;
            }

            // Preserve existing behaviour for non-partial Timesheets (HR line edits excepted).
            if (parent.Is_Partial_Allowed__c == false && !hrSync) {
                continue;
            }

            List<Timesheet_Line_Item__c> items =
                itemsByTimesheet.get(parent.Id);

            if (items == null || items.isEmpty()) {
                continue;
            }

            // Check only existing line items.
            // No requirement for all seven days to contain entries.
            Boolean allLineItemsApproved = true;
            Integer newItemCount = 0;

            for (Timesheet_Line_Item__c li : items) {
                if (li.Line_Item_Status__c != 'Approved') {
                    allLineItemsApproved = false;
                }

                if (li.Line_Item_Status__c == 'New') {
                    newItemCount++;
                }
            }

            // Approve only when weekly hours are met
            // and all existing line items are Approved.
            // If all line items are New, parent status becomes New.
            // Any other combination becomes Submitted.
            String newStatus;

            if (parent.Met_Weekly_Hours__c == true && allLineItemsApproved) {
                newStatus = 'Approved';
            } else if (newItemCount == items.size()) {
                newStatus = 'New';
            } else {
                newStatus = 'Submitted';
            }

            // A line that is only being inserted (oldMap == null) is New, so it can never reject or reopen
            // anything: it must not lower an Approved or Submitted parent (for example an Absence line added
            // to a Submitted timesheet whose other lines are still New). Lowering happens only through a line
            // status change (manager reject), which takes the other path.
            if (oldMap == null
                && (parent.Status__c == 'Approved'
                    || (parent.Status__c == 'Submitted' && newStatus == 'New'))) {
                continue;
            }

            if (newStatus != parent.Status__c) {
                parentsToUpdate.add(
                    new Timesheet__c(
                        Id = parent.Id,
                        Status__c = newStatus
                    )
                );
            }
        }

        if (!parentsToUpdate.isEmpty()) {
            new ParentTimesheetWriter().updateRecords(parentsToUpdate);
        }
    }

    // Status__c and Accrued_Hours__c on the parent are kept in sync by this trigger, not typed by
    // the user. A manager approving line items has Read-only (View All) on Timesheet__c, and
    // stripInaccessible(UPDATABLE) throws NoAccessException for a user without object Edit, so
    // these derived values are written in system mode. allOrNone=false keeps the old behaviour.
    private without sharing class ParentTimesheetWriter {
        public void updateRecords(List<Timesheet__c> records) {
            // Status protection: this is the line-item sync, so each parent may take exactly the status computed for it.
            // Snapshot first: Id/status pairs grouped by status, so no Id is ever permitted for another record's status.
            Map<String, Set<Id>> byStatus = new Map<String, Set<Id>>();
            for (Timesheet__c ts : records) {
                if (ts.Id == null || !TimesheetTriggerHandler.isPermitStatus(ts.Status__c)) {
                    continue;
                }
                Set<Id> ids = byStatus.get(ts.Status__c);
                if (ids == null) {
                    ids = new Set<Id>();
                    byStatus.put(ts.Status__c, ids);
                }
                ids.add(ts.Id);
            }
            // One handle per status group; every handle that was opened is closed, whatever happens.
            List<TimesheetTriggerHandler.StatusPermit> opened = new List<TimesheetTriggerHandler.StatusPermit>();
            try {
                for (String status : byStatus.keySet()) {
                    opened.add(TimesheetTriggerHandler.openStatusPermit(byStatus.get(status), status));
                }
                Database.update(records, false, AccessLevel.SYSTEM_MODE);
            } finally {
                for (TimesheetTriggerHandler.StatusPermit permit : opened) {
                    permit.close();
                }
            }
        }
    }
}
