import { createElement } from '@lwc/engine-dom';
import TimesheetLineItemEntry from 'c/timesheetLineItemEntry';
import getTimesheet from '@salesforce/apex/WeeklyTimesheetController.getTimesheet';
import getWeeklyTimesheetItems from '@salesforce/apex/WeeklyTimesheetController.getWeeklyTimesheetItems';
import getProjects from '@salesforce/apex/WeeklyTimesheetController.getProjects';
import getProjectActivities from '@salesforce/apex/WeeklyTimesheetController.getProjectActivities';
import getEmployeeTimesheetItems from '@salesforce/apex/WeeklyTimesheetController.getEmployeeTimesheetItems';

jest.mock('@salesforce/apex/WeeklyTimesheetController.getTimesheet', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.getWeeklyTimesheetItems', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.getProjects', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.getProjectActivities', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.getEmployeeTimesheetItems', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.saveWeek', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('@salesforce/apex/WeeklyTimesheetController.submitTimesheet', () => ({ default: jest.fn() }), { virtual: true });
jest.mock('lightning/confirm', () => ({ __esModule: true, default: { open: jest.fn() } }), { virtual: true });

// The template uses <lightning-select>, which has no stub in sfdx-lwc-jest; provide an inert one.
jest.mock('lightning/select', () => {
    const { LightningElement } = require('lwc');
    return {
        __esModule: true,
        default: class extends LightningElement {
        }
    };
}, { virtual: true });

const flushPromises = () => new Promise(resolve => setTimeout(resolve, 0));

// Monday 2026-10-05 .. Friday 2026-10-09 are day indexes 0..4 of the grid.
const DAY = { MON: 0, TUE: 1, WED: 2, THU: 3, FRI: 4 };

function line(dayIndex, extra) {
    return {
        Id: 'a02000000000' + String(dayIndex).padStart(3, '0') + 'AAA',
        Date__c: '2026-10-0' + (5 + dayIndex),
        Duration__c: 8,
        Type__c: 'Attendance',
        Project__c: 'a07000000000001AAA',
        Activity__c: 'Testing',
        Project__r: { Name: 'Project One', Billable__c: 'Yes' },
        Description__c: null,
        Rejection_Notes__c: null,
        Line_Item_Status__c: 'New',
        ...extra
    };
}

async function mountGrid(timesheetStatus, lines) {
    getTimesheet.mockResolvedValue({
        Id: 'a0O000000000001AAA',
        Name: 'Week',
        Employee__c: 'a01000000000001AAA',
        Start_Date__c: '2026-10-05',
        End_Date__c: '2026-10-11',
        Status__c: timesheetStatus,
        Is_Partial_Allowed__c: true
    });
    getWeeklyTimesheetItems.mockResolvedValue(lines);
    getProjects.mockResolvedValue([]);
    getProjectActivities.mockResolvedValue([]);
    getEmployeeTimesheetItems.mockResolvedValue([]);

    const element = createElement('c-timesheet-line-item-entry', { is: TimesheetLineItemEntry });
    element.recordId = 'a0O000000000001AAA';
    document.body.appendChild(element);
    await flushPromises();
    await flushPromises();
    return element;
}

function noteButton(element, dayIndex) {
    return element.shadowRoot.querySelector(`button[data-for="project"][data-day-index="${dayIndex}"]`);
}

function modal(element) {
    return {
        textarea: element.shadowRoot.querySelector('lightning-textarea.custom-note-textarea'),
        buttons: Array.from(element.shadowRoot.querySelectorAll('footer lightning-button')).map(b => b.label),
        rejection: element.shadowRoot.querySelector('.slds-theme_error')
    };
}

async function click(button) {
    button.click();
    await flushPromises();
}

describe('c-timesheet-line-item-entry note button', () => {
    afterEach(() => {
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
        jest.clearAllMocks();
    });

    it('is green and clickable for an Approved line whatever its Description', async () => {
        const element = await mountGrid('Submitted', [
            line(DAY.MON, { Line_Item_Status__c: 'Approved', Description__c: null }),
            line(DAY.TUE, { Line_Item_Status__c: 'Approved', Description__c: 'Closed the ticket' })
        ]);

        for (const day of [DAY.MON, DAY.TUE]) {
            const button = noteButton(element, day);
            expect(button.classList.contains('note-approved')).toBe(true);
            expect(button.disabled).toBe(false);
        }
    });

    it('opens the existing popup read-only for an Approved line, empty or with a saved note', async () => {
        const element = await mountGrid('Submitted', [
            line(DAY.MON, { Line_Item_Status__c: 'Approved', Description__c: null }),
            line(DAY.TUE, { Line_Item_Status__c: 'Approved', Description__c: 'Closed the ticket' })
        ]);

        await click(noteButton(element, DAY.MON));
        let popup = modal(element);
        expect(popup.textarea).not.toBeNull();
        expect(popup.textarea.disabled).toBe(true);
        expect(popup.textarea.value).toBe('');
        expect(popup.buttons).toEqual(['Close']); // no Save
        expect(popup.rejection).toBeNull();
        await click(element.shadowRoot.querySelector('footer lightning-button'));
        expect(modal(element).textarea).toBeNull();

        await click(noteButton(element, DAY.TUE));
        popup = modal(element);
        expect(popup.textarea.disabled).toBe(true);
        expect(popup.textarea.value).toBe('Closed the ticket');
        expect(popup.buttons).toEqual(['Close']);
    });

    it('keeps the Submitted line grey and disabled', async () => {
        const element = await mountGrid('Submitted', [
            line(DAY.WED, { Line_Item_Status__c: 'Submitted', Description__c: 'waiting' })
        ]);
        const button = noteButton(element, DAY.WED);
        expect(button.classList.contains('note-approved')).toBe(false);
        expect(button.classList.contains('slds-button_destructive')).toBe(false);
        expect(button.disabled).toBe(true);
    });

    it('keeps the New line as before: editable popup with Save', async () => {
        const element = await mountGrid('New', [
            line(DAY.THU, { Line_Item_Status__c: 'New', Description__c: 'draft' })
        ]);
        const button = noteButton(element, DAY.THU);
        expect(button.classList.contains('note-approved')).toBe(false);
        expect(button.disabled).toBe(false);
        await click(button);
        const popup = modal(element);
        expect(popup.textarea.disabled).toBe(false);
        expect(popup.buttons).toEqual(['Cancel', 'Save']);
    });

    it('keeps the rejected line red and shows the Manager Rejection Reason in the popup', async () => {
        const element = await mountGrid('Submitted', [
            line(DAY.FRI, { Line_Item_Status__c: 'New', Rejection_Notes__c: 'Hours look wrong' })
        ]);
        const button = noteButton(element, DAY.FRI);
        expect(button.classList.contains('slds-button_destructive')).toBe(true);
        expect(button.classList.contains('note-approved')).toBe(false);
        expect(button.disabled).toBe(false);
        await click(button);
        const popup = modal(element);
        expect(popup.rejection).not.toBeNull();
        expect(popup.rejection.textContent).toContain('Hours look wrong');
    });

    it('a rejection reason wins over green even on an Approved status', async () => {
        const element = await mountGrid('Submitted', [
            line(DAY.MON, { Line_Item_Status__c: 'Approved', Rejection_Notes__c: 'old reason' })
        ]);
        const button = noteButton(element, DAY.MON);
        expect(button.classList.contains('slds-button_destructive')).toBe(true);
        expect(button.classList.contains('note-approved')).toBe(false);
    });

    it('a blank line status is green when the parent timesheet is Approved, and only then', async () => {
        const approved = await mountGrid('Approved', [
            line(DAY.MON, { Line_Item_Status__c: null, Description__c: null }),
            line(DAY.TUE, { Line_Item_Status__c: null, Description__c: 'saved' }),
            line(DAY.WED, { Line_Item_Status__c: 'Submitted' })
        ]);
        for (const day of [DAY.MON, DAY.TUE]) {
            const button = noteButton(approved, day);
            expect(button.classList.contains('note-approved')).toBe(true);
            expect(button.disabled).toBe(false);
        }
        // An explicit Submitted status is not overridden by the parent.
        expect(noteButton(approved, DAY.WED).classList.contains('note-approved')).toBe(false);

        await click(noteButton(approved, DAY.MON));
        const popup = modal(approved);
        expect(popup.textarea.disabled).toBe(true);
        expect(popup.buttons).toEqual(['Close']);

        document.body.removeChild(approved);
        const open = await mountGrid('Submitted', [line(DAY.MON, { Line_Item_Status__c: null })]);
        expect(noteButton(open, DAY.MON).classList.contains('note-approved')).toBe(false);
    });
});
