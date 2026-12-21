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
    private static Set<Id> notifiedItems = new Set<Id>();
    @TestVisible
    private static Integer sentCount = 0;

    /**
     * @description To be set by TimesheetApprovalController while it approves/rejects, so the Timesheet trigger
     *              does not send its own individual-format notification first.
     */
    public static Boolean controllerManaged = false;

    private class Entry {
        Id targetId;
        Date startDate;
        Date endDate;
        String reason;
    }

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
        decided(timesheetIds, decision, notes, false);
    }

    /**
     * @description Weekly (whole timesheet) notification. isBulk = false: one message per timesheet.
     *              isBulk = true: one combined message per employee listing all their selected weeks.
     */
    public static void decided(Set<Id> timesheetIds, String decision, String notes, Boolean isBulk) {
        Map<Id, String> notesByTs = new Map<Id, String>();
        if (timesheetIds != null && String.isNotBlank(notes)) {
            for (Id tsId : timesheetIds) {
                notesByTs.put(tsId, notes);
            }
        }
        decidedCore(timesheetIds, decision, notesByTs, isBulk == true);
    }

    /**
     * @description Individual-format notification with a separate rejection reason per timesheet.
     */
    public static void decidedWithNotes(Set<Id> timesheetIds, String decision, Map<Id, String> notesByTs) {
        decidedCore(timesheetIds, decision, notesByTs, false);
    }

    private static void decidedCore(Set<Id> timesheetIds, String decision, Map<Id, String> notesByTs, Boolean isBulk) {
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

        Map<Id, List<Entry>> byRecipient = new Map<Id, List<Entry>>();
        for (Timesheet__c ts : [
            SELECT Id, OwnerId, Employee__r.User__c, Start_Date__c, End_Date__c
            FROM Timesheet__c
            WHERE Id IN :toProcess
            ORDER BY Start_Date__c
        ]) {
            Id recipient = ts.Employee__r?.User__c != null ? ts.Employee__r.User__c : ts.OwnerId;
            Entry e = new Entry();
            e.targetId = ts.Id;
            e.startDate = ts.Start_Date__c;
            e.endDate = ts.End_Date__c;
            e.reason = notesByTs?.get(ts.Id);
            addEntry(byRecipient, recipient, e);
        }
        sendGrouped(byRecipient, decision, false, isBulk);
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

    /**
     * @description Daily (Partial Submit ON) notification for line items approved/rejected by the manager.
     *              isBulk = false: one message per entry. isBulk = true: one combined message per employee.
     */
    public static void lineItemsDecidedBy(List<Timesheet_Line_Item__c> items, String decision, Boolean isBulk) {
        if (items == null || items.isEmpty()) {
            return;
        }
        Set<Id> toProcess = new Set<Id>();
        for (Timesheet_Line_Item__c li : items) {
            if (li.Id != null && !notifiedItems.contains(li.Id)) {
                toProcess.add(li.Id);
                notifiedItems.add(li.Id);
            }
        }
        if (toProcess.isEmpty()) {
            return;
        }

        Map<Id, List<Entry>> byRecipient = new Map<Id, List<Entry>>();
        for (Timesheet_Line_Item__c li : [
            SELECT Id, Date__c, Rejection_Notes__c, Timesheet__c,
                   Timesheet__r.OwnerId, Timesheet__r.Employee__r.User__c
            FROM Timesheet_Line_Item__c
            WHERE Id IN :toProcess
            ORDER BY Date__c
        ]) {
            Id recipient = li.Timesheet__r?.Employee__r?.User__c != null
                ? li.Timesheet__r.Employee__r.User__c
                : li.Timesheet__r?.OwnerId;
            // Same as before: once the employee has been told about this timesheet in this transaction,
            // a later timesheet-level notification for it is skipped.
            notifiedDecided.add(li.Timesheet__c);
            Entry e = new Entry();
            e.targetId = li.Timesheet__c;
            e.startDate = li.Date__c;
            e.reason = decision == 'Rejected' ? li.Rejection_Notes__c : null;
            addEntry(byRecipient, recipient, e);
        }
        sendGrouped(byRecipient, decision, true, isBulk == true);
    }

    private static void addEntry(Map<Id, List<Entry>> byRecipient, Id recipient, Entry e) {
        List<Entry> entries = byRecipient.get(recipient);
        if (entries == null) {
            entries = new List<Entry>();
            byRecipient.put(recipient, entries);
        }
        entries.add(e);
    }

    // Sends the messages for one decision. Each employee only ever gets their own records.
    private static void sendGrouped(Map<Id, List<Entry>> byRecipient, String decision, Boolean daily, Boolean isBulk) {
        String verb = decision.toLowerCase();
        Boolean rejected = decision == 'Rejected';
        for (Id recipient : byRecipient.keySet()) {
            List<Entry> entries = byRecipient.get(recipient);
            if (!isBulk) {
                for (Entry e : entries) {
                    String title = (daily ? 'Timesheet entry ' : 'Timesheet ') + verb;
                    String body = 'Your timesheet ' + (daily ? 'entry for ' : 'for ')
                        + label(e, daily) + ' has been ' + verb + ' by your manager.';
                    if (rejected && String.isNotBlank(e.reason)) {
                        body += ' Reason: ' + e.reason.trim().removeEnd('.') + '.';
                    }
                    send(recipient, title, body, e.targetId);
                }
            } else {
                List<String> parts = new List<String>();
                for (Entry e : entries) {
                    String part = label(e, daily);
                    if (rejected && String.isNotBlank(e.reason)) {
                        part += ' (Reason: ' + e.reason.trim().removeEnd('.') + ')';
                    }
                    parts.add(part);
                }
                String title = (daily ? 'Timesheet entries ' : 'Timesheets ') + verb;
                String body = (daily
                    ? 'Your timesheet entries for the following dates'
                    : 'Your timesheets for the following weeks')
                    + ' have been ' + verb + ' by your manager: ' + String.join(parts, ', ') + '.';
                send(recipient, title, body, entries[0].targetId);
            }
        }
    }

    private static String label(Entry e, Boolean daily) {
        return daily ? formatDay(e.startDate) : formatRange(e.startDate, e.endDate);
    }

    private static String formatDay(Date d) {
        return d == null ? '' : Datetime.newInstance(d, Time.newInstance(0, 0, 0, 0)).format('d MMM yyyy');
    }

    // 12-18 Oct 2026, 26 Oct-1 Nov 2026, 29 Dec 2026-4 Jan 2027 (en dash).
    private static String formatRange(Date startD, Date endD) {
        if (startD == null) {
            return '';
        }
        if (endD == null || endD == startD) {
            return formatDay(startD);
        }
        String dash = '–';
        if (startD.year() != endD.year()) {
            return formatDay(startD) + dash + formatDay(endD);
        }
        if (startD.month() != endD.month()) {
            return Datetime.newInstance(startD, Time.newInstance(0, 0, 0, 0)).format('d MMM') + dash + formatDay(endD);
        }
        return String.valueOf(startD.day()) + dash + formatDay(endD);
    }

    @TestVisible
    private static void reset() {
        notifiedSubmitted.clear();
        notifiedDecided.clear();
        notifiedItems.clear();
        controllerManaged = false;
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
