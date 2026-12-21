public with sharing class TimesheetTriggerHandler extends TriggerHandler {

     @TestVisible private static Boolean isCascading = false;

    /** True while cascadeStatusToLineItems is updating line items (used by the Approved lock on line items). */
    public static Boolean cascadingNow() {
        return isCascading;
    }

    // ------------------------------------------------------------------ Approved timesheet lock
    // While a Timesheet__c is Approved, its line items cannot be created, deleted or changed, and its employee and
    // week dates cannot change. The same whether Partial Submit is on or off. This class holds the parent half
    // (called from TimesheetTrigger) and the state both halves share; TimesheetLineItemTriggerHandler holds the line
    // item half. Status itself is protected by the status protection section below.
    //
    // Not locked, on purpose: fields the system derives (accrued hours, billable amounts, the hours-limit flag), the
    // Approved cascade onto line items (it only runs while cascadingNow() is true), and deleting a whole timesheet
    // (its line items go with it; demo cleanup relies on that).

    @TestVisible
    private static final String LOCK_SHEET_MESSAGE =
        'This timesheet is Approved and locked. Its employee and dates cannot be changed.';

    // Unit tests of other features change lines of Approved timesheets in their setup, so the lock is skipped while
    // tests run unless a test turns it on (the lock tests do). Never true outside a test.
    @TestVisible private static Boolean enforceLockInTests = false;

    // Timesheets being deleted in this transaction: their line items are deleted with them.
    private static Set<Id> deleting = new Set<Id>();

    /** True while the Approved lock is switched off for other features' unit tests. Never true outside a test. */
    public static Boolean lockSkipped() {
        return Test.isRunningTest() && !enforceLockInTests;
    }

    // ------------------------------------------------------------------ Status protection
    // Nobody changes Timesheet__c.Status__c or Timesheet_Line_Item__c.Line_Item_Status__c by hand (UI, inline edit,
    // API, Data Loader, Flow, system-mode Apex, any profile, System Administrator included), with two exceptions:
    //
    //  1. The application's own operations. Each opens a narrow, handle-based PERMIT for exact (timesheet, status)
    //     pairs around its DML and closes it in a finally block:
    //         Submit            New -> Submitted             (WeeklyTimesheetController)
    //         Manager approval  Submitted -> Approved / New  (TimesheetApprovalController)
    //         Line-item sync    parent follows its lines     (TimesheetLineItemTriggerHandler)
    //         Demo data         lines and parent -> Approved (DemoDataController)
    //     Parent -> line cascades need no permit: they only run after an already validated parent change.
    //  2. Holders of the packaged Timesheet_HR_Admin permission set (directly or through an Updated permission set
    //     group) who also have effective edit access to the status field. They may make the transitions listed in
    //     hrParentTransitionAllowed / hrLineTransitionAllowed. Everybody else, even with field edit access, is refused.
    //
    // An Approved timesheet is locked: its status can only go back to New or Submitted, and only by HR, whatever permits are open.
    // Trust boundary: the permit openers are public, not global, so Apex outside the package cannot call them; any
    // Apex inside the package can, so only the classes listed above should call the permit openers.

    @TestVisible
    private static final String BLOCKED_MESSAGE =
        'The Timesheet Status cannot be changed manually. It changes only when the timesheet is submitted '
        + 'and when the manager approves or rejects it.';
    @TestVisible
    private static final String APPROVED_LOCKED_MESSAGE =
        'An Approved timesheet is locked: its Status can only be set back to New or Submitted by an HR Admin.';
    public static final String LINE_BLOCKED_MESSAGE =
        'The line item Status cannot be changed manually. It changes only when the timesheet is submitted '
        + 'and when the manager approves or rejects it.';

    // Unit tests of other features set statuses directly in their data setup, so the protection is skipped while
    // tests run unless a test turns it on (the status protection tests do). Never true outside a test.
    @TestVisible private static Boolean enforceStatusInTests = false;

    /** True while the status protection is switched off for other features' unit tests. Never true outside a test. */
    public static Boolean statusSkipped() {
        return Test.isRunningTest() && !enforceStatusInTests;
    }

    public class StatusPermitException extends Exception {}

    private static final Set<String> PERMIT_STATUSES = new Set<String>{ 'New', 'Submitted', 'Approved' };

    /** True for a status a permit can name (New, Submitted, Approved). */
    public static Boolean isPermitStatus(String status) {
        return status != null && PERMIT_STATUSES.contains(status);
    }

    // Timesheet Id -> status -> number of open permits (operations nest: an approval updates line items, whose
    // trigger syncs the parent). Parent permits and line-item permits are separate stores.
    private static Map<Id, Map<String, Integer>> parentPermits = new Map<Id, Map<String, Integer>>();
    private static Map<Id, Map<String, Integer>> linePermits = new Map<Id, Map<String, Integer>>();

    /**
     * An open permit. close() closes exactly the (timesheet, status) pairs this handle opened; calling it again does
     * nothing. Always close in a finally block.
     */
    public class StatusPermit {
        private final Boolean forLines;
        private final List<Id> ids = new List<Id>();
        private final List<String> statuses = new List<String>();
        private Boolean closed = false;

        private StatusPermit(Boolean forLines) {
            this.forLines = forLines;
        }

        public void close() {
            if (closed) {
                return;
            }
            closed = true;
            Map<Id, Map<String, Integer>> store = forLines ? linePermits : parentPermits;
            for (Integer i = 0; i < ids.size(); i++) {
                Map<String, Integer> open = store.get(ids[i]);
                if (open == null) {
                    continue;
                }
                Integer left = (open.containsKey(statuses[i]) ? open.get(statuses[i]) : 0) - 1;
                if (left > 0) {
                    open.put(statuses[i], left);
                } else {
                    open.remove(statuses[i]);
                }
                if (open.isEmpty()) {
                    store.remove(ids[i]);
                }
            }
        }
    }

    /**
     * Permit to move these timesheets to ONE status. One status per call, so a timesheet can never be permitted for
     * another record's status. Inputs are validated first: when an exception is thrown nothing was opened.
     */
    public static StatusPermit openStatusPermit(Set<Id> timesheetIds, String targetStatus) {
        return open(false, pairs(timesheetIds, targetStatus));
    }

    /** Permit to move the line items of these timesheets to ONE line status. */
    public static StatusPermit openLineStatusPermit(Set<Id> timesheetIds, String lineStatus) {
        return open(true, pairs(timesheetIds, lineStatus));
    }

    /** Permit for line items with a different status per timesheet (exactly the given pairs, nothing else). */
    public static StatusPermit openLineStatusPermits(Map<Id, String> statusByTimesheet) {
        Map<Id, String> pairs = new Map<Id, String>();
        if (statusByTimesheet != null) {
            for (Id tsId : statusByTimesheet.keySet()) {
                if (tsId != null) {
                    pairs.put(tsId, statusByTimesheet.get(tsId));
                }
            }
        }
        return open(true, pairs);
    }

    private static Map<Id, String> pairs(Set<Id> timesheetIds, String status) {
        Map<Id, String> pairs = new Map<Id, String>();
        if (timesheetIds != null) {
            for (Id tsId : timesheetIds) {
                if (tsId != null) {
                    pairs.put(tsId, status);
                }
            }
        }
        return pairs;
    }

    private static StatusPermit open(Boolean forLines, Map<Id, String> pairs) {
        for (Id tsId : pairs.keySet()) {
            if (!isPermitStatus(pairs.get(tsId))) {
                throw new StatusPermitException('Invalid status for a status permit: ' + pairs.get(tsId));
            }
            if (tsId.getSobjectType() != Timesheet__c.SObjectType) {
                throw new StatusPermitException('Only Timesheet records can be permitted: ' + tsId);
            }
        }
        StatusPermit permit = new StatusPermit(forLines);
        Map<Id, Map<String, Integer>> store = forLines ? linePermits : parentPermits;
        for (Id tsId : pairs.keySet()) {
            String status = pairs.get(tsId);
            Map<String, Integer> open = store.get(tsId);
            if (open == null) {
                open = new Map<String, Integer>();
                store.put(tsId, open);
            }
            open.put(status, (open.containsKey(status) ? open.get(status) : 0) + 1);
            permit.ids.add(tsId);
            permit.statuses.add(status);
        }
        return permit;
    }

    private static Boolean hasPermit(Map<Id, Map<String, Integer>> store, Id timesheetId, String status) {
        Map<String, Integer> open = timesheetId == null ? null : store.get(timesheetId);
        return open != null && status != null && open.containsKey(status);
    }

    /** True when a line-item permit names this timesheet and line status. */
    public static Boolean linePermitOpen(Id timesheetId, String lineStatus) {
        return hasPermit(linePermits, timesheetId, lineStatus);
    }

    // ---- HR Admin

    // User Id -> holds the packaged Timesheet_HR_Admin set (cached for the transaction).
    private static Map<Id, Boolean> hrAssignedCache = new Map<Id, Boolean>();

    /**
     * True for a user who holds the packaged Timesheet_HR_Admin permission set (directly or through an Updated
     * permission set group) AND whose effective permissions let them edit the status field being changed
     * (forLines: the line item status, otherwise the timesheet status). The second part honours muting in a
     * permission set group and anything an administrator removed; the first stops any other holder of field edit
     * access (for example a System Administrator profile) from becoming HR.
     */
    public static Boolean isHrAdmin(Boolean forLines) {
        Id userId = UserInfo.getUserId();
        Boolean assigned = hrAssignedCache.get(userId);
        if (assigned == null) {
            assigned = new HrReader().assigned(userId);
            hrAssignedCache.put(userId, assigned);
        }
        if (!assigned) {
            return false;
        }
        return forLines
            ? Schema.SObjectType.Timesheet_Line_Item__c.fields.Line_Item_Status__c.isUpdateable()
            : Schema.SObjectType.Timesheet__c.fields.Status__c.isUpdateable();
    }

    @TestVisible
    private static void resetHrCache() {
        hrAssignedCache.clear();
    }

    // ---- Namespace of this package, derived (never hardcoded) from two independent sources:
    //   this class:        'dbt.TimesheetTriggerHandler' -> 'dbt',  'TimesheetTriggerHandler' -> null
    //   the Timesheet__c:  'dbt__Timesheet__c'           -> 'dbt',  'Timesheet__c'           -> null
    // Both must agree, otherwise the namespace is unknown and nobody is HR (fails closed).

    @TestVisible
    private static String namespaceOfClassName(String className) {
        List<String> parts = className == null ? new List<String>() : className.split('\\.');
        return parts.size() > 1 ? parts[0] : null;
    }

    @TestVisible
    private static String namespaceOfObjectName(String objectName) {
        List<String> parts = objectName == null ? new List<String>() : objectName.split('__');
        return parts.size() > 2 ? parts[0] : null;
    }

    /** True when both sources name the same namespace (both null counts: an org without a namespace). */
    @TestVisible
    private static Boolean namespacesAgree(String fromClass, String fromObject) {
        return fromClass == fromObject;
    }

    /** The package namespace (null when not namespaced), valid only when namespacesAgree() holds. */
    @TestVisible
    private static String packageNamespace() {
        return namespaceOfClassName(TimesheetTriggerHandler.class.getName());
    }

    @TestVisible
    private static Boolean packageNamespaceConsistent() {
        return namespacesAgree(
            namespaceOfClassName(TimesheetTriggerHandler.class.getName()),
            namespaceOfObjectName(Timesheet__c.SObjectType.getDescribe().getName()));
    }

    // System mode on purpose: the check must see the assignment whatever the user can read.
    private without sharing class HrReader {
        public Boolean assigned(Id userId) {
            if (!packageNamespaceConsistent()) {
                return false; // namespace unknown: fail closed, no name-only fallback
            }
            // Exact name AND this package's namespace ('dbt' when packaged, null in an org without one). An
            // org-created set of the same name in a namespaced org has no namespace and does not match.
            String ns = packageNamespace();
            try {
                Integer direct = [
                    SELECT COUNT() FROM PermissionSetAssignment
                    WHERE AssigneeId = :userId
                      AND PermissionSet.Name = 'Timesheet_HR_Admin'
                      AND PermissionSet.NamespacePrefix = :ns
                    LIMIT 1
                ];
                if (direct > 0) {
                    return true;
                }
            } catch (Exception e) {
                return false;
            }
            // Through a permission set group (dynamic SOQL so the package does not hard-depend on the group
            // objects). Only an Updated group counts; any failure counts as "not HR" (fails closed).
            try {
                String soql = 'SELECT COUNT() FROM PermissionSetGroupComponent '
                    + 'WHERE PermissionSet.Name = \'Timesheet_HR_Admin\' AND PermissionSet.NamespacePrefix = :ns '
                    + 'AND PermissionSetGroup.Status = \'Updated\' '
                    + 'AND PermissionSetGroupId IN (SELECT PermissionSetGroupId FROM PermissionSetAssignment '
                    + 'WHERE AssigneeId = :userId AND PermissionSetGroupId != null) LIMIT 1';
                return Database.countQuery(soql) > 0;
            } catch (Exception e) {
                return false;
            }
        }
    }

    /** HR transitions of a timesheet that is NOT Approved. (Approved -> New is handled by the Approved lock.) */
    @TestVisible
    private static Boolean hrParentTransitionAllowed(String fromStatus, String toStatus) {
        return (fromStatus == 'New' && (toStatus == 'Submitted' || toStatus == 'Approved'))
            || (fromStatus == 'Submitted' && (toStatus == 'New' || toStatus == 'Approved'));
    }

    /** HR transitions of a line item (parent not Approved): the parent matrix plus Approved -> New. */
    public static Boolean hrLineTransitionAllowed(String fromStatus, String toStatus) {
        return hrParentTransitionAllowed(fromStatus, toStatus) || (fromStatus == 'Approved' && toStatus == 'New');
    }

    // ---- HR markers
    // A direct HR edit of the parent status leaves a marker (old -> new). It is written only by
    // validateStatusChanges, reset for every timesheet at the start of every validate pass, read (never consumed) by
    // enforceApprovalRule and by the cascade, and cleared only by the cascade's finally block.
    private class HrMark {
        String fromStatus;
        String toStatus;
    }
    private static Map<Id, HrMark> hrMarks = new Map<Id, HrMark>();
    // Timesheets whose HR status change the cascade is pushing to the lines right now: the line -> parent
    // write-back must not flip them back.
    private static Set<Id> cascadeHrIds = new Set<Id>();

    private static void markHr(Id timesheetId, String fromStatus, String toStatus) {
        HrMark mark = new HrMark();
        mark.fromStatus = fromStatus;
        mark.toStatus = toStatus;
        hrMarks.put(timesheetId, mark);
    }

    // A marker counts only when it matches the very change in this DML (a leftover of a failed row never does).
    private static Boolean hrMarkMatches(Id timesheetId, String fromStatus, String toStatus) {
        HrMark mark = hrMarks.get(timesheetId);
        return mark != null && mark.fromStatus == fromStatus && mark.toStatus == toStatus;
    }

    /** True while the cascade pushes an HR status change of this timesheet onto its line items. */
    public static Boolean hrCascadeRunning(Id timesheetId) {
        return cascadeHrIds.contains(timesheetId);
    }

    /** Test helper: true when no permit, marker or cascade state is left. */
    @TestVisible
    private static Boolean statusStateEmpty() {
        return parentPermits.isEmpty() && linePermits.isEmpty() && hrMarks.isEmpty() && cascadeHrIds.isEmpty()
            && partialModePermits.isEmpty();
    }

    @TestVisible
    private static Integer openPermitCount(Id timesheetId, String status, Boolean forLines) {
        Map<String, Integer> open = (forLines ? linePermits : parentPermits).get(timesheetId);
        return (open == null || !open.containsKey(status)) ? 0 : open.get(status);
    }

    @TestVisible
    private static Integer hrMarkCount() {
        return hrMarks.size();
    }

    /**
     * @description Timesheet before insert/update. Adds an error to every record whose Status changed without a
     *              permit that names that record and that target status, or an allowed HR transition.
     *              oldMap is null on insert, where only New (or blank, which defaults to New) is accepted.
     *              Returns the Ids of refused records (update only), so later rules do not add a second error:
     *              Salesforce keeps one error per record, and this one is the clearest.
     */
    public static Set<Id> validateStatusChanges(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        Set<Id> refused = new Set<Id>();
        // Start from a clean marker for every record in this DML, whatever happened to it before.
        for (Timesheet__c ts : newTimesheets) {
            if (ts.Id != null) {
                hrMarks.remove(ts.Id);
            }
        }
        if (statusSkipped()) {
            return refused;
        }
        Boolean hr = null;
        for (Timesheet__c ts : newTimesheets) {
            if (oldMap == null) {
                if (ts.Status__c != null && ts.Status__c != 'New') {
                    ts.addError(BLOCKED_MESSAGE);
                }
                continue;
            }
            Timesheet__c old = oldMap.get(ts.Id);
            if (old == null || ts.Status__c == old.Status__c) {
                continue;
            }
            if (hr == null) {
                hr = isHrAdmin(false);
            }
            // The Approved lock comes first: no permit can reopen an Approved timesheet.
            if (old.Status__c == 'Approved') {
                if (hr && (ts.Status__c == 'New' || ts.Status__c == 'Submitted')) {
                    markHr(ts.Id, old.Status__c, ts.Status__c);
                } else {
                    ts.addError(APPROVED_LOCKED_MESSAGE);
                    refused.add(ts.Id);
                }
                continue;
            }
            // An application operation (no marker, even when the running user is HR).
            if (hasPermit(parentPermits, ts.Id, ts.Status__c)) {
                continue;
            }
            if (hr && hrParentTransitionAllowed(old.Status__c, ts.Status__c)) {
                markHr(ts.Id, old.Status__c, ts.Status__c);
                continue;
            }
            ts.addError(BLOCKED_MESSAGE);
            refused.add(ts.Id);
        }
        return refused;
    }

    /** The Ids in `ids` that are not being deleted in this transaction. */
    public static Set<Id> withoutDeleting(Set<Id> ids) {
        Set<Id> kept = ids.clone();
        kept.removeAll(deleting);
        return kept;
    }

    /** Timesheet before delete: remembers the Ids so the cascade delete of their line items is not refused. */
    public static void noteDeleting(List<Timesheet__c> oldTimesheets) {
        for (Timesheet__c ts : oldTimesheets) {
            deleting.add(ts.Id);
        }
    }

    /** Timesheet before update: an Approved timesheet keeps its employee and its week. */
    public static void validateLockedTimesheets(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        if (lockSkipped() || oldMap == null) {
            return;
        }
        for (Timesheet__c ts : newTimesheets) {
            Timesheet__c old = oldMap.get(ts.Id);
            if (old != null && old.Status__c == 'Approved' && ts.Status__c == 'Approved'
                && (ts.Employee__c != old.Employee__c || ts.Start_Date__c != old.Start_Date__c
                    || ts.End_Date__c != old.End_Date__c)) {
                ts.addError(LOCK_SHEET_MESSAGE);
            }
        }
    }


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

    // ------------------------------------------------------------------ Approval Mode (write-once)
    // Timesheet__c.Approval_Mode__c records how the timesheet was FIRST submitted and never changes afterwards:
    //     Partial = the Custom Submit button (WeeklyTimesheetController.submitTimesheet)
    //     Full    = Submit for Approval (the Timesheet_Approval_Process submit action)
    // Nobody types the value. The trigger itself derives it, in the very save that moves the Status to Submitted, so
    // the value exists only if that submission saved (a failed submission rolls both back together):
    //   - Partial: only while submitTimesheet holds an open partial-submit permit for that exact timesheet AND the
    //     Submitted parent status permit it opens for the same save.
    //   - Full: only when the timesheet has an approval request that is still starting (ProcessInstance Status Started: the approval process creates it before it runs its submit actions) at the moment its Status becomes Submitted
    //     and no Partial permit is open (the approval process creates its request before it runs its submit actions).
    // Any other Blank -> value is refused; once a value exists every change, clearing included, is refused for every
    // user (System Administrator and HR Admin included), every API, Flow and system-mode Apex, because this runs in
    // the Timesheet trigger. A timesheet submitted by neither path (an HR status edit, data loaded before this field
    // existed) stays blank. Not skipped in tests: nothing else writes this field.

    public static final String MODE_PARTIAL = 'Partial';
    public static final String MODE_FULL = 'Full';

    @TestVisible
    private static final String MODE_LOCKED_MESSAGE =
        'The Approval Mode is set by the first submission of the timesheet and cannot be changed.';
    @TestVisible
    private static final String MODE_BLOCKED_MESSAGE =
        'The Approval Mode cannot be set manually. It is recorded when the timesheet is first submitted.';

    // Timesheet Id -> number of open partial-submit permits (nested operations are counted, like the status permits).
    private static Map<Id, Integer> partialModePermits = new Map<Id, Integer>();

    /** Handle of an open partial-submit permit. close() is idempotent; always call it in a finally block. */
    public class PartialSubmitPermit {
        private final Id timesheetId;
        private Boolean closed = false;

        private PartialSubmitPermit(Id timesheetId) {
            this.timesheetId = timesheetId;
        }

        public void close() {
            if (closed) {
                return;
            }
            closed = true;
            Integer left = (partialModePermits.containsKey(timesheetId) ? partialModePermits.get(timesheetId) : 0) - 1;
            if (left > 0) {
                partialModePermits.put(timesheetId, left);
            } else {
                partialModePermits.remove(timesheetId);
            }
        }
    }

    /**
     * Permit for the Custom Submit to record Partial on ONE timesheet. It names a single timesheet and can only ever mean
     * Partial; it has no effect unless the Submitted parent status permit of the same timesheet is open in the same
     * save. Public, not global, like the status permit openers: only Apex inside the package can call it, and only
     * WeeklyTimesheetController.submitTimesheet should.
     */
    public static PartialSubmitPermit openPartialSubmitPermit(Id timesheetId) {
        if (timesheetId == null || timesheetId.getSobjectType() != Timesheet__c.SObjectType) {
            throw new StatusPermitException('Only a Timesheet record can be permitted: ' + timesheetId);
        }
        partialModePermits.put(timesheetId, (partialModePermits.containsKey(timesheetId) ? partialModePermits.get(timesheetId) : 0) + 1);
        return new PartialSubmitPermit(timesheetId);
    }

    // System mode on purpose: whether an approval request exists must not depend on what the saving user can see.
    private without sharing class PendingApprovalReader {
        public Set<Id> pending(Set<Id> timesheetIds) {
            Set<Id> found = new Set<Id>();
            for (ProcessInstance pi : [
                SELECT TargetObjectId FROM ProcessInstance
                WHERE TargetObjectId IN :timesheetIds AND Status = 'Started'
            ]) {
                found.add(pi.TargetObjectId);
            }
            return found;
        }
    }

    /**
     * @description Timesheet before insert/update. Enforces the write-once Approval Mode described above.
     *              Runs after the status sync so it sees the final Status of the save; at most one query, and only
     *              when a blank mode meets a Status change to Submitted that no partial permit explains.
     */
    public static void enforceApprovalMode(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        Map<Id, String> expected = new Map<Id, String>();
        Set<Id> needPendingCheck = new Set<Id>();
        List<Timesheet__c> firstSubmits = new List<Timesheet__c>();

        for (Timesheet__c ts : newTimesheets) {
            if (oldMap == null) {
                if (ts.Approval_Mode__c != null) {
                    ts.addError(MODE_BLOCKED_MESSAGE);
                }
                continue;
            }
            Timesheet__c old = oldMap.get(ts.Id);
            if (old == null) {
                continue;
            }
            if (old.Approval_Mode__c != null) {
                if (ts.Approval_Mode__c != old.Approval_Mode__c) {
                    ts.addError(MODE_LOCKED_MESSAGE);
                }
                continue;
            }
            Boolean submitting = old.Status__c != 'Submitted' && ts.Status__c == 'Submitted';
            if (!submitting) {
                if (ts.Approval_Mode__c != null) {
                    ts.addError(MODE_BLOCKED_MESSAGE);
                }
                continue;
            }
            firstSubmits.add(ts);
            if (hasPermit(parentPermits, ts.Id, 'Submitted')) {
                // An application operation (the Custom Submit or the line-item sync) holds a Submitted permit; only the
                // Custom Submit also holds the partial-submit permit. Neither is a Submit for Approval, so no lookup.
                if (partialModePermits.containsKey(ts.Id)) {
                    expected.put(ts.Id, MODE_PARTIAL);
                }
            } else if (!statusSkipped()) {
                // Nothing in the application moved the Status, so this is HR by hand or an approval process submission
                // (the status protection refuses everyone else). statusSkipped() is never true outside a test: other
                // features' unit tests set statuses directly and must not pay for this lookup, like the protections.
                needPendingCheck.add(ts.Id);
            }
        }

        if (!needPendingCheck.isEmpty()) {
            for (Id pendingId : new PendingApprovalReader().pending(needPendingCheck)) {
                expected.put(pendingId, MODE_FULL);
            }
        }

        for (Timesheet__c ts : firstSubmits) {
            String mode = expected.get(ts.Id);
            if (ts.Approval_Mode__c != null && ts.Approval_Mode__c != mode) {
                ts.addError(MODE_BLOCKED_MESSAGE);
            } else {
                ts.Approval_Mode__c = mode;
            }
        }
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

    // Unit tests of other features save Approved timesheets without lines or hours, so the approval rule is
    // skipped while tests run unless a test turns it on (the approval rule tests do).
    @TestVisible private static Boolean enforceApprovalRuleInTests = false;

    /**
     * @description Central approval rule. A timesheet can become Approved only when EVERY line item is Approved
     *              AND Met_Weekly_Hours__c is true. It applies to every path that sets the status (manager
     *              approval, HR Admin edits, workflow field updates, demo data, API), with no exemptions.
     *              A timesheet that is already Approved is not re-checked. A new timesheet has no lines and no
     *              hours, so it cannot be inserted as Approved either.
     *              Lines and hours are read in system mode so the check does not depend on what the user can see.
     *              Two queries for the whole batch, and none when nothing is becoming Approved.
     */
    public static void enforceApprovalRule(List<Timesheet__c> newTimesheets, Map<Id, Timesheet__c> oldMap) {
        if (Test.isRunningTest() && !enforceApprovalRuleInTests) {
            return;
        }

        List<Timesheet__c> becomingApproved = new List<Timesheet__c>();
        for (Timesheet__c ts : newTimesheets) {
            if (ts.Status__c != 'Approved') {
                continue;
            }
            if (oldMap == null) {
                ts.addError(APPROVAL_RULE_MESSAGE);
            } else if (oldMap.get(ts.Id).Status__c != 'Approved') {
                // A direct HR edit of the parent status is the one documented exception to the rule.
                if (hrMarkMatches(ts.Id, oldMap.get(ts.Id).Status__c, 'Approved')) {
                    continue;
                }
                becomingApproved.add(ts);
            }
        }
        if (becomingApproved.isEmpty()) {
            return;
        }

        Set<Id> ids = new Map<Id, Timesheet__c>(becomingApproved).keySet();
        ApprovalRuleReader reader = new ApprovalRuleReader();
        Set<Id> hoursMet = reader.timesheetsWithWeeklyHoursMet(ids);
        Set<Id> withOpenLines = reader.timesheetsWithLinesNotApproved(ids);

        for (Timesheet__c ts : becomingApproved) {
            if (!hoursMet.contains(ts.Id)) {
                ts.addError(APPROVAL_RULE_MESSAGE + ' The weekly hours are not met.');
            } else if (withOpenLines.contains(ts.Id)) {
                ts.addError(APPROVAL_RULE_MESSAGE + ' Some line items are not Approved.');
            }
        }
    }

    private static final String APPROVAL_RULE_MESSAGE =
        'A timesheet can only be Approved when all its line items are Approved and the weekly hours are met.';

    // System mode on purpose: the rule must see every line and the real hours, not only what the user can read.
    private without sharing class ApprovalRuleReader {
        public Set<Id> timesheetsWithWeeklyHoursMet(Set<Id> timesheetIds) {
            Set<Id> met = new Set<Id>();
            for (Timesheet__c ts : [
                SELECT Id FROM Timesheet__c WHERE Id IN :timesheetIds AND Met_Weekly_Hours__c = true
            ]) {
                met.add(ts.Id);
            }
            return met;
        }

        public Set<Id> timesheetsWithLinesNotApproved(Set<Id> timesheetIds) {
            Set<Id> open = new Set<Id>();
            for (AggregateResult row : [
                SELECT Timesheet__c ts FROM Timesheet_Line_Item__c
                WHERE Timesheet__c IN :timesheetIds AND Line_Item_Status__c != 'Approved'
                GROUP BY Timesheet__c
            ]) {
                open.add((Id) row.get('ts'));
            }
            return open;
        }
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
        // HR marker state is cleared here on every exit path (nothing to cascade, re-entry, a thrown line update),
        // for the timesheets of this call only.
        Set<Id> hrCascading = new Set<Id>();
        try {
            cascadeStatus(newTimesheets, oldMap, hrCascading);
        } finally {
            for (Timesheet__c ts : newTimesheets) {
                hrMarks.remove(ts.Id);
            }
            cascadeHrIds.removeAll(hrCascading);
        }
    }

    private static void cascadeStatus(
        List<Timesheet__c> newTimesheets,
        Map<Id, Timesheet__c> oldMap,
        Set<Id> hrCascading
    ) {
        if (isCascading) {
            return;
        }
        Map<Id, String> timesheetStatusMap = new Map<Id, String>();
        // Timesheets moved from Approved to New (an HR un-approval): their Approved lines go back to New too.
        Set<Id> unapprovedIds = new Set<Id>();
        // Timesheets an HR user set to Approved directly: every line that is not Approved yet is approved with it.
        Set<Id> hrApprovedIds = new Set<Id>();

        // Collect Timesheets whose status changed
        for (Timesheet__c ts : newTimesheets) {
            Timesheet__c oldTs = oldMap.get(ts.Id);

            if (ts.Status__c != oldTs.Status__c) {
                timesheetStatusMap.put(ts.Id, ts.Status__c);
                if (ts.Status__c == 'New' && oldTs.Status__c == 'Approved') {
                    unapprovedIds.add(ts.Id);
                }
                if (hrMarkMatches(ts.Id, oldTs.Status__c, ts.Status__c)) {
                    hrCascading.add(ts.Id);
                    if (ts.Status__c == 'Approved') {
                        hrApprovedIds.add(ts.Id);
                    }
                }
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

            // Timesheet New: Submitted lines go back to New. Approved lines stay Approved when a Submitted
            // timesheet is rejected (earlier approvals must survive); they go back to New only when the
            // timesheet itself was Approved (HR un-approves it). New lines stay New.
            // An HR status change mirrors onto every line: Approved lines go back to New as well.
            if (timesheetStatus == 'New') {
                Boolean resetLine = li.Line_Item_Status__c == 'Submitted'
                    || (li.Line_Item_Status__c == 'Approved'
                        && (unapprovedIds.contains(li.Timesheet__c) || hrCascading.contains(li.Timesheet__c)));
                if (resetLine) {
                    li.Line_Item_Status__c = 'New';
                    lineItemsToUpdate.add(li);
                }
            }

            // Timesheet Submitted -> all except Approved become Submitted.
            // An HR status change mirrors onto every line: Approved lines become Submitted as well.
            else if (timesheetStatus == 'Submitted') {
                Boolean submitLine = (li.Line_Item_Status__c != 'Approved' && li.Line_Item_Status__c != 'Submitted')
                    || (li.Line_Item_Status__c == 'Approved' && hrCascading.contains(li.Timesheet__c));
                if (submitLine) {
                    li.Line_Item_Status__c = 'Submitted';
                    lineItemsToUpdate.add(li);
                }
            }

            // Timesheet Approved -> Submitted Line Items Approved. New and rejected lines (rejected lines are
            // back to New) are never approved by the cascade; enforceApprovalRule only lets a timesheet become
            // Approved when every line is already Approved, so in production this has nothing left to change.
            // The one exception is a direct HR approval, which skips that rule: it approves every open line too.
            else if (timesheetStatus == 'Approved') {
                if (li.Line_Item_Status__c == 'Submitted'
                    || (hrApprovedIds.contains(li.Timesheet__c) && li.Line_Item_Status__c != 'Approved')) {
                    li.Line_Item_Status__c = 'Approved';
                    lineItemsToUpdate.add(li);
                }
            }
        }

        // Single bulk update
        if (!lineItemsToUpdate.isEmpty()) {
            isCascading = true;
            cascadeHrIds.addAll(hrCascading);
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

        // Met_Weekly_Hours__c is a formula: read it from the saved parent (Trigger.new still holds the old value).
        List<Timesheet_Line_Item__c> allItems = [
            SELECT Id, Timesheet__c, Line_Item_Status__c, Timesheet__r.Met_Weekly_Hours__c
            FROM Timesheet_Line_Item__c
            WHERE Timesheet__c IN :timesheetsToSync.keySet()
        ];

        Map<Id, Integer> totalCount = new Map<Id, Integer>();
        Map<Id, Integer> newCount = new Map<Id, Integer>();
        Map<Id, Integer> approvedCount = new Map<Id, Integer>();
        Map<Id, Boolean> weeklyHoursMet = new Map<Id, Boolean>();

        for (Timesheet_Line_Item__c li : allItems) {
            if (!totalCount.containsKey(li.Timesheet__c)) {
                totalCount.put(li.Timesheet__c, 0);
                newCount.put(li.Timesheet__c, 0);
                approvedCount.put(li.Timesheet__c, 0);
                weeklyHoursMet.put(li.Timesheet__c, li.Timesheet__r != null && li.Timesheet__r.Met_Weekly_Hours__c == true);
            }
            totalCount.put(li.Timesheet__c, totalCount.get(li.Timesheet__c) + 1);

            if (li.Line_Item_Status__c == 'New') {
                newCount.put(li.Timesheet__c, newCount.get(li.Timesheet__c) + 1);
            } else if (li.Line_Item_Status__c == 'Approved') {
                approvedCount.put(li.Timesheet__c, approvedCount.get(li.Timesheet__c) + 1);
            }
        }

        for (Timesheet__c ts : timesheetsToSync.values()) {
            // An unrelated save (for example the roll-up update after an Absence line is added, edited or
            // deleted) must not lower an Approved timesheet. Lowering is done by explicit status changes only.
            if (oldMap.get(ts.Id).Status__c == 'Approved') {
                continue;
            }
            if (totalCount.containsKey(ts.Id)) {
                Integer total = totalCount.get(ts.Id);
                Integer newItems = newCount.get(ts.Id);
                Integer approved = approvedCount.get(ts.Id);

                if (total == 0) {
                    continue;
                } else if (newItems == total) {
                    // A Submitted timesheet is sent back to New only by the manager's explicit reject, never by
                    // a save that merely finds every line New (legacy lines, or a New Absence line just added).
                    if (oldMap.get(ts.Id).Status__c != 'Submitted') {
                        ts.Status__c = 'New';
                    }
                } else {
                    String oldStatus = oldMap.get(ts.Id).Status__c;
                    Boolean alreadyApproved = oldStatus == 'Approved';
                    Integer submittedItems = total - newItems - approved;

                    if (approved == total && (weeklyHoursMet.get(ts.Id) == true || alreadyApproved)) {
                        // Approval rule: Approved needs every line Approved AND the weekly hours met. A timesheet
                        // that is already Approved stays Approved (an unrelated save must not undo an earlier approval).
                        ts.Status__c = 'Approved';
                    } else if (oldStatus == 'New' && submittedItems == 0) {
                        // A rejected timesheet that kept earlier Approved lines is New with no Submitted line,
                        // including when every remaining line is Approved but the weekly hours are not met.
                        // An unrelated save must not turn it into Submitted (that would also submit its New lines);
                        // it becomes Submitted when the employee actually submits a line.
                        ts.Status__c = 'New';
                    } else {
                        ts.Status__c = 'Submitted';
                    }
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
        // The approval controller sends its own (individual or bulk) notification after its DML.
        if (TimesheetNotifier.controllerManaged) {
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
            TimesheetNotifier.decidedWithNotes(rejectedIds, 'Rejected', notesByTs);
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