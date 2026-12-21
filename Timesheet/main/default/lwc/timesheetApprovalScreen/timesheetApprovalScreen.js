import { LightningElement, track } from 'lwc';
import getTimesheetData from '@salesforce/apex/TimesheetApprovalController.getTimesheetData';
import approveLineItems from '@salesforce/apex/TimesheetApprovalController.approveLineItems';
import rejectLineItemsWithNotes from '@salesforce/apex/TimesheetApprovalController.rejectLineItemsWithNotes';
import approveTimesheets from '@salesforce/apex/TimesheetApprovalController.approveTimesheets';
import rejectTimesheets from '@salesforce/apex/TimesheetApprovalController.rejectTimesheets';
import getApprovalSummary from '@salesforce/apex/TimesheetApprovalController.getApprovalSummary';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import TIMESHEET_LINE_ITEM_OBJECT from '@salesforce/schema/Timesheet_Line_Item__c';

// Apex returns line items with org keys (Duration__c here, dbt__Duration__c in the package org).
// fromOrg adds the dbt__ keys in an unnamespaced org, so the dbt__ reads below work in both.
const HAS_NS = TIMESHEET_LINE_ITEM_OBJECT.objectApiName.startsWith('dbt__');
const fromOrg = r => { if (HAS_NS || !r || typeof r !== 'object') return r; const out = { ...r }; Object.keys(r).forEach(k => { if (/__(c|r)$/.test(k)) out['dbt__' + k] = k.endsWith('__r') ? fromOrg(r[k]) : r[k]; }); return out; };

// Records shown at first and added by each Load More click.
const DISPLAY_PAGE_SIZE = 50;

// Wait before asking Apex for new summary counts after Employee / Project changes.
const SUMMARY_DEBOUNCE_MS = 300;

// Timesheet names listed in the Timesheet column of a grouped row; the rest shows as "+N more".
const TIMESHEET_NAMES_SHOWN = 3;

// One shared collator: natural order (TS-2 before TS-10) without building a collator per comparison.
const NAME_COLLATOR = new Intl.Collator(undefined, { numeric: true });

// Columns that cannot be grouped by.
const NON_GROUPABLE_COLUMN_IDS = new Set(['duration', 'activityName']);

const MAIN_COLUMN_DEFS = [
{ id: 'employeeName', label: 'Employee', fieldName: 'employeeName', order: 1, isExpanded: true, isDuration: false, sortDirection: 'asc', isFilterOpen: false },
{ id: 'date', label: 'Date', fieldName: 'date', order: 2, isExpanded: true, isDuration: false, sortDirection: 'asc', isFilterOpen: false },
{ id: 'projectName', label: 'Project', fieldName: 'projectName', order: 3, isExpanded: true, isDuration: false, sortDirection: 'asc', isFilterOpen: false },
{ id: 'activityName', label: 'Activity', fieldName: 'activityName', order: 4, isExpanded: true, isDuration: false, sortDirection: 'asc', isFilterOpen: false },
{ id: 'duration', label: 'Duration', fieldName: 'duration', order: 5, isExpanded: true, isDuration: true, sortDirection: 'asc', isFilterOpen: false },
{ id: 'status', label: 'Status', fieldName: 'status', order: 6, isExpanded: true, isDuration: false, sortDirection: 'asc', isFilterOpen: false }
];

