import { LightningElement, api } from 'lwc';
import TimesheetSubmitConfirmModal from 'c/timesheetSubmitConfirmModal';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';

export default class TimesheetSubmitAction extends LightningElement {
    @api recordId;

    isExecuting = false;

    @api
    async invoke() {
        if (this.isExecuting) {
            return;
        }

        this.isExecuting = true;

        try {
            // The modal runs the existing submit and closes with 'success' only when it worked.
            // Cancel / X close it with no result and nothing happens here.
            const result = await TimesheetSubmitConfirmModal.open({
                size: 'small',
                recordId: this.recordId
            });

            if (result === 'success') {
                this.showToast(
                    'Success',
                    'Timesheet submitted successfully.',
                    'success'
                );

                await notifyRecordUpdateAvailable([
                    { recordId: this.recordId }
                ]);

                // Reload the page right away (only after a successful submit) so the updated status shows.
                window.location.reload();
            }
        } catch (error) {
            console.error('Timesheet submission error:', error);

            this.showToast(
                'Error',
                error.body?.message || error.message || 'An unexpected error occurred.',
                'error'
            );
        } finally {
            this.isExecuting = false;
        }
    }

    showToast(title, message, variant) {
        this.dispatchEvent(
            new ShowToastEvent({
                title,
                message,
                variant
            })
        );
    }
}
