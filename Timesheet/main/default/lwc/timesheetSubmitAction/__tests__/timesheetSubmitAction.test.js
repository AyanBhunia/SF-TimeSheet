import { createElement } from '@lwc/engine-dom';
import TimesheetSubmitAction from 'c/timesheetSubmitAction';
import TimesheetSubmitConfirmModal from 'c/timesheetSubmitConfirmModal';
import { notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';
// The stock stub drops the toast's title/message/variant, so use one that keeps them as event detail.
jest.mock(
    'lightning/platformShowToastEvent',
    () => ({
        ShowToastEvent: class extends CustomEvent {
            constructor(detail) {
                super('lightning__showtoast', { detail, bubbles: true, composed: true });
            }
        }
    }),
    { virtual: true }
);
const ShowToastEventName = 'lightning__showtoast';

jest.mock(
    'c/timesheetSubmitConfirmModal',
    () => ({ __esModule: true, default: { open: jest.fn() } }),
    { virtual: true }
);

jest.mock(
    'lightning/uiRecordApi',
    () => ({ notifyRecordUpdateAvailable: jest.fn().mockResolvedValue(undefined) }),
    { virtual: true }
);

const RECORD_ID = 'a01000000000001AAA';

function createAction() {
    const element = createElement('c-timesheet-submit-action', {
        is: TimesheetSubmitAction
    });
    element.recordId = RECORD_ID;
    const toastHandler = jest.fn();
    element.addEventListener(ShowToastEventName, toastHandler);
    document.body.appendChild(element);
    return { element, toastHandler };
}

describe('c-timesheet-submit-action', () => {
    let reloadSpy;
    const originalLocation = window.location;

    beforeEach(() => {
        reloadSpy = jest.fn();
        Object.defineProperty(window, 'location', {
            configurable: true,
            value: { ...originalLocation, reload: reloadSpy }
        });
    });

    afterEach(() => {
        Object.defineProperty(window, 'location', { configurable: true, value: originalLocation });
        while (document.body.firstChild) {
            document.body.removeChild(document.body.firstChild);
        }
        jest.restoreAllMocks();
        TimesheetSubmitConfirmModal.open.mockReset();
        notifyRecordUpdateAvailable.mockClear();
    });

    it('invoke() opens the small confirmation modal for the record', async () => {
        TimesheetSubmitConfirmModal.open.mockResolvedValue(undefined);
        const { element } = createAction();

        await element.invoke();

        expect(TimesheetSubmitConfirmModal.open).toHaveBeenCalledTimes(1);
        expect(TimesheetSubmitConfirmModal.open).toHaveBeenCalledWith({
            size: 'small',
            recordId: RECORD_ID
        });
    });

    it('a successful modal result shows the success toast, notifies the record update and reloads the page immediately', async () => {
        TimesheetSubmitConfirmModal.open.mockResolvedValue('success');
        const { element, toastHandler } = createAction();

        await element.invoke(); // the reload happens immediately, with no timer

        expect(toastHandler).toHaveBeenCalledTimes(1);
        const toast = toastHandler.mock.calls[0][0].detail;
        expect(toast.title).toBe('Success');
        expect(toast.message).toBe('Timesheet submitted successfully.');
        expect(toast.variant).toBe('success');
        expect(notifyRecordUpdateAvailable).toHaveBeenCalledWith([{ recordId: RECORD_ID }]);
        expect(reloadSpy).toHaveBeenCalledTimes(1);
    });

    it('Cancel (no result) does not toast, notify or reload', async () => {
        TimesheetSubmitConfirmModal.open.mockResolvedValue(undefined);
        const { element, toastHandler } = createAction();

        await element.invoke();

        expect(toastHandler).not.toHaveBeenCalled();
        expect(notifyRecordUpdateAvailable).not.toHaveBeenCalled();
        expect(reloadSpy).not.toHaveBeenCalled();
    });

    it('X (closed with no result) does not toast, notify or reload', async () => {
        TimesheetSubmitConfirmModal.open.mockResolvedValue(null);
        const { element, toastHandler } = createAction();

        await element.invoke();

        expect(toastHandler).not.toHaveBeenCalled();
        expect(notifyRecordUpdateAvailable).not.toHaveBeenCalled();
        expect(reloadSpy).not.toHaveBeenCalled();
    });

    it('guards against a second invoke() while the modal is open, and allows it afterwards', async () => {
        let closeModal;
        TimesheetSubmitConfirmModal.open.mockReturnValue(
            new Promise((resolve) => {
                closeModal = resolve;
            })
        );
        const { element } = createAction();

        const first = element.invoke();
        await element.invoke();
        expect(TimesheetSubmitConfirmModal.open).toHaveBeenCalledTimes(1);

        closeModal(undefined);
        await first;

        TimesheetSubmitConfirmModal.open.mockResolvedValue(undefined);
        await element.invoke();
        expect(TimesheetSubmitConfirmModal.open).toHaveBeenCalledTimes(2);
    });

    it('shows an error toast if the modal cannot be opened', async () => {
        jest.spyOn(console, 'error').mockImplementation(() => {});
        TimesheetSubmitConfirmModal.open.mockRejectedValue(new Error('modal failed'));
        const { element, toastHandler } = createAction();

        await element.invoke();

        expect(toastHandler.mock.calls[0][0].detail.variant).toBe('error');
        expect(toastHandler.mock.calls[0][0].detail.message).toBe('modal failed');
    });
});