export default class TimesheetApprovalScreen extends LightningElement {

@track dateRange =
window.localStorage.getItem('managerApprovalDateRange') || 'Current Week';
@track statusFilter = 'All';
@track employeeSearch = '';
@track projectFilter = 'All';
@track isBulkRejectModalOpen = false;
@track isApproveMode = false; // shared bulk modal: true = approve, false = reject
_isApproving = false; // true while an approval request is in flight
@track bulkRejectionReason = '';
@track customStartDate =
window.localStorage.getItem('managerApprovalCustomStartDate') || null;

@track customEndDate =
window.localStorage.getItem('managerApprovalCustomEndDate') || null;
@track isTableLoading = false;

@track columns = MAIN_COLUMN_DEFS.map(c => Object.assign({}, c));
@track groupingIndexes = [];

_rawRows = [];
tableRows = []; // always replaced, never mutated: no @track (deep proxies are slow on thousands of rows)
@track totalCount = 0;

// Load More: the full filtered + sorted set and its group totals are kept here;
// only the first visibleRecordCount records are rendered.
visibleRecordCount = DISPLAY_PAGE_SIZE;
_sortedRows = [];
_groupStats = new Map(); // group key -> { count, totalDuration } over the complete set

// Loading state.
@track isRetrieving = false;
_fetchToken = 0;

// Selection = set of record ids (line item ids; timesheet ids for non-partial rows).
// Deliberately not @track: every change re-renders through tableRows / selectedLineItemIds.
_selectedIds = new Set();

// Built once per _recompute for the complete filtered + sorted set.
_sortedKeys = [];       // per grouping level: group key of every sorted row
_groupTotals = [];      // per grouping level: Map(group key -> selectable records)
_idToIndex = new Map(); // row id -> index in _sortedRows
_timesheetMode = false;
_summarySortColId = null; // right-hand column the user explicitly clicked sort on (orders group rows by summary)
_groupLevels = 0;       // number of active grouping levels of the last _recompute
_groupRows = [];        // one entry per deepest-level group, in display order (grouped view only)

@track isLoadingMore = false;

selectedTimesheetIds = [];
selectedLineItemIds = [];

_processedRowIds = new Set();

@track _columnFilterSelections = {};
@track _activeSortColId = 'employeeName';
@track isTimesheetFilterOpen = false;
// Column filter popups: ONE shared state decides which popup (column id) is open; null = none.
@track activeFilterColumn = null;
// "Search Values" text of each column filter popup, kept per column (survives closing / switching popups).
@track _filterSearchText = {};
@track timesheetFilterSelections = null;
@track timesheetSortDirection = 'asc';
@track allTimesheetNames = [];
allFilterValues = {};

_dragColId = null;
_dragTarget = null;

// Summary cards (Total / Approved / Pending): counted by Apex over ALL matching records,
// independent of the rows loaded in the table, Load More, sorting, grouping and client-only filters.
@track summary = { total: 0, approved: 0, pending: 0 };
@track isSummaryLoading = false;
@track hasSummaryError = false;
_summaryToken = 0;
_summaryTimer = null;
_appliedDateFilter = null; // date filter of the last table load (what the summary must match)

// Initializes the screen.
connectedCallback() {
    this.fetchData();
    // A click anywhere outside an open filter popup closes it (clicks inside the popup and on the
    // filter icons stop propagation before reaching the document).
    this._closeFilterOnOutsideClick = () => {
        if (this.activeFilterColumn !== null || this.isTimesheetFilterOpen) {
            this.activeFilterColumn = null;
            this.isTimesheetFilterOpen = false;
        }
    };
    document.addEventListener('click', this._closeFilterOnOutsideClick);
}

disconnectedCallback() {
    window.clearTimeout(this._summaryTimer);
    document.removeEventListener('click', this._closeFilterOnOutsideClick);
}

get summaryTotalText() {
    return this._summaryText(this.summary.total);
}

get summaryApprovedText() {
    return this._summaryText(this.summary.approved);
}

get summaryPendingText() {
    return this._summaryText(this.summary.pending);
}

// "-" when the summary could not be loaded, an ellipsis while it loads.
_summaryText(value) {
    if (this.hasSummaryError) {
        return '-';
    }

    return this.isSummaryLoading ? '…' : String(value);
}

// Asks Apex for the summary counts; only the latest response is applied.
// A failure only affects the cards (they show "-"), never the table.
fetchSummary() {
    const token = ++this._summaryToken;

    this.isSummaryLoading = true;

    // Same date filter the table was last loaded with (fetchData). Employee / Project changes only
    // re-filter the loaded rows, so the summary must not pick up a half-entered Custom date that
    // the table has not applied. Apex treats a Custom range with a missing date as "no date
    // restriction", exactly as getTimesheetData does.
    const date = this._appliedDateFilter || {
        dateRange: this.dateRange,
        customStartDate: this.customStartDate,
        customEndDate: this.customEndDate
    };

    getApprovalSummary({
        dateRange: date.dateRange,
        customStartDate: date.customStartDate,
        customEndDate: date.customEndDate,
        employeeSearch: this.employeeSearch && this.employeeSearch.trim()
            ? this.employeeSearch.trim()
            : null,
        projectName: this.projectFilter && this.projectFilter !== 'All'
            ? this.projectFilter
            : null
    })
        .then(result => {
            if (token === this._summaryToken) {
                this.summary = {
                    total: result.total || 0,
                    approved: result.approved || 0,
                    pending: result.pending || 0
                };
                this.hasSummaryError = false;
            }
        })
        .catch(error => {
            if (token === this._summaryToken) {
                this.hasSummaryError = true;
                this.showToast(
                    'Error',
                    'Summary counts could not be loaded. ' +
                        ((error && error.body && error.body.message) || (error && error.message) || ''),
                    'error'
                );
            }
        })
        .finally(() => {
            if (token === this._summaryToken) {
                this.isSummaryLoading = false;
            }
        });
}

// Employee / Project typing and selection: refresh the summary after a short pause.
_scheduleSummaryRefresh() {
    window.clearTimeout(this._summaryTimer);
    this._summaryTimer = window.setTimeout(() => this.fetchSummary(), SUMMARY_DEBOUNCE_MS);
}

// Checks for a custom date range.
get isCustomDate() {
return this.dateRange === 'Custom';
}

// Checks whether nothing is selected (what Approve / Reject would send).
get isNoSelection() {
return this.selectedLineItemIds.length === 0 &&
    this.selectedTimesheetIds.length === 0;
}

get isTimesheetApprovalMode() {
return this._timesheetMode;
}
get timesheetSortIcon() {
return this.timesheetSortDirection === 'desc' ? '↓' : '↑';
}

get timesheetSortTitle() {
return this.timesheetSortDirection === 'desc'
    ? 'Sort Descending — click for Ascending'
    : 'Sort Ascending — click for Descending';
}

get timesheetFilterBtnClass() {
return 'tli-col-filter-btn' +
    (this.timesheetFilterSelections != null
        ? ' tli-filter-active'
        : '');
}

get timesheetFilterOptions() {
const values = new Set();

this.allTimesheetNames.forEach(name => {
    const value =
        name != null &&
        String(name).trim() !== ''
            ? String(name).trim()
            : '(Blank)';

    values.add(value);
});

const selected = this.timesheetFilterSelections;

return Array.from(values)
    .sort((a, b) => a.localeCompare(b))
    .map(value => ({
        label: value,
        value: value,
        checked:
            selected == null ||
            selected.has(value)
    }));
}
get isGroupingSelectionMode() {
return this.groupingIndexes.length > 0;

}
// Checks whether the standard selection column is visible.
get showSelectionColumn() {
return !this.groupingIndexes || this.groupingIndexes.length === 0;
}
// Checks whether all visible rows are disabled.
get isAllCheckboxesDisabled() {
if (!this.tableRows || this.tableRows.length === 0) {
return false;
}

const visibleRows = this.tableRows.filter(
row => !row.hidden
);

if (visibleRows.length === 0) {
return false;
}

return visibleRows.every(
row => row.actioned === true
);
}

// Checks whether the table is empty.
get isTableEmpty() {
return !this.tableRows || this.tableRows.length === 0;
}

// Total number of display units: records when ungrouped, group rows when grouped.
get unitTotal() {
return this._groupLevels > 0 ? this._groupRows.length : this.totalCount;
}

// Number of display units currently rendered (50 per page, with or without grouping).
get displayedRecordCount() {
return Math.min(this.visibleRecordCount, this.unitTotal);
}

// Checks whether Load More has more rows to show.
get hasMoreRecords() {
return !this.isRetrieving && this.displayedRecordCount < this.unitTotal;
}

// Shows the record banner while loading or when there are matching records.
get showRecordBanner() {
return this.isRetrieving || this.totalCount > 0;
}

// Text of the yellow record banner above the table.
get recordBannerMessage() {
if (this.isRetrieving) {
    return 'Loading Manager Approval records...';
}

const shown = this.displayedRecordCount;
const total = this.unitTotal;
const grouped = this._groupLevels > 0;
const unit = grouped ? (total === 1 ? 'group' : 'groups') : 'records';
const detail = grouped ? ` (${this.totalCount} records)` : '';

if (shown < total) {
    const next = Math.min(DISPLAY_PAGE_SIZE, total - shown);
    const prefix = shown <= DISPLAY_PAGE_SIZE ? 'Showing first' : 'Showing';
    // While records are selected the count badge sits on the right, so the Load More hint is dropped.
    const hint = this.hasBannerSelection ? '' : ` Use Load More below to see the next ${next}.`;
    return `${prefix} ${shown} of ${total} ${unit}${detail}.${hint}`;
}

return `Showing all ${total} ${unit}${detail}.`;
}

// Number of selected records, from the same selection state Approve / Reject use (no separate counter).
get bannerSelectedCount() {
return this.selectedLineItemIds.length + this.selectedTimesheetIds.length;
}

// The count badge replaces nothing while loading; it only shows when something is selected.
get hasBannerSelection() {
return !this.isRetrieving && this.bannerSelectedCount > 0;
}

get bannerSelectedLabel() {
return `${this.bannerSelectedCount} selected`;
}

// Label of the Load More button while the next page is being rendered.
get loadMoreLabel() {
return this.isLoadingMore ? 'Loading...' : 'Load More';
}

// Returns date range options.
get dateRangeOptions() {
return [
{ label: 'Current Week', value: 'Current Week' },
{ label: 'Last Week', value: 'Last Week' },
{ label: 'Current Month', value: 'Current Month' },
{ label: 'Last Month', value: 'Last Month' },
{ label: 'All Pending', value: 'All Pending' },
{ label: 'Custom', value: 'Custom' }
];
}

// Returns status filter options.
get statusOptions() {
return [
{ label: 'All Statuses', value: 'All' },
{ label: 'Submitted', value: 'Submitted' },
{ label: 'Partial', value: 'Partial' }
];
}

// Returns project filter options.
get projectOptions() {
const projects = new Set();

this._rawRows.forEach(r => {
if (r.projectName) {
    projects.add(r.projectName);
}

});

const opts = [{ label: 'All Projects', value: 'All' }];

Array.from(projects).sort().forEach(p => {
opts.push({ label: p, value: p });
});

return opts;
}

// Returns ordered columns.
get orderedColumns() {
let ordered = [...this.columns]
.sort((a, b) => a.order - b.order);

return ordered.map((col, index) => {
const isAsc = col.sortDirection !== 'desc';
const isSortActive = this._activeSortColId === col.id;
const selectedSet = this._columnFilterSelections[col.id];
const isFiltered = selectedSet != null;
const distinctValues = new Set();

const allValues = this.allFilterValues[col.id] || [];
allValues.forEach(value => {
    const val =
        value != null && String(value).trim() !== ''
            ? String(value).trim()
            : '(Blank)';

    distinctValues.add(val);
});

const allFilterOptions = Array.from(distinctValues)
.sort()
.map(val => {
const isChecked = selectedSet == null ? true : selectedSet.has(val);

return {
    label: val,
    value: val,
    checked: isChecked
};

});

// "Search Values": narrows only the list that is shown. Checked state is never touched here.
const searchText = this._filterSearchText[col.id] || '';
const searchQuery = searchText.trim().toLowerCase();
const filterOptions = searchQuery
? allFilterOptions.filter(opt => opt.label.toLowerCase().includes(searchQuery))
: allFilterOptions;

return Object.assign({}, col, {
isFilterOpen: this.activeFilterColumn === col.id,
filterSearchText: searchText,
filterCountText: searchQuery
? filterOptions.length + ' of ' + allFilterOptions.length + ' values'
: allFilterOptions.length + ' values',
hasFilterOptions: filterOptions.length > 0,
sortIcon: isAsc ? '↑' : '↓',

sortTitle: isAsc
? 'Sort Ascending — click for Descending'
: 'Sort Descending — click for Ascending',

sortBtnClass:
'tli-col-action-btn' +
(isSortActive ? ' tli-sort-active' : ''),

filterBtnClass:
'tli-col-filter-btn' +
(isFiltered ? ' tli-filter-active' : ''),

filterOptions,
columnIndex: index,
showGroupByButton:
index < 5 &&
!NON_GROUPABLE_COLUMN_IDS.has(col.id) &&
(
this.groupingIndexes.includes(index) ||
index === this.groupingIndexes.length
),

groupByIcon:
this.groupingIndexes.includes(index)
? '☰'
: '|||',

groupByBtnClass: 'tli-col-type-btn',
groupByTitle: this.groupingIndexes.includes(index)
? 'Grouped'
: 'Group by this column'

});
});
}

// Returns the table column span.
get colSpan() {
return this.orderedColumns.length + 2;
}

// Checks whether all selectable rows that are shown are selected.
get isAllSelected() {
let selectable = 0;

for (const row of this.tableRows) {
    if (row.hidden || row.actioned) {
        continue;
    }

    selectable++;

    if (!this._selectedIds.has(row.id)) {
        return false;
    }
}

return selectable > 0;
}

// Loads all eligible timesheet data in one call (getTimesheetData); the LWC then
// filters, sorts and groups the complete set and shows it 50 records at a time.
fetchData() {
// Only the latest request is applied (e.g. when the date range changes twice quickly).
const token = ++this._fetchToken;

this.isTableLoading = true;
this.isRetrieving = true;
this._resetVisibleRecords();

// Summary cards refresh together with every table (re)load: first load, date change,
// Refresh, Approve, Reject and Clear Filters all go through here.
window.clearTimeout(this._summaryTimer);
this._appliedDateFilter = {
    dateRange: this.dateRange,
    customStartDate: this.customStartDate,
    customEndDate: this.customEndDate
};
this.fetchSummary();

getTimesheetData({
dateRange: this.dateRange,
customStartDate: this.customStartDate,
customEndDate: this.customEndDate
})

.then(result => {
if (token === this._fetchToken) {
    this._applyLoadedData(result);
}
})

.catch(error => {
if (token === this._fetchToken) {
    this.showToast(
    'Error',
    error.body ? error.body.message : error.message,
    'error'
    );
}
})
.finally(() => {
if (token === this._fetchToken) {
    this.isRetrieving = false;
    this.isTableLoading = false;
}
});
}

// Applies the loaded rows to the screen.
_applyLoadedData(result) {
// Get all Timesheet names for the Timesheet filter
this.allTimesheetNames = Array.isArray(result.timesheetNames)
    ? result.timesheetNames
    : [];

// Parse Apex results first.
this._rawRows = this._parseApexResult(result.rows);

// Evaluated once here; the template reads it for every row.
this._timesheetMode = this._rawRows.length > 0 &&
    this._rawRows.every(row => row.isPartialAllowed === false);

// Build distinct filter values from the loaded Manager Approval rows.
const filterValues = {};

this.columns.forEach(col => {
    const values = new Set();

    this._rawRows.forEach(row => {
        const rawValue = row[col.fieldName];

        const value =
            rawValue !== null &&
            rawValue !== undefined &&
            String(rawValue).trim() !== ''
                ? String(rawValue).trim()
                : '(Blank)';

        values.add(value);
    });

    filterValues[col.id] = Array.from(values);
});

this.allFilterValues = filterValues;

this._recompute();
}

// Shows the first DISPLAY_PAGE_SIZE records again (after a filter, sort, grouping or reload change).
_resetVisibleRecords() {
this.visibleRecordCount = DISPLAY_PAGE_SIZE;
}

// Appends the next DISPLAY_PAGE_SIZE records of the already filtered and sorted set.
handleLoadMore() {
    if (this.isLoadingMore || this.displayedRecordCount >= this.unitTotal) {
        return;
    }

    this.isLoadingMore = true;

    // Let the button repaint ("Loading...") before the next rows are built and rendered,
    // so the click never looks frozen.
    requestAnimationFrame(() => {
        setTimeout(() => {
            this.visibleRecordCount += DISPLAY_PAGE_SIZE;
            this._renderVisibleRows();
            this.isLoadingMore = false;
        }, 0);
    });
}

// Renders the first visibleRecordCount display units (50 per page): records when ungrouped,
// group rows when grouped. Group counts / totals / selected counts always come from the
// complete set (_buildGroupCaches), never just from the rows shown.
_renderVisibleRows() {
const cols = this.orderedColumns;

this.tableRows = this._groupLevels > 0
    ? this._buildGroupedRows(this._groupRows.slice(0, this.visibleRecordCount), cols)
    : this._buildDisplayRows(this._sortedRows.slice(0, this.visibleRecordCount), cols);
}

// Parses Apex results.
_parseApexResult(rawList) {
if (!rawList) {
return [];
}

const rows = [];

rawList.forEach((wrapper, wIdx) => {
const empName = wrapper.employeeName || 'Unknown Employee';
const tsStatus = wrapper.timesheetStatus || 'Submitted';
const fallbackDate = wrapper.startDate ? String(wrapper.startDate) : '';
const tsId = wrapper.timesheetId || wrapper.id;
const tsName = wrapper.timesheetName || '';
const isPartialAllowed = wrapper.isPartialAllowed === true;

// Partial Allowed = TRUE: approval is at line-item level.
if (isPartialAllowed && wrapper.lineItems && wrapper.lineItems.length > 0) {
    wrapper.lineItems.forEach((rawLi, lIdx) => {
        const li = fromOrg(rawLi);
        const typeVal = li.dbt__Type__c;
        const isAbsence = typeVal === 'Absence';
       const absenceCat =
    li.dbt__Absence_Category__c ||
    li.Absence_Category__c ||
    'Absence';

const aName = isAbsence
    ? '-'
    : (
        li.dbt__Activity__c ||
        li.Activity__c ||
        li.dbt__Description__c ||
        li.Description__c ||
        typeVal ||
        '-'
    );
        const projObj = li.dbt__Project__r;
        const projId = li.dbt__Project__c;

        const pName = isAbsence
            ? absenceCat
            : (projObj ? projObj.Name : (projId || wrapper.projectName || 'N/A'));

        
        const durVal = li.dbt__Duration__c;
        const dur = durVal !== undefined && durVal !== null ? parseFloat(durVal) : 0;
        const lineItemStatus = li.dbt__Line_Item_Status__c || '';
        const lineDate = li.dbt__Date__c || fallbackDate;

        rows.push({
            id: li.Id || (tsId + '_li_' + lIdx),
            lineItemId: li.Id || null,
            timesheetId: tsId,
            timesheetName: tsName,
            timesheetStatus: tsStatus,
            isPartialAllowed: true,
            employeeId: wrapper.employeeId || null,
            employeeName: empName,
            date: lineDate,
            projectId: projId || null,
            projectName: pName,
            activityName: aName,
            duration: dur,
            status: lineItemStatus,
            lineItemStatus: lineItemStatus,
            statusClass: this._statusClass(lineItemStatus)
        });
    });
    return;
}

// Partial Allowed = FALSE: approval is at Timesheet level.
// One selectable row represents the complete Timesheet.
rows.push({
      id: tsId || wrapper.id || ('ts_' + wIdx),
    lineItemId: null,
    timesheetId: tsId,
    timesheetName: tsName,
    timesheetStatus: tsStatus,
    isPartialAllowed: false,
    employeeName: empName,

date: wrapper.timesheetPeriod
    ? wrapper.timesheetPeriod.replace(' to ', ' - ')
    : fallbackDate,
    projectName: wrapper.projectName || '-',

    activityName: wrapper.activityName || '-',

    duration: wrapper.duration || 0,
    status: tsStatus,
    lineItemStatus: null,
    statusClass: this._statusClass(tsStatus)
});
});

return rows;

}

// Checks whether a line item is processed.
_isLineItemProcessed(record) {
if (!record) {
return false;
}

// Non-partial records are processed when the parent Timesheet is approved.
if (record.isPartialAllowed === false) {
return record.status === 'Approved' ||
    (record.id && this._processedRowIds.has(record.id));
}

// Partial records are processed from the line-item status.
if (
record.lineItemStatus === 'Partial Approved' ||
record.lineItemStatus === 'Approved'
) {
return true;
}

return record.id &&
this._processedRowIds &&
this._processedRowIds.has(record.id);

}

// Recomputes table rows.
_recompute() {
let filtered = [...this._rawRows];
// Find timesheets where ALL line items are processed/disabled
const timesheetGroups = new Map();

this._rawRows.forEach(row => {
if (!row.timesheetId || !row.lineItemId) {
    return;
}

if (!timesheetGroups.has(row.timesheetId)) {
timesheetGroups.set(row.timesheetId, []);
}

timesheetGroups.get(row.timesheetId).push(row);
});

const fullyProcessedTimesheets = new Set();

timesheetGroups.forEach((lineItems, timesheetId) => {
const allProcessed =
lineItems.length > 0 &&
lineItems.every(lineItem =>
// Checks whether a line item is processed.
this._isLineItemProcessed(lineItem)
);

if (allProcessed) {
fullyProcessedTimesheets.add(timesheetId);
}

});

// Remove the ENTIRE timesheet only when all its line items are processed
filtered = filtered.filter(
row => !fullyProcessedTimesheets.has(row.timesheetId)
);

if (this.statusFilter && this.statusFilter !== 'All') {
filtered = filtered.filter(r => r.status === this.statusFilter);
}

if (this.employeeSearch && this.employeeSearch.trim()) {
const q = this.employeeSearch.trim().toLowerCase();

filtered = filtered.filter(r =>
r.employeeName &&
r.employeeName.toLowerCase().includes(q)
);

}

if (this.projectFilter && this.projectFilter !== 'All') {
filtered = filtered.filter(r => r.projectName === this.projectFilter);
}

for (const col of this.columns) {
const selectedSet = this._columnFilterSelections[col.id];

if (selectedSet != null) {
filtered = filtered.filter(r => {
    const val = r[col.fieldName] != null && String(r[col.fieldName]).trim() !== ''
    ? String(r[col.fieldName])
    : '(Blank)';

    return selectedSet.has(val);
});

}
}

if (
this.isTimesheetApprovalMode &&
this.timesheetFilterSelections != null
) {
filtered = filtered.filter(row => {
    const value =
        row.timesheetName != null &&
        String(row.timesheetName).trim() !== ''
            ? String(row.timesheetName)
            : '(Blank)';

    return this.timesheetFilterSelections.has(value);
});
}


this.totalCount = filtered.length;

// Aggregate and sort the complete filtered set; the Load More display
// limit is applied only after sorting and grouping (_renderVisibleRows).
const sorted = filtered;
const cols = this.orderedColumns;
const getSortVal = (r, ci) => {
const col = cols[ci];
const rawVal = r[col.fieldName];

if (col.isDuration) {
    return parseFloat(rawVal) || 0;
}

return rawVal != null ? String(rawVal).toLowerCase() : '';
};

const activeCol = cols.find(c => c.id === this._activeSortColId) || cols[0];
const activeIdx = cols.indexOf(activeCol);
const activeGroupingLevels = Math.min(this.groupingIndexes.length, 5);
const isTimesheetSort =
this.isTimesheetApprovalMode &&
this._activeSortColId === 'timesheet';

sorted.sort((a, b) => {
// Keep every active grouping level contiguous. The user's normal sort
// still applies after the grouping prefix has been compared.
if (isTimesheetSort) {
    const va =
        a.timesheetName != null
            ? String(a.timesheetName).toLowerCase()
            : '';

    const vb =
        b.timesheetName != null
            ? String(b.timesheetName).toLowerCase()
            : '';

    if (va < vb) {
        return this.timesheetSortDirection === 'desc'
            ? 1
            : -1;
    }

    if (va > vb) {
        return this.timesheetSortDirection === 'desc'
            ? -1
            : 1;
    }

    return 0;
}
for (let gi = 0; gi < activeGroupingLevels; gi++) {
const groupingCol = cols[gi];
const ga = getSortVal(a, gi);
const gb = getSortVal(b, gi);

if (ga < gb) {
    return groupingCol.sortDirection === 'desc' ? 1 : -1;
}

if (ga > gb) {
    return groupingCol.sortDirection === 'desc' ? -1 : 1;
}

// Same display value but a different group (e.g. two employees with the
// same name): order by the grouping token so each group stays contiguous.
const ta = this._getGroupingToken(a, groupingCol);
const tb = this._getGroupingToken(b, groupingCol);

if (ta !== tb) {
    return ta < tb ? -1 : 1;
}
}

if (activeIdx >= 0) {
const va = getSortVal(a, activeIdx);
const vb = getSortVal(b, activeIdx);

if (va < vb) {
    return activeCol.sortDirection === 'desc' ? 1 : -1;
}

if (va > vb) {
return activeCol.sortDirection === 'desc' ? -1 : 1;
}

}

for (let ci = 0; ci < cols.length; ci++) {
if (ci === activeIdx || ci < activeGroupingLevels) {
continue;
}

const col = cols[ci];
const va = getSortVal(a, ci);
const vb = getSortVal(b, ci);

if (va < vb) {
return col.sortDirection === 'desc' ? 1 : -1;
}

if (va > vb) {
return col.sortDirection === 'desc' ? -1 : 1;
}
}

return 0;
});

// Keep the complete sorted set with its group keys / totals; only the first
// visibleRecordCount records are rendered (_renderVisibleRows).
this._sortedRows = sorted;
this._buildGroupCaches(sorted, cols);
this._syncSelectedIds();
this._renderVisibleRows();
}

// Returns the grouping token.
_getGroupingToken(row, col) {
if (!row || !col) {
return '(Blank)';
}

let value = row[col.fieldName];

if (col.id === 'employeeName') {
value = row.employeeId || row.employeeName;
} else if (col.id === 'projectName') {
value = row.projectId || row.projectName;
}
else if (col.id === 'date') {
value = row.date;

if (value) {
value = String(value).substring(0, 10);
}

}

if (value === null || value === undefined || String(value).trim() === '') {
return '(Blank)';
}

if (col.isDuration) {
const numberValue = Number(value);
return Number.isFinite(numberValue)
    ? numberValue.toFixed(6)
    : '(Blank)';
}

return String(value);

}

// Returns a grouping key for the selected grouping level.

// Returns the grouping key.
_getGroupingKey(row, cols, level) {
const parts = [];

for (let i = 0; i <= level; i++) {
const columnIndex =
    this.groupingIndexes[i];

const column =
    cols[columnIndex];

const token =
    this._getGroupingToken(
        row,
        column
    );

parts.push(
    '|L' +
    i +
    ':' +
    String(token ?? '')
);
}

return parts.join('');

}

// Formats a duration value.
_formatDurationValue(value) {
const numberValue = Number(value) || 0;

if (Number.isInteger(numberValue)) {
return String(numberValue);
}

return numberValue
.toFixed(2)
.replace(/0+$/, '')
.replace(/\.$/, '');

}



// Group checkbox state of one group cell. Totals and selected counts are GLOBAL
// (whole filtered set), not just the rows currently shown.
_getGroupCheckboxState(totalCount, selectedCount, colIndex, groupKey, showCell) {
    if (!showCell) {
        return {
            showGroupCheckbox: false,
            groupSelectionKey: '',
            groupSelectionLevel: colIndex,
            groupCheckboxChecked: false,
            groupCheckboxIndeterminate: false,
            groupCheckboxDisabled: true,
            groupSelectedCount: 0,
            groupTotalCount: 0
        };
    }

    return {
        showGroupCheckbox: true,
        groupSelectionKey: groupKey,
        groupSelectionLevel: colIndex,
        groupCheckboxChecked: totalCount > 0 && selectedCount === totalCount,
        groupCheckboxIndeterminate: selectedCount > 0 && selectedCount < totalCount,
        groupCheckboxDisabled: totalCount === 0,
        groupSelectedCount: selectedCount,
        groupTotalCount: totalCount
    };
}

// Selected records per group, per level, over the whole filtered set.
_getSelectedGroupCounts(levels) {
    const counts = [];

    for (let level = 0; level < levels; level++) {
        counts.push(new Map());
    }

    if (levels === 0 || this._selectedIds.size === 0) {
        return counts;
    }

    this._selectedIds.forEach(id => {
        const index = this._idToIndex.get(id);
        const row = index === undefined ? null : this._sortedRows[index];

        if (!row || this._isLineItemProcessed(row)) {
            return;
        }

        for (let level = 0; level < levels; level++) {
            const keys = this._sortedKeys[level];

            if (keys) {
                counts[level].set(keys[index], (counts[level].get(keys[index]) || 0) + 1);
            }
        }
    });

    return counts;
}

// Summary of the distinct values of a group in a column to the right of the grouped ones.
// mode 'count': always the count ("1 Project", "2 Activities"), used when only column 0 is grouped.
// mode 'value': the value itself when there is exactly one ("Development"), else the count.
// mode 'list': the value, or the actual values ("Development, Testing", at most
//              TIMESHEET_NAMES_SHOWN followed by "+N more"), used when 3 columns are grouped.
// "-" when there is no value.
_summaryLabel(values, one, many, mode) {
    if (values.size === 0) {
        return '-';
    }

    if (mode === 'count') {
        return this._plural(values.size, one, many);
    }

    if (values.size === 1) {
        return String(values.values().next().value);
    }

    if (mode === 'list') {
        const names = Array.from(values.values()).map(String).sort(NAME_COLLATOR.compare);
        const rest = names.length - TIMESHEET_NAMES_SHOWN;

        return names.slice(0, TIMESHEET_NAMES_SHOWN).join(', ') + (rest > 0 ? ' +' + rest + ' more' : '');
    }

    return this._plural(values.size, one, many);
}

// "1 Project" / "100 Projects".
_plural(count, one, many) {
    return count + ' ' + (count === 1 ? one : many);
}

// Builds, once per _recompute and for the COMPLETE filtered + sorted set:
//  - the group key of every record per level (nested: key of level n = key of level n-1 + token),
//  - record count / duration per group and the selectable records per group,
//  - the id -> index lookup,
//  - one "group row" per deepest-level group with the summaries shown in the columns to the
//    right of the grouped ones (distinct employees / projects / activities / statuses,
//    date range, total duration).
_buildGroupCaches(sorted, cols) {
    const levels = Math.min(
        this.groupingIndexes ? this.groupingIndexes.length : 0,
        6,
        cols.length
    );

    const keysByLevel = [];
    const totals = [];
    const stats = new Map();
    const idToIndex = new Map();
    const groupRows = [];
    let current = null;

    for (let level = 0; level < levels; level++) {
        keysByLevel.push(new Array(sorted.length));
        totals.push(new Map());
    }

    for (let i = 0; i < sorted.length; i++) {
        const row = sorted[i];
        idToIndex.set(row.id, i);

        if (levels === 0) {
            continue;
        }

        const selectable = !this._isLineItemProcessed(row);
        const duration = parseFloat(row.duration) || 0;
        const levelKeys = new Array(levels);
        let key = '';

        for (let level = 0; level < levels; level++) {
            key += '|L' + level + ':' + this._getGroupingToken(row, cols[level]);
            keysByLevel[level][i] = key;
            levelKeys[level] = key;

            let stat = stats.get(key);

            if (!stat) {
                stat = { count: 0, totalDuration: 0 };
                stats.set(key, stat);
            }

            stat.count += 1;
            stat.totalDuration += duration;

            if (selectable) {
                totals[level].set(key, (totals[level].get(key) || 0) + 1);
            }
        }

        if (!current || current.key !== key) {
            current = {
                key,
                levelKeys,
                record: row,
                order: groupRows.length,
                count: 0,
                duration: 0,
                employees: new Map(),   // id -> name
                projects: new Map(),    // id -> name
                activities: new Set(),
                statuses: new Set(),
                timesheets: new Set(),
                minDate: null,
                maxDate: null
            };
            groupRows.push(current);
        }

        current.count += 1;
        current.duration += duration;
        const employeeToken = row.employeeId || row.employeeName || '';
        const projectToken = row.projectId || row.projectName || '';

        if (!current.employees.has(employeeToken)) {
            current.employees.set(employeeToken, row.employeeName || employeeToken);
        }

        if (!current.projects.has(projectToken)) {
            current.projects.set(projectToken, row.projectName || projectToken);
        }

        if (row.activityName && row.activityName !== '-') {
            current.activities.add(String(row.activityName));
        }

        if (row.status) {
            current.statuses.add(String(row.status));
        }

        if (this._timesheetMode && row.timesheetName) {
            current.timesheets.add(String(row.timesheetName));
        }

        const date = row.date ? String(row.date).substring(0, 10) : null;

        if (date) {
            if (!current.minDate || date < current.minDate) {
                current.minDate = date;
            }

            if (!current.maxDate || date > current.maxDate) {
                current.maxDate = date;
            }
        }
    }

    this._sortedKeys = keysByLevel;
    this._groupTotals = totals;
    this._groupStats = stats;
    this._idToIndex = idToIndex;
    this._groupLevels = levels;
    this._groupRows = groupRows;

    if (levels > 0) {
        this._sortGroupRowsBySummary(cols, levels);
    }
}

// Value a group row has in a summarised (right-hand) column; used to sort group rows.
_groupSummaryValue(group, colId) {
    switch (colId) {
        case 'employeeName': return group.employees.size;
        case 'date': return group.minDate || '';
        case 'projectName': return group.projects.size;
        case 'activityName': return group.activities.size;
        case 'duration': return group.duration;
        case 'status': return Array.from(group.statuses).sort().join(',');
        default: return '';
    }
}

// Sorting by a column to the right of the grouped ones orders the group rows by that
// column's summary. Group rows stay under their parent group (parents keep their order).
_sortGroupRowsBySummary(cols, levels) {
    // Only an explicit sort click reorders group rows by a summary; the default sort column must not.
    const activeIdx = cols.findIndex(col => col.id === this._summarySortColId);

    if (activeIdx < levels) {
        return;
    }

    const col = cols[activeIdx];
    const direction = col.sortDirection === 'desc' ? -1 : 1;
    const parentLevel = levels - 2;
    const parentRank = new Map();

    this._groupRows.forEach(group => {
        if (parentLevel >= 0 && !parentRank.has(group.levelKeys[parentLevel])) {
            parentRank.set(group.levelKeys[parentLevel], parentRank.size);
        }
    });

    const rank = group => (parentLevel >= 0 ? parentRank.get(group.levelKeys[parentLevel]) : 0);

    this._groupRows.sort((a, b) => {
        const rankA = rank(a);
        const rankB = rank(b);

        if (rankA !== rankB) {
            return rankA - rankB;
        }

        const valueA = this._groupSummaryValue(a, col.id);
        const valueB = this._groupSummaryValue(b, col.id);

        if (valueA < valueB) {
            return -direction;
        }

        if (valueA > valueB) {
            return direction;
        }

        return a.order - b.order;
    });
}

// Ungrouped view: one row per record (50 per page).
_buildDisplayRows(data, cols) {
    if (!data || !data.length) {
        return [];
    }

    return data.map((raw, index) => {
        const row = {
            id: raw.id || ('row_' + index),
            timesheetId: raw.timesheetId,
            timesheetName: raw.timesheetName,
            lineItemId: raw.lineItemId || null,
            isPartialAllowed: raw.isPartialAllowed === true,
            rowNum: index + 1,
            records: [raw],
            cells: [],
            hidden: false,
            selected: this._selectedIds.has(raw.id),
            actioned: this._isLineItemProcessed(raw)
        };

        cols.forEach(col => {
            const isStatus = col.id === 'status';

            row.cells.push({
                id: col.id + '_' + row.id,
                colId: col.id,
                value: raw[col.fieldName] != null ? String(raw[col.fieldName]) : '',
                summaryValue: '',
                rowspan: 1,
                showCell: true,
                isGrouped: false,
                isStatus,
                statusClass: isStatus ? raw.statusClass : '',
                isDuration: col.isDuration
            });
        });

        return row;
    });
}

// Grouped view: one row per deepest-level group (50 group rows per page).
//  - Grouped columns (the first N): one merged cell per group at every level, with the group
//    checkbox, "(records in the group)" and "x of y selected".
//  - Columns to the right: a summary of ALL records of the group
//    (e.g. "100 Employees", "100 Projects", "1 Activity", "2026-09-14 → 2026-11-27", "800 Hours").
_buildGroupedRows(groups, cols) {
    if (!groups || !groups.length) {
        return [];
    }

    const levels = this._groupLevels;
    const deepest = levels - 1;
    const count = groups.length;
    const runLengths = [];

    for (let level = 0; level < levels; level++) {
        const run = new Array(count);

        for (let i = count - 1; i >= 0; i--) {
            run[i] =
                i + 1 < count && groups[i + 1].levelKeys[level] === groups[i].levelKeys[level]
                    ? run[i + 1] + 1
                    : 1;
        }

        runLengths.push(run);
    }

    const selectedCounts = this._getSelectedGroupCounts(levels);

    // 1 grouped column: counts; 2: the value when single, else the count; 3: the actual values.
    const summaryMode = levels === 1 ? 'count' : (levels >= 3 ? 'list' : 'value');

    return groups.map((group, index) => {
        const record = group.record;
        const deepKey = group.levelKeys[deepest];
        const deepTotal = this._groupTotals[deepest].get(deepKey) || 0;
        const deepSelected = selectedCounts[deepest].get(deepKey) || 0;
        // Timesheet column (not a grouped column): list the group's timesheet names.
        const allNames = group.timesheets.size > 0
            ? Array.from(group.timesheets).sort(NAME_COLLATOR.compare)
            : [];
        const hiddenNames = Math.max(0, allNames.length - TIMESHEET_NAMES_SHOWN);

        const row = {
            id: group.key,
            timesheetId: record.timesheetId,
            // One-line text (works with a template that only shows row.timesheetName).
            timesheetName: allNames.length > 0
                ? allNames.slice(0, TIMESHEET_NAMES_SHOWN).join(', ') + (hiddenNames > 0 ? ' +' + hiddenNames + ' more' : '')
                : '',
            timesheetNames: allNames.length > 0
                ? allNames.slice(0, TIMESHEET_NAMES_SHOWN).map(name => ({ name }))
                : null,
            timesheetMore: hiddenNames > 0 ? '+' + hiddenNames + ' more' : '',
            timesheetTitle: hiddenNames > 0 ? allNames.join(', ') : '',
            lineItemId: null,
            isPartialAllowed: record.isPartialAllowed === true,
            rowNum: index + 1,
            records: [record],
            cells: [],
            hidden: false,
            selected: deepTotal > 0 && deepSelected === deepTotal,
            actioned: deepTotal === 0
        };

        cols.forEach((col, colIndex) => {
            const isStatus = col.id === 'status';
            const cellId = col.id + '_' + row.id;

            // Grouped column.
            if (colIndex < levels) {
                const groupKey = group.levelKeys[colIndex];
                const showCell = index === 0 || groups[index - 1].levelKeys[colIndex] !== groupKey;
                const rowspan = showCell ? runLengths[colIndex][index] : 0;
                let value = record[col.fieldName] != null ? String(record[col.fieldName]) : '';

                if (!value && col.id === 'employeeName') {
                    value = record.employeeName || record.employeeId || '';
                }

                if (showCell) {
                    const stat = this._groupStats.get(groupKey);
                    value += ' (' + (stat ? stat.count : group.count) + ')';
                }

                const total = this._groupTotals[colIndex].get(groupKey) || 0;
                const selected = selectedCounts[colIndex].get(groupKey) || 0;

                row.cells.push(Object.assign({
                    id: cellId,
                    colId: col.id,
                    value,
                    summaryValue: '',
                    rowspan,
                    showCell,
                    isGrouped: true,
                    isStatus,
                    statusClass: '',
                    isDuration: col.isDuration
                }, this._getGroupCheckboxState(total, selected, colIndex, groupKey, showCell)));
                return;
            }

            // Column to the right of the grouped ones: summary of the whole group.
            let value = '';
            let statusItems = null;

            switch (col.id) {
                case 'employeeName':
                    value = this._summaryLabel(group.employees, 'Employee', 'Employees', summaryMode);
                    break;
                case 'projectName':
                    value = this._summaryLabel(group.projects, 'Project', 'Projects', summaryMode);
                    break;
                case 'activityName':
                    value = this._summaryLabel(group.activities, 'Activity', 'Activities', summaryMode);
                    break;
                case 'date':
                    value = !group.minDate
                        ? ''
                        : (group.minDate === group.maxDate
                            ? group.minDate
                            : group.minDate + ' → ' + group.maxDate);
                    break;
                case 'duration': {
                    const hours = this._formatDurationValue(group.duration);
                    value = hours + (hours === '1' ? ' Hour' : ' Hours');
                    break;
                }
                case 'status':
                    statusItems = Array.from(group.statuses).sort().map(status => ({
                        label: status,
                        className: this._statusClass(status)
                    }));
                    if (statusItems.length === 0) {
                        statusItems = null;
                    }
                    break;
                default:
                    break;
            }

            row.cells.push({
                id: cellId,
                colId: col.id,
                value,
                summaryValue: '',
                rowspan: 1,
                showCell: true,
                isGrouped: false,
                isStatus,
                statusClass: '',
                statusItems,
                isDuration: col.isDuration
            });
        });

        return row;
    });
}

// Handles column sorting.
handleSort(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;

if (!colId) {
return;
}
if (colId === 'timesheet') {
this._activeSortColId = 'timesheet';

this.timesheetSortDirection =
    this.timesheetSortDirection === 'asc'
        ? 'desc'
        : 'asc';

this._resetVisibleRecords();
this._recompute();
return;
}

this._activeSortColId = colId;
this._summarySortColId = colId;

this.columns = this.columns.map(col => {
if (col.id === colId) {
return {
...col,
sortDirection:
col.sortDirection === 'asc'
? 'desc'
: 'asc'
};
}

return col;
});

// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();
}
// Handles column grouping.
// Clicking the next available column adds one level. Clicking an active
// grouped column removes that level and every child level, returning to the

// Handles column grouping.
handleHeaderGroupBy(event) {
event.stopPropagation();

const columnIndex = Number(
event.currentTarget.dataset.columnIndex
);


if (
Number.isNaN(columnIndex) ||
columnIndex < 0 ||
columnIndex > 5
) {
return;
}

const currentLength = this.groupingIndexes.length;
const column = this.orderedColumns[columnIndex];

// Only the next column can be newly grouped, and never Duration or Activity.
if (columnIndex === currentLength) {
if (!column || NON_GROUPABLE_COLUMN_IDS.has(column.id)) {
    return;
}
this.groupingIndexes = [
    ...this.groupingIndexes,
    columnIndex
];
// Clicking any currently grouped column expands it and removes
// all grouping levels to its right.
} else if (columnIndex < currentLength) {
this.groupingIndexes = Array.from(
    { length: columnIndex },
    (_, index) => index
);
} else {
// Future columns are disabled until the previous level is grouped.
return;
}

// Grouping is done in the browser on the rows already loaded.
this._resetVisibleRecords();
this._recompute();

}

// Toggles a column filter.
handleColFilterToggle(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;

// One shared state: opening a popup closes whichever other one was open; clicking the open
// one again closes it. Selections and search text are not touched.
this.activeFilterColumn = this.activeFilterColumn === colId ? null : colId;
this.isTimesheetFilterOpen = false;
}

// Closes a column filter.
handleColFilterClose(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;

if (this.activeFilterColumn === colId) {
this.activeFilterColumn = null;
}

}

// Distinct values of a column exactly as the popup lists them (blank -> "(Blank)").
_distinctFilterValues(colId) {
const values = new Set();
(this.allFilterValues[colId] || []).forEach(value => {
values.add(
    value != null && String(value).trim() !== ''
        ? String(value).trim()
        : '(Blank)'
);
});
return Array.from(values);
}

// Values currently listed in a popup after its Search Values text is applied.
_searchedFilterValues(colId) {
const query = (this._filterSearchText[colId] || '').trim().toLowerCase();
const all = this._distinctFilterValues(colId);
return query ? all.filter(v => v.toLowerCase().includes(query)) : all;
}

// Search Values typing: only this column's search text changes.
handleFilterSearchInput(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;
this._filterSearchText = Object.assign({}, this._filterSearchText, {
[colId]: event.target.value
});
}

// Applies Select All (checked = true) / Clear All (checked = false) to the values shown by the
// current search; selections outside the search results are kept. Returns false when no search
// text is active so the caller keeps the original whole-column behaviour.
_applyFilterToSearchResults(colId, checked) {
if (!(this._filterSearchText[colId] || '').trim()) {
return false;
}

const all = this._distinctFilterValues(colId);
const current = this._columnFilterSelections[colId];
const next = current == null ? new Set(all) : new Set(current);

this._searchedFilterValues(colId).forEach(v => {
if (checked) {
    next.add(v);
} else {
    next.delete(v);
}
});

this._columnFilterSelections = Object.assign({}, this._columnFilterSelections, {
[colId]: next.size === all.length ? null : next
});
return true;
}

// Handles dropdown clicks.
handleDropdownClick(event) {
event.stopPropagation();
}

// Selects all filter values.
handleFilterSelectAll(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;

if (!this._applyFilterToSearchResults(colId, true)) {
const nextMap = Object.assign({}, this._columnFilterSelections);

nextMap[colId] = null;
this._columnFilterSelections = nextMap;
}

// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();

}

// Clears all filter values.
handleFilterClearAll(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;

if (!this._applyFilterToSearchResults(colId, false)) {
const nextMap = Object.assign({}, this._columnFilterSelections);

nextMap[colId] = new Set();
this._columnFilterSelections = nextMap;
}

// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();

}

// Updates filter values.
handleFilterOptionChange(event) {
event.stopPropagation();

const colId = event.currentTarget.dataset.colId;
const val = event.target.value;
const checked = event.target.checked;

const targetCol = this.columns.find(c => c.id === colId);

if (!targetCol) {
return;
}

let currentSet = this._columnFilterSelections[colId];

if (currentSet == null) {
currentSet = new Set();

const allValues = this.allFilterValues[colId] || [];
allValues.forEach(value => {
const v =
    value != null &&
    String(value).trim() !== ''
        ? String(value).trim()
        : '(Blank)';
currentSet.add(v);
});

} else {
currentSet = new Set(currentSet);
}

if (checked) {
currentSet.add(val);
} else {
currentSet.delete(val);
}

const allDistinct = new Set();

const allValuesForDistinct = this.allFilterValues[colId] || [];
allValuesForDistinct.forEach(value => {
const v =
    value != null &&
    String(value).trim() !== ''
        ? String(value).trim()
        : '(Blank)';
allDistinct.add(v);
});

const nextMap = Object.assign({}, this._columnFilterSelections);

nextMap[colId] =
currentSet.size === allDistinct.size
? null
: currentSet;

this._columnFilterSelections = nextMap;

// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();
}
handleTimesheetFilterToggle(event) {
event.stopPropagation();

this.isTimesheetFilterOpen =
    !this.isTimesheetFilterOpen;
// Only one filter popup at a time: opening this one closes any column popup.
this.activeFilterColumn = null;
}

handleTimesheetFilterClose(event) {
event.stopPropagation();

this.isTimesheetFilterOpen = false;
}

handleTimesheetFilterSelectAll(event) {
event.stopPropagation();

this.timesheetFilterSelections = null;
this.isTimesheetFilterOpen = true;

this._resetVisibleRecords();
this._recompute();
}

handleTimesheetFilterClearAll(event) {
event.stopPropagation();

this.timesheetFilterSelections = new Set();
this.isTimesheetFilterOpen = true;

this._resetVisibleRecords();
this._recompute();
}

handleTimesheetFilterOptionChange(event) {
event.stopPropagation();

const value = event.target.value;
const checked = event.target.checked;

let currentSet = this.timesheetFilterSelections;

if (currentSet == null) {
    currentSet = new Set(
        this.timesheetFilterOptions.map(
            option => option.value
        )
    );
} else {
    currentSet = new Set(currentSet);
}

if (checked) {
    currentSet.add(value);
} else {
    currentSet.delete(value);
}

const allValues = new Set(
    this.timesheetFilterOptions.map(
        option => option.value
    )
);

this.timesheetFilterSelections =
    currentSet.size === allValues.size
        ? null
        : currentSet;

this._resetVisibleRecords();
this._recompute();
}

handleTimesheetSort(event) {
event.stopPropagation();

this._activeSortColId = 'timesheet';

this.timesheetSortDirection =
    this.timesheetSortDirection === 'asc'
        ? 'desc'
        : 'asc';

this._resetVisibleRecords();
this._recompute();
}

// Starts column dragging.
handleColDragStart(event) {
const colId = event.currentTarget.dataset.colId;

this._dragColId = colId;
this._dragTarget = null;

if (event.dataTransfer) {
event.dataTransfer.effectAllowed = 'move';
event.dataTransfer.setData('text/plain', colId);
}

const sourceTh = event.currentTarget.closest('th');

if (sourceTh) {
sourceTh.classList.add('tli-column-dragging');
}
}

// Handles column drag-over.
handleColDragOver(event) {
event.preventDefault();
event.stopPropagation();

const targetId = event.currentTarget.dataset.colId;

if (
!this._dragColId ||
!targetId ||
targetId === this._dragColId
) {
return;
}

if (event.dataTransfer) {
event.dataTransfer.dropEffect = 'move';
}

this._dragTarget = targetId;

this.template
.querySelectorAll('.tli-column-drag-over')
.forEach(el => {
el.classList.remove('tli-column-drag-over');
});

event.currentTarget.classList.add(
'tli-column-drag-over'
);
}

// Handles column drag-leave.
handleColDragLeave(event) {
const th = event.currentTarget;

if (!th.contains(event.relatedTarget)) {
th.classList.remove(
'tli-column-drag-over'
);

if (
this._dragTarget ===
th.dataset.colId
) {
    this._dragTarget = null;
}

}
}

// Reorders a column.

// Swaps the positions of two columns.
handleColDrop(event) {
    event.preventDefault();
    event.stopPropagation();

    const sourceId =
        event.dataTransfer?.getData('text/plain') ||
        this._dragColId;

    const targetId =
        event.currentTarget.dataset.colId;

    if (!sourceId || !targetId || sourceId === targetId) {
        this._resetColumnDrag();
        return;
    }

    const sourceIndex = this.columns.findIndex(
        col => col.id === sourceId
    );

    const targetIndex = this.columns.findIndex(
        col => col.id === targetId
    );

    if (sourceIndex === -1 || targetIndex === -1) {
        this._resetColumnDrag();
        return;
    }

    const groupedCount = this.groupingIndexes.length;

    // Grouped columns must remain in the grouped section.
    // This preserves the existing grouping implementation.
    if (
        groupedCount > 0 &&
        (
            (sourceIndex < groupedCount) !==
            (targetIndex < groupedCount)
        )
    ) {
        this.showToast(
            'Column Reorder',
            'Please reorder grouped columns within the grouped section and other columns within the remaining section.',
            'warning'
        );

        this._resetColumnDrag();
        return;
    }

    // Copy the existing column configuration.
    const swappedColumns = [...this.columns];

    // Swap the two column objects.
    [
        swappedColumns[sourceIndex],
        swappedColumns[targetIndex]
    ] = [
        swappedColumns[targetIndex],
        swappedColumns[sourceIndex]
    ];

    // Update column order without changing column IDs or field mappings.
    this.columns = swappedColumns.map((col, index) => ({
        ...col,
        order: index + 1
    }));

    this._resetColumnDrag();

    // Grouping summaries are rebuilt in the browser.
    this._resetVisibleRecords();
    this._recompute();
}


// Ends column dragging.
handleColDragEnd() {
// Resets column drag state.
this._resetColumnDrag();
}

// Resets column drag state.
_resetColumnDrag() {

this.template
.querySelectorAll(
'.tli-column-dragging, .tli-column-drag-over'
)
.forEach(el => {

el.classList.remove(
'tli-column-dragging',
'tli-column-drag-over'
);

});

this._dragColId = null;
this._dragTarget = null;
}
renderedCallback() {
    if (this.groupingIndexes.length === 0) {
        return;
    }

    // "indeterminate" can only be set from JS; touch a checkbox only when its state differs.
    this.template
        .querySelectorAll('input.tli-col-checkbox[data-group-key]')
        .forEach(checkbox => {
            const indeterminate = checkbox.dataset.indeterminate === 'true';

            if (checkbox.indeterminate !== indeterminate) {
                checkbox.indeterminate = indeterminate;
            }
        });
}

// Handles row selection (ungrouped view).
handleRowSelect(event) {
    const rowId = event.target.dataset.id;
    const checked = event.target.checked;

    const rowIndex = this.tableRows.findIndex(row => row.id === rowId);

    if (rowIndex === -1) {
        return;
    }

    if (this.tableRows[rowIndex].actioned) {
        event.target.checked = false;
        return;
    }

    if (checked) {
        this._selectedIds.add(rowId);
    } else {
        this._selectedIds.delete(rowId);
    }

    // Only the clicked row changes, so only that row object is replaced.
    const rows = this.tableRows.slice();
    rows[rowIndex] = { ...rows[rowIndex], selected: checked };
    this.tableRows = rows;

    this._syncSelectedIds();

    // Group checkbox counts only exist while grouped.
    if (this.groupingIndexes.length > 0) {
        this._renderVisibleRows();
    }
}

// Handles group selection.
handleGroupSelect(event) {
    event.stopPropagation();

    const groupKey = event.currentTarget.dataset.groupKey;
    const groupLevel = Number(event.currentTarget.dataset.groupLevel);
    const checked = event.target.checked;

    if (!groupKey || Number.isNaN(groupLevel)) {
        return;
    }

    this._applyGroupSelection(groupKey, groupLevel, checked);
}

// Selects / deselects EVERY record of a group (also the ones not loaded yet by Load More),
// so the "x of y selected" text, the (y) in the label and what Approve / Reject act on all agree.
_applyGroupSelection(groupKey, groupLevel, checked) {
    const keys = this._sortedKeys[groupLevel];

    if (!keys) {
        return;
    }

    for (let i = 0; i < keys.length; i++) {
        if (keys[i] !== groupKey) {
            continue;
        }

        const record = this._sortedRows[i];

        if (!record || this._isLineItemProcessed(record)) {
            continue;
        }

        if (checked) {
            this._selectedIds.add(record.id);
        } else {
            this._selectedIds.delete(record.id);
        }
    }

    this._syncSelectedIds();
    this._renderVisibleRows();
}

// Handles select-all (the rows currently shown).
handleSelectAll(event) {
    const checked = event.target.checked;

    this._selectedIds.clear();

    if (checked) {
        this.tableRows.forEach(row => {
            if (!row.hidden && !row.actioned) {
                this._selectedIds.add(row.id);
            }
        });
    }

    this._syncSelectedIds();
    this._renderVisibleRows();
}

// Derives the ids sent to Apex from the selection, limited to records that are
// in the current filtered set (a record hidden by a filter is never approved / rejected).
_syncSelectedIds() {
    const lineItemSet = new Set();
    const timesheetSet = new Set();

    this._selectedIds.forEach(id => {
        const index = this._idToIndex.get(id);
        const row = index === undefined ? null : this._sortedRows[index];

        if (!row || this._isLineItemProcessed(row)) {
            return;
        }

        if (row.isPartialAllowed === false) {
            if (row.timesheetId) {
                timesheetSet.add(row.timesheetId);
            }
        } else if (row.lineItemId) {
            lineItemSet.add(row.lineItemId);
        }
    });

    this.selectedLineItemIds = Array.from(lineItemSet);
    this.selectedTimesheetIds = Array.from(timesheetSet);
}

// Clears row selection.
_clearSelection() {
    this._selectedIds.clear();
    this.selectedLineItemIds = [];
    this.selectedTimesheetIds = [];
    this._renderVisibleRows();
}

// Handles custom date changes.
handleCustomDateChange(event) {
const fieldName = event.target.name;

if (fieldName === 'startDate') {
this.customStartDate = event.detail.value;

window.localStorage.setItem(
'managerApprovalCustomStartDate',
this.customStartDate
);

} else if (fieldName === 'endDate') {
this.customEndDate = event.detail.value;

window.localStorage.setItem(
'managerApprovalCustomEndDate',
this.customEndDate
);

}

if (this.customStartDate && this.customEndDate) {
this.fetchData();
}
}

// Handles date range changes.
handleDateRangeChange(event) {
this.dateRange = event.detail.value;

// Remember selected date range after page refresh
window.localStorage.setItem(
'managerApprovalDateRange',
this.dateRange
);

// Normal date ranges fetch immediately
if (this.dateRange !== 'Custom') {
    this.fetchData();
}

}

// Handles status filter changes.
handleStatusFilterChange(event) {
this.statusFilter = event.detail.value;
// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();
}

// Handles employee search changes.
handleEmployeeSearchChange(event) {
this.employeeSearch = event.target.value;
// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();
this._scheduleSummaryRefresh();
}

// Handles project filter changes.
handleProjectFilterChange(event) {
this.projectFilter = event.detail.value;
// Recomputes table rows.
this._resetVisibleRecords();
this._recompute();
this._scheduleSummaryRefresh();
}

// Resets table filters.
handleClearFilters() {
this.dateRange = 'All Pending';
window.localStorage.setItem(
'managerApprovalDateRange',
'All Pending'
);
this.statusFilter = 'All';
this.employeeSearch = '';
this.projectFilter = 'All';

this._columnFilterSelections = {};
this._filterSearchText = {};

// Clears row selection.
this._clearSelection();

this.fetchData();

}

// Validates submitted timesheets.
validateSubmittedTimesheets() {
const selectedIds = new Set(this.selectedLineItemIds || []);
const submittedTimesheetIds = new Set();

this._rawRows.forEach(row => {
if (
    row.isPartialAllowed === true &&
    row.timesheetId &&
    row.lineItemId &&
    row.timesheetStatus === 'Submitted' &&
    selectedIds.has(row.lineItemId)
) {
    submittedTimesheetIds.add(row.timesheetId);
}
});

if (submittedTimesheetIds.size === 0) {
return true;
}

for (const timesheetId of submittedTimesheetIds) {
const allLineItems = this._rawRows.filter(row =>
    row.isPartialAllowed === true &&
    row.timesheetId === timesheetId &&
    row.lineItemId
);

const selectedLineItems = allLineItems.filter(row =>
    selectedIds.has(row.lineItemId)
);

if (selectedLineItems.length !== allLineItems.length) {
    return false;
}
}

return true;

}
// Kept only because the existing template still binds onmousedown to it.
handleApproveMouseDown() {}

get hasSelectedLineItems() {
    return this.selectedLineItemIds.length > 0;
}

get hasSelectedTimesheets() {
    return this.selectedTimesheetIds.length > 0;
}

get confirmButtonLabel() {
    return this.isApproveMode ? 'Confirm Approval' : 'Confirm Reject';
}

get isConfirmDisabled() {
    return this.isApproveMode && this._isApproving;
}

get confirmButtonVariant() {
    return this.isApproveMode ? 'success' : 'destructive';
}

// Opens the shared bulk modal in approve mode.
handleApprove() {
    if (this.isNoSelection) {
        this.showToast(
            'Warning',
            'Please select at least one record to approve.',
            'warning'
        );
        return;
    }
    this.isApproveMode = true;
    this.isBulkRejectModalOpen = true;
}

// Approves the selected line items and/or timesheets (existing logic, run on confirm).
_executeApprove() {
    if (this._isApproving) {
        return;
    }

    const lineItemIds = [...this.selectedLineItemIds];
    const timesheetIds = [...this.selectedTimesheetIds];
    const requests = [];

    // Partial Allowed = TRUE: approval at line-item level.
    if (lineItemIds.length > 0) {
        requests.push(
            approveLineItems({ lineItemIds }).then(result => {
                if (result && result.startsWith('Error:')) {
                    throw new Error(result);
                }
                lineItemIds.forEach(id => this._processedRowIds.add(id));
            })
        );
    }

    // Partial Allowed = FALSE: approval at timesheet level.
    if (timesheetIds.length > 0) {
        requests.push(
            approveTimesheets({ timesheetIds }).then(result => {
                if (result && result.startsWith('Error:')) {
                    throw new Error(result);
                }
                timesheetIds.forEach(id => this._processedRowIds.add(id));
            })
        );
    }

    if (requests.length === 0) {
        this.showToast(
            'Error',
            'No valid records found for approval.',
            'error'
        );
        return;
    }

    this._isApproving = true;

    Promise.all(requests)
        .then(() => {
            this._clearSelection();
            this.closeBulkRejectModal();
            this.showToast(
                'Success',
                'Selected records approved successfully.',
                'success'
            );
            this.fetchData();
        })
        .catch(error => {
            this.showToast(
                'Error',
                (error && error.body && error.body.message) ||
                (error && error.message) ||
                'Approval failed.',
                'error'
            );
        })
        .finally(() => {
            this._isApproving = false;
        });
}

// Opens the rejection dialog.
handleBulkReject() {
if (this.isNoSelection) {
this.showToast(
'Warning',
'Please select at least one line item to reject.',
'warning'
);
return;
}



this.bulkRejectionReason = '';
this.isApproveMode = false;
this.isBulkRejectModalOpen = true;
}

// Closes the rejection dialog.
closeBulkRejectModal() {
this.isBulkRejectModalOpen = false;
this.isApproveMode = false;
this.bulkRejectionReason = '';
}

// Updates the rejection reason.
handleBulkRejectionReasonChange(event) {
this.bulkRejectionReason = event.target.value;
}

// Rejects selected line items.
confirmBulkReject() {
if (this.isApproveMode) {
this._executeApprove();
return;
}
if (!this.bulkRejectionReason || !this.bulkRejectionReason.trim()) {
this.showToast('Warning', 'Please provide a reason for rejection.', 'warning');
return;
}

if (this.isNoSelection) {
this.showToast('Warning', 'Please select at least one record to reject.', 'warning');
return;
}

const lineItemIds = [...this.selectedLineItemIds];
const timesheetIds = [...this.selectedTimesheetIds];
const rejectionNotes = this.bulkRejectionReason.trim();
const requests = [];

if (lineItemIds.length > 0) {
requests.push(
    rejectLineItemsWithNotes({
        lineItemIds,
        rejectionNotes
    }).then(result => {
        if (result && result.startsWith('Error:')) {
            throw new Error(result);
        }
        lineItemIds.forEach(id => this._processedRowIds.add(id));
    })
);
}

if (timesheetIds.length > 0) {
requests.push(
    rejectTimesheets({ timesheetIds, rejectionNotes })
        .then(result => {
            if (result && result.startsWith('Error:')) {
                throw new Error(result);
            }
            timesheetIds.forEach(id => this._processedRowIds.add(id));
        })
);
}

Promise.all(requests)
.then(() => {
    this._clearSelection();
    this.closeBulkRejectModal();
    this.showToast(
        'Success',
        'Selected records rejected successfully.',
        'success'
    );
    this.fetchData();
})
.catch(error => {
    this.showToast(
        'Error',
        error.body ? error.body.message : error.message,
        'error'
    );
});

}

// Returns the status CSS class.
_statusClass(st) {
if (st === 'Approved') {
return 'status-pill status-approved';
}

if (st === 'Partial Approved') {
return 'status-pill status-partial-approved';
}

if (st === 'Partial Submitted') {
return 'status-pill status-partial';
}

if (st === 'New') {
return 'status-pill status-new';
}

if (st === 'Rejected') {
return 'status-pill status-rejected';
}

if (st === 'Submitted') {
return 'status-pill status-submitted';
}

return 'status-pill status-submitted';
}

// Displays a toast message.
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