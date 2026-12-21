import { api } from 'lwc';
import LightningModal from 'lightning/modal';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import submitTimesheet from '@salesforce/apex/WeeklyTimesheetController.submitTimesheet';

export default class TimesheetSubmitConfirmModal extends LightningModal {
    @api recordId;

    isSubmitting = false;

    // Closes the modal without submitting anything.
    handleCancel() {
        if (this.isSubmitting) {
            return;
        }
        this.close();
    }

    // Runs the existing submit. The modal closes only on success; on failure it stays open for a retry.
    async handleConfirm() {
        if (this.isSubmitting) {
            return;
        }

        this.isSubmitting = true;
        this.disableClose = true; // blocks X / ESC while the Apex call is running

        try {
            const result = await submitTimesheet({ timesheetId: this.recordId });

            if (result === 'Success') {
                this.disableClose = false; // close() is ignored while disableClose is true
                this.close('success');
                return;
            }
            this.showError(result);
        } catch (error) {
            console.error('Timesheet submission error:', error);
            this.showError(
                error.body?.message || error.message || 'An unexpected error occurred.'
            );
        }

        this.isSubmitting = false;
        this.disableClose = false;
    }

    showError(message) {
        this.dispatchEvent(
            new ShowToastEvent({
                title: 'Error',
                message,
                variant: 'error'
            })
        );
    }
}
