public with sharing class EmployeeTriggerHandler extends TriggerHandler {

    protected override void beforeInsert() {
        checkUserDuplicationForEmployeeBeforeInsert((List<Employee__c>)Trigger.new);
        populateEmployeeFields((List<Employee__c>)Trigger.new);
        populateEmployeeName((List<Employee__c>)Trigger.new);
        populateClientManager((List<Employee__c>)Trigger.new);
        initialAccrualTotals((List<Employee__c>)Trigger.new);
    }

    protected override void beforeUpdate() {
        checkUserDuplicationForEmployeeBeforeUpdate((List<Employee__c>)Trigger.new);
        populateEmployeeFields((List<Employee__c>)Trigger.new);
        populateEmployeeName((List<Employee__c>)Trigger.new);
        populateClientManager((List<Employee__c>)Trigger.new);
    }

    protected override void afterUpdate() {
        refreshAccrualTotals((List<Employee__c>)Trigger.new, (Map<Id, Employee__c>)Trigger.oldMap);
    }

    /**
     * The stored totals (Total_Accrued_Hours__c, Total_Absence_Hours__c) are built from Extra_Accrued_Hours__c,
     * Extra_Absence_Hours__c and Accrual_Start_Date__c, so a change of any of them must refresh them. Detected by
     * comparing the new and old values (null counts as 0), so only the employees that really changed are
     * recalculated, and the recalculation's own update (which touches the totals only) never starts another one.
     */
    public static void refreshAccrualTotals(List<Employee__c> newList, Map<Id, Employee__c> oldMap) {
        Map<Id, Date> changed = new Map<Id, Date>();
        for (Employee__c emp : newList) {
            Employee__c old = oldMap == null ? null : oldMap.get(emp.Id);
            if (old == null) {
                continue; // new employees get their totals in before insert (initialAccrualTotals), no query needed
            }
            if (valueOf(emp.Extra_Accrued_Hours__c) != valueOf(old.Extra_Accrued_Hours__c)
                || valueOf(emp.Extra_Absence_Hours__c) != valueOf(old.Extra_Absence_Hours__c)
                || emp.Accrual_Start_Date__c != old.Accrual_Start_Date__c) {
                changed.put(emp.Id, emp.Accrual_Start_Date__c);
            }
        }
        EmployeeAccrualRecalculator.recalculate(changed);
    }

    /**
     * A new employee has no timesheets, so with an Accrual Start Date its totals are exactly its extra hours (what
     * AccrualCalculationService gives an employee without approved timesheets). Set in memory before the insert: no
     * query, no DML.
     */
    public static void initialAccrualTotals(List<Employee__c> newList) {
        for (Employee__c emp : newList) {
            if (emp.Accrual_Start_Date__c != null) {
                emp.Total_Accrued_Hours__c = valueOf(emp.Extra_Accrued_Hours__c);
                emp.Total_Absence_Hours__c = valueOf(emp.Extra_Absence_Hours__c);
            }
        }
    }

    private static Decimal valueOf(Decimal hours) {
        return hours == null ? 0 : hours;
    }

    public static void populateClientManager(List<Employee__c> newList) {
        Set<Id> managerIds = new Set<Id>();
        for (Employee__c e : newList) {
            if (e.Manager__c != null && (e.Client_Manager__c == null || e.Client_Manager_email__c == null)) {
                managerIds.add(e.Manager__c);
            }
        }
        if (managerIds.isEmpty()) return;

        Map<Id, User> usersById = new Map<Id, User>(
            [SELECT Id, Email FROM User WHERE Id IN :managerIds]
        );

        for (Employee__c e : newList) {
            if (e.Manager__c != null && (e.Client_Manager__c == null || e.Client_Manager_email__c == null)) {
                User mgr = usersById.get(e.Manager__c);
                if (mgr != null) {
                    e.Client_Manager__c = mgr.Id;
                    e.Client_Manager_email__c = mgr.Email;
                }
            }
        }
    }

    public static void populateEmployeeFields(List<Employee__c> empList) {
        Set<Id> userIds = new Set<Id>();
        for (Employee__c emp : empList) {
            if (emp.User__c != null) {
                userIds.add(emp.User__c);
            	}
        	}  

        if (!userIds.isEmpty()) {
            Map<Id, User> userMap = new Map<Id, User>([
                SELECT Id, FirstName, LastName, ManagerId
                FROM User
                WHERE Id IN :userIds
            ]);

            for (Employee__c emp : empList) {
                if (emp.User__c != null && userMap.containsKey(emp.User__c)) {
                    User u = userMap.get(emp.User__c);
                    // Only map fields from User (not overwriting Name anymore)
                    // Keep a manually set manager when the User has none.
                    if (u.ManagerId != null) {
                        emp.Manager__c = u.ManagerId;
                    }
                    emp.OwnerId   = u.Id;
            	}
        	}
       }
    }
    
    // 🔹 Always set Employee Name = First_Name__c + Last_Name__c
    public static void populateEmployeeName(List<Employee__c> empList) {
        for (Employee__c emp : empList) {
            String firstName = emp.First_Name__c;
            String lastName  = emp.Last_Name__c;

            if (String.isNotBlank(firstName) || String.isNotBlank(lastName)) {
                emp.Name = (String.isNotBlank(firstName) ? firstName : '') +
                           (String.isNotBlank(lastName)  ? ' ' + lastName : '');
            }
        }
    }
    
    public static void checkUserDuplicationForEmployeeBeforeInsert(List<Employee__c	> employees){
        Map<Id, Employee__c> userEmployeeMap = getUserEmployeeMapForBeforeInsert(employees);
        if (userEmployeeMap.size() > 0){
            for(Employee__c	 employee : employees){
            	if(employee.User__c != null && userEmployeeMap.get(employee.User__c) != null){
                	employee.User__c.addError('An Employee with same user already exists');
            	}
        	}  
        }
    }
    
    public static void checkUserDuplicationForEmployeeBeforeUpdate(List<Employee__c> employees){
        Map<Id, Employee__c> userEmployeeMap = getUserEmployeeMapForBeforeUpdate(employees);
        if (userEmployeeMap.size() > 0){
            for(Employee__c	 employee : employees){
            	if(employee.User__c != null && userEmployeeMap.get(employee.User__c) != null && employee.Id != userEmployeeMap.get(employee.User__c).Id  ){
                	employee.User__c.addError('An Employee with same user already exists');
            	}
        	}
       }
    }
    
    private static Map<Id, Employee__c> getUserEmployeeMapForBeforeInsert(List<Employee__c> employees){
        Map<Id, Employee__c> userEmployeeMap = new Map<Id, Employee__c>();
        if(Employee__c.SObjectType.getDescribe().isCreateable() 
            && Schema.SObjectType.Employee__c.fields.User__c.isCreateable()) {
                userEmployeeMap = getUserEmployeeMap(employees);                                  
        } else{
            addError(employees);
        }
        return userEmployeeMap;
    }
    
    private static Map<Id, Employee__c> getUserEmployeeMapForBeforeUpdate(List<Employee__c> employees){
        // Only a change of User__c needs this check. System updates such as the accrual totals written when a
        // timesheet is approved leave it unchanged, and the user behind them need not have Edit on Employee.
        if (Trigger.oldMap != null) {
            List<Employee__c> userChanged = new List<Employee__c>();
            for (Employee__c employee : employees) {
                if (employee.User__c != ((Employee__c) Trigger.oldMap.get(employee.Id)).User__c) {
                    userChanged.add(employee);
                }
            }
            if (userChanged.isEmpty()) {
                return new Map<Id, Employee__c>();
            }
            employees = userChanged;
        }
        Map<Id, Employee__c> userEmployeeMap = new Map<Id, Employee__c>();
        if(Employee__c.SObjectType.getDescribe().isUpdateable() 
            && Schema.SObjectType.Employee__c.fields.User__c.isUpdateable()) {
                userEmployeeMap = getUserEmployeeMap(employees);
        } else{
            addError(employees);
        }
        return userEmployeeMap;
    }

    private static Map<Id, Employee__c> getUserEmployeeMap(List<Employee__c> employees){
        Map<Id, Employee__c> userEmployeeMap = new Map<Id, Employee__c>();
        Map<Id, Employee__c> employeeMap = new Map<Id, Employee__c>([SELECT
                                                            Id,
                                                            User__c
                                                            FROM Employee__c
                                                            WHERE User__c = : getUserIds(employees)
                                                            WITH SECURITY_ENFORCED]);
        if(employeeMap != null && employeeMap.size() > 0){
            for(Id id : employeeMap.keySet()){
                userEmployeeMap.put(employeeMap.get(id).User__c, employeeMap.get(id));
            }
        }
        return userEmployeeMap;
    }

    private static List<Id> getUserIds(List<Employee__c> employees){
        List<Id> userIds = new List<Id>();
        for(Employee__c	 employee : employees){
            if (employee.User__c != null) {
                userIds.add(employee.User__c);
            }
        }
        return userIds;
    }

    private static void addError(List<Employee__c> employees){
        for(Employee__c	 employee : employees){
            employee.addError('You do not have access, Please contact system admin');
        }
    }
}