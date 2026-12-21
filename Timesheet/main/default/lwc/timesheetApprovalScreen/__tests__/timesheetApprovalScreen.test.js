import { createElement } from '@lwc/engine-dom';
import TimesheetApprovalScreen from 'c/timesheetApprovalScreen';
import getTimesheetData from '@salesforce/apex/TimesheetApprovalController.getTimesheetData';
import getApprovalSummary from '@salesforce/apex/TimesheetApprovalController.getApprovalSummary';
import approveLineItems from '@salesforce/apex/TimesheetApprovalController.approveLineItems';
import rejectLineItemsWithNotes from '@salesforce/apex/TimesheetApprovalController.rejectLineItemsWithNotes';
import approveTimesheets from '@salesforce/apex/TimesheetApprovalController.approveTimesheets';

jest.mock('@salesforce/apex/TimesheetApprovalController.getTimesheetData', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/TimesheetApprovalController.getApprovalSummary', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/TimesheetApprovalController.approveLineItems', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/TimesheetApprovalController.rejectLineItemsWithNotes', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/TimesheetApprovalController.approveTimesheets', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/TimesheetApprovalController.rejectTimesheets', () => ({ default: jest.fn() }), { virtual: true });

// The ShowToastEvent stub shipped with sfdx-lwc-jest drops its argument, so event.detail is null. This mock keeps
// the title / message / variant in detail, as the real event does, so tests can read what the screen toasted.
jest.mock('lightning/platformShowToastEvent', () => ({
    ShowToastEvent: class extends CustomEvent {
        constructor(detail) {
            super('lightning__showtoast', { detail, composed: true, cancelable: true, bubbles: true });
        }
    }
}), { virtual: true });

const flushPromises = () => new Promise(resolve => setTimeout(resolve, 0));

const lineItem = n => ({
    Id: 'L' + n,
    Type__c: 'Project',
    Project__c: 'P1',
    Project__r: { Name: 'Proj A' },
    Duration__c: 8,
    Date__c: '2026-12-01',
    Line_Item_Status__c: 'Submitted',
    Activity__c: 'Dev'
});

const tableData = lineCount => ({
    rows: [
        {
            id: 'T1_Proj A',
            timesheetId: 'T1',
            timesheetName: 'TS-1',
            employeeId: 'E1',
            employeeName: 'Emp One',
            projectName: 'Proj A',
            timesheetStatus: 'Submitted',
            startDate: '2026-12-01',
            isPartialAllowed: true,
            duration: 8 * lineCount,
            lineItems: Array.from({ length: lineCount }, (_, i) => lineItem(i + 1))
        }
    ],
    timesheetNames: ['TS-1']
});

const deferred = () => {
    let resolve;
    let reject;
    const promise = new Promise((res, rej) => {
        resolve = res;
        reject = rej;
    });
    return { promise, resolve, reject };
};

const cardValue = (element, id) =>
    element.shadowRoot.querySelector(`[data-id="${id}"] .tli-summary-value`).textContent;

const mount = async () => {
    const element = createElement('c-timesheet-approval-screen', { is: TimesheetApprovalScreen });
    document.body.appendChild(element);
    await flushPromises();
    return element;
};

// Stubbed lightning-* components keep label / name as properties, not attributes.
const findByProp = (element, selector, prop, value) =>
    Array.from(element.shadowRoot.querySelectorAll(selector)).find(el => el[prop] === value);

// Row checkboxes only (the header select-all checkbox has no data-id).
const rowCheckboxes = element => element.shadowRoot.querySelectorAll('input.tli-col-checkbox[data-id]');

const changeDateRange = async (element, value) => {
    const combobox = findByProp(element, 'lightning-combobox', 'name', 'dateRange');
    combobox.dispatchEvent(new CustomEvent('change', { detail: { value } }));
    await flushPromises();
};

describe('c-timesheet-approval-screen summary cards', () => {
    beforeEach(() => {
        window.localStorage.clear();
        getTimesheetData.mockReset();
        getApprovalSummary.mockReset();
        approveLineItems.mockReset();
        rejectLineItemsWithNotes.mockReset();
        getTimesheetData.mockResolvedValue(tableData(2));
        getApprovalSummary.mockResolvedValue({ total: 10, approved: 3, pending: 7 });
    });

    afterEach(() => {
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
    });

    it('loads the summary once with the screen filters and shows the three cards', async () => {
        const element = await mount();

        expect(getApprovalSummary).toHaveBeenCalledTimes(1);
        expect(getApprovalSummary).toHaveBeenCalledWith({
            dateRange: 'Current Week',
            customStartDate: null,
            customEndDate: null,
            employeeSearch: null,
            projectName: null
        });
        expect(cardValue(element, 'summary-total')).toBe('10');
        expect(cardValue(element, 'summary-approved')).toBe('3');
        expect(cardValue(element, 'summary-pending')).toBe('7');
    });

    it('refreshes the summary when the date range changes', async () => {
        const element = await mount();
        getApprovalSummary.mockResolvedValue({ total: 5, approved: 1, pending: 4 });

        await changeDateRange(element, 'All Pending');

        expect(getApprovalSummary).toHaveBeenCalledTimes(2);
        expect(getApprovalSummary.mock.calls[1][0].dateRange).toBe('All Pending');
        expect(cardValue(element, 'summary-total')).toBe('5');
        expect(cardValue(element, 'summary-pending')).toBe('4');
    });

    it('loads table and summary together for Custom only once both dates are entered', async () => {
        const element = await mount();
        await changeDateRange(element, 'Custom');
        expect(getTimesheetData).toHaveBeenCalledTimes(1);
        expect(getApprovalSummary).toHaveBeenCalledTimes(1);

        const setDate = async (name, value) => {
            const input = findByProp(element, 'lightning-input', 'name', name);
            input.dispatchEvent(new CustomEvent('change', { detail: { value } }));
            await flushPromises();
        };

        // One date only: neither the table nor the summary reloads.
        await setDate('startDate', '2026-12-01');
        expect(getTimesheetData).toHaveBeenCalledTimes(1);
        expect(getApprovalSummary).toHaveBeenCalledTimes(1);

        // Both dates: both reload with the same range.
        await setDate('endDate', '2026-12-07');
        expect(getTimesheetData).toHaveBeenCalledTimes(2);
        expect(getApprovalSummary).toHaveBeenCalledTimes(2);
        expect(getApprovalSummary.mock.calls[1][0]).toMatchObject({
            dateRange: 'Custom',
            customStartDate: '2026-12-01',
            customEndDate: '2026-12-07'
        });
        expect(getTimesheetData.mock.calls[1][0]).toMatchObject({
            dateRange: 'Custom',
            customStartDate: '2026-12-01',
            customEndDate: '2026-12-07'
        });
    });

    it('ignores an older summary response that arrives after a newer one', async () => {
        const first = deferred();
        const second = deferred();
        getApprovalSummary.mockReset();
        getApprovalSummary
            .mockReturnValueOnce(first.promise)
            .mockReturnValueOnce(second.promise);

        const element = await mount();
        await changeDateRange(element, 'Last Week');

        second.resolve({ total: 2, approved: 1, pending: 1 });
        await flushPromises();
        first.resolve({ total: 99, approved: 90, pending: 9 });
        await flushPromises();

        expect(cardValue(element, 'summary-total')).toBe('2');
        expect(cardValue(element, 'summary-approved')).toBe('1');
        expect(cardValue(element, 'summary-pending')).toBe('1');
    });

    it('shows "-" and keeps the table when the summary fails', async () => {
        getApprovalSummary.mockRejectedValue({ body: { message: 'boom' } });

        const element = await mount();

        expect(cardValue(element, 'summary-total')).toBe('-');
        expect(cardValue(element, 'summary-approved')).toBe('-');
        expect(cardValue(element, 'summary-pending')).toBe('-');
        expect(rowCheckboxes(element).length).toBe(2);
    });

    it('does not ask for the summary again on Load More', async () => {
        getTimesheetData.mockResolvedValue(tableData(60));
        const element = await mount();
        expect(getApprovalSummary).toHaveBeenCalledTimes(1);

        const loadMore = findByProp(element, 'lightning-button', 'label', 'Load More');
        expect(loadMore).not.toBeNull();
        loadMore.click();
        await new Promise(resolve => setTimeout(resolve, 50));

        expect(getApprovalSummary).toHaveBeenCalledTimes(1);
        expect(getTimesheetData).toHaveBeenCalledTimes(1);
    });

    it('refreshes table and summary after Approve', async () => {
        approveLineItems.mockResolvedValue('Success');
        const element = await mount();

        const checkbox = rowCheckboxes(element)[0];
        checkbox.checked = true;
        checkbox.dispatchEvent(new CustomEvent('change'));
        await flushPromises();

        getApprovalSummary.mockResolvedValue({ total: 10, approved: 4, pending: 6 });
        element.shadowRoot.querySelector('button.tli-approve-btn').click();
        await flushPromises();
        expect(approveLineItems).not.toHaveBeenCalled();
        findByProp(element, 'lightning-button', 'label', 'Confirm Approval').click();
        await flushPromises();
        await flushPromises();

        expect(approveLineItems).toHaveBeenCalledTimes(1);
        expect(getTimesheetData).toHaveBeenCalledTimes(2);
        expect(getApprovalSummary).toHaveBeenCalledTimes(2);
        expect(cardValue(element, 'summary-approved')).toBe('4');
        expect(cardValue(element, 'summary-pending')).toBe('6');
    });

    it('refreshes table and summary after Reject', async () => {
        rejectLineItemsWithNotes.mockResolvedValue('Success');
        const element = await mount();

        const checkbox = rowCheckboxes(element)[0];
        checkbox.checked = true;
        checkbox.dispatchEvent(new CustomEvent('change'));
        await flushPromises();

        element.shadowRoot.querySelector('button.tli-reject-btn').click();
        await flushPromises();

        const reason = findByProp(element, 'lightning-input', 'label', 'Rejection Reason');
        reason.value = 'Wrong hours';
        reason.dispatchEvent(new CustomEvent('change'));
        await flushPromises();

        getApprovalSummary.mockResolvedValue({ total: 8, approved: 3, pending: 5 });
        findByProp(element, 'lightning-button', 'label', 'Confirm Reject').click();
        await flushPromises();
        await flushPromises();

        expect(rejectLineItemsWithNotes).toHaveBeenCalledTimes(1);
        expect(getTimesheetData).toHaveBeenCalledTimes(2);
        expect(getApprovalSummary).toHaveBeenCalledTimes(2);
        expect(cardValue(element, 'summary-total')).toBe('8');
        expect(cardValue(element, 'summary-pending')).toBe('5');
    });
});

// ------------------------------------------------------------------ bulk approve confirmation modal
describe('c-timesheet-approval-screen bulk approve modal', () => {
    const nonPartialData = () => {
        const data = tableData(2);
        data.rows[0].isPartialAllowed = false;
        return data;
    };

    const selectFirstRow = async element => {
        const checkbox = rowCheckboxes(element)[0];
        checkbox.checked = true;
        checkbox.dispatchEvent(new CustomEvent('change'));
        await flushPromises();
    };

    const openApprove = async element => {
        element.shadowRoot.querySelector('button.tli-approve-btn').click();
        await flushPromises();
    };

    const confirmApproval = () => flushPromises();
    const modal = element => element.shadowRoot.querySelector('section.slds-modal');
    const confirmButton = element => findByProp(element, 'lightning-button', 'label', 'Confirm Approval');
    const modalText = element => modal(element).textContent.replace(/\s+/g, ' ');

    beforeEach(() => {
        window.localStorage.clear();
        [getTimesheetData, getApprovalSummary, approveLineItems, approveTimesheets, rejectLineItemsWithNotes]
            .forEach(m => m.mockReset());
        getTimesheetData.mockResolvedValue(tableData(2));
        getApprovalSummary.mockResolvedValue({ total: 10, approved: 3, pending: 7 });
    });

    afterEach(() => {
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
    });

    it('opens the modal on Approve without calling Apex (Partial ON shows line items)', async () => {
        const element = await mount();
        await selectFirstRow(element);
        await openApprove(element);

        expect(modal(element)).not.toBeNull();
        expect(modalText(element)).toContain('Bulk Approve Records');
        expect(modalText(element)).toContain('You have selected 1 line item(s) to approve.');
        expect(modalText(element)).not.toContain('timesheet(s)');
        expect(findByProp(element, 'lightning-input', 'label', 'Rejection Reason')).toBeUndefined();
        expect(confirmButton(element).variant).toBe('success');
        expect(approveLineItems).not.toHaveBeenCalled();
        expect(approveTimesheets).not.toHaveBeenCalled();
    });

    it('Cancel and X close the modal without calling Apex', async () => {
        const element = await mount();
        await selectFirstRow(element);

        await openApprove(element);
        findByProp(element, 'lightning-button', 'label', 'Cancel').click();
        await flushPromises();
        expect(modal(element)).toBeNull();

        await openApprove(element);
        element.shadowRoot.querySelector('button.slds-modal__close').click();
        await flushPromises();
        expect(modal(element)).toBeNull();

        expect(approveLineItems).not.toHaveBeenCalled();
        expect(approveTimesheets).not.toHaveBeenCalled();
    });

    it('Partial ON: Confirm Approval calls approveLineItems, closes the modal and refreshes', async () => {
        approveLineItems.mockResolvedValue('Success');
        const element = await mount();
        await selectFirstRow(element);
        await openApprove(element);
        confirmButton(element).click();
        await confirmApproval();
        await flushPromises();

        expect(approveLineItems).toHaveBeenCalledTimes(1);
        expect(approveLineItems).toHaveBeenCalledWith({ lineItemIds: ['L1'] });
        expect(approveTimesheets).not.toHaveBeenCalled();
        expect(modal(element)).toBeNull();
        expect(getTimesheetData).toHaveBeenCalledTimes(2);
    });

    it('Partial OFF: shows the timesheet count and calls approveTimesheets', async () => {
        getTimesheetData.mockResolvedValue(nonPartialData());
        approveTimesheets.mockResolvedValue('Success');
        const element = await mount();
        await selectFirstRow(element);
        await openApprove(element);

        expect(modalText(element)).toContain('You have selected 1 timesheet(s) to approve.');
        expect(modalText(element)).not.toContain('line item(s)');

        confirmButton(element).click();
        await flushPromises();
        await flushPromises();

        expect(approveTimesheets).toHaveBeenCalledWith({ timesheetIds: ['T1'] });
        expect(approveLineItems).not.toHaveBeenCalled();
        expect(modal(element)).toBeNull();
    });

    it('keeps the modal open and shows an error toast when approval fails', async () => {
        approveLineItems.mockRejectedValue({ body: { message: 'Approval boom' } });
        const element = await mount();
        const toasts = [];
        element.addEventListener('lightning__showtoast', e => toasts.push(e.detail));
        await selectFirstRow(element);
        await openApprove(element);
        confirmButton(element).click();
        await flushPromises();
        await flushPromises();

        expect(modal(element)).not.toBeNull();
        expect(toasts.some(t => t.variant === 'error' && t.message === 'Approval boom')).toBe(true);
        expect(getTimesheetData).toHaveBeenCalledTimes(1);
        // the guard resets, so the button is usable again
        expect(confirmButton(element).disabled).toBeFalsy();
    });

    it('ignores repeated Confirm clicks while approval is in progress', async () => {
        const pending = deferred();
        approveLineItems.mockReturnValue(pending.promise);
        const element = await mount();
        await selectFirstRow(element);
        await openApprove(element);

        const btn = confirmButton(element);
        btn.click();
        btn.click();
        await flushPromises();

        expect(approveLineItems).toHaveBeenCalledTimes(1);
        expect(confirmButton(element).disabled).toBe(true);

        pending.resolve('Success');
        await flushPromises();
        await flushPromises();
        expect(approveLineItems).toHaveBeenCalledTimes(1);
    });

    it('Reject still requires a reason and works after an Approve modal was opened', async () => {
        rejectLineItemsWithNotes.mockResolvedValue('Success');
        const element = await mount();
        await selectFirstRow(element);

        await openApprove(element);
        findByProp(element, 'lightning-button', 'label', 'Cancel').click();
        await flushPromises();

        element.shadowRoot.querySelector('button.tli-reject-btn').click();
        await flushPromises();
        expect(modalText(element)).toContain('Bulk Reject Records');
        expect(findByProp(element, 'lightning-input', 'label', 'Rejection Reason')).toBeDefined();

        findByProp(element, 'lightning-button', 'label', 'Confirm Reject').click();
        await flushPromises();
        expect(rejectLineItemsWithNotes).not.toHaveBeenCalled(); // reason is mandatory

        const reason = findByProp(element, 'lightning-input', 'label', 'Rejection Reason');
        reason.value = 'Wrong hours';
        reason.dispatchEvent(new CustomEvent('change'));
        await flushPromises();
        findByProp(element, 'lightning-button', 'label', 'Confirm Reject').click();
        await flushPromises();
        await flushPromises();

        expect(rejectLineItemsWithNotes).toHaveBeenCalledTimes(1);
        expect(approveLineItems).not.toHaveBeenCalled();
    });
});

// ------------------------------------------------------------------ column filter popups

const richLine = (n, date, duration, activity, status, project) => ({
    Id: 'L' + n,
    Type__c: 'Project',
    Project__c: 'P1',
    Project__r: { Name: project },
    Duration__c: duration,
    Date__c: date,
    Line_Item_Status__c: status,
    Activity__c: activity
});

const richData = () => ({
    rows: [
        {
            id: 'T1_Alpha', timesheetId: 'T1', timesheetName: 'TS-1', employeeId: 'E1',
            employeeName: 'Alice Smith', projectName: 'Alpha', timesheetStatus: 'Submitted',
            startDate: '2026-12-01', isPartialAllowed: true, duration: 12,
            lineItems: [
                richLine(1, '2026-12-01', 8, 'Design', 'Submitted', 'Alpha'),
                richLine(2, '2026-12-02', 4, 'Testing', 'Submitted', 'Alpha')
            ]
        },
        {
            id: 'T2_Beta', timesheetId: 'T2', timesheetName: 'TS-2', employeeId: 'E2',
            employeeName: 'Bob Jones', projectName: 'Beta Project', timesheetStatus: 'Submitted',
            startDate: '2026-12-03', isPartialAllowed: true, duration: 6,
            lineItems: [richLine(3, '2026-12-03', 6, 'Design', 'Submitted', 'Beta Project')]
        },
        {
            id: 'T3_Alpha', timesheetId: 'T3', timesheetName: 'TS-3', employeeId: 'E3',
            employeeName: 'carol White', projectName: 'Alpha', timesheetStatus: 'Submitted',
            startDate: '2026-12-04', isPartialAllowed: true, duration: 8,
            lineItems: [richLine(4, '2026-12-04', 8, 'Review', 'Approved', 'Alpha')]
        }
    ],
    timesheetNames: ['TS-1', 'TS-2', 'TS-3']
});

const filterBtn = (element, colId) =>
    element.shadowRoot.querySelector(`button.tli-col-filter-btn[data-col-id="${colId}"]`);
const openPopups = element => element.shadowRoot.querySelectorAll('.tli-filter-dropdown');
const popupOf = (element, colId) =>
    filterBtn(element, colId).closest('.tli-col-filter-wrap').querySelector('.tli-filter-dropdown');
const clickFilter = async (element, colId) => {
    filterBtn(element, colId).click();
    await flushPromises();
};
const typeSearch = async (element, colId, text) => {
    const input = popupOf(element, colId).querySelector('input.tli-filter-search');
    input.value = text;
    input.dispatchEvent(new CustomEvent('input'));
    await flushPromises();
};
const optionLabels = (element, colId) =>
    Array.from(popupOf(element, colId).querySelectorAll('.tli-filter-opt-label')).map(l => l.textContent.trim());
const optionBox = (element, colId, label) =>
    Array.from(popupOf(element, colId).querySelectorAll('label.tli-filter-item')).find(
        l => l.textContent.trim() === label
    ).querySelector('input');
const clickLink = async (element, colId, text) => {
    Array.from(popupOf(element, colId).querySelectorAll('button.tli-filter-link'))
        .find(b => b.textContent.trim() === text)
        .click();
    await flushPromises();
};
const toggleOption = async (element, colId, label, checked) => {
    const box = optionBox(element, colId, label);
    box.checked = checked;
    box.dispatchEvent(new CustomEvent('change', { bubbles: true }));
    await flushPromises();
};
const visibleRowCount = element => element.shadowRoot.querySelectorAll('tbody tr').length;

describe('c-timesheet-approval-screen column filter popups', () => {
    beforeEach(() => {
        window.localStorage.clear();
        getTimesheetData.mockReset();
        getApprovalSummary.mockReset();
        getTimesheetData.mockResolvedValue(richData());
        getApprovalSummary.mockResolvedValue({ total: 4, approved: 1, pending: 3 });
    });

    afterEach(() => {
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
    });

    it('every one of the six column popups has its own Search Values input', async () => {
        const element = await mount();
        for (const colId of ['employeeName', 'date', 'projectName', 'activityName', 'duration', 'status']) {
            await clickFilter(element, colId);
            expect(popupOf(element, colId).querySelector('input.tli-filter-search')).not.toBeNull();
        }
    });

    it('searches each column: partial, case-insensitive, dates and numbers', async () => {
        const element = await mount();

        await clickFilter(element, 'employeeName');
        await typeSearch(element, 'employeeName', 'CAROL');
        expect(optionLabels(element, 'employeeName')).toEqual(['carol White']);

        await clickFilter(element, 'date'); // switches popup
        await typeSearch(element, 'date', '12-03');
        expect(optionLabels(element, 'date').length).toBe(1);
        expect(optionLabels(element, 'date')[0]).toContain('12-03');

        await clickFilter(element, 'projectName');
        await typeSearch(element, 'projectName', 'bet');
        expect(optionLabels(element, 'projectName')).toEqual(['Beta Project']);

        await clickFilter(element, 'activityName');
        await typeSearch(element, 'activityName', 'sTiN');
        expect(optionLabels(element, 'activityName')).toEqual(['Testing']);

        await clickFilter(element, 'duration');
        await typeSearch(element, 'duration', '6');
        expect(optionLabels(element, 'duration').every(l => l.includes('6'))).toBe(true);
        expect(optionLabels(element, 'duration').length).toBeGreaterThan(0);

        await clickFilter(element, 'status');
        await typeSearch(element, 'status', 'appro');
        expect(optionLabels(element, 'status')).toEqual(['Approved']);
    });

    it('shows the matching count and a no-match message, and restores everything when cleared', async () => {
        const element = await mount();
        await clickFilter(element, 'employeeName');
        expect(popupOf(element, 'employeeName').querySelector('.tli-filter-count').textContent).toBe('3 values');

        await typeSearch(element, 'employeeName', 'bob');
        expect(popupOf(element, 'employeeName').querySelector('.tli-filter-count').textContent).toBe('1 of 3 values');

        await typeSearch(element, 'employeeName', 'zzz');
        expect(optionLabels(element, 'employeeName')).toEqual([]);
        expect(popupOf(element, 'employeeName').querySelector('.tli-filter-empty').textContent).toBe('No matching values');

        await typeSearch(element, 'employeeName', '');
        expect(optionLabels(element, 'employeeName').length).toBe(3);
        expect(popupOf(element, 'employeeName').querySelector('.tli-filter-empty')).toBeNull();
    });

    it('searching alone never changes selections; clearing the search keeps them', async () => {
        const element = await mount();
        expect(visibleRowCount(element)).toBe(3);
        await clickFilter(element, 'employeeName');
        await toggleOption(element, 'employeeName', 'Bob Jones', false); // 2 rows left (Approved lines are hidden by the default status filter)

        await typeSearch(element, 'employeeName', 'alice');
        expect(visibleRowCount(element)).toBe(2);
        await typeSearch(element, 'employeeName', '');
        expect(optionBox(element, 'employeeName', 'Bob Jones').checked).toBe(false);
        expect(optionBox(element, 'employeeName', 'Alice Smith').checked).toBe(true);
        expect(visibleRowCount(element)).toBe(2);
    });

    it('Select All / Clear All act on the search results only, keeping other selections', async () => {
        const element = await mount();
        await clickFilter(element, 'projectName');

        // Nothing selected, then search "alpha" and Select All -> only Alpha is selected.
        await clickLink(element, 'projectName', 'Clear All');
        expect(visibleRowCount(element)).toBe(0);
        await typeSearch(element, 'projectName', 'alpha');
        await clickLink(element, 'projectName', 'Select All');
        expect(optionBox(element, 'projectName', 'Alpha').checked).toBe(true);
        await typeSearch(element, 'projectName', '');
        expect(optionBox(element, 'projectName', 'Beta Project').checked).toBe(false);
        expect(visibleRowCount(element)).toBe(2);

        // Select everything, search "beta", Clear All -> only Beta is removed.
        await clickLink(element, 'projectName', 'Select All');
        expect(visibleRowCount(element)).toBe(3);
        await typeSearch(element, 'projectName', 'beta');
        await clickLink(element, 'projectName', 'Clear All');
        await typeSearch(element, 'projectName', '');
        expect(optionBox(element, 'projectName', 'Beta Project').checked).toBe(false);
        expect(optionBox(element, 'projectName', 'Alpha').checked).toBe(true);
        expect(visibleRowCount(element)).toBe(2);

        // Without search text they keep their whole-column behaviour.
        await clickLink(element, 'projectName', 'Clear All');
        expect(visibleRowCount(element)).toBe(0);
        await clickLink(element, 'projectName', 'Select All');
        expect(visibleRowCount(element)).toBe(3);
    });

    it('opens only one popup at a time and the icon toggles it', async () => {
        const element = await mount();
        await clickFilter(element, 'employeeName');
        expect(openPopups(element).length).toBe(1);

        await clickFilter(element, 'projectName');
        expect(openPopups(element).length).toBe(1);
        expect(popupOf(element, 'employeeName')).toBeNull();
        expect(popupOf(element, 'projectName')).not.toBeNull();

        for (const colId of ['activityName', 'date', 'duration', 'status']) {
            await clickFilter(element, colId);
            expect(openPopups(element).length).toBe(1);
            expect(popupOf(element, colId)).not.toBeNull();
        }

        await clickFilter(element, 'status'); // same icon again
        expect(openPopups(element).length).toBe(0);
    });

    it('closes the popup on an outside click but not on a click inside it', async () => {
        const element = await mount();
        await clickFilter(element, 'employeeName');

        popupOf(element, 'employeeName').querySelector('input.tli-filter-search').click();
        await flushPromises();
        expect(openPopups(element).length).toBe(1);

        document.body.click();
        await flushPromises();
        expect(openPopups(element).length).toBe(0);
    });

    it('keeps selections and each column search text while switching popups', async () => {
        const element = await mount();
        await clickFilter(element, 'employeeName');
        await typeSearch(element, 'employeeName', 'o');
        await toggleOption(element, 'employeeName', 'Bob Jones', false);

        await clickFilter(element, 'projectName');
        await typeSearch(element, 'projectName', 'alp');
        expect(popupOf(element, 'projectName').querySelector('input.tli-filter-search').value).toBe('alp');

        await clickFilter(element, 'employeeName');
        expect(popupOf(element, 'employeeName').querySelector('input.tli-filter-search').value).toBe('o');
        expect(optionBox(element, 'employeeName', 'Bob Jones').checked).toBe(false);
        await clickFilter(element, 'projectName');
        expect(popupOf(element, 'projectName').querySelector('input.tli-filter-search').value).toBe('alp');
    });

    it('combines several column filters with AND', async () => {
        const element = await mount();
        expect(visibleRowCount(element)).toBe(3); // Approved lines are hidden by the default status filter

        await clickFilter(element, 'projectName');
        await toggleOption(element, 'projectName', 'Beta Project', false); // Alice's two lines remain
        expect(visibleRowCount(element)).toBe(2);

        await clickFilter(element, 'activityName');
        await toggleOption(element, 'activityName', 'Design', false); // removes Alice's Design line
        expect(visibleRowCount(element)).toBe(1);

        await clickFilter(element, 'employeeName');
        await toggleOption(element, 'employeeName', 'Alice Smith', false); // nothing satisfies all three
        expect(visibleRowCount(element)).toBe(0);
    });
});

describe('c-timesheet-approval-screen selected-count badge in the record banner', () => {
    beforeEach(() => {
        window.localStorage.clear();
        getTimesheetData.mockReset();
        getApprovalSummary.mockReset();
        getTimesheetData.mockResolvedValue(tableData(120));
        getApprovalSummary.mockResolvedValue({ total: 120, approved: 0, pending: 120 });
    });

    afterEach(() => {
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
    });

    const banner = element => element.shadowRoot.querySelector('.tli-sticky-banner');
    const bannerText = element => banner(element).querySelector('.tli-banner-text').textContent.trim();
    const badge = element => banner(element).querySelector('[data-id="selected-badge"]');
    const selectAllBox = element => element.shadowRoot.querySelector('input.tli-col-checkbox:not([data-id])');
    const setChecked = async (box, checked) => {
        box.checked = checked;
        box.dispatchEvent(new CustomEvent('change'));
        await flushPromises();
    };
    const clickLoadMore = async element => {
        findByProp(element, 'lightning-button', 'label', 'Load More').click();
        await new Promise(resolve => setTimeout(resolve, 50));
    };

    it('shows the unchanged pagination message and no badge while nothing is selected', async () => {
        const element = await mount();

        expect(bannerText(element)).toBe('Showing first 50 of 120 records. Use Load More below to see the next 50.');
        expect(badge(element)).toBeNull();
    });

    it('Select All selects the 50 loaded records and shows "50 selected" in the same banner', async () => {
        const element = await mount();

        await setChecked(selectAllBox(element), true);

        expect(element.shadowRoot.querySelectorAll('.tli-sticky-banner').length).toBe(1);
        expect(bannerText(element)).toBe('Showing first 50 of 120 records.');
        expect(badge(element).textContent).toContain('50 selected');
        expect(badge(element).querySelector('lightning-icon').iconName).toBe('utility:check');
    });

    it('updates the count as single rows are deselected and selected', async () => {
        const element = await mount();
        await setChecked(selectAllBox(element), true);

        await setChecked(rowCheckboxes(element)[0], false);
        expect(badge(element).textContent).toContain('49 selected');

        await setChecked(rowCheckboxes(element)[0], true);
        expect(badge(element).textContent).toContain('50 selected');
    });

    it('hides the badge and restores the original message when everything is deselected', async () => {
        const element = await mount();
        await setChecked(selectAllBox(element), true);
        expect(badge(element)).not.toBeNull();

        await setChecked(selectAllBox(element), false);

        expect(badge(element)).toBeNull();
        expect(bannerText(element)).toBe('Showing first 50 of 120 records. Use Load More below to see the next 50.');
    });

    it('Load More keeps the earlier selection, leaves new rows unchecked and keeps the count', async () => {
        const element = await mount();
        await setChecked(selectAllBox(element), true);

        await clickLoadMore(element);

        const boxes = rowCheckboxes(element);
        expect(boxes.length).toBe(100);
        expect(Array.from(boxes).slice(0, 50).every(box => box.checked)).toBe(true);
        expect(Array.from(boxes).slice(50).some(box => box.checked)).toBe(false);
        expect(bannerText(element)).toBe('Showing 100 of 120 records.');
        expect(badge(element).textContent).toContain('50 selected');

        await setChecked(boxes[60], true);
        expect(badge(element).textContent).toContain('51 selected');
    });

    it('Select All after Load More selects only the loaded records', async () => {
        const element = await mount();
        await clickLoadMore(element);

        await setChecked(selectAllBox(element), true);

        expect(badge(element).textContent).toContain('100 selected');
    });
});
