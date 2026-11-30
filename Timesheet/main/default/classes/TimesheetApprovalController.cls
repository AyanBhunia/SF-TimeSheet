public with sharing class TimesheetApprovalController {
    public class TimesheetWrapper {
        @AuraEnabled public String id { get; set; }
        @AuraEnabled public String timesheetId { get; set; }
        @AuraEnabled public String timesheetName { get; set; }
        @AuraEnabled public String employeeId { get; set; }
        @AuraEnabled public String employeeName { get; set; }
        @AuraEnabled public String projectId { get; set; }
        @AuraEnabled public String projectName { get; set; }
        @AuraEnabled public String activityName { get; set; }
        @AuraEnabled public Decimal duration { get; set; }
        @AuraEnabled public String timesheetPeriod { get; set; }
        @AuraEnabled public String timesheetStatus { get; set; }
        @AuraEnabled public Date startDate { get; set; }
        @AuraEnabled public Boolean isPartialAllowed { get; set; }
        @AuraEnabled public List<Timesheet_Line_Item__c> lineItems { get; set; }

        // Initializes the timesheet wrapper.
        public TimesheetWrapper(
            String id,
            String timesheetId,
            String timesheetName,
            String employeeId,
            String employeeName,
            String projectId,
            String projectName,
            String timesheetPeriod,
            String timesheetStatus,
            Date startDate
        ) {
            this.id = id;
            this.timesheetId = timesheetId;
            this.timesheetName = timesheetName;
            this.employeeId = employeeId;
            this.employeeName = employeeName;
            this.projectId = projectId;
            this.projectName = projectName;
            this.timesheetPeriod = timesheetPeriod;
            this.timesheetStatus = timesheetStatus;
            this.startDate = startDate;
            this.duration = 0;
            this.lineItems = new List<Timesheet_Line_Item__c>();
        }
    }

    public class TimesheetDataResponse {
        @AuraEnabled public List<TimesheetWrapper> rows { get; set; }
        @AuraEnabled public List<String> timesheetNames { get; set; }

        // Initializes the timesheet data response.
        public TimesheetDataResponse() {
            this.rows = new List<TimesheetWrapper>();
            this.timesheetNames = new List<String>();
        }
    }

    /**
     * @description Returns the submitted line items the current manager has to approve, with one SOQL query.
     *              Grouping, sorting, filtering and group totals are all done in the LWC
     *              (timesheetApprovalScreen), so no aggregate or grouping work happens here.
     */
    @AuraEnabled
    public static TimesheetDataResponse getTimesheetData(
        String dateRange,
        Date customStartDate,
        Date customEndDate
    ) {
        Date startDate;
        Date endDate;
        if (dateRange == 'Current Week') {
            startDate = Date.today().toStartOfWeek();
            endDate = startDate.addDays(6);
        } else if (dateRange == 'Last Week') {
            startDate = Date.today().toStartOfWeek().addDays(-7);
            endDate = startDate.addDays(6);
        } else if (dateRange == 'Current Month') {
            startDate = Date.today().toStartOfMonth();
            endDate = startDate.addMonths(1).addDays(-1);
        } else if (dateRange == 'Last Month') {
            startDate = Date.today().toStartOfMonth().addMonths(-1);
            endDate = Date.today().toStartOfMonth().addDays(-1);
        } else if (dateRange == 'Custom') {
            startDate = customStartDate;
            endDate = customEndDate;
        }
        Boolean hasRange = startDate != null && endDate != null;
        String dateFilter = hasRange ? 'AND Date__c >= :startDate AND Date__c <= :endDate ' : '';

        String userId = UserInfo.getUserId();
        String query =
            'SELECT Id, Name, Employee__c, Employee__r.Name, Start_Date__c, End_Date__c, Status__c, ' +
            'Is_Partial_Allowed__c, Total_Hours__c, ' +
            '(SELECT Id, Date__c, Duration__c, Project__c, Project__r.Name, ' +
            'Type__c, Description__c, Billable__c, Line_Item_Status__c, ' +
            'Rejection_Notes__c, Activity__c, Absence_Category__c ' +
            'FROM Timesheets__r ' +
            'WHERE Line_Item_Status__c = \'Submitted\' ' + dateFilter +
            'ORDER BY Date__c ASC) ' +
            'FROM Timesheet__c ' +
            'WHERE Manager__c = :userId ' +
            'AND Id IN (SELECT Timesheet__c FROM Timesheet_Line_Item__c ' +
            'WHERE Line_Item_Status__c = \'Submitted\' ' + dateFilter + ')';
        List<Timesheet__c> timesheets = Database.query(query);

        TimesheetDataResponse response = new TimesheetDataResponse();
        Set<String> timesheetNameSet = new Set<String>();
        Map<String, TimesheetWrapper> wrapperMap = new Map<String, TimesheetWrapper>();

        for (Timesheet__c ts : timesheets) {
            if (ts.Status__c == 'Submitted' && !String.isBlank(ts.Name)) {
                timesheetNameSet.add(ts.Name);
            }
            if (ts.Timesheets__r == null || ts.Timesheets__r.isEmpty()) {
                continue;
            }
            String period =
                (ts.Start_Date__c != null ? ts.Start_Date__c.format() : '') +
                ' to ' +
                (ts.End_Date__c != null ? ts.End_Date__c.format() : '');

            // Partial Allowed = FALSE: one row for the whole timesheet, approved as a unit.
            if (ts.Is_Partial_Allowed__c == false) {
                if (ts.Status__c != 'Submitted') {
                    continue;
                }
                Set<String> projectNames = new Set<String>();
                Set<String> activityNames = new Set<String>();
                for (Timesheet_Line_Item__c line : ts.Timesheets__r) {
                    String projectName = line.Type__c == 'Absence'
                        ? (line.Absence_Category__c != null ? line.Absence_Category__c : 'Absence')
                        : (line.Project__r != null ? line.Project__r.Name : null);
                    if (!String.isBlank(projectName)) {
                        projectNames.add(projectName);
                    }
                    if (line.Type__c != 'Absence') {
                        String activityName = !String.isBlank(line.Activity__c) ? line.Activity__c
                            : (!String.isBlank(line.Description__c) ? line.Description__c : line.Type__c);
                        if (!String.isBlank(activityName)) {
                            activityNames.add(activityName);
                        }
                    }
                }
                String key = String.valueOf(ts.Id);
                TimesheetWrapper wrapper = new TimesheetWrapper(
                    key,
                    key,
                    ts.Name,
                    String.valueOf(ts.Employee__c),
                    ts.Employee__r.Name,
                    null,
                    projectNames.isEmpty() ? '-' : String.join(new List<String>(projectNames), ', '),
                    period,
                    ts.Status__c,
                    ts.Start_Date__c
                );
                wrapper.isPartialAllowed = false;
                wrapper.duration = ts.Total_Hours__c != null ? ts.Total_Hours__c : 0;
                wrapper.activityName = activityNames.isEmpty() ? '-' : String.join(new List<String>(activityNames), ', ');
                wrapper.lineItems.addAll(ts.Timesheets__r);
                wrapperMap.put(key, wrapper);
                continue;
            }

            // Partial Allowed = TRUE: the LWC shows (and approves) each line item on its own.
            for (Timesheet_Line_Item__c line : ts.Timesheets__r) {
                String projName = line.Type__c == 'Absence'
                    ? 'Absence'
                    : (line.Project__c != null ? line.Project__r.Name : line.Type__c);
                String key = ts.Id + '_' + projName;
                TimesheetWrapper wrapper = wrapperMap.get(key);
                if (wrapper == null) {
                    wrapper = new TimesheetWrapper(
                        key,
                        String.valueOf(ts.Id),
                        ts.Name,
                        String.valueOf(ts.Employee__c),
                        ts.Employee__r.Name,
                        String.valueOf(line.Project__c),
                        projName,
                        period,
                        ts.Status__c,
                        ts.Start_Date__c
                    );
                    wrapper.isPartialAllowed = true;
                    wrapperMap.put(key, wrapper);
                }
                wrapper.duration += line.Duration__c != null ? line.Duration__c : 0;
                wrapper.lineItems.add(line);
            }
        }

        response.rows.addAll(wrapperMap.values());
        response.timesheetNames.addAll(timesheetNameSet);
        return response;
    }

// Approves the selected timesheets.


@AuraEnabled
public static String approveTimesheets(List<Id> timesheetIds) {
    if (timesheetIds == null || timesheetIds.isEmpty()) {
        return 'Error: No timesheets provided.';
    }

    Savepoint sp = Database.setSavepoint();
    try {
        Set<Id> ids = new Set<Id>(timesheetIds);
        assertIsManager(ids);
        updateNonPartialLineItems(ids, 'Approved', null);
        updateNonPartialTimesheetStatus(ids, 'Approved');

        // Complete the standard approval request too (if it was sent via
        // "Submit for Approval"), so Approval History shows Approved.
        processSalesforceApprovals(ids, 'Approve', 'Approved by Manager');

        TimesheetNotifier.decided(ids, 'Approved', null);

        return 'Success';

    } catch (Exception e) {
        Database.rollback(sp);
        return 'Error: ' + e.getMessage();
    }
}


// Approves the selected line items.
@AuraEnabled
public static String approveLineItems(List<Id> lineItemIds) {
    if (lineItemIds == null || lineItemIds.isEmpty()) {
        return 'Error: No line items provided.';
    }

    try {
        List<Timesheet_Line_Item__c> selectedItems = [
            SELECT Id,
                   Line_Item_Status__c,
                   Timesheet__c,
                   Timesheet__r.Is_Partial_Allowed__c,
                   Timesheet__r.Manager__c
            FROM Timesheet_Line_Item__c
            WHERE Id IN :lineItemIds
        ];
        assertManagerOfItems(selectedItems);

        List<Timesheet_Line_Item__c> itemsToApprove =
            new List<Timesheet_Line_Item__c>();

        for (Timesheet_Line_Item__c li : selectedItems) {
            if (
                li.Timesheet__r.Is_Partial_Allowed__c == true
                && li.Line_Item_Status__c == 'Submitted'
            ) {
                li.Line_Item_Status__c = 'Approved';
                itemsToApprove.add(li);
            }
        }

        if (!itemsToApprove.isEmpty()) {
            new ApprovalWriter().updateRecords(itemsToApprove);
            TimesheetNotifier.lineItemsDecided(itemsToApprove, 'Approved', null);
        }

        // Parent status for partial Timesheets is handled by
        // TimesheetLineItemTriggerHandler.
        return 'Success';
    } catch (Exception e) {
        return 'Error: ' + e.getMessage();
    }
}

// Rejects selected line items with rejection notes.
@AuraEnabled
public static String rejectLineItemsWithNotes(
    List<Id> lineItemIds,
    String rejectionNotes
) {
    if (lineItemIds == null || lineItemIds.isEmpty()) {
        return 'Error: No line items provided.';
    }

    try {
        List<Timesheet_Line_Item__c> selectedItems = [
            SELECT Id,
                   Line_Item_Status__c,
                   Rejection_Notes__c,
                   Timesheet__c,
                   Timesheet__r.Is_Partial_Allowed__c,
                   Timesheet__r.Manager__c
            FROM Timesheet_Line_Item__c
            WHERE Id IN :lineItemIds
        ];
        assertManagerOfItems(selectedItems);

        List<Timesheet_Line_Item__c> itemsToReject =
            new List<Timesheet_Line_Item__c>();

        for (Timesheet_Line_Item__c li : selectedItems) {
            if (
                li.Timesheet__r.Is_Partial_Allowed__c == true
                && li.Line_Item_Status__c == 'Submitted'
            ) {
                li.Line_Item_Status__c = 'New';
                li.Rejection_Notes__c = rejectionNotes;
                itemsToReject.add(li);
            }
        }

        if (!itemsToReject.isEmpty()) {
            new ApprovalWriter().updateRecords(itemsToReject);
            TimesheetNotifier.lineItemsDecided(itemsToReject, 'Rejected', rejectionNotes);
        }

        // Parent status for partial Timesheets is handled by
        // TimesheetLineItemTriggerHandler.
        return 'Success';
    } catch (Exception e) {
        return 'Error: ' + e.getMessage();
    }
}

// Updates the submitted line items of the given Timesheets.
private static void updateNonPartialLineItems(
    Set<Id> timesheetIds,
    String newStatus,
    String rejectionNotes
) {
    List<Timesheet_Line_Item__c> lineItems = [
        SELECT Id,
               Line_Item_Status__c,
               Rejection_Notes__c
        FROM Timesheet_Line_Item__c
        WHERE Timesheet__c IN :timesheetIds
        AND Line_Item_Status__c = 'Submitted'
    ];

    for (Timesheet_Line_Item__c lineItem : lineItems) {
        lineItem.Line_Item_Status__c = newStatus;

        if (newStatus == 'New') {
            lineItem.Rejection_Notes__c = rejectionNotes;
        }
    }

    if (!lineItems.isEmpty()) {
        new ApprovalWriter().updateRecords(lineItems);
    }
}

// Updates the parent Timesheet status for non-partial approval/rejection.
// The line-item trigger skips parent status updates when partial is false.
private static void updateNonPartialTimesheetStatus(
    Set<Id> timesheetIds,
    String newStatus
) {
    List<Timesheet__c> toUpdate = new List<Timesheet__c>();
    for (Timesheet__c timesheet : [
        SELECT Id, Is_Partial_Allowed__c
        FROM Timesheet__c
        WHERE Id IN :timesheetIds
    ]) {
        if (timesheet.Is_Partial_Allowed__c == false) {
            timesheet.Status__c = newStatus;
            toUpdate.add(timesheet);
        }
    }

    if (!toUpdate.isEmpty()) {
        new ApprovalWriter().updateRecords(toUpdate);
    }
}

private static final String NOT_YOUR_TEAM =
    'You can only approve or reject timesheets of your own team.';

// AuraHandledException.getMessage() returns "Script-thrown exception" unless setMessage is called,
// and the callers return 'Error: ' + e.getMessage() to the screen.
private static AuraHandledException notYourTeam() {
    AuraHandledException e = new AuraHandledException(NOT_YOUR_TEAM);
    e.setMessage(NOT_YOUR_TEAM);
    return e;
}

// Only the manager of a timesheet (Manager__c) may approve or reject it.
private static void assertIsManager(Set<Id> timesheetIds) {
    Id me = UserInfo.getUserId();
    List<Timesheet__c> timesheets = [
        SELECT Id, Manager__c
        FROM Timesheet__c
        WHERE Id IN :timesheetIds
    ];
    if (timesheets.size() != timesheetIds.size()) {
        throw notYourTeam();
    }
    for (Timesheet__c ts : timesheets) {
        if (ts.Manager__c != me) {
            throw notYourTeam();
        }
    }
}

private static void assertManagerOfItems(List<Timesheet_Line_Item__c> items) {
    Id me = UserInfo.getUserId();
    for (Timesheet_Line_Item__c li : items) {
        if (li.Timesheet__r == null || li.Timesheet__r.Manager__c != me) {
            throw notYourTeam();
        }
    }
}

// System mode on purpose: managers have Read-only (View All) on Timesheet__c, and editing
// Master-Detail line items needs Edit on the parent. Access is checked above
// (assertIsManager / assertManagerOfItems) before anything is written.
private without sharing class ApprovalWriter {
    public void updateRecords(List<SObject> records) {
        Database.update(records, AccessLevel.SYSTEM_MODE);
    }
}

// Rejects the selected timesheets.

@AuraEnabled
public static String rejectTimesheets(
    List<Id> timesheetIds,
    String rejectionNotes
) {
    if (timesheetIds == null || timesheetIds.isEmpty()) {
        return 'Error: No timesheets provided.';
    }

    Savepoint sp = Database.setSavepoint();
    try {
        Set<Id> ids = new Set<Id>(timesheetIds);
        assertIsManager(ids);
        updateNonPartialLineItems(ids, 'New', rejectionNotes);
        updateNonPartialTimesheetStatus(ids, 'New');

        // Reject the standard approval request too, so Approval History
        // shows Rejected with the manager's notes as the comment.
        processSalesforceApprovals(ids, 'Reject', rejectionNotes);

        TimesheetNotifier.decided(ids, 'Rejected', rejectionNotes);

        return 'Success';

    } catch (Exception e) {
        Database.rollback(sp);
        return 'Error: ' + e.getMessage();
    }
}

// Updates new line items when a timesheet is submitted.
public static void updateSubmittedTimesheetLineItems(Id timesheetId) {
    try {
        Timesheet__c timesheet = [
        SELECT Id, Status__c
        FROM Timesheet__c
        WHERE Id = :timesheetId
        LIMIT 1
        ];
        if (timesheet.Status__c == 'Submitted') {

           
            List<Timesheet_Line_Item__c> lineItems = [
            SELECT Id, Line_Item_Status__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c = :timesheetId
            AND Line_Item_Status__c = 'New'
            ];


if (lineItems.isEmpty()) {
    throw new AuraHandledException(
        'There are no new line items to submit.'
    );
}

            for (Timesheet_Line_Item__c lineItem : lineItems) {
                lineItem.Line_Item_Status__c = 'Submitted';
            }
        if (!lineItems.isEmpty()) {
            SObjectAccessDecision decision =
            Security.stripInaccessible(
            AccessType.UPDATABLE,
            lineItems,
            true
        );
        update decision.getRecords();
    }
}
} catch (Exception e) {
AuraHandledException ae =
// Handles AuraHandledException.
new AuraHandledException(e.getMessage());
throw ae;
}
}
// Approves or rejects ('Approve' / 'Reject') the pending Salesforce approval
// requests of the given Timesheets, in one call.
private static void processSalesforceApprovals(
    Set<Id> timesheetIds,
    String action,
    String comments
) {
    List<Approval.ProcessWorkitemRequest> requests =
        new List<Approval.ProcessWorkitemRequest>();

    for (ProcessInstanceWorkitem wi : [
        SELECT Id
        FROM ProcessInstanceWorkitem
        WHERE ProcessInstance.TargetObjectId IN :timesheetIds
        AND ProcessInstance.Status = 'Pending'
    ]) {
        Approval.ProcessWorkitemRequest req =
            new Approval.ProcessWorkitemRequest();
        req.setComments(comments);
        req.setAction(action);
        req.setWorkitemId(wi.Id);
        requests.add(req);
    }

    if (requests.isEmpty()) {
        return;
    }

    for (Approval.ProcessResult result : Approval.process(requests, false)) {
        if (!result.isSuccess()) {
            String errorMessage = action == 'Approve' ? 'Approval failed.' : 'Rejection failed.';
            if (result.getErrors() != null && !result.getErrors().isEmpty()) {
                errorMessage = result.getErrors()[0].getMessage();
            }
            AuraHandledException e = new AuraHandledException(errorMessage);
            e.setMessage(errorMessage);
            throw e;
        }
    }
}
}
