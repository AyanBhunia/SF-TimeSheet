/**
 * @description Background part of EmployeeAccrualRecalculator: recalculates every employee flagged
 * Accrual_Recalc_Pending__c, a few at a time (each one on its own, so a scope cannot reach a governor limit).
 * Started by the Employee trigger only when a change is too large to recalculate in the same transaction.
 * Needs no setup, schedule or Developer Console access. Running it twice is harmless.
 */
public without sharing class EmployeeAccrualRecalcBatch implements Database.Batchable<SObject> {

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id FROM Employee__c WHERE Accrual_Recalc_Pending__c = true
        ]);
    }

    public void execute(Database.BatchableContext bc, List<Employee__c> scope) {
        for (Employee__c emp : scope) {
            EmployeeAccrualRecalculator.refreshNow(new Set<Id>{ emp.Id });
        }
    }

    public void finish(Database.BatchableContext bc) {
    }
}
