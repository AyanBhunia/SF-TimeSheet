/**
 * @description Salesforce bell notifications for Timesheets: to the manager when a timesheet is submitted,
 *              and to the employee when it is approved or rejected. Works for both custom submit and
 *              standard approval processes, with static deduplication to prevent duplicate alerts.
 */
public without sharing class TimesheetNotifier {

    private static final String TYPE_NAME = 'Timesheet_Notification';
    private static final Integer TITLE_MAX = 250;
    private static final Integer BODY_MAX = 750;

    @TestVisible
    private static Set<Id> notifiedSubmitted = new Set<Id>();
    @TestVisible
    private static Set<Id> notifiedDecided = new Set<Id>();
    @TestVisible
    private static Integer sentCount = 0;

    /**
     * @description Notifies each timesheet's manager that it has been submitted for approval.
     */
    public static void submitted(Set<Id> timesheetIds) {
        if (timesheetIds == null || timesheetIds.isEmpty()) {
            return;
        }

        Set<Id> toProcess = new Set<Id>();
        for (Id tsId : timesheetIds) {
            if (tsId != null && !notifiedSubmitted.contains(tsId)) {
                toProcess.add(tsId);
                notifiedSubmitted.add(tsId);
            }
        }
        if (toProcess.isEmpty()) {
            return;
        }

        // If a standard approval workitem is pending for this timesheet,
        // Salesforce's Approval Engine already sent a native bell notification to the manager.
        Set<Id> pendingApprovalTsIds = new Set<Id>();
        for (ProcessInstanceWorkitem wi : [
            SELECT ProcessInstance.TargetObjectId
            FROM ProcessInstanceWorkitem
            WHERE ProcessInstance.TargetObjectId IN :toProcess
            AND ProcessInstance.Status = 'Pending'
        ]) {
            pendingApprovalTsIds.add(wi.ProcessInstance.TargetObjectId);
        }

        for (Timesheet__c ts : [
            SELECT Id, Name, Manager__c, Employee__r.Name, Start_Date__c, End_Date__c
            FROM Timesheet__c
            WHERE Id IN :toProcess
        ]) {
            if (ts.Manager__c == null || pendingApprovalTsIds.contains(ts.Id)) {
                continue;
            }
            String empName = String.isNotBlank(ts.Employee__r?.Name) ? ts.Employee__r.Name : 'An employee';
            String title = 'Timesheet from ' + empName + ' needs your approval';
            String body = empName + ' submitted timesheet ' + ts.Name + ' for ' + formatDates(ts.Start_Date__c, ts.End_Date__c) + '.';
            send(ts.Manager__c, title, body, ts.Id);
        }
    }

    /**
     * @description Notifies each timesheet's employee that it was approved or rejected.
     */
    public static void decided(Set<Id> timesheetIds, String decision, String notes) {
        if (timesheetIds == null || timesheetIds.isEmpty()) {
            return;
        }

        Set<Id> toProcess = new Set<Id>();
        for (Id tsId : timesheetIds) {
            if (tsId != null && !notifiedDecided.contains(tsId)) {
                toProcess.add(tsId);
                notifiedDecided.add(tsId);
            }
        }
        if (toProcess.isEmpty()) {
            return;
        }

        for (Timesheet__c ts : [
            SELECT Id, Name, OwnerId, Employee__r.User__c, Start_Date__c, End_Date__c
            FROM Timesheet__c
            WHERE Id IN :toProcess
        ]) {
            Id recipient = ts.Employee__r?.User__c != null ? ts.Employee__r.User__c : ts.OwnerId;
            String title = 'Your timesheet ' + ts.Name + ' was ' + decision.toLowerCase();
            String body = 'Your timesheet for ' + formatDates(ts.Start_Date__c, ts.End_Date__c) + ' was ' + decision.toLowerCase() + '.'
                + (String.isBlank(notes) ? '' : '\nReason: ' + notes);
            send(recipient, title, body, ts.Id);
        }
    }

    /**
     * @description Notifies employees when specific line items were approved or rejected.
     *              Skips (and adds to) notifiedDecided, so when a line-item approve/reject also
     *              changes the timesheet Status (trigger already sent decided()), the employee
     *              gets only ONE notification.
     */
    public static void lineItemsDecided(List<Timesheet_Line_Item__c> items, String decision, String notes) {
        if (items == null || items.isEmpty()) {
            return;
        }
        Set<Id> tsIds = new Set<Id>();
        for (Timesheet_Line_Item__c li : items) {
            if (li.Timesheet__c != null && !notifiedDecided.contains(li.Timesheet__c)) {
                tsIds.add(li.Timesheet__c);
            }
        }
        if (tsIds.isEmpty()) {
            return;
        }
        decided(tsIds, decision, notes);
    }

    @TestVisible
    private static void reset() {
        notifiedSubmitted.clear();
        notifiedDecided.clear();
        sentCount = 0;
    }

    private static String formatDates(Date startD, Date endD) {
        if (startD == null) return '';
        return startD.format() + (endD != null && endD != startD ? ' - ' + endD.format() : '');
    }

    private static void send(Id recipientId, String title, String body, Id targetId) {
        if (recipientId == null || recipientId == UserInfo.getUserId()) {
            return;
        }
        Id notifId = notificationTypeId();
        if (notifId == null) {
            return;
        }

        Messaging.CustomNotification n = new Messaging.CustomNotification();
        n.setNotificationTypeId(notifId);
        n.setTitle(title.abbreviate(TITLE_MAX));
        n.setBody(body.abbreviate(BODY_MAX));
        n.setTargetId(targetId);
        try {
            n.send(new Set<String>{ String.valueOf(recipientId) });
            sentCount++;
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'Timesheet notification failed: ' + e.getMessage());
        }
    }

    private static Id cachedTypeId;
    private static Boolean typeLookedUp = false;

    private static Id notificationTypeId() {
        if (!typeLookedUp) {
            List<CustomNotificationType> types = [
                SELECT Id FROM CustomNotificationType WHERE DeveloperName = :TYPE_NAME LIMIT 1
            ];
            if (!types.isEmpty()) {
                cachedTypeId = types[0].Id;
            } else {
                List<CustomNotificationType> fallback = [
                    SELECT Id FROM CustomNotificationType
                    WHERE DeveloperName IN ('Timesheet_Timer_Notification', 'Time_Sheet_Vacation_Notification', 'PTO_Request_Update')
                    LIMIT 1
                ];
                cachedTypeId = fallback.isEmpty() ? null : fallback[0].Id;
            }
            typeLookedUp = true;
        }
        return cachedTypeId;
    }
}
